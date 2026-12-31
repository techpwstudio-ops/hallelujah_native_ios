import Foundation
import Testing
@testable import Hallelujah

// NIST SP 800-38A, F.5.5 (CTR-AES256.Encrypt).
private let nistKey = bytes("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
private let nistIV = bytes("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
private let nistPlain = bytes(
    "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
        + "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710"
)
private let nistCipher = bytes(
    "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c5"
        + "2b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6"
)

/// The same vectors as the Flutter app's `test/services/offline_media_crypto_test.dart`:
/// a file encrypted by one app's code must read back with the other's.
struct OfflineMediaCryptoTests {
    @Test func matchesTheNISTVector() throws {
        #expect(try OfflineMediaCrypto.xor(nistPlain, at: 0, key: nistKey, iv: nistIV) == nistCipher)
        #expect(try OfflineMediaCrypto.xor(nistCipher, at: 0, key: nistKey, iv: nistIV) == nistPlain)
    }

    @Test func decryptsAnyRangeOnItsOwn() throws {
        for start in [0, 1, 15, 16, 17, 31, 33, 50] {
            for end in [start + 1, start + 7, 64] where end <= 64 && end > start {
                let part = try OfflineMediaCrypto.xor(Array(nistCipher[start..<end]), at: UInt64(start), key: nistKey, iv: nistIV)
                #expect(part == Array(nistPlain[start..<end]), "range \(start)..<\(end)")
            }
        }
    }

    @Test func counterCarriesAcrossBytes() {
        #expect(OfflineMediaCrypto.counter(iv: nistIV, blockIndex: 0) == nistIV)
        #expect(OfflineMediaCrypto.counter(iv: nistIV, blockIndex: 0x10203) == bytes("f0f1f2f3f4f5f6f7f8f9fafbfcff0102"))
    }

    @Test func newIVLeavesRoomForTheCounter() throws {
        for _ in 0..<64 {
            #expect(try OfflineMediaCrypto.newIV()[8] & 0x80 == 0)
        }
    }

    @Test func headerIsByteForByteTheFlutterOne() {
        let header = OfflineMediaCrypto.header(key: nistKey, iv: nistIV)
        #expect(header == bytes("484c4a454e430100b93c72b74bc8487df0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"))
        #expect(OfflineMediaCrypto.parseHeader(header) == .init(keyID: bytes("b93c72b74bc8487d"), iv: nistIV))
        #expect(OfflineMediaCrypto.parseHeader(Array("ID3\u{4}".utf8) + [UInt8](repeating: 0, count: 40)) == nil)
    }

    @Test func encryptsAFileInPlaceOnceAndReadsBackAnyRange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("song.m4a")
        let plain = (0..<(OfflineMediaCrypto.chunkSize * 2 + 12_345)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        try Data(plain).write(to: url)
        let key = try OfflineMediaCrypto.newKey()

        #expect(try OfflineMediaCrypto.encryptFileInPlace(at: url, key: key))
        #expect(try OfflineMediaCrypto.encryptFileInPlace(at: url, key: key) == false)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.size] as? Int) == plain.count + OfflineMediaCrypto.headerLength)
        #expect(!FileManager.default.fileExists(atPath: url.path + OfflineMediaCrypto.tempSuffix))

        let header = try #require(OfflineMediaCrypto.readHeader(at: url))
        #expect(header.matches(key: key))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        for (offset, length) in [(0, 100), (1_048_570, 20), (plain.count - 5, 5), (333, 70_000)] {
            let data = try OfflineMediaCrypto.decrypt(from: handle, offset: UInt64(offset), length: length, key: key, iv: header.iv)
            #expect([UInt8](data) == Array(plain[offset..<(offset + length)]))
        }
    }
}

private func bytes(_ hex: String) -> [UInt8] {
    var out: [UInt8] = []
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        out.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return out
}
