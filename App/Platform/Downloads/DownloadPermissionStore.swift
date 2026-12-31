import Foundation

/// Whether a song may be saved for offline play, as the server says
/// (backend `docs/features/song-downloads.md`). Mirrors Flutter's
/// `lib/services/offline/download_permissions.dart`.
///
/// The server stamps `downloadable: true|false` on every song it sends;
/// `SongDTO.toDomain()` copies it onto `Song.downloadable` and records it here,
/// in a small map that survives relaunches, because the played-song cache asks
/// while the phone is offline (when no fresh `Song` is at hand).
///
/// Absent means "not told", which is what an older server sends: the Download
/// row stays, and `DownloadEngine.downloadAllowed(songID:)` asks the server
/// before a download starts. The proxy also refuses the file itself
/// (`purpose=download`), so this is what the listener sees, not the only lock.
final class DownloadPermissionStore: @unchecked Sendable {
    static let shared = DownloadPermissionStore()

    private static let defaultsKey = "download_permissions_v1"
    private static let maxEntries = 3000

    private let lock = NSLock()
    private let defaults: UserDefaults
    /// songID -> downloadable, plus insertion order (oldest first) for trimming.
    private var values: [String: Bool]
    private var order: [String]
    private var saveScheduled = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Bool] ?? [:]
        values = stored
        order = Array(stored.keys)
    }

    /// Records what a song payload said. `nil` (server did not say) changes nothing.
    func note(songID: String, downloadable: Bool?) {
        guard let downloadable else { return }
        lock.lock()
        defer { lock.unlock() }
        if values[songID] == downloadable { return }
        if values[songID] == nil { order.append(songID) }
        values[songID] = downloadable
        while order.count > Self.maxEntries {
            values[order.removeFirst()] = nil
        }
        scheduleSaveLocked()
    }

    /// `true` only when the server said this song may NOT be downloaded.
    func isBlocked(songID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return values[songID] == false
    }

    private func scheduleSaveLocked() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let snapshot = self.values
            self.saveScheduled = false
            self.lock.unlock()
            self.defaults.set(snapshot, forKey: Self.defaultsKey)
        }
    }
}
