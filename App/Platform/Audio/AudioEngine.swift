import AVFoundation
import Foundation
import Observation

/// T31 — the low-level playback engine: `AVQueuePlayer` wrapping,
/// `AVAudioSession` lifecycle (category, interruptions, route changes),
/// quality-aware source resolution, and a small resident-item window for a
/// gapless-ish advance between songs.
///
/// Ports the *engine* half of `MyAudioHandler` (`lib/services/audio_service.dart`)
/// only. Queue source tracking, shuffle/repeat mode, and "what's next"
/// resolution live in `PlayerBloc` on the Dart side and, natively, in
/// `QueueController` (T33) — this engine only exposes `repeatOneActive`/
/// `onQueueExhausted` as narrow integration points for that orchestrator,
/// plus `status`/`currentSong`/`currentPosition` for it (and T32's Now
/// Playing wiring) to read. Ads and playback analytics stay out of scope
/// entirely — the same split Dart already has.
///
/// One deliberate simplification vs. Dart: `MyAudioHandler` keeps only ~5
/// `AVPlayerItem`s resident via manual insert/remove window-sliding, an
/// iOS-only optimization justified there by needing to work even while a
/// suspended Dart isolate can't run background logic. A native `AVQueuePlayer`
/// observer isn't subject to that suspension, so this just tops the queue up
/// by one item whenever the current item advances (`AVQueuePlayer` itself
/// already dequeues a finished item once playback moves past it) rather than
/// porting the trim-from-the-front bookkeeping verbatim.
@MainActor
@Observable
final class AudioEngine {
    enum Status: Sendable, Equatable {
        case idle
        case loading
        case playing
        case paused
        case failed(String)
    }

    private(set) var status: Status = .idle
    private(set) var currentSong: Song?
    private(set) var currentPosition: TimeInterval = 0
    /// Bumped on every seek, so Now Playing republishes the new position:
    /// a seek from the in-app player otherwise left the lock screen's
    /// scrubber where it was until the next play/pause.
    private(set) var seekGeneration = 0
    /// Where the last seek went, and until when time ticks that disagree with
    /// it are ignored: the player keeps reporting the old time until the
    /// seek lands, which made the seek bar jump back before jumping forward.
    @ObservationIgnored private var pendingSeek: (target: TimeInterval, until: Date)?
    private(set) var currentItemDuration: TimeInterval?

    /// True while the current song is only CUED: restored from the last
    /// session by `cue(queue:startAt:position:)`, shown in the mini player at
    /// its saved position, but with nothing loaded into the player yet. The
    /// first play tap loads it and starts it from that position. Nothing
    /// touches the network or the analytics pipeline until then, so a launch
    /// is never reported as a play.
    private(set) var isCued = false

    /// Throttles the position write the periodic time observer makes while
    /// playing, so a force-quit (or an iOS kill in the background) loses at
    /// most a few seconds, not everything since the last pause.
    @ObservationIgnored private var lastPositionPersistAt = Date.distantPast
    private static let positionPersistInterval: TimeInterval = 10

    private let player = AVQueuePlayer()
    private let sourceResolver: AudioSourceResolver
    private let qualitySelector: AudioQualitySelector
    private let tokenProvider: any AuthTokenProviding
    private let keyValueStore: any KeyValueStoring
    private let logger = AppLogger(category: .playback)

    /// T38 — narrow integration point for `PlaybackAnalyticsRecorder`
    /// (`seekForward`/`seekBackward` events, `SongAnalyticsManager.seek`),
    /// the same "engine exposes a closure, doesn't know who's listening"
    /// shape `onQueueExhausted` already established for `QueueController`.
    var onSeek: ((_ from: TimeInterval, _ to: TimeInterval) -> Void)?

    /// T69 — narrow integration point for `AdPacingController`, which asks the
    /// server for a break whenever the song changes: the same "engine exposes a
    /// closure, doesn't know who's listening" shape as `onSeek`/
    /// `onQueueExhausted` above. Fired at both places `currentSong` is assigned
    /// (a fresh load and a window top-up advance) — never from inside an ad
    /// break itself, since ad playback never touches this engine's `player`.
    var onSongChanged: ((Song) -> Void)?

    /// Fired when an audio-session interruption (a call, an alarm, Siri) ends,
    /// after the session has been set up again, with whether iOS said playback
    /// may resume. An ad break plays on a player of its own, which this engine
    /// never resumes — `AdPacingController` listens here to resume it.
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?

    /// Set by `AdPacingController` for the length of an ad break. While held,
    /// nothing may start the speakers: a song picked mid-break (a list tap, the
    /// mini player, Next, the lock screen) still loads and becomes current, but
    /// stays paused — queued behind the ad — and the break's own end (finished
    /// or skipped) lowers the hold and calls `resume()`, which starts it.
    var isPlaybackHeld = false

    /// Bumped by every `play(queue:startAt:)`. With the two below it lets a
    /// tap during the load cancel (or re-arm) that load's start without a
    /// second play() ever being issued for it.
    private var startGeneration = 0
    /// True from `play(queue:startAt:)` being called until it starts playback.
    private var isStartPending = false
    /// The `startGeneration` whose start the listener cancelled mid-load.
    private var cancelledStartGeneration: Int?

    /// T38 — `last_song_id`/`last_song_position_ms` (`audio_service.dart:1637-1680`,
    /// `savePlaybackState`): the resume-position mechanism, independent of
    /// the playback-analytics pipeline entirely (a different, simpler
    /// `StorageService` key pair, not one of the SQLite analytics tables).
    private static let lastSongIDKey = "playback.lastSongID"
    private static let lastSongPositionMSKey = "playback.lastSongPositionMS"

    /// The engine's own linear bookkeeping of "what's resident and where" —
    /// `QueueController` (T33) is the real source of truth for the full
    /// queue/source/shuffle/repeat model one layer up, and drives this pair
    /// via `play(queue:startAt:)`/`adoptQueue(_:currentIndex:)` rather than
    /// this engine tracking any of that itself.
    private var logicalQueue: [Song] = []
    private var logicalIndex = 0

    /// T33 integration points — `QueueController` owns `RepeatMode`/shuffle/
    /// source state and drives these; this engine knows nothing about those
    /// types, only these two narrow signals, matching the split this file's
    /// own top-level doc comment already called for.
    /// Changing it re-splices the resident ahead-window: under repeat-one
    /// every ahead slot is a copy of the current song, otherwise the next
    /// songs. Without the re-splice, turning Loop on kept the next songs
    /// queued (the song didn't loop), and turning it off kept the copies
    /// queued — the song repeated twice more, then a song was skipped.
    private(set) var repeatOneActive = false
    private(set) var repeatAllActive = false

    func setRepeat(one: Bool, all: Bool) {
        let oneChanged = one != repeatOneActive
        repeatOneActive = one
        repeatAllActive = all
        guard oneChanged, currentSong != nil else { return }
        Task { await fillAheadWindow() }
    }
    var onQueueExhausted: (() async -> Void)?

    /// A song that plays again and again with no other song between its plays:
    /// repeat-one, or repeat-all over a queue of one. Each play is a song change,
    /// but none of them is a boundary an ad break can sit on.
    var isLoopingOneSong: Bool {
        repeatOneActive || (repeatAllActive && logicalQueue.count <= 1)
    }

    /// T47 — offline playback's local-file-first source check. Same "engine
    /// exposes a closure, doesn't know who's listening" shape as `onSeek`/
    /// `onQueueExhausted` above, rather than this engine taking a
    /// `DownloadEngine` dependency directly: that would couple this file's
    /// `init` to `DownloadEngine`'s own composition-root wiring, which is
    /// out of scope here. `nil` (or a `nil`-returning closure) means "no
    /// downloads exist yet" — `makePlayerItem` falls straight through to
    /// `sourceResolver` in that case, same as today.
    var localFileURLProvider: ((_ songID: String) -> URL?)?

