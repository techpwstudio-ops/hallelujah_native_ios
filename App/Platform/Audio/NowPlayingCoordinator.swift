import MediaPlayer
import Observation
import UIKit

/// T32 — feeds `AudioEngine`'s state to `MPNowPlayingInfoCenter` and wires
/// `MPRemoteCommandCenter` (lock screen / Control Center) back into it.
/// Deliberately a separate observer, not folded into `AudioEngine` itself —
/// `AudioEngine`'s own T31 doc comment already scoped it as "exposes
/// status/currentSong/currentPosition/currentItemDuration for... T32's Now
/// Playing wiring to read," anticipating exactly this split.
///
/// Ports the OS-facing half of `MyAudioHandler`
/// (`lib/services/audio_service.dart`), which itself sits on top of the
/// `audio_service` package rather than calling `MPNowPlayingInfoCenter`/
/// `MPRemoteCommandCenter` directly — so this ports what Dart FEEDS that
/// package (`_buildMediaItem`, the remote-command overrides,
/// `_broadcastState`'s update cadence), not any Dart call site 1:1.
@MainActor
final class NowPlayingCoordinator {
    /// Matches `_buildMediaItem`'s own `variant: 'md'` (`audio_service.dart:630-636`)
    /// — deliberately not `.lg` despite that variant's own doc comment naming
    /// it for "Full player / hero artwork"; Dart's real choice for lock-screen
    /// artwork is `.md`, matched here rather than the seemingly-more-fitting one.
    private static let artworkVariant = ImageVariant.md
    private static let artworkMaxPixelSize: CGFloat = 300

    private let engine: AudioEngine
    private let queueController: QueueController
    private let tokenProvider: any AuthTokenProviding
    private let proxyHost: String?
    /// The current song's lock-screen artwork, kept so every republish
    /// (each play/pause/loading change) carries it. Rebuilding the info
    /// without it blanked the artwork until the async fetch put it back —
    /// the flicker on every tap in Control Center / the lock screen.
    private var artwork: (songID: String, artwork: MPMediaItemArtwork)?
    /// The one pending republish for the next chapter start. Replaced on
    /// every publish, cancelled when nothing is playing a chaptered episode.
    private var chapterBoundaryTask: Task<Void, Never>?

    init(
        engine: AudioEngine,
        queueController: QueueController,
        tokenProvider: any AuthTokenProviding,
        configuration: AppConfiguration = .current
    ) {
        self.engine = engine
        self.queueController = queueController
        self.tokenProvider = tokenProvider
        proxyHost = configuration.proxyBaseURL.host

        registerRemoteCommands()
        trackEngine()
    }

    // MARK: - Observation

