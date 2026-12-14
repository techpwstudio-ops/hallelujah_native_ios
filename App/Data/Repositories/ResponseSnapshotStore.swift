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
/// Used by `HTTPClient.sendReadSnapshot` after a transport failure, and on a
/// slow network once the live request has taken longer than
/// `snapshotSlowNetworkWait`; the live reply still overwrites the snapshot. Not
/// used for page 2+, which a user can't scroll to without page 1 having loaded.
///
/// Lives in Application Support (not Caches) because "my library" is the
/// content people most expect to see offline and the OS may purge Caches under
/// storage pressure. Excluded from iCloud backup. Wiped on sign-out by
/// `SessionTeardown` - it is per-account data.
///
/// **"Has this changed?"** The server's `ETag` for a copy is kept beside it
/// (`<name>.etag`); the next request for the same list sends it as
/// `If-None-Match`, and a `304` (no body) is answered from the copy. Express
/// sets a weak `ETag` on every JSON reply. Same as the Flutter app.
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

    private static let etagSuffix = ".etag"

    /// The tag is removed first and written only after the body, so a tag
    /// never describes a body other than the one beside it.
    static func store(_ data: Data, for key: String, etag: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let file = file(for: key) else { return }
        let tag = file.appendingPathExtension(String(etagSuffix.dropFirst()))
        try? FileManager.default.removeItem(at: tag)
        try? data.write(to: file, options: .atomic)
        if let etag, !etag.isEmpty {
            try? Data(etag.utf8).write(to: tag, options: .atomic)
        }
        trimIfNeeded()
    }

    /// The server's `ETag` for the saved copy of `key`, or nil.
    static func etag(for key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let file = file(for: key),
              FileManager.default.fileExists(atPath: file.path),
              let data = try? Data(contentsOf: file.appendingPathExtension(String(etagSuffix.dropFirst())))
        else { return nil }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The server confirmed the copy is current (`304`): it counts as fresh
    /// from now, for `maxAge` and for the slow-network rule.
    static func touch(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let file = file(for: key) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    }

    /// `notBefore` also rejects a copy saved before that moment. The
    /// slow-network path passes `UserChangeClock.lastChangeAt`, so a list saved
    /// before the user's last like / new playlist is never shown as current.
    static func data(for key: String, notBefore: Date? = nil) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let file = file(for: key),
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < maxAge
        else { return nil }
        if let notBefore, modified < notBefore { return nil }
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
              let all = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
              )
        else { return }
        let files = all.filter { !$0.lastPathComponent.hasSuffix(etagSuffix) }
        guard files.count > maxFiles else { return }
        let dated = files.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return (url, date)
        }.sorted { $0.1 < $1.1 }
        for (url, _) in dated.prefix(files.count - maxFiles) {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension(String(etagSuffix.dropFirst())))
        }
    }
}

/// When the user last changed something a snapshot-backed list shows, so the
/// slow-network path never serves a list saved before that change. Only the
/// writes below count: counting every POST would switch the feature off on
/// every launch, because launch itself posts (device/topic sync, analytics).
/// Mirrors `_MutationClockInterceptor` in the Flutter app's `DioService.dart`.
enum UserChangeClock {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stamp: Date?

    /// Path fragments of the writes that change a snapshot-backed list.
    static let listChangingPaths = [
        "/toggle", // favourite song, library item, playlist visibility, VOTD likes
        "/creators/follow",
        "/creators/un-follow",
        "/library/", // user playlists: create, attach, detach, follow, delete
        "/report", // report / undo-report hide a song from lists
        "/undo-report",
        "/save/languages", // content languages change genre and artist lists
    ]

    static var lastChangeAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return stamp
    }

    /// Whether a reply to this request means a saved list may now be out of date.
    static func isListChange(method: HTTPMethod, path: String, statusCode: Int) -> Bool {
        (200..<300).contains(statusCode)
            && (method != .get || path.contains("/toggle"))
            && listChangingPaths.contains(where: { path.contains($0) })
    }

    static func record(method: HTTPMethod, path: String, statusCode: Int, now: Date = Date()) {
        guard isListChange(method: method, path: path, statusCode: statusCode) else { return }
        lock.lock()
        stamp = now
        lock.unlock()
    }

}

