import Foundation

/// Songs the listener has already heard, kept on the phone so a replay costs
/// no data and starts at once — the way Spotify keeps its cache. Same rules
/// as `AudioCacheManager` in the Flutter app.
///
/// This is NOT the download feature. Downloads are the listener's choice,
/// shown in the Library and kept until removed. This cache is invisible,
/// bounded (`maxBytes`) and evicted oldest-used first, from the Caches
/// folder, which iOS may also clear under storage pressure.
///
/// **When a song is saved.** AVPlayer never shares its bytes, so saving a
/// song means fetching it once more in the background. So a song is saved
/// only after a real listen (`minListen`), once the player already holds all
/// of it (the save never competes with what is playing), on Wi‑Fi after the
/// first listen or on mobile data from the second listen within
/// `replayWindow`, and never under Low Data Mode (`shouldSave`).
///
/// **Format.** Encrypted exactly like a download (`OfflineMediaVault`).
/// Named `<songId>_<quality>_<fingerprint>.<ext>`; the fingerprint is taken
/// from the song's audio key and variant list, so a re-uploaded song is
/// never served from an old copy.
///
/// **Which copy plays.** `lookup` returns a copy at the wanted quality or
/// better: a `lite` copy saved on a bus must not become the only thing heard
/// at home.
actor PlayedSongCache {
    static let shared = PlayedSongCache()

    /// Disk budget for the whole cache. ~60 songs at standard quality.
    static let maxBytes: Int64 = 300 * 1024 * 1024
    /// What counts as a real listen (a skip is not worth keeping).
    static let minListen: TimeInterval = 30
    /// A second real listen inside this window saves the song on mobile data.
    static let replayWindow: TimeInterval = 30 * 24 * 3600

    private static let historyKey = "played_song_cache_listens_v1"
    private static let historyMax = 500

    private let directory: URL
    private let store: any KeyValueStoring
    private var inProgress: Set<String> = []

    init(
        directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("played_audio", isDirectory: true),
        store: any KeyValueStoring = UserDefaultsKeyValueStore()
    ) {
        self.directory = directory
        self.store = store
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A crash mid-save leaves a .tmp behind; it is never playable.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasSuffix(".tmp") {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    // MARK: - Pure rules

    /// FNV‑1a over the audio key and variant list: stable across launches
    /// (`hashValue` is not).
    static func fingerprint(audioFile: String?, audioVariants: String?) -> String {
        var hash: UInt32 = 0x811c9dc5
        for byte in "\(audioFile ?? "")|\(audioVariants ?? "")".utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x01000193
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 8 - hex.count)) + hex
    }

    static func fileName(songID: String, quality: AudioQuality, fingerprint: String, ext: String) -> String {
        "\(songID)_\(quality.rawValue)_\(fingerprint).\(ext)"
    }

    /// Among cached `names`, the copy to play: the lowest one at or above
    /// `wanted`. Nil when every copy is worse.
    static func pick(names: [String], songID: String, fingerprint: String, wanted: AudioQuality) -> String? {
        var best: (name: String, quality: AudioQuality)?
        for name in names {
            guard let parsed = parse(name),
                  parsed.songID == songID,
                  parsed.fingerprint == fingerprint,
                  parsed.quality >= wanted
            else { continue }
            if best == nil || parsed.quality < best!.quality {
                best = (name, parsed.quality)
            }
        }
        return best?.name
    }

    private static func parse(_ name: String) -> (songID: String, quality: AudioQuality, fingerprint: String)? {
        guard !name.hasSuffix(".tmp") else { return nil }
        let stem = name.split(separator: ".", omittingEmptySubsequences: false).dropLast().joined(separator: ".")
        var parts = stem.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3,
              let fingerprint = parts.popLast(),
              let quality = parts.popLast().flatMap(AudioQuality.init(rawValue:))
        else { return nil }
        return (parts.joined(separator: "_"), quality, fingerprint)
    }

    /// Whether a song that just reached `minListen` should be saved now.
    static func shouldSave(unmetered: Bool, saveData: Bool, heardBefore: Bool) -> Bool {
        if saveData { return false }
        return unmetered || heardBefore
    }

    // MARK: - Cache

    /// The cached copy to play for this song at `quality`, or nil.
    func lookup(songID: String, audioFile: String?, audioVariants: String?, quality: AudioQuality) -> URL? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              let name = Self.pick(
                names: names,
                songID: songID,
                fingerprint: Self.fingerprint(audioFile: audioFile, audioVariants: audioVariants),
                wanted: quality
              )
        else { return nil }
        let url = directory.appendingPathComponent(name)
        // Oldest-used is evicted first, so a play counts as a use.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }

    /// Records a real listen; true when it was not the first inside `replayWindow`.
    func noteListen(songID: String, now: Date = Date()) -> Bool {
        var history = store.data(forKey: Self.historyKey)
            .flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
        let at = now.timeIntervalSince1970
        let heardBefore = history[songID].map { at - $0 <= Self.replayWindow } ?? false
        history[songID] = at
        if history.count > Self.historyMax {
            for (key, _) in history.sorted(by: { $0.value < $1.value }).prefix(history.count - Self.historyMax) {
                history.removeValue(forKey: key)
            }
        }
        store.setData(try? JSONEncoder().encode(history), forKey: Self.historyKey)
        return heardBefore
    }

    /// Saves one song in the background. Never throws: a failure just means
    /// the next play streams as before. `url` is the link the player is
    /// already using; `headers` carry the bearer token for the proxy.
    func save(
        songID: String,
        audioFile: String?,
        audioVariants: String?,
        quality: AudioQuality,
        url: URL,
        headers: [String: String]
    ) async {
        let key = "\(songID)_\(quality.rawValue)"
        guard !inProgress.contains(key) else { return }
        guard lookup(songID: songID, audioFile: audioFile, audioVariants: audioVariants, quality: quality) == nil else { return }
        inProgress.insert(key)
        defer { inProgress.remove(key) }

        let ext = Self.fileExtension(of: url)
        let fingerprint = Self.fingerprint(audioFile: audioFile, audioVariants: audioVariants)
        let destination = directory.appendingPathComponent(
            Self.fileName(songID: songID, quality: quality, fingerprint: fingerprint, ext: ext)
        )
        var request = URLRequest(url: url, timeoutInterval: 20)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        do {
            let (downloaded, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: downloaded) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
            let tmp = destination.appendingPathExtension("tmp")
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.moveItem(at: downloaded, to: tmp)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tmp, to: destination)
        } catch {
            return
        }
        _ = await OfflineMediaVault.shared.encrypt(destination)
        evict()
    }

    private static func fileExtension(of url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        let known: Set<String> = ["m4a", "mp4", "aac", "mp3", "flac", "wav", "ogg", "opus"]
        if known.contains(ext) { return ext }
        // The proxy carries the storage key in `?path=`.
        if let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "path" })?.value {
            let inner = (path as NSString).pathExtension.lowercased()
            if known.contains(inner) { return inner }
        }
        return "m4a"
    }

    private func evict() {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var files: [(url: URL, date: Date, size: Int64)] = urls.compactMap { url in
            guard !url.lastPathComponent.hasSuffix(".tmp"),
                  let values = try? url.resourceValues(forKeys: Set(keys))
            else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }
        files.sort { $0.date < $1.date }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        for file in files where total > Self.maxBytes {
            try? fileManager.removeItem(at: file.url)
            total -= file.size
        }
    }

    /// Deletes every cached song and the listen history. Call on sign-out.
    func clearAll() {
        store.removeValue(forKey: Self.historyKey)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