    /// Play-time links (`PlayLinkStore`). Asked only when a song's list
    /// links are missing or stale, so while the server still sends links in
    /// lists this costs nothing. `nil` = straight to the proxy, as before.
    @ObservationIgnored var playLinks: PlayLinkStore?

    /// How many songs after the one being loaded ride along in its
    /// play-link request, so they start from memory.
    private static let playLinkLookahead = 4

    private var itemSongIDs: [ObjectIdentifier: String] = [:]

    /// Whether `songID` is loaded in the player: the current song, or an item
    /// already queued behind it. `DownloadEngine` never encrypts such a file
    /// while the player may still be reading it as a plain file.
    func hasLoaded(songID: String) -> Bool {
        currentSong?.id == songID || itemSongIDs.values.contains(songID)
    }
    private var retriedViaProxy: Set<String> = []
    /// Songs whose signed CDN link was refused and already retried once with
    /// a fresh link; the next failure goes to the proxy as before.
    private var retriedWithFreshLink: Set<String> = []
    /// Songs whose stream timed out and were already retried once at a
    /// lighter rung; the next failure takes the existing fresh-link / proxy
    /// ladder.
    private var retriedLighter: Set<String> = []

    /// The same-song item `reloadSourcesAtCurrentPosition` swapped in —
    /// `topUpWindow` must not read that swap as an advance (no
    /// `onSongChanged`, so no ad-pacing tick; Dart's `suppressBlocUpdates`).
    @ObservationIgnored private weak var reloadedItem: AVPlayerItem?

    /// The item `loadCurrentAndAheadItems` just made current. Its own
    /// `currentItem` change reaches `topUpWindow`, which must not announce
    /// it a second time.
    @ObservationIgnored private weak var freshlyLoadedItem: AVPlayerItem?

    /// Songs with no playable source; the ahead-window steps over them.
    /// Cleared on every fresh `play`.
    private var unresolvableSongIDs: Set<String> = []

    private static let residentWindowAhead = 2

    private var wasPlayingBeforeInterruption = false
    nonisolated(unsafe) private var keepAliveTask: Task<Void, Never>?

    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var itemFailureObserver: NSObjectProtocol?
    nonisolated(unsafe) private var mediaResetObserver: NSObjectProtocol?
    private var currentItemObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
    /// `status` of whichever item is current. A stream refused before it
    /// starts (a 401 on the first request) only ever flips this to
    /// `.failed` — `FailedToPlayToEndTime` never fires for it.
    private var currentItemStatusObservation: NSKeyValueObservation?
    nonisolated(unsafe) private var timeObserverToken: Any?
    nonisolated(unsafe) private var accessLogObserver: NSObjectProtocol?

    /// Slow-network evidence for `NetworkQualityMonitor`: stalls, slow starts
    /// and clean plays of the current item.
    @ObservationIgnored private var stallDetector = PlaybackStallDetector()
    /// Re-feeds the detector while the player waits: the periodic time
    /// observer is silent while time stands still, which is exactly a stall.
    @ObservationIgnored private var stallTickTask: Task<Void, Never>?
    /// The quality each streamed item was built at, so a lowered network cap
    /// reloads only an item that is above it.
    @ObservationIgnored private var itemQualities: [ObjectIdentifier: AudioQuality] = [:]
    /// The link each streamed item plays from, so a song really listened to
    /// can be kept for replays (`PlayedSongCache`).
    @ObservationIgnored private var itemStreams: [ObjectIdentifier: (url: URL, quality: AudioQuality, needsAuth: Bool)] = [:]
    /// Items playing a copy from `PlayedSongCache`: no network, so they say
    /// nothing about the connection (see `feedStallDetector`).
    @ObservationIgnored private var cachedItems: Set<ObjectIdentifier> = []
    /// The item whose play was already judged for `PlayedSongCache`, so the
    /// check costs one comparison per tick after that.
    @ObservationIgnored private var keepJudgedItem: ObjectIdentifier?
    /// The last time a lowered cap reloaded the current song. A reload drops
    /// the buffer, so two in a row would only make things worse.
    @ObservationIgnored private var lastNetworkDropAt: Date?
    private static let networkDropDebounce: TimeInterval = 30

    init(
        proxyBaseURL: URL,
        keyValueStore: any KeyValueStoring,
        batteryMonitor: any BatteryLevelMonitoring,
        connectivityType: any ConnectivityTypeProviding,
        tokenProvider: any AuthTokenProviding
    ) {
        sourceResolver = AudioSourceResolver(proxyBaseURL: proxyBaseURL)
        qualitySelector = AudioQualitySelector(
            keyValueStore: keyValueStore,
            batteryMonitor: batteryMonitor,
            connectivityType: connectivityType
        )
        self.tokenProvider = tokenProvider
        self.keyValueStore = keyValueStore

        configureAudioSession()
        observeInterruptions()
        observeRouteChanges()
        observeMediaServicesReset()
        observeItemFailures()
        observePlayerAdvance()
        addTimeObserver()
        observeAccessLog()
        ConnectionHintObserver.shared.start()
        NetworkQualityMonitor.shared.setLoweredHandler { [weak self] cap in
            Task { @MainActor in
                await self?.networkCapLowered(to: cap)
            }
        }
    }

    deinit {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let routeChangeObserver { NotificationCenter.default.removeObserver(routeChangeObserver) }
        if let itemFailureObserver { NotificationCenter.default.removeObserver(itemFailureObserver) }
        if let mediaResetObserver { NotificationCenter.default.removeObserver(mediaResetObserver) }
        if let accessLogObserver { NotificationCenter.default.removeObserver(accessLogObserver) }
        if let timeObserverToken { player.removeTimeObserver(timeObserverToken) }
        keepAliveTask?.cancel()
    }

    // MARK: - Public control surface

    /// Loads `queue` starting at `index` and begins playback. The full
    /// replacement-vs-append/"play next" surface T33's orchestrator will
    /// want is deliberately not here yet — this is the minimum a caller
    /// needs to start something playing.
    func play(queue: [Song], startAt index: Int, startPosition: TimeInterval = 0) async {
        guard queue.indices.contains(index) else { return }
        isCued = false
        startGeneration &+= 1
        let generation = startGeneration
        isStartPending = true
        logicalQueue = queue
        logicalIndex = index
        retriedViaProxy.removeAll()
        retriedWithFreshLink.removeAll()
        retriedLighter.removeAll()
        unresolvableSongIDs.removeAll()
        await loadCurrentAndAheadItems(startPosition: startPosition)
        if cancelledStartGeneration == generation {
            // The listener tapped pause while this was loading: leave the
            // song loaded and paused, and let their next tap play it.
            cancelledStartGeneration = nil
            isStartPending = false
            if status == .loading { status = .paused }
            return
        }
        // An older load finishing after a newer one the listener cancelled
        // must not start the speakers either.
        if generation != startGeneration, cancelledStartGeneration == startGeneration { return }
        if generation == startGeneration { isStartPending = false }
        activateSessionAndPlay()
    }

    /// What the play/pause button shows: the listener's intent. A song that
    /// is loading or buffering is one they asked to hear, so it shows PAUSE
    /// (with a spinner — see `PlayerPlayPauseDisc`), never a dimmed play
    /// icon, as Spotify and Apple Music do.
    var intendsToPlay: Bool { status == .playing || status == .loading }

    /// The one tap handler for every play/pause button, so they all mean the
    /// same thing: pause what is playing or about to play, else play.
    func togglePlayPause() {
        if intendsToPlay { pause() } else { resume() }
    }