extension HTTPClient {
    /// How long a snapshot-backed read waits for the server before showing the
    /// saved copy instead. Long enough that a normal connection always answers
    /// live, short enough that a weak one does not look broken.
    static let snapshotSlowNetworkWait: Duration = .milliseconds(2500)

    /// `send`, plus a disk snapshot of a successful reply, used two ways:
    ///
    /// - **Slow network:** when a saved copy exists and the live request has
    ///   not answered within `snapshotSlowNetworkWait`, the copy is returned so
    ///   the screen paints, and the live request carries on and refreshes the
    ///   copy for next time. Before this a slow but working connection never
    ///   "failed", so the copy was never used and the user sat on a spinner for
    ///   up to ~90 s of 30 s timeouts and retries.
    /// - **No response at all** (no connection, timeout, DNS): the copy is
    ///   replayed, as before.
    ///
    /// A reply that arrives within the wait always wins. An HTTP error status is
    /// returned as-is: it is the server talking, and masking it with old data
    /// would hide real problems (an expired subscription, a deleted playlist).
    ///
    /// Pass `snapshot: false` for page 2 and beyond.
    func sendReadSnapshot(_ endpoint: Endpoint, snapshot: Bool = true) async throws -> HTTPResponse {
        guard snapshot else { return try await send(endpoint) }
        let key = endpoint.path

        // Silent: when the copy answers instead, a "no connection" toast over a
        // working screen would be the only thing wrong with it. Toasts for the
        // reply the caller actually receives are raised below.
        // "Has this changed?": with a saved copy, send its ETag; a 304 costs
        // no body and the copy answers.
        let etag = ResponseSnapshotStore.etag(for: key)
        let live = Task { () throws -> HTTPResponse in
            let response = try await self.send(
                endpoint,
                silent: true,
                extraHeaders: etag.map { ["If-None-Match": $0] } ?? [:]
            )
            if response.statusCode == 304 {
                if let cached = ResponseSnapshotStore.data(for: key) {
                    ResponseSnapshotStore.touch(key)
                    return HTTPResponse(statusCode: 200, data: cached, etag: response.etag)
                }
                // The copy went missing between the two reads: ask in full.
                return try await self.send(endpoint, silent: true)
            }
            if response.statusCode == 200 {
                ResponseSnapshotStore.store(response.data, for: key, etag: response.etag)
            }
            return response
        }

        let finished = Task { () -> Bool in
            _ = await live.result
            return true
        }
        let answeredInTime = await AsyncDeadline.value(of: finished, within: Self.snapshotSlowNetworkWait) != nil
        if !answeredInTime,
           let cached = ResponseSnapshotStore.data(for: key, notBefore: UserChangeClock.lastChangeAt) {
            // `live` keeps running and refreshes the copy for next time.
            return HTTPResponse(statusCode: 200, data: cached)
        }

        do {
            let response = try await live.value
            Self.toastIfNeeded(response, endpoint: endpoint)
            return response
        } catch let error as APIError {
            if case .transport = error, let cached = ResponseSnapshotStore.data(for: key) {
                return HTTPResponse(statusCode: 200, data: cached)
            }
            if case .transport(let urlError) = error {
                Self.transportToastIfNeeded(urlError, endpoint: endpoint)
            }
            throw error
        }
    }

    /// The 429 / 5xx toast `send` would have shown had it not run silent.
    private static func toastIfNeeded(_ response: HTTPResponse, endpoint: Endpoint) {
        guard !HTTPRequestPolicy.isSilent(path: endpoint.path),
              let message = HTTPRequestPolicy.responseToast(statusCode: response.statusCode)
        else { return }
        Task { @MainActor in ToastCenter.shared.show(message) }
    }

    /// The closing "no connection" toast `send` would have shown.
    private static func transportToastIfNeeded(_ error: URLError, endpoint: Endpoint) {
        guard error.code != .cancelled, !HTTPRequestPolicy.isSilent(path: endpoint.path) else { return }
        Task { @MainActor in
            ToastCenter.shared.show(
                HTTPRequestPolicy.transportToast(for: error, isOnline: ReachabilityBroadcast.shared.isOnline)
            )
        }
    }
}
