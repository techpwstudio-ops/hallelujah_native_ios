import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Encrypted downloads: turns a finished download into an encrypted file,
/// and opens one for the player. File format: `OfflineMediaCrypto`.
///
/// Old downloads (saved before this existed) keep playing exactly as before:
/// a file without the header is opened as a plain file. They are encrypted
/// in the background, one at a time, by `DownloadEngine`.
final class OfflineMediaVault: @unchecked Sendable {
    static let shared = OfflineMediaVault(keyStore: .shared)

    enum EncryptResult: Equatable { case encrypted, alreadyEncrypted, noKey, failed }

    private let keyStore: OfflineMediaKeyStore
    /// One encryption at a time, off the main thread: a migration of a
    /// large library never competes with itself for disk or CPU.
    private let queue = DispatchQueue(label: "today.hallelujah.offline-media.encrypt", qos: .utility)
    private let lock = NSLock()
    /// Files being encrypted right now, and who waits for each to finish.
    private var inProgress: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(keyStore: OfflineMediaKeyStore) {
        self.keyStore = keyStore
    }

    /// The asset for a downloaded file, or nil when it is encrypted with a
    /// key this install does not have (the caller streams the song instead).
    func playableAsset(for url: URL) -> AVURLAsset? {
        guard let header = OfflineMediaCrypto.readHeader(at: url) else { return AVURLAsset(url: url) }
        guard let key = keyStore.key(create: false), header.matches(key: key) else { return nil }
        return EncryptedMediaLoader.makeAsset(fileURL: url, key: key, iv: header.iv)
    }

    /// Returns at once unless `url` is being encrypted right now; then it
    /// returns when that is done (well under a second for a song). The
    /// player waits on this so it never opens a file mid-swap.
    func settled(_ url: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waits = lock.withLock {
                guard inProgress[url.path] != nil else { return false }
                inProgress[url.path]?.append(continuation)
                return true
            }
            if !waits { continuation.resume() }
        }
    }

    /// Encrypts the file in place, on the vault's own queue.
    func encrypt(_ url: URL) async -> EncryptResult {
        lock.withLock { inProgress[url.path] = inProgress[url.path] ?? [] }
        let result = await encryptOnQueue(url)
        let waiting = lock.withLock { inProgress.removeValue(forKey: url.path) ?? [] }
        waiting.forEach { $0.resume() }
        return result
    }

    private func encryptOnQueue(_ url: URL) async -> EncryptResult {
        await withCheckedContinuation { continuation in
            queue.async { [keyStore] in
                guard OfflineMediaCrypto.readHeader(at: url) == nil else {
                    continuation.resume(returning: .alreadyEncrypted)
                    return
                }
                guard let key = keyStore.key(create: true) else {
                    continuation.resume(returning: .noKey)
                    return
                }
                do {
                    let changed = try OfflineMediaCrypto.encryptFileInPlace(at: url, key: key)
                    continuation.resume(returning: changed ? .encrypted : .alreadyEncrypted)
                } catch {
                    continuation.resume(returning: .failed)
                }
            }
        }
    }

    /// Deletes `.hljtmp` files an encryption left when the app was killed
    /// in the middle of one. The original is always intact beside it.
    func removeLeftovers(in directory: URL) {
        queue.async {
            let fileManager = FileManager.default
            guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
            for name in names where name.hasSuffix(OfflineMediaCrypto.tempSuffix) {
                try? fileManager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }
}

/// Feeds AVPlayer the decrypted bytes of an encrypted download. The asset's
/// URL uses a scheme AVFoundation does not know (`hljenc://`), so it asks
/// this delegate for every byte range; each range is decrypted in memory
/// (AES-CTR can start at any block) and nothing is written in the clear.
final class EncryptedMediaLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "hljenc"
    /// Plaintext served per `respond(with:)`: small enough that a cancelled
    /// request stops quickly, large enough to keep the call count low.
    private static let responseChunk = 256 * 1024
    nonisolated(unsafe) private static var associationKey: UInt8 = 0

    private let fileURL: URL
    private let key: [UInt8]
    private let iv: [UInt8]
    private let contentLength: Int64
    private let contentType: String
    let queue: DispatchQueue
    /// Opened on first use. Touched only on `queue`.
    private var handle: FileHandle?

    private init(fileURL: URL, key: [UInt8], iv: [UInt8], contentLength: Int64) {
        self.fileURL = fileURL
        self.key = key
        self.iv = iv
        self.contentLength = contentLength
        contentType = UTType(filenameExtension: fileURL.pathExtension)?.identifier ?? UTType.mpeg4Audio.identifier
        queue = DispatchQueue(label: "today.hallelujah.offline-media.loader", qos: .userInitiated)
    }

    deinit {
        try? handle?.close()
    }

    static func isEncryptedAsset(_ url: URL) -> Bool { url.scheme == scheme }

    static func makeAsset(fileURL: URL, key: [UInt8], iv: [UInt8]) -> AVURLAsset? {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
        let contentLength = size - Int64(OfflineMediaCrypto.headerLength)
        guard contentLength > 0,
              var components = URLComponents(url: fileURL, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = scheme
        guard let url = components.url else { return nil }
        let loader = EncryptedMediaLoader(fileURL: fileURL, key: key, iv: iv, contentLength: contentLength)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        // The resource loader holds its delegate weakly: the asset keeps it alive.
        objc_setAssociatedObject(asset, &associationKey, loader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return asset
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = contentLength
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = true
        }
        if let dataRequest = loadingRequest.dataRequest {
            do {
                try serve(dataRequest, of: loadingRequest)
            } catch {
                loadingRequest.finishLoading(with: error)
                return true
            }
        }
        if !loadingRequest.isCancelled {
            loadingRequest.finishLoading()
        }
        return true
    }

    private func serve(_ dataRequest: AVAssetResourceLoadingDataRequest, of loadingRequest: AVAssetResourceLoadingRequest) throws {
        var offset = max(dataRequest.currentOffset, dataRequest.requestedOffset)
        let end = dataRequest.requestsAllDataToEndOfResource
            ? contentLength
            : min(contentLength, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
        guard offset < end else { return }
        if handle == nil { handle = try FileHandle(forReadingFrom: fileURL) }
        guard let handle else { return }
        while offset < end, !loadingRequest.isCancelled {
            let length = Int(min(Int64(Self.responseChunk), end - offset))
            let data = try autoreleasepool {
                try OfflineMediaCrypto.decrypt(from: handle, offset: UInt64(offset), length: length, key: key, iv: iv)
            }
            guard !data.isEmpty else { break }
            dataRequest.respond(with: data)
            offset += Int64(data.count)
        }
    }
}
