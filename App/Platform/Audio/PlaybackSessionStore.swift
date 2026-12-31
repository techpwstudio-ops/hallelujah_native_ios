import Foundation

/// The queue the listener had when the app was last closed: which songs, which
/// one was current, and what it was playing from. `QueueController` writes it
/// whenever the queue changes and reads it once when the signed-in shell
/// appears, so a relaunch comes back to the same song, paused, at the same
/// position (the Spotify / Apple Music behaviour).
///
/// The playback POSITION is not in here. It changes twice a second, so it
/// lives in the small `playback.lastSongID` / `playback.lastSongPositionMS`
/// pair `AudioEngine.persistPlaybackPosition()` already writes, and is only
/// applied when that song is still the current one of this queue.
struct SavedPlaybackSession: Codable, Sendable, Equatable {
    static let currentVersion = 1

    var version: Int
    var songs: [SavedQueueSong]
    var currentIndex: Int
    var sourceType: PlayerType
    var sourceID: String?
    var sourceTitle: String
    var savedAt: Date
}

/// Enough of a `Song` to show it in the mini player and play it again. Like
/// `RecentSongSnapshot`, deliberately NOT `Song` made `Codable`: presigned
/// `audioUrls` expire within hours and must never be persisted, so this type
/// has no field for them at all. A restored song plays through
/// `AudioSourceResolver`'s proxy / play-time-link tiers from the stable
/// `audioFile` / `audioVariants` keys, or from its downloaded file.
struct SavedQueueSong: Codable, Sendable, Equatable {
    let id: String
    let title: String?
    let type: String?
    let image: String?
    let imageVariants: String?
    let rectangleImage: String?
    let rectangleImageVariants: String?
    let primaryArtists: String?
    let featuredArtists: String?
    let audioFile: String?
    let audioVariants: String?
    let duration: Int?
    let videoFile: String?
    let videoVariants: String?

    init(song: Song) {
        id = song.id
        title = song.title
        type = song.type
        image = song.image
        imageVariants = song.imageVariants
        rectangleImage = song.rectangleImage
        rectangleImageVariants = song.rectangleImageVariants
        primaryArtists = song.primaryArtists
        featuredArtists = song.featuredArtists
        audioFile = song.audioFile
        audioVariants = song.audioVariants
        duration = song.duration
        videoFile = song.videoFile
        videoVariants = song.videoVariants
    }

    var asSong: Song {
        var song = Song(
            id: id,
            title: title,
            description: nil,
            type: type,
            image: image,
            imageVariants: imageVariants,
            rectangleImage: rectangleImage,
            rectangleImageVariants: rectangleImageVariants,
            audioFile: audioFile,
            audioVariants: audioVariants,
            audioUrls: SongAudioURLs(original: nil, low: nil, standard: nil, high: nil),
            duration: duration,
            language: nil,
            releaseDate: nil,
            plays: nil,
            likes: nil,
            shares: nil,
            downloads: nil,
            writers: nil,
            primaryArtists: primaryArtists,
            featuredArtists: featuredArtists,
            isrcCode: nil,
            copyrightYear: nil,
            productionYear: nil,
            copyrightOwners: nil,
            songStatus: nil,
            reviewStatus: nil,
            processingStatus: nil,
            isScheduled: nil,
            dominantColor: nil,
            vibrantColor: nil,
            darkVibrantColor: nil,
            lightVibrantColor: nil,
            mutedColor: nil,
            onColor: nil,
            isDark: nil,
            gradient: nil,
            createdAt: nil,
            updatedAt: nil,
            creator: nil,
            primaryGenre: nil,
            playlistTitles: [],
            songPrimaryArtists: [],
            transcripts: nil,
            songCredits: nil,
            isFavorited: false
        )
        song.videoFile = videoFile
        song.videoVariants = videoVariants
        return song
    }
}

/// One JSON file in Application Support (not Caches: iOS may purge Caches, and
/// a purged file is exactly the "came back to an empty player" bug this
/// exists to fix). Writes happen off the main actor.
struct PlaybackSessionStore: Sendable {
    /// A huge queue (a whole catalogue added at once) is trimmed to this many
    /// songs around the current one, so the file stays small and quick to read.
    static let maxSavedSongs = 300

    let fileURL: URL?

    init(fileURL: URL? = PlaybackSessionStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    static func defaultFileURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("Playback", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    func load() -> SavedPlaybackSession? {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let session = try? JSONDecoder().decode(SavedPlaybackSession.self, from: data),
              session.version == SavedPlaybackSession.currentVersion,
              session.songs.indices.contains(session.currentIndex)
        else { return nil }
        return session
    }

    func save(_ session: SavedPlaybackSession) async {
        guard let fileURL else { return }
        await Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(session) else { return }
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }.value
    }

    func remove() {
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// The songs to save and the current song's index among them: everything
    /// when the queue is small, otherwise a window around the current song
    /// (a little behind it for Previous, the rest ahead).
    static func window(of songs: [Song], currentIndex: Int) -> (songs: [Song], currentIndex: Int) {
        guard songs.count > maxSavedSongs, songs.indices.contains(currentIndex) else {
            return (songs, currentIndex)
        }
        let behind = min(currentIndex, 50)
        var start = currentIndex - behind
        let end = min(songs.count, start + maxSavedSongs)
        start = max(0, end - maxSavedSongs)
        return (Array(songs[start..<end]), currentIndex - start)
    }
}
