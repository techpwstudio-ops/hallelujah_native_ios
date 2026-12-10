import CommonCrypto
import CryptoKit
import Foundation
import Security

/// The encrypted-download file format, byte for byte the same as the Flutter
/// app's (`lib/services/offline/offline_media_crypto.dart`).
///
/// ```
/// offset  size  field
///      0     6  magic "HLJENC"
///      6     1  version (1)
///      7     1  reserved (0)
///      8     8  key id: first 8 bytes of SHA-256(key)
///     16    16  IV: the initial AES counter block
///     32     …  AES-256-CTR ciphertext of the original file
/// ```
///
/// Why CTR: AVPlayer seeks and reads byte ranges. CTR makes AES a keystream
/// that can start at any 16-byte block (counter = IV + block index), so any
/// range is decrypted on its own, in memory, and nothing is ever written to
/// disk in the clear. The ciphertext is as long as the file. There is no
/// authentication tag: the threat is copying a file out of the app, and a
/// tampered file only fails to play.
///
/// The IV is random with bit 7 of byte 8 cleared, so the low 64 bits of the
/// counter never wrap inside a file and every implementation (CommonCrypto,
/// OpenSSL, PointyCastle) produces the same keystream.
enum OfflineMediaCrypto {
    static let magic: [UInt8] = Array("HLJENC".utf8)
    static let version: UInt8 = 1
    static let headerLength = 32
    static let keyLength = 32
    /// Plaintext processed per call when encrypting a whole file.
    static let chunkSize = 1 << 20
    /// What an in-place encryption writes before it renames over the original.
    static let tempSuffix = ".hljtmp"

    struct Header: Equatable {
        let keyID: [UInt8]
        let iv: [UInt8]

        func matches(key: [UInt8]) -> Bool { OfflineMediaCrypto.keyID(key) == keyID }
    }

    enum CryptoError: Error { case randomFailed, cipherFailed(Int32), io(String) }

    static func randomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw CryptoError.randomFailed }
        return bytes
    }

    static func newKey() throws -> [UInt8] { try randomBytes(keyLength) }

    static func newIV() throws -> [UInt8] {
        var iv = try randomBytes(16)
        iv[8] &= 0x7F
        return iv
    }

    static func keyID(_ key: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: key).prefix(8)) }

    static func header(key: [UInt8], iv: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: headerLength)
        h.replaceSubrange(0..<6, with: magic)
        h[6] = version
        h.replaceSubrange(8..<16, with: keyID(key))
        h.replaceSubrange(16..<32, with: iv)
        return h
    }

    /// The header, or nil when `bytes` does not start with one (an older,
    /// unencrypted download).
    static func parseHeader(_ bytes: [UInt8]) -> Header? {
        guard bytes.count >= headerLength, Array(bytes[0..<6]) == magic, bytes[6] == version else { return nil }
        return Header(keyID: Array(bytes[8..<16]), iv: Array(bytes[16..<32]))
    }

    /// IV + blockIndex as a 128-bit big-endian integer.
    static func counter(iv: [UInt8], blockIndex: UInt64) -> [UInt8] {
        var out = iv
        var carry = blockIndex
        var i = 15
        while i >= 0, carry > 0 {
            let sum = UInt64(out[i]) + (carry & 0xFF)
            out[i] = UInt8(sum & 0xFF)
            carry = (carry >> 8) + (sum >> 8)
            i -= 1
        }
        return out
    }

    /// Encrypts or decrypts (the same thing in CTR) `data`, which sits at byte
    /// `offset` of the plaintext. Any offset works.
    static func xor(_ data: [UInt8], at offset: UInt64, key: [UInt8], iv: [UInt8]) throws -> [UInt8] {
        guard !data.isEmpty else { return [] }
        let skip = Int(offset % 16)
        let input = [UInt8](repeating: 0, count: skip) + data
        var ctr = counter(iv: iv, blockIndex: offset / 16)
        var cryptor: CCCryptorRef?
        var status = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
            &ctr, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor
        )
        guard status == CCCryptorStatus(kCCSuccess), let cryptor else { throw CryptoError.cipherFailed(status) }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        status = CCCryptorUpdate(cryptor, input, input.count, &output, output.count, &moved)
        guard status == CCCryptorStatus(kCCSuccess), moved == input.count else { throw CryptoError.cipherFailed(status) }
        return Array(output[skip...])
    }

    // MARK: Files

    static func readHeader(at url: URL) -> Header? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: headerLength) else { return nil }
        return parseHeader([UInt8](data))
    }

    /// Encrypts the file at `url` in place: writes `<name>.hljtmp`, then
    /// renames it over the original, so a crash leaves the untouched original
    /// or the finished file, never half of one. Returns false (and changes
    /// nothing) when it is already encrypted. Blocking: call off the main actor.
    @discardableResult
    static func encryptFileInPlace(at url: URL, key: [UInt8]) throws -> Bool {
        if readHeader(at: url) != nil { return false }
        let fileManager = FileManager.default
        let temp = url.appendingPathExtension(String(tempSuffix.dropFirst()))
        try? fileManager.removeItem(at: temp)
        guard fileManager.createFile(atPath: temp.path, contents: nil) else { throw CryptoError.io("create temp") }
        let iv = try newIV()
        do {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: temp)
            defer { try? output.close() }
            try output.write(contentsOf: Data(header(key: key, iv: iv)))
            var offset: UInt64 = 0
            while true {
                let chunk = try autoreleasepool { try input.read(upToCount: chunkSize) }
                guard let chunk, !chunk.isEmpty else { break }
                try output.write(contentsOf: Data(try xor([UInt8](chunk), at: offset, key: key, iv: iv)))
                offset += UInt64(chunk.count)
            }
            try output.synchronize()
        } catch {
            try? fileManager.removeItem(at: temp)
            throw error
        }
        // rename(2) swaps the finished file in atomically. A player that
        // still has the old file open keeps reading the old bytes.
        guard rename(temp.path, url.path) == 0 else {
            try? fileManager.removeItem(at: temp)
            throw CryptoError.io("rename failed: \(errno)")
        }
        return true
    }

    /// Plaintext bytes `[offset, offset + length)` of the encrypted file open
    /// in `handle`.
    static func decrypt(from handle: FileHandle, offset: UInt64, length: Int, key: [UInt8], iv: [UInt8]) throws -> Data {
        try handle.seek(toOffset: UInt64(headerLength) + offset)
        guard let data = try handle.read(upToCount: length), !data.isEmpty else { return Data() }
        return Data(try xor([UInt8](data), at: offset, key: key, iv: iv))
    }
}