    /// Puts `queue[index]` up as the current song, paused at `position`,
    /// WITHOUT loading it: the relaunch restore (`QueueController.
    /// restoreSavedSession`). The mini player, full player, lock screen and
    /// CarPlay all show it; `resume()` (any play button) loads it and starts
    /// from `currentPosition`, so a scrub made while cued is honoured too.
    /// Only for an idle engine: it never replaces something already loaded.
    func cue(queue: [Song], startAt index: Int, position: TimeInterval) {
        guard queue.indices.contains(index), currentSong == nil, status == .idle else { return }
        startGeneration &+= 1
        isStartPending = false
        cancelledStartGeneration = nil
        player.removeAllItems()
        itemSongIDs.removeAll()
        logicalQueue = queue
        logicalIndex = index
        let song = queue[index]
        currentItemDuration = song.duration.flatMap { $0 > 0 ? TimeInterval($0) : nil }
        currentPosition = max(0, position)
        isCued = true
        currentSong = song
        status = .paused
    }

    /// Swaps the cued song for a fresher copy of itself (the detail call made
    /// after a restore: real duration, favourite state, creator). Does nothing
    /// once the song has started or anything else has replaced it.
    func replaceCuedSong(_ song: Song) {
        guard isCued, currentSong?.id == song.id,
              logicalQueue.indices.contains(logicalIndex), logicalQueue[logicalIndex].id == song.id
        else { return }
        logicalQueue[logicalIndex] = song
        currentSong = song
        if let duration = song.duration, duration > 0 { currentItemDuration = TimeInterval(duration) }
    }

    /// Re-splices the resident ahead-window around a reordered queue
    /// WITHOUT restarting the currently-playing item — used by
    /// `QueueController` for shuffle toggle and manual reorder, neither of
    /// which ever changes WHICH song is current (shuffle pins the current
    /// song first; reorder only moves its position in the array), only
    /// what surrounds it. `play(queue:startAt:)` above is for genuine song
    /// changes (skip/jump), where restarting from position 0 is correct
    /// because it's a different song.
    func adoptQueue(_ queue: [Song], currentIndex: Int) async {
        // The song actually playing decides where we are, not the caller's
        // index: the engine can auto-advance a moment before the caller has
        // caught up, and trusting a stale index here restarted the previous
        // song (adding a second playlist right at a track change did it).
        let resolvedIndex = currentSong.flatMap { Self.index(of: $0.id, in: queue, near: currentIndex) }
        if isCued {
            // Nothing is loaded yet: just remember the new order. Filling the
            // ahead-window now would make the NEXT song the player's current
            // item. A cued song dropped from the queue cues the given position.
            guard let index = resolvedIndex ?? (queue.indices.contains(currentIndex) ? currentIndex : nil) else { return }
            logicalQueue = queue
            logicalIndex = index
            if currentSong?.id != queue[index].id {
                currentSong = queue[index]
                currentPosition = 0
                currentItemDuration = queue[index].duration.flatMap { $0 > 0 ? TimeInterval($0) : nil }
            }
            return
        }
        guard let resolvedIndex else {
            // The current song is no longer in the queue at all: start the
            // given position fresh.
            guard queue.indices.contains(currentIndex) else { return }
            await play(queue: queue, startAt: currentIndex)
            return
        }
        logicalQueue = queue
        logicalIndex = resolvedIndex
        // Rebuilt against the new order; `fillAheadWindow` drops ahead
        // items that no longer match and keeps any that still do.
        await fillAheadWindow()
    }

    /// `reloadSourcesAtCurrentPosition` (`audio_service.dart:1735-1779`):
    /// rebuilds the resident items after the user picks a new audio quality
    /// so the change is heard now, not from the next song on. The current
    /// song resumes where it was, in the same play/pause state. A downloaded
    /// current song has no quality to change, so only its ahead items are
    /// rebuilt.
    func reloadSourcesAtCurrentPosition() async {
        // A cued song is built at the new quality when it is first played.
        guard !isCued else { return }
        guard let song = currentSong,
              logicalQueue.indices.contains(logicalIndex),
              logicalQueue[logicalIndex].id == song.id
        else { return }

        if localFileURLProvider?(song.id) == nil {
            guard let item = await makePlayerItem(for: song), currentSong?.id == song.id else { return }
            swapInReloadedItem(item, songID: song.id)
        } else {
            removeAheadItems()
        }
        await fillAheadWindow()
    }

    /// Synchronous on purpose: from an `async` context `player.seek(to:)`
    /// resolves to the completion-handler overload, which AVFoundation
    /// rejects on an item that isn't `readyToPlay` yet. The plain overload
    /// just queues the seek until it is. Callers from an `async` context
    /// route through `seekSynchronously(to:)` below to get this overload too.
    private func swapInReloadedItem(_ item: AVPlayerItem, songID: String, resume: Bool? = nil) {
        let wasPlaying = resume ?? (player.timeControlStatus != .paused)
        let position = currentPosition
        reloadedItem = item
        player.removeAllItems()
        itemSongIDs.removeAll()
        player.insert(item, after: nil)
        itemSongIDs[ObjectIdentifier(item)] = songID
        seekSynchronously(to: position)
        if wasPlaying {
            activateSessionAndPlay()
        }
    }

    /// A non-`async` function, so a call here always resolves to the plain
    /// `player.seek(to:)` overload — see `swapInReloadedItem` above. Exists
    /// so `async` callers (e.g. `handleItemFailure`) can get that overload
    /// too, instead of the completion-handler one Swift picks when the call
    /// sits directly in an `async` context.
    private func seekSynchronously(to position: TimeInterval) {
        player.seek(to: CMTime(seconds: position, preferredTimescale: 1000))
    }

    func resume() {
        // The song restored from the last session: load it now and start it
        // where the listener left off (or wherever they scrubbed to since).
        if isCued {
            let queue = logicalQueue
            let index = logicalIndex
            let position = currentPosition
            isCued = false
            status = .loading
            Task { await play(queue: queue, startAt: index, startPosition: position) }
            return
        }
        // A tap on play after the listener cancelled a start that is still
        // loading: re-arm that start instead of calling play() here, so
        // `play(queue:startAt:)` stays the only thing that starts a loading
        // queue and rapid taps can never start it twice.
        if let cancelled = cancelledStartGeneration, cancelled == startGeneration {
            cancelledStartGeneration = nil
            isStartPending = true
            status = .loading
            return
        }
        // A song that failed (a stream refused after hours in the
        // background, its one retry used up) can't be played again as it
        // is: `play()` on a dead item does nothing, which is the "play
        // button doesn't respond" report. Rebuild it from a fresh source,
        // at the same position, and play.
        if needsRebuildToPlay {
            logger.warning("play tapped on a failed item (status \(String(describing: status))); rebuilding it")
            Task { await rebuildCurrentItem(resume: true) }
            return
        }
        // Paused long enough for a signed link to lapse (a queue left for
        // hours): fetch fresh links before playing, so the resume doesn't
        // fail first and fall back to the proxy.
        if residentItemsHaveExpiredLinks {
            logger.info("resuming after the signed links lapsed; refreshing them first")
            Task { await refreshExpiredLinks(resume: true) }
            return
        }
        activateSessionAndPlay()
    }

    /// The signed CDN link an item streams from has lapsed, or will within
    /// `margin`. Downloads, the encrypted loader and the proxy carry no
    /// `Expires` and never count.
    static func hasExpiredLink(_ item: AVPlayerItem, margin: TimeInterval = 60, now: Date = Date()) -> Bool {
        guard let url = (item.asset as? AVURLAsset)?.url else { return false }
        return linkHasExpired(url, margin: margin, now: now)
    }

