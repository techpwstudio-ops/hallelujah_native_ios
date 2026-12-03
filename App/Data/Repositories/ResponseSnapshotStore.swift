import CryptoKit
import Foundation

/// The last good first page of a handful of read-only list endpoints (Library,
/// Liked songs/artists, playlist and creator pages), kept on disk so that a
/// screen opened with no connection - or on a network so weak the request
/// times out - shows what the user saw last time instead of an empty state.
///
/// Stored as the RAW response bytes and replayed through the exact decode path
/// a live response takes, so there is no second schema to drift (same idea as
/// `HomeFeedCache`).
///
/// Used ONLY as a fallback after a transport failure (`HTTPClient.sendReadSnapshot`):
/// a response from the server always wins and overwrites the snapshot. Not
/// used for page 2+, which a user can't scroll to without page 1 having loaded.
///
/// Lives in Application Support (not Caches) because "my library" is the
/// content people most expect to see offline and the OS may purge Caches under
/// storage pressure. Excluded from iCloud backup. Wiped on sign-out by
/// `SessionTeardown` - it is per-account data.
enum ResponseSnapshotStore {
    /// Snapshots older than this are ignored: a month-old library is
    /// misleading more than useful.
    static let maxAge: TimeInterval = 30 * 24 * 60 * 60
    private static let maxFiles = 200

    private static let lock = NSLock()

    private static var directory: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        var directory = base.appendingPathComponent("ResponseSnapshots", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        return directory
    }

    private static func file(for key: String) -> URL? {
        let digest = SHA256.hash(data: Data(key.utf8))
        return directory?.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
    }

    static func store(_ data: Data, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let file = file(for: key) else { return }
        try? data.write(to: file, options: .atomic)
        trimIfNeeded()
    }

    static func data(for key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let file = file(for: key),
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < maxAge
        else { return nil }
        return try? Data(contentsOf: file)
    }

    static func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Oldest files first, once past `maxFiles`. Called under `lock`.
    private static func trimIfNeeded() {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
              ),
              files.count > maxFiles
        else { return }
        let dated = files.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return (url, date)
        }.sorted { $0.1 < $1.1 }
        for (url, _) in dated.prefix(files.count - maxFiles) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

extension HTTPClient {
    /// `send`, plus a disk snapshot of a successful reply and a replay of that
    /// snapshot when - and only when - the request never got any response
    /// (no connection, timeout, DNS). An HTTP error status is returned as-is:
    /// it is the server talking, and masking it with old data would hide real
    /// problems (an expired subscription, a deleted playlist).
    ///
    /// Pass `snapshot: false` for page 2 and beyond.
    func sendReadSnapshot(_ endpoint: Endpoint, snapshot: Bool = true) async throws -> HTTPResponse {
        guard snapshot else { return try await send(endpoint) }
        let key = endpoint.path
        do {
            let response = try await send(endpoint)
            if response.statusCode == 200 {
                ResponseSnapshotStore.store(response.data, for: key)
            }
            return response
        } catch let error as APIError {
            if case .transport = error, let cached = ResponseSnapshotStore.data(for: key) {
                return HTTPResponse(statusCode: 200, data: cached)
            }
            throw error
        }
    }
}