    /// Re-registers itself on every fire — `withObservationTracking`'s
    /// `onChange` closure runs exactly once per registration, the standard
    /// pattern for observing an `@Observable` type outside a SwiftUI view
    /// body. Deliberately reads only `status`/`currentSong`/
    /// `currentItemDuration`, never `currentPosition` — matching
    /// `_broadcastState`'s own explicit anti-pattern warning
    /// (`audio_service.dart:280-288`): iOS animates the lock-screen scrubber
    /// automatically from the last known position + rate, so a position-tick-
    /// driven republish (Dart measured this at "potentially hundreds of
    /// times a minute" in the background) has zero visual benefit and real
    /// CPU/IPC cost. `currentItemDuration` only ever changes once per track
    /// (nil -> a value, then stable), so tracking it doesn't reintroduce that
    /// same problem.
    private func trackEngine() {
        withObservationTracking {
            _ = engine.status
            _ = engine.currentSong
            _ = engine.currentItemDuration
            _ = engine.seekGeneration
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.publish()
                self?.trackEngine()
            }
        }
    }

    // MARK: - Publishing

    private func publish() {
        guard let song = engine.currentSong else {
            chapterBoundaryTask?.cancel()
            chapterBoundaryTask = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title ?? "",
            MPMediaItemPropertyArtist: Self.artistLine(for: song),
            MPMediaItemPropertyAlbumTitle: Self.albumLine(for: song),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: engine.currentPosition,
            MPNowPlayingInfoPropertyPlaybackRate: engine.status == .playing ? 1.0 : 0.0,
        ]
        let duration = engine.currentItemDuration ?? TimeInterval(song.duration ?? 0)
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        applyChapter(of: song, to: &info)
        if let artwork, artwork.songID == song.id {
            info[MPMediaItemPropertyArtwork] = artwork.artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let publishedSongID = song.id
        Task { [weak self] in
            guard let self, let image = await self.resolveArtworkImage(for: song) else { return }
            guard self.engine.currentSong?.id == publishedSongID else { return }
            let artwork = Self.makeArtwork(image)
            self.artwork = (publishedSongID, artwork)
            var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            updated[MPMediaItemPropertyArtwork] = artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
        }
    }

    /// Lock-screen and Control Center chapter number/count (podcast Phase 3).
    /// Only set for episodes that carry chapters, so music and chapterless
    /// episodes publish exactly the info they did before. Deliberately never
    /// driven by the position tick: the next chapter start schedules one
    /// republish (`scheduleNextChapterPublish`), and only while playing —
    /// a paused position does not move, so a timer would only re-fire.
    private func applyChapter(of song: Song, to info: inout [String: Any]) {
        chapterBoundaryTask?.cancel()
        chapterBoundaryTask = nil
        guard let chapters = song.episodeTimeline?.chapters, !chapters.isEmpty else { return }

        let positionMs = Int(engine.currentPosition * 1000)
        let index = Self.chapterIndex(in: chapters, positionMs: positionMs)
        info[MPNowPlayingInfoPropertyChapterNumber] = index + 1
        info[MPNowPlayingInfoPropertyChapterCount] = chapters.count
        scheduleNextChapterPublish(chapters: chapters, index: index, positionMs: positionMs)
    }

    private func scheduleNextChapterPublish(chapters: [EpisodeChapter], index: Int, positionMs: Int) {
        guard engine.status == .playing, index + 1 < chapters.count else { return }
        let delayMs = chapters[index + 1].startMs - positionMs
        guard delayMs > 0 else { return }
        chapterBoundaryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }
            self?.publish()
        }
    }

    /// Last chapter that has started by `positionMs`. Chapters are sorted by
    /// `EpisodeTimelineMapper`; before the first start (a non-zero first
    /// chapter) this answers the first chapter rather than nothing.
    nonisolated static func chapterIndex(in chapters: [EpisodeChapter], positionMs: Int) -> Int {
        chapters.lastIndex(where: { $0.startMs <= positionMs }) ?? 0
    }

    /// Built in a nonisolated context: MediaPlayer invokes the request handler
    /// on its own queue, and a closure formed in a main-actor method traps the
    /// runtime isolation check there.
    /// A remote-command handler built outside the main actor. MediaPlayer
    /// calls these on its own queue when the app is in the background (the
    /// lock screen, Control Center, headphones): a closure formed inside a
    /// main-actor method is main-actor isolated under Swift 6, and calling
    /// it off the main thread traps — the app crashed on the first lock-screen
    /// tap after the phone had slept. `action` gets the seek target for
    /// `changePlaybackPosition`, `nil` otherwise.
    private nonisolated static func handler(
        _ action: @escaping @MainActor @Sendable (TimeInterval?) -> Void
    ) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor in action(position) }
            return .success
        }
    }

    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// `artUri`/`artHeaders` (`audio_service.dart:638-645`): a proxy URL
    /// needs the same bearer header `AudioSourceResolver`'s
    /// `requiresAuthHeader` case already carries for audio (T31); a direct
    /// CDN URL needs none (`ArtworkImageCache`'s own default path, unchanged
    /// for every pre-T32 caller).
    private func resolveArtworkImage(for song: Song) async -> UIImage? {
        guard let url = ArtworkURLResolver().resolve(
            path: song.displayImage, variant: Self.artworkVariant, allowedVariants: song.displayImageVariants
        ) else { return nil }

        guard let proxyHost, url.host == proxyHost else {
            return await ArtworkImageCache.shared.image(for: url, maxPixelSize: Self.artworkMaxPixelSize)
        }
        let token = await tokenProvider.validAccessToken() ?? ""
        return await ArtworkImageCache.shared.image(
            for: url, maxPixelSize: Self.artworkMaxPixelSize, headers: ["Authorization": "Bearer \(token)"]
        )
    }

    /// `artistLine`/`artist` (`audio_service.dart:645-653`): primaryArtists +
    /// featuredArtists joined by Dart's own `dotSign` (`" • "`,
    /// `lib/constants/strings.dart:22`), falling back to the creator's name,
    /// falling back to an empty string — never the literal "Unknown", per
    /// Dart's own comment that an empty artist line reads better on the lock
    /// screen than a placeholder when the metadata genuinely isn't available.
    private static func artistLine(for song: Song) -> String {
        let joined = song.artistLine
        if !joined.isEmpty { return joined }
        if let name = song.creator?.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            return name
        }
        return ""
    }

    /// `album` (`audio_service.dart:655-661`): creator name if present, else
    /// `song.type`, both `.capitalized` — matched exactly, including
    /// capitalizing the creator name itself, since that's what Dart's own
    /// code does uniformly rather than only capitalizing the `song.type`
    /// fallback branch.
    private static func albumLine(for song: Song) -> String {
        if let name = song.creator?.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            return name.capitalized
        }
        return (song.type ?? "").capitalized
    }

    // MARK: - Remote commands

    /// Ports `MyAudioHandler`'s overridden `play`/`pause`/`seek`/
    /// `skipToNext`/`skipToPrevious` (`audio_service.dart:1657-1984,2315-2325`).
    /// No `fastForward`/`rewind`/`setRating` handler exists in Dart either
    /// (confirmed absent, not just unported) — `skipForwardCommand`/
    /// `skipBackwardCommand` stay disabled rather than advertising a control
    /// with no real behavior behind it. `MPRemoteCommandCenter` target
    /// closures aren't guaranteed to run on the main thread, so each one
    /// only synchronously extracts its (`Sendable`) event payload before
    /// hopping onto `@MainActor` — `AudioEngine`'s own isolation requires it.
    private func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget(handler: Self.handler { [weak self] _ in self?.engine.resume() })
        center.pauseCommand.addTarget(handler: Self.handler { [weak self] _ in self?.engine.pause() })
        center.togglePlayPauseCommand.addTarget(handler: Self.handler { [weak self] _ in
            guard let self else { return }
            if self.engine.status == .playing { self.engine.pause() } else { self.engine.resume() }
        })
        center.nextTrackCommand.addTarget(handler: Self.handler { [weak self] _ in
            Task { await self?.queueController.skipToNext() }
        })
        center.previousTrackCommand.addTarget(handler: Self.handler { [weak self] _ in
            // `skipToPrevious()`'s >3s-restart branch only seeks — it
            // doesn't touch status/currentSong/currentItemDuration, so it
            // wouldn't otherwise republish. A redundant republish after a
            // real track change is harmless.
            Task {
                await self?.queueController.skipToPrevious()
                self?.publish()
            }
        })
        center.changePlaybackPositionCommand.addTarget(handler: Self.handler { [weak self] position in
            guard let position else { return }
            self?.engine.seek(to: position)
            self?.publish()
        })
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
    }
}