    static func linkHasExpired(_ url: URL, margin: TimeInterval = 60, now: Date = Date()) -> Bool {
        guard !url.isFileURL,
              let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "Expires" })?.value,
              let expires = TimeInterval(raw)
        else { return false }
        return expires <= now.timeIntervalSince1970 + margin
    }

    private var residentItemsHaveExpiredLinks: Bool {
        player.items().contains { Self.hasExpiredLink($0) }
    }

    /// Rebuilds the current item (at its position) and the ahead window when
    /// any of them streams from a lapsed link. `resume` plays afterwards.
    private func refreshExpiredLinks(resume: Bool) async {
        let items = player.items()
        guard let current = items.first else {
            if resume { activateSessionAndPlay() }
            return
        }
        if Self.hasExpiredLink(current) {
            await rebuildCurrentItem(resume: resume)
            return // rebuildCurrentItem refills the ahead window too
        }
        if items.dropFirst().contains(where: { Self.hasExpiredLink($0) }) {
            removeAheadItems()
            await fillAheadWindow()
        }
        if resume { activateSessionAndPlay() }
    }

    private var needsRebuildToPlay: Bool {
        guard currentSong != nil, !isPlaybackHeld else { return false }
        if case .failed = status { return true }
        guard let item = player.currentItem else { return true }
        return item.status == .failed
    }

    /// Builds the current song again from a fresh source (token refreshed
    /// if needed, presigned URL re-checked) and swaps it in at the current
    /// position. Its retry allowance starts over: this is a new attempt the
    /// listener asked for.
    private func rebuildCurrentItem(resume: Bool) async {
        guard let song = currentSong,
              logicalQueue.indices.contains(logicalIndex),
              logicalQueue[logicalIndex].id == song.id
        else { return }
        retriedViaProxy.remove(song.id)
        retriedWithFreshLink.remove(song.id)
        retriedLighter.remove(song.id)
        // Nothing left in the player (the queue ran out on this song):
        // play it again from the top rather than seek to its very end.
        if player.currentItem == nil { currentPosition = 0 }
        status = .loading
        guard let item = await makePlayerItem(for: song), currentSong?.id == song.id else {
            status = .failed(String(localized: "Couldn't play this song"))
            return
        }
        swapInReloadedItem(item, songID: song.id, resume: resume)
        // A paused rebuild gets no `timeControlStatus` change to clear
        // `.loading`.
        if !resume { status = .paused }
        await fillAheadWindow()
    }

    func pause() {
        // A cued song is already paused and nothing is loaded. Going on would
        // start the keep-alive, which activates the audio session and would
        // cut off another app's audio on a launch where nothing was played.
        if isCued { return }
        // A pause while a tapped song is still loading cancels its start:
        // `play(queue:startAt:)` checks this before it would call play().
        if isStartPending {
            isStartPending = false
            cancelledStartGeneration = startGeneration
        }
        player.pause()
        // Mid-load the player may already be paused (nothing in it yet), so
        // no `timeControlStatus` change arrives to clear `.loading`.
        if status == .loading { status = .paused }
        persistPlaybackPosition()
        startKeepAlive()
    }

    /// `StopPlayerEvent` — unlike `pause()`, forgets the song entirely so
    /// every observer (Now Playing, mini player, CarPlay) sees "nothing is
    /// playing" rather than a paused track.
    func stop() {
        persistPlaybackPosition()
        isCued = false
        player.pause()
        player.removeAllItems()
        itemSongIDs.removeAll()
        logicalQueue = []
        logicalIndex = 0
        currentSong = nil
        currentPosition = 0
        currentItemDuration = nil
        status = .idle
        stopKeepAlive()
    }

    // Deliberately no bare `skipToNext()`/`skipToPrevious()` primitives here
    // (T31 originally had simple index±1 ones) — `QueueController` (T33)
    // is now the only correct way to navigate a queue, since it alone
    // knows about repeat-mode wraparound and shuffle order; a bare
    // index±1 primitive on this engine would be a footgun for a future
    // caller to bypass that. Skip/jump instead go through `play(queue:startAt:)`
    // above, called by `QueueController` with an already-resolved index.

    /// The playhead in whole milliseconds, read from the player now (I1).
    /// `currentPosition` is only refreshed every 0.5 s, so the podcast clock
    /// reads it on demand. The same `pendingSeek` rule as the periodic tick applies.
    func currentPlaybackMs() -> Int {
        Self.playbackMilliseconds(
            reported: player.currentTime().seconds,
            current: currentPosition,
            pendingSeek: pendingSeek,
            now: Date()
        )
    }

    /// The rule behind `currentPlaybackMs()`, pure so it can be tested without
    /// AVFoundation. While a seek is pending, a reading far from its target is
    /// the old position still, so the last position already published stands in.
    nonisolated static func playbackMilliseconds(
        reported: TimeInterval,
        current: TimeInterval,
        pendingSeek: (target: TimeInterval, until: Date)?,
        now: Date
    ) -> Int {
        guard reported.isFinite else { return Int(current * 1000) }
        if let pendingSeek, now < pendingSeek.until, abs(reported - pendingSeek.target) > 1 {
            return Int(current * 1000)
        }
        return Int(reported * 1000)
    }

    func seek(to time: TimeInterval) {
        let from = currentPosition
        player.seek(to: CMTime(seconds: time, preferredTimescale: 1000))
        // Now Playing republishes right after a lock-screen seek; with the
        // old position still here its scrubber jumped back to it.
        currentPosition = time
        pendingSeek = (time, Date().addingTimeInterval(1.5))
        seekGeneration &+= 1
        onSeek?(from, time)
        // A seek past what is buffered needs a new request; on a lapsed link
        // that would be refused, so the item is rebuilt from a fresh link at
        // the new position instead.
        if let item = player.currentItem, Self.hasExpiredLink(item), !isCued {
            let wasPlaying = intendsToPlay
            Task { await rebuildCurrentItem(resume: wasPlaying) }
        }
    }

    /// `savePlaybackState` (`audio_service.dart:1670-1680`): called on app
    /// background (`AppShellView`'s `scenePhase` hook, matching
    /// `_applyBackgroundSuspendFlow`'s `audioHandler.savePlaybackState()`
    /// call site), on pause, and every 10 s while playing, so a force-quit
    /// loses at most a few seconds. Read back on launch by
    /// `QueueController.restoreSavedSession()`, which cues the saved queue
    /// at this position.
    func persistPlaybackPosition() {
        guard let currentSong else { return }
        keyValueStore.setString(currentSong.id, forKey: Self.lastSongIDKey)
        keyValueStore.setString(String(Int(currentPosition * 1000)), forKey: Self.lastSongPositionMSKey)
    }

    /// The position `persistPlaybackPosition()` last saved, if it was saved
    /// for `songID`; `nil` for any other song.
    func savedPlaybackPosition(for songID: String) -> TimeInterval? {
        guard keyValueStore.string(forKey: Self.lastSongIDKey) == songID,
              let raw = keyValueStore.string(forKey: Self.lastSongPositionMSKey),
              let milliseconds = Int(raw), milliseconds > 0
        else { return nil }
        return TimeInterval(milliseconds) / 1000
    }

    /// Sign-out / an explicit Stop: the next launch must not bring it back.
    func forgetSavedPlaybackPosition() {
        keyValueStore.removeValue(forKey: Self.lastSongIDKey)
        keyValueStore.removeValue(forKey: Self.lastSongPositionMSKey)
    }

    /// The one sanctioned way to mutate `currentSong` from outside this
    /// class (otherwise `private(set)`): T44's favourite toggle needs the
    /// mini/full player to reflect an optimistic like/unlike immediately,
    /// without re-fetching or replaying the queue. No-op if nothing is
    /// currently loaded, or if the toggle target isn't the current song
    /// (stale callback from a since-skipped song).
    func setCurrentSongFavorited(_ isFavorited: Bool, songId: String) {
        guard let currentSong, currentSong.id == songId else { return }
        self.currentSong = currentSong.withFavorited(isFavorited)
    }

    // MARK: - Session

    /// Category configured once, matching `AudioSessionConfiguration.music()`
    /// (`audio_session-0.2.4/lib/src/core.dart:548-557`, resolved from Dart's
    /// `session.configure(...)` call in `initAudioService()`): `.playback`
    /// category, `.default` mode, no special options.
    private func configureAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        } catch {
            logger.warning("audio session category configuration failed: \(error)")
        }
    }

    private func activateSessionAndPlay() {
        guard !isPlaybackHeld else {
            // `loadCurrentAndAheadItems` left the status on `.loading`, and a
            // player that never started has no `timeControlStatus` change to
            // clear it — the queued song reads as paused until the ad ends.
            if status == .loading { status = .paused }
            return
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            logger.warning("audio session activation failed: \(error)")
        }
        player.play()
        stopKeepAlive()
    }

    /// Ports the reconfigure-then-reactivate step of Dart's interruption-end
    /// handler (`audio_service.dart:228-249`) — "iOS can reset the session
    /// category during suspension," so this restores it explicitly rather
    /// than assuming it survived.
    private func reconfigureAndReactivateSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            logger.warning("audio session reconfigure after interruption failed: \(error)")
        }
    }

    /// Ports `_startKeepAlive` (`audio_service.dart:415-428`): a 30s repeat
    /// of `setActive(true)` while paused, to stop iOS reassigning the Now
    /// Playing session away from this app during a long pause — a real
    /// production workaround, not speculative hardening.
    private func startKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                guard self != nil else { return }
            }
        }
    }

    private func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
    }

    // MARK: - Interruptions

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { @Sendable [weak self] notification in
            guard let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt
            else { return }
            let wasSuspended = (info[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) ?? false
            let optionsValue = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            Task { @MainActor in
                self?.handleInterruption(typeValue: typeValue, wasSuspended: wasSuspended, optionsValue: optionsValue)
            }
        }
    }

    private func handleInterruption(typeValue: UInt, wasSuspended: Bool, optionsValue: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            guard !wasSuspended else { return }
            wasPlayingBeforeInterruption = (status == .playing)
        case .ended:
            reconfigureAndReactivateSession()
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            onInterruptionEnded?(options.contains(.shouldResume))
            guard wasPlayingBeforeInterruption, options.contains(.shouldResume), status != .idle else { return }
            activateSessionAndPlay()
        @unknown default:
            break
        }
    }

    // MARK: - Foreground / media services

    /// The app is back on screen. A song still meant to be playing gets
    /// its audio session re-activated: after a long sleep iOS can leave it
    /// inactive while the player clock keeps running — the progress bar
    /// moved and nothing was heard. Cheap and harmless when it's fine.
    func handleDidBecomeActive() {
        guard status == .playing || player.rate != 0 else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            logger.warning("audio session re-activation on foreground failed: \(error)")
        }
        if let item = player.currentItem, item.status == .failed {
            let identifier = ObjectIdentifier(item)
            Task { await handleItemFailure(identifier: identifier) }
        }
    }

    /// iOS restarted its media server (it can, during a long sleep): every
    /// player item from before is dead, so audio stops while our state still
    /// says playing. Apple's guidance is to set the session up again and
    /// rebuild — the current song resumes where it was.
    private func observeMediaServicesReset() {
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { @Sendable [weak self] _ in
            Task { @MainActor in await self?.handleMediaServicesReset() }
        }
    }

    private func handleMediaServicesReset() async {
        logger.warning("media services were reset; rebuilding the player items")
        configureAudioSession()
        // A cued song has no item to rebuild; it loads on its first play.
        guard currentSong != nil, !isCued else { return }
        let wasPlaying = status == .playing || status == .loading
        await rebuildCurrentItem(resume: wasPlaying)
    }

    // MARK: - Route changes

    /// Ports `becomingNoisyEventStream` (`audio_service.dart:251-253`,
    /// traced to `audio_session`'s own `.oldDeviceUnavailable`-only filter) —
    /// pause on ANY old-device-unavailable route change, not just a
    /// disambiguated headphone unplug; the package this ports doesn't
    /// disambiguate either.
    private func observeRouteChanges() {
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { @Sendable [weak self] notification in
            guard let info = notification.userInfo,
                  let reasonValue = info[AVAudioSessionRouteChangeReasonKey] as? UInt
            else { return }
            Task { @MainActor in
                self?.handleRouteChange(reasonValue: reasonValue)
            }
        }
    }

    private func handleRouteChange(reasonValue: UInt) {
        guard let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue), reason == .oldDeviceUnavailable else { return }
        pause()
    }

    // MARK: - Queue / item loading

    private func loadCurrentAndAheadItems(startPosition: TimeInterval = 0) async {
        guard logicalQueue.indices.contains(logicalIndex) else { return }
        status = .loading

        let currentSongToLoad = logicalQueue[logicalIndex]
        guard let item = await makePlayerItem(for: currentSongToLoad) else {
            status = .failed(String(localized: "Couldn't load this song"))
            return
        }

        player.removeAllItems()
        itemSongIDs.removeAll()
        player.insert(item, after: nil)
        itemSongIDs[ObjectIdentifier(item)] = currentSongToLoad.id
        freshlyLoadedItem = item
        currentSong = currentSongToLoad
        onSongChanged?(currentSongToLoad)
        currentItemDuration = nil
        currentPosition = 0
        if startPosition > 0 {
            // Resuming a restored song: queued on the not-yet-ready item, the
            // plain `seek(to:)` overload simply waits until it is ready.
            seekSynchronously(to: startPosition)
            currentPosition = startPosition
            pendingSeek = (startPosition, Date().addingTimeInterval(1.5))
        }
        // `setAudioSources` (`audio_service.dart:1634-1639`): "save song ID
        // at position 0 so an app kill mid-play still captures which song
        // was last loaded; position is updated again on pause/background."
        keyValueStore.setString(currentSongToLoad.id, forKey: Self.lastSongIDKey)
        keyValueStore.setString(String(Int(startPosition * 1000)), forKey: Self.lastSongPositionMSKey)

        await fillAheadWindow()
    }

    /// The songs that should sit behind the current item, in order: under
    /// repeat-one, copies of the CURRENT song (`AVQueuePlayer` advancing into
    /// a duplicate is indistinguishable from looping it in place; `topUpWindow`
    /// resolves each copy back to the same `logicalIndex`), otherwise
    /// `logicalQueue[logicalIndex+1...]`, stepping over songs with no source.
    private func desiredAheadSongs() -> [Song] {
        guard logicalQueue.indices.contains(logicalIndex) else { return [] }
        if repeatOneActive {
            return Array(repeating: logicalQueue[logicalIndex], count: Self.residentWindowAhead)
        }
        var songs: [Song] = []
        var index = logicalIndex + 1
        while songs.count < Self.residentWindowAhead, index < logicalQueue.count {
            let song = logicalQueue[index]
            if !unresolvableSongIDs.contains(song.id) { songs.append(song) }
            index += 1
        }
        return songs
    }

    /// Where `songID` sits in `songs`, searching forward from `near` first.
    /// A playlist can hold the same song twice; a plain `firstIndex` sent an
    /// advance into the second copy back to the first one, and the songs in
    /// between played again.
    static func index(of songID: String, in songs: [Song], near: Int) -> Int? {
        let start = min(max(near, 0), songs.count)
        return songs[start...].firstIndex(where: { $0.id == songID })
            ?? songs.firstIndex(where: { $0.id == songID })
    }

    private func removeAheadItems(from offset: Int = 0) {
        for item in player.items().dropFirst(1 + offset) {
            player.remove(item)
            itemSongIDs[ObjectIdentifier(item)] = nil
        }
    }

    /// Brings the resident items behind the current one in line with
    /// `desiredAheadSongs()`: keeps the matching prefix, drops anything
    /// after the first mismatch, and appends what is missing.
    ///
    /// Idempotent and safe to run concurrently, which is the point. It used
    /// to be two routines — "append two after a fresh load" and "top up one
    /// per advance, at `newIndex + residentCount`" — and a fresh load ran
    /// both at once (its own `currentItem` change fires the top-up while the
    /// load is still awaiting its ahead items). Both appended the next song,
    /// so it played twice, and the `+ residentCount` arithmetic then counted
    /// the duplicate and skipped a song further on. Every iteration here
    /// re-reads the player after its `await`, so a slot another caller has
    /// already filled is never filled twice.
    private func fillAheadWindow() async {
        while true {
            guard player.currentItem != nil else { return }
            let desired = desiredAheadSongs()
            let residentIDs = player.items().dropFirst().map { itemSongIDs[ObjectIdentifier($0)] }
            let matching = zip(residentIDs, desired).prefix(while: { $0.0 == $0.1.id }).count
            if matching < residentIDs.count {
                removeAheadItems(from: matching)
            }
            guard matching < desired.count else { return }

            let song = desired[matching]
            guard let item = await makePlayerItem(for: song) else {
                if repeatOneActive { return }
                // No source: step over it, as the window always has.
                unresolvableSongIDs.insert(song.id)
                continue
            }
            // Re-check after the await: the queue, the current song or the
            // window may have moved on, or another fill filled this slot.
            let nowDesired = desiredAheadSongs()
            let nowResident = player.items().dropFirst().map { itemSongIDs[ObjectIdentifier($0)] }
            let nowMatching = zip(nowResident, nowDesired).prefix(while: { $0.0 == $0.1.id }).count
            guard player.currentItem != nil,
                  nowMatching == nowResident.count,
                  nowMatching < nowDesired.count,
                  nowDesired[nowMatching].id == song.id
            else { continue }
            player.insert(item, after: player.items().last)
            itemSongIDs[ObjectIdentifier(item)] = song.id
        }
    }

    /// Called whenever `AVQueuePlayer.currentItem` changes (playback
    /// advancing into the next resident item): follows the advance, then
    /// tops the window back up. `AVQueuePlayer` auto-removes a finished item
    /// once it moves past it, so there's no matching "trim" step needed here.
    private func topUpWindow() async {
        guard let currentItem = player.currentItem,
              let songID = itemSongIDs[ObjectIdentifier(currentItem)],
              let newIndex = Self.index(of: songID, in: logicalQueue, near: logicalIndex)
        else { return }

        // A same-song swap (quality reload, proxy retry) or the item a fresh
        // load just made current: already announced, not an advance.
        let isAdvance = currentItem !== reloadedItem && currentItem !== freshlyLoadedItem
        if isAdvance {
            freshlyLoadedItem = nil
            logicalIndex = newIndex
            currentSong = logicalQueue[newIndex]
            onSongChanged?(logicalQueue[newIndex])
            currentItemDuration = nil
            // A new item is current: an earlier item's failure no longer applies.
            if case .failed = status {
                status = player.timeControlStatus == .paused ? .paused : .loading
                applyTimeControlStatus(player.timeControlStatus)
            }
        }
        await fillAheadWindow()
    }

    /// `AVQueuePlayer.currentItem` becomes `nil` once the final resident
    /// item finishes with nothing queued after it (default `.advance`
    /// behavior — unchanged from T31, still relied on here) — the natural
    /// "queue genuinely ran out" signal, as distinct from an ordinary
    /// advance into the next resident item. `QueueController` sets
    /// `onQueueExhausted` to resolve this (repeat-all wraps back to index 0;
    /// repeat-off leaves playback stopped on the last song, matching this
    /// engine's existing no-op-when-nil behavior from before T33).
    private func observePlayerAdvance() {
        // Every handler here is `@Sendable`, i.e. not main-actor isolated:
        // AVFoundation and AVAudioSession call them on their own threads
        // (an auto-advance or an interruption while the phone sleeps), and
        // under Swift 6 a main-actor closure called off the main thread
        // traps — a crash on waking the phone. Each one only hops to the
        // main actor.
        currentItemObservation = player.observe(\.currentItem, options: [.new]) { @Sendable [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.observeCurrentItemStatus()
                if self.player.currentItem == nil {
                    await self.onQueueExhausted?()
                } else {
                    await self.topUpWindow()
                }
            }
        }
        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new]) { @Sendable [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.applyTimeControlStatus(self.player.timeControlStatus)
            }
        }
    }

    /// `.initial` as well: a lookahead item that already failed while it
    /// waited reports it the moment it becomes current.
    private func observeCurrentItemStatus() {
        currentItemStatusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
            guard item.status == .failed else { return }
            let identifier = ObjectIdentifier(item)
            Task { @MainActor in
                await self?.handleItemFailure(identifier: identifier)
            }
        }
    }

    private func applyTimeControlStatus(_ timeControlStatus: AVPlayer.TimeControlStatus) {
        feedStallDetector()
        updateStallTick(timeControlStatus)
        // Audio actually coming out always wins over an earlier failure.
        // `.failed` used to be sticky: once one item failed (typically a
        // lookahead item while locked), the queue moved on and kept playing
        // but `status` never left `.failed`, so Now Playing published rate 0
        // and iOS dropped the lock-screen player as "not playing".
        if timeControlStatus == .playing {
            status = .playing
            return
        }
        guard case .failed = status else {
            switch timeControlStatus {
            case .paused: status = .paused
            case .waitingToPlayAtSpecifiedRate: status = .loading
            case .playing: status = .playing
            @unknown default: break
            }
            return
        }
    }

    private func addTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if let pending = self.pendingSeek {
                    if Date() < pending.until, abs(time.seconds - pending.target) > 1 { return }
                    self.pendingSeek = nil
                }
                self.currentPosition = time.seconds
                self.feedStallDetector()
                self.maybeKeepCurrentSong()
                if self.status == .playing,
                   Date().timeIntervalSince(self.lastPositionPersistAt) >= Self.positionPersistInterval {
                    self.lastPositionPersistAt = Date()
                    self.persistPlaybackPosition()
                }
                if let duration = self.player.currentItem?.duration, duration.isNumeric, duration.seconds.isFinite {
                    self.currentItemDuration = duration.seconds
                }
            }
        }
    }

    // MARK: - Source resolution

    private func makePlayerItem(for song: Song, forceProxy: Bool = false, freshLink: Bool = false) async -> AVPlayerItem? {
        // T47 — `getAudioSource`'s own priority order (`audio_service.dart:770-800`):
        // "1. Local downloaded file — no network at all," checked strictly
        // before any of `sourceResolver`'s own tiers. `forceProxy` (the
        // item-failure retry path) skips this: a local file that's already
        // failing to play has nothing left to retry via proxy, so that path
        // stays remote-only, same as before. No fallback-to-remote if the
        // local file itself fails to play — Dart has none either, it only
        // ever checks `file.exists()` before committing to the local path.
        //
        // A download may be encrypted (`OfflineMediaVault`): it then plays
        // through `EncryptedMediaLoader`, an older plain one as a plain file.
        // One this install cannot decrypt (another phone's file, a locked
        // Keychain) is streamed instead, as if it was never downloaded.
        if !forceProxy, let localURL = localFileURLProvider?(song.id) {
            await OfflineMediaVault.shared.settled(localURL)
            if let asset = OfflineMediaVault.shared.playableAsset(for: localURL) {
                return AVPlayerItem(asset: asset)
            }
            logger.warning("download of song \(song.id) cannot be decrypted here; streaming it")
        }

        let quality = await qualitySelector.targetQuality()

        // A copy kept from an earlier listen, at this quality or better: no
        // network at all. `forceProxy` (a failed item's retry) skips it, so a
        // damaged copy falls back to streaming. A song whose rights owner keeps
        // it off downloads uses its copy only while online (it saves data);
        // offline it would be a download by another name
        // (backend docs/features/song-downloads.md).
        let cacheAllowed = ReachabilityBroadcast.shared.isOnline
            || !(song.downloadable == false || DownloadPermissionStore.shared.isBlocked(songID: song.id))
        if !forceProxy, cacheAllowed, let cachedURL = await PlayedSongCache.shared.lookup(
            songID: song.id,
            audioFile: song.audioFile,
            audioVariants: song.audioVariants,
            quality: quality
        ) {
            await OfflineMediaVault.shared.settled(cachedURL)
            if let asset = OfflineMediaVault.shared.playableAsset(for: cachedURL) {
                let item = AVPlayerItem(asset: asset)
                cachedItems = cachedItems.filter { itemSongIDs[$0] != nil }
                cachedItems.insert(ObjectIdentifier(item))
                return item
            }
        }

        let resolved: AudioSourceResolver.ResolvedSource?
        if forceProxy {
            resolved = sourceResolver.resolveViaProxy(song: song, targetQuality: quality)
        } else if !freshLink, let fromList = sourceResolver.resolvePresigned(urls: song.audioUrls, duration: song.duration, targetQuality: quality) {
            resolved = fromList
        } else if let fromPlayLink = await playLinkSource(for: song, quality: quality, fresh: freshLink) {
            resolved = fromPlayLink
        } else {
            // No list link and no play-time link in time: the file proxy,
            // exactly what a build without play-time links does.
            resolved = sourceResolver.resolveViaProxy(song: song, targetQuality: quality)
        }
        guard let resolved else { return nil }

        var options: [String: Any] = [:]
        if resolved.requiresAuthHeader {
            let token = await tokenProvider.validAccessToken() ?? ""
            options["AVURLAssetHTTPHeaderFieldsKey"] = [
                "Content-Type": "application/json",
                "Authorization": "Bearer \(token)",
            ]
        }
        let asset = AVURLAsset(url: resolved.url, options: options)
        let item = AVPlayerItem(asset: asset)
        // Drop entries for items that left the queue; the dictionary is only
        // ever read for the current item.
        itemQualities = itemQualities.filter { itemSongIDs[$0.key] != nil }
        itemQualities[ObjectIdentifier(item)] = resolved.quality
        itemStreams = itemStreams.filter { itemSongIDs[$0.key] != nil }
        itemStreams[ObjectIdentifier(item)] = (resolved.url, resolved.quality, resolved.requiresAuthHeader)
        return item
    }

    /// A signed link handed out at play time, or nil (no store, the server
    /// refused, or no answer within the store's wait limit).
    private func playLinkSource(for song: Song, quality: AudioQuality, fresh: Bool = false) async -> AudioSourceResolver.ResolvedSource? {
        guard let playLinks, song.audioFile?.isEmpty == false else { return nil }
        if fresh { await playLinks.drop(song.id) }
        let upcoming = upcomingSongIDsNeedingLinks(after: song.id, quality: quality)
        guard let urls = await playLinks.links(for: song.id, upcoming: upcoming) else { return nil }
        return sourceResolver.resolvePresigned(urls: urls, duration: song.duration, targetQuality: quality)
    }

    /// The next few queued songs that will need a play-time link: streamed
    /// (not downloaded) and without a usable link of their own.
    private func upcomingSongIDsNeedingLinks(after songID: String, quality: AudioQuality) -> [String] {
        guard let start = logicalQueue.firstIndex(where: { $0.id == songID }) else { return [] }
        var ids: [String] = []
        for next in logicalQueue.dropFirst(start + 1) {
            guard ids.count < Self.playLinkLookahead else { break }
            guard next.audioFile?.isEmpty == false,
                  localFileURLProvider?(next.id) == nil,
                  !sourceResolver.hasUsableListLink(song: next, targetQuality: quality)
            else { continue }
            ids.append(next.id)
        }
        return ids
    }

    // MARK: - Played-song cache

    /// Keeps the current song on the phone for replays once it has been
    /// really listened to and the player already holds all of it. Rules
    /// (Wi‑Fi vs mobile data, Low Data Mode) are `PlayedSongCache.shouldSave`.
    private func maybeKeepCurrentSong() {
        guard let item = player.currentItem else { return }
        let identifier = ObjectIdentifier(item)
        guard keepJudgedItem != identifier,
              let songID = itemSongIDs[identifier],
              let stream = itemStreams[identifier],
              currentPosition >= PlayedSongCache.minListen,
              item.duration.isNumeric, item.duration.seconds.isFinite
        else { return }
        let bufferedEnd = item.loadedTimeRanges.map { $0.timeRangeValue.end.seconds }.max() ?? 0
        guard bufferedEnd >= item.duration.seconds - 2 else { return }
        keepJudgedItem = identifier

        let song = logicalQueue.first { $0.id == songID }
        let audioFile = song?.audioFile
        let audioVariants = song?.audioVariants
        let unmetered = ConnectionHintObserver.shared.unmetered
        let saveData = ConnectionHintObserver.shared.saveData
        let tokenProvider = tokenProvider
        let url = stream.url
        let quality = stream.quality
        let needsAuth = stream.needsAuth
        Task {
            let heardBefore = await PlayedSongCache.shared.noteListen(songID: songID)
            guard PlayedSongCache.shouldSave(unmetered: unmetered, saveData: saveData, heardBefore: heardBefore) else { return }
            var headers: [String: String] = [:]
            if needsAuth {
                let token = await tokenProvider.validAccessToken() ?? ""
                headers["Authorization"] = "Bearer \(token)"
            }
            await PlayedSongCache.shared.save(
                songID: songID,
                audioFile: audioFile,
                audioVariants: audioVariants,
                quality: quality,
                url: url,
                headers: headers
            )
        }
    }

    // MARK: - Network quality

    /// One reading of the player for `PlaybackStallDetector`. The track is the
    /// ITEM, not the song: a quality reload swaps in a new item that has to
    /// buffer, and counting that as a stall would lower the cap again, and
    /// again, all the way down.
    private func feedStallDetector(now: Date = Date()) {
        let item = player.currentItem
        let songID = item.flatMap { itemSongIDs[ObjectIdentifier($0)] }
        let track = item.flatMap { item in songID.map { "\($0)#\(ObjectIdentifier(item).hashValue)" } }
        let isLocal = (songID.map { localFileURLProvider?($0) != nil } ?? false)
            || (item.map { cachedItems.contains(ObjectIdentifier($0)) } ?? false)
        let events = stallDetector.update(
            track: track,
            isLocal: isLocal,
            playing: player.timeControlStatus != .paused,
            sounding: player.timeControlStatus == .playing,
            now: now
        )
        for event in events {
            switch event {
            case .stall, .slowStart:
                logger.info("playback \(event == .stall ? "stalled" : "started slowly") on song \(songID ?? "?"); lowering the network cap")
                NetworkQualityMonitor.shared.recordStall(
                    playing: item.flatMap { itemQualities[ObjectIdentifier($0)] },
                    now: now
                )
            case .cleanPlay:
                NetworkQualityMonitor.shared.recordCleanPlay(now: now)
            }
        }
    }

    private func updateStallTick(_ timeControlStatus: AVPlayer.TimeControlStatus) {
        guard timeControlStatus == .waitingToPlayAtSpecifiedRate else {
            stallTickTask?.cancel()
            stallTickTask = nil
            return
        }
        guard stallTickTask == nil else { return }
        stallTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.feedStallDetector()
            }
        }
    }

    /// AVPlayer's own download rate, from each new access-log entry. Comes
    /// from the CDN transfer itself, so unlike an API timing it is not slowed
    /// by server work. Downloaded files say nothing about the network.
    private func observeAccessLog() {
        accessLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry,
            object: nil,
            queue: nil
        ) { @Sendable notification in
            guard let item = notification.object as? AVPlayerItem,
                  let assetURL = (item.asset as? AVURLAsset)?.url,
                  !assetURL.isFileURL, !EncryptedMediaLoader.isEncryptedAsset(assetURL),
                  let bitrate = item.accessLog()?.events.last?.observedBitrate
            else { return }
            NetworkQualityMonitor.shared.recordObservedBitrate(bitrate)
        }
    }

    /// The connection got worse: move the current song down now, rather than
    /// let it stall until the next one. Only when it is streamed above the new
    /// cap, a lower file really exists, and no such reload happened in the
    /// last `networkDropDebounce`.
    private func networkCapLowered(to cap: AudioQuality, now: Date = Date()) async {
        guard let item = player.currentItem,
              let current = itemQualities[ObjectIdentifier(item)], cap < current,
              let song = currentSong, localFileURLProvider?(song.id) == nil,
              let lower = sourceResolver.resolve(song: song, targetQuality: cap), lower.quality < current,
              (item.asset as? AVURLAsset)?.url != lower.url
        else { return }
        if let lastNetworkDropAt, now.timeIntervalSince(lastNetworkDropAt) < Self.networkDropDebounce { return }
        lastNetworkDropAt = now
        logger.info("network cap fell to \(cap.rawValue); reloading song \(song.id) from \(current.rawValue)")
        await reloadSourcesAtCurrentPosition()
    }

    // MARK: - Error recovery

    /// Ports the shape (not the mechanism) of Dart's load-failure recovery:
    /// where `_setPlayerSourcesWithRetry` retries the SAME URL twice before
    /// giving up, this retries once via the proxy specifically — closing the
    /// gap the research into `audio_service.dart` flagged (no expired-signature-
    /// specific recovery exists there). Only the current item is retried;
    /// a resident lookahead item that fails is left to fail again (and get
    /// this same treatment) once it becomes current.
    private func observeItemFailures() {
        itemFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: nil
        ) { @Sendable [weak self] notification in
            guard let failedItem = notification.object as? AVPlayerItem else { return }
            let identifier = ObjectIdentifier(failedItem)
            Task { @MainActor in
                await self?.handleItemFailure(identifier: identifier)
            }
        }
    }

    /// An HTTP 401/403 in the item's access/error log.
    private static func isAuthFailure(_ item: AVPlayerItem) -> Bool {
        item.errorLog()?.events.contains { [401, 403].contains($0.errorStatusCode) } ?? false
    }

    private func handleItemFailure(identifier: ObjectIdentifier) async {
        guard let currentItem = player.currentItem, ObjectIdentifier(currentItem) == identifier,
              let songID = itemSongIDs[identifier],
              let song = logicalQueue.first(where: { $0.id == songID })
        else { return }

        // The network did not deliver in time (NSURLErrorTimedOut, -1001):
        // that is evidence the rung is too heavy for this line, not that the
        // link is bad. Retrying the same file (fresh link, then proxy) asks
        // the same weak line for the same bytes; the Flutter app did exactly
        // that on device (2026-12-17). Record it as a stall, so the cap drops
        // one rung below what was loading, and retry once at that rung when a
        // lighter file really exists.
        if Self.isTimeout(currentItem), !retriedLighter.contains(song.id) {
            retriedLighter.insert(song.id)
            let loadedAt = itemQualities[identifier]
            NetworkQualityMonitor.shared.recordStall(playing: loadedAt)
            // `freshLink`: skip the links saved with the song and ask the
            // server. A song saved before the lite backfill carries no lite
            // link, so its list would hand back the same low file that just
            // timed out (seen in the Flutter app 2026-12-18: "Baruch Haba"
            // has lite in admin, the retry replayed low). The play-time link
            // comes from the server's current variants.
            if let lighter = await makePlayerItem(for: song, freshLink: true),
               let lighterQuality = itemQualities[ObjectIdentifier(lighter)],
               loadedAt.map({ lighterQuality < $0 }) ?? false,
               let stillCurrent = player.currentItem, ObjectIdentifier(stillCurrent) == identifier {
                logger.warning("song \(song.id) timed out at \(loadedAt?.rawValue ?? "?"); retrying at \(lighterQuality.rawValue)")
                itemSongIDs[ObjectIdentifier(lighter)] = song.id
                let wasPlaying = status == .playing || status == .loading
                let position = currentPosition
                reloadedItem = lighter
                player.replaceCurrentItem(with: lighter)
                if position > 1 { seekSynchronously(to: position) }
                if wasPlaying { activateSessionAndPlay() }
                return
            }
            logger.warning("song \(song.id) timed out at \(loadedAt?.rawValue ?? "?"); nothing lighter to load")
        }

        // A signed CDN link refused (lapsed after a long pause, or signed by
        // a CDN key since rotated): one retry with a FRESH play-time link,
        // still straight from the CDN, before the proxy fallback below.
        if let url = (currentItem.asset as? AVURLAsset)?.url,
           URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "Expires" }) == true,
           playLinks != nil,
           !retriedWithFreshLink.contains(song.id) {
            retriedWithFreshLink.insert(song.id)
            logger.warning("signed link refused for song \(song.id) at \(Int(currentPosition))s: \(Self.failureSummary(currentItem)); retrying with a fresh link")
            if let fresh = await makePlayerItem(for: song, freshLink: true),
               let stillCurrent = player.currentItem, ObjectIdentifier(stillCurrent) == identifier {
                itemSongIDs[ObjectIdentifier(fresh)] = song.id
                let wasPlaying = status == .playing || status == .loading
                let position = currentPosition
                reloadedItem = fresh
                player.replaceCurrentItem(with: fresh)
                if position > 1 { seekSynchronously(to: position) }
                if wasPlaying { activateSessionAndPlay() }
                return
            }
        }

        guard !retriedViaProxy.contains(song.id) else {
            logger.warning("playback failed again after proxy retry for song \(song.id)")
            status = .failed(String(localized: "Couldn't play this song"))
            return
        }
        retriedViaProxy.insert(song.id)
        logger.warning("playback item failed for song \(song.id) at \(Int(currentPosition))s: \(Self.failureSummary(currentItem)); retrying via proxy")

        // The stream was refused for the token (stale after an update or a
        // long background): get a fresh one before the retry, or the retry
        // carries the same dead token and the song is stuck loading until
        // the user signs out and in again.
        if Self.isAuthFailure(currentItem) {
            logger.warning("playback item for song \(song.id) was refused (auth); refreshing the session")
            _ = try? await tokenProvider.refreshIfNeeded()
        }

        guard let retryItem = await makePlayerItem(for: song, forceProxy: true) else {
            status = .failed(String(localized: "Couldn't play this song"))
            return
        }
        itemSongIDs[ObjectIdentifier(retryItem)] = song.id

        let stillCurrent = player.currentItem.map { ObjectIdentifier($0) == identifier } ?? false
        guard stillCurrent else { return }

        // `.loading` counts: a song that never started was still meant to
        // play, and leaving the retry paused is the "stuck" player.
        let wasPlaying = status == .playing || status == .loading
        // Carry on where it broke off: a stream refused mid-song used to
        // restart the song from the beginning.
        let position = currentPosition
        reloadedItem = retryItem
        player.replaceCurrentItem(with: retryItem)
        if position > 1 {
            seekSynchronously(to: position)
        }
        if wasPlaying {
            activateSessionAndPlay()
        }
    }

    /// The item stopped because the network did not deliver in time.
    nonisolated static func isTimeout(_ item: AVPlayerItem) -> Bool {
        if let error = item.error as NSError?, isTimeout(error) { return true }
        return item.errorLog()?.events.contains { $0.errorStatusCode == NSURLErrorTimedOut } ?? false
    }

    /// `NSURLErrorTimedOut`, directly or as the underlying error AVFoundation
    /// wraps it in.
    nonisolated static func isTimeout(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorTimedOut { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTimeout(underlying)
        }
        return false
    }

    /// Why an item stopped, for the log: its error and the last HTTP status
    /// AVFoundation recorded.
    private static func failureSummary(_ item: AVPlayerItem) -> String {
        let error = item.error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "no error"
        let http = item.errorLog()?.events.last.map { "HTTP \($0.errorStatusCode) \($0.errorDomain)" } ?? "no error log"
        return "\(error), \(http)"
    }
}
