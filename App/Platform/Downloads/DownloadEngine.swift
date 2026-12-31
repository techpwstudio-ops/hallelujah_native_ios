import Foundation
import Observation

/// T46 — the offline-download engine: a background `URLSession`, up to 3
/// concurrent transfers, and the catalog of what's been downloaded. Mirrors
/// `AudioEngine`'s own shape (`@Observable @MainActor final class` wrapping
/// a system API) rather than `AudioEngine` itself — this owns its own
/// session, not the player's.
///
/// Ports `DownloaderBloc`/`MyDownloadTask` (`lib/blocs/downloader/bloc.dart`,
/// `lib/models/my_download_task.dart`), which drove Dart's `flutter_downloader`
/// plugin. There's no native equivalent to port *to* here beyond `URLSession`
/// itself, so this is closer to a from-scratch design than most T4x ports —
/// grounded against Dart's behavior where it matters (fire-and-forget
/// completion ping, reconciliation on load) but not its implementation.
///
/// Two deliberate departures from Dart, both intentional per the task spec:
/// - `retry(songID:)` actually re-enqueues. Dart's `retryDownload` calls
///   `FlutterDownloader.retry(taskId:)` against a taskId `MyDownloadTask`
///   never actually persists across the enum mapping it goes through
///   (`_mapStringToDownloadTaskStatus`/`updateTask` never round-trips a real
///   plugin taskId back in), so it silently no-ops in practice. This does
///   the real thing: reset to `.queued` and let normal promotion restart it.
/// - The Wi-Fi-only toggle IS honoured: the `download_wifi_only` flag Settings
///   writes (`SettingsView`) is read at the moment each transfer's request is
///   built and mapped to `allowsCellularAccess = false`, the native analog of
///   `FlutterDownloader.enqueue(allowCellular:)`.
///
/// ## Song snapshots, not a cache
/// There is no local `Song` cache anywhere in this app yet (`Database.swift`'s
/// own doc comment: GRDB has zero tables registered). `DownloadTask` copes by
/// denormalizing the handful of `Song` fields a downloads list actually
/// renders (`songTitle`, `songArtworkPath`, …) directly onto itself at
/// `enqueue` time, the same snapshot approach `MyDownloadTask` uses. That
/// covers *display*, but not *resolving a fresh source URL* — `resume`/
/// `retry`/queue-promotion all need a full `Song` to call
/// `AudioSourceResolver.resolve(song:targetQuality:)` again (a presigned URL
/// can expire, or tier-2 proxying needs `audioFile`/`audioVariants`, neither
/// of which `DownloadTask` stores). This engine keeps a small in-memory-only
/// `songs` cache, populated at `enqueue`, for exactly that. A `.paused` or
/// `.queued` task that outlives a relaunch has no `Song` left to resolve a
/// fresh source from — `resume`/`retry`/queue-promotion below all detect
/// that case and surface it as `.failed` (safely retryable, never silently
/// stuck) rather than pretend they can restart it.
@MainActor
@Observable
final class DownloadEngine {
    private(set) var tasks: [String: DownloadTask] = [:]

    /// Sum of `bytesWritten` across every task still "on disk" in some form
    /// — queued/downloading/paused ones count their partial bytes, completed
    /// ones their full size. `.failed` is excluded: a failed transfer's
    /// partial bytes were already deleted (see `handleDownloadFailed`), so
    /// it has nothing left occupying storage to count.
    var totalBytesUsed: Int64 {
        tasks.values.reduce(into: 0) { total, task in
            switch task.state {
            case .queued, .downloading, .paused, .completed:
                total += task.bytesWritten
            case .failed:
                break
            }
        }
    }

    private let tokenProvider: any AuthTokenProviding
    private let catalogStore: DownloadCatalogStore
    private let client: HTTPClient
    private let sourceResolver: AudioSourceResolver
    private let urlSession: URLSession
    private let sessionDelegate: DownloadSessionDelegate
    private let logger = AppLogger(category: .playback)

    /// Session-scoped only, never persisted — see this file's top doc
    /// comment. Populated at `enqueue`, consulted by `resume`/`retry`/queue
    /// promotion, cleared once a task is `.completed`/deleted/cancelled.
    private var songs: [String: Song] = [:]
    /// Live OS task handles for every in-flight download, keyed by songID
    /// (one download per song) — lets `pause`/`cancel` act on the real task
    /// directly instead of re-querying `getAllTasks` on every call.
    private var activeDownloadTasks: [String: URLSessionDownloadTask] = [:]
    /// From `URLSessionDownloadTask.cancel(byProducingResumeData:)` — lets
    /// `resume(songID:)` continue a paused transfer instead of restarting it
    /// from byte zero. Session-scoped only, same reasoning as `songs`.
    private var resumeData: [String: Data] = [:]
    /// Throttle state for requirement #8 — see `persistThrottled`.
    private var lastPersistedProgressAt: [String: Date] = [:]
    /// Songs already restarted once after the server refused the transfer
    /// (401/403), so a refusal a fresh token doesn't fix isn't retried forever.
    private var authRetried: Set<String> = []
    /// In-flight silent-video transfers, keyed by songID. Separate from `activeDownloadTasks` on
    /// purpose: they are not part of the audio download's state machine and never change it.
    private var activeVideoTasks: [String: URLSessionDownloadTask] = [:]

    /// Whether the player has this song loaded (playing, paused or queued
    /// up next). Such a file is never encrypted under the player's feet:
    /// it is done later. Set by the composition root.
    var isSongInUse: ((_ songID: String) -> Bool)?
    /// Songs being encrypted right now (`OfflineMediaVault`).
    private var encrypting: Set<String> = []
    private let vault = OfflineMediaVault.shared

    private static let maxConcurrentDownloads = 3
    private static let backgroundSessionIdentifierSuffix = ".downloads"
    /// How often a bare progress tick (`didWriteData`) is allowed to hit
    /// disk for a given song. State transitions (queued->downloading,
    /// ->completed, ->failed, ->paused) always persist immediately
    /// regardless of this — this only throttles the high-frequency,
    /// low-stakes byte-count ticks in between.
    private static let progressPersistInterval: TimeInterval = 1

    init(
        proxyBaseURL: URL,
        tokenProvider: any AuthTokenProviding,
        catalogStore: DownloadCatalogStore,
        client: HTTPClient
    ) {
        self.tokenProvider = tokenProvider
        self.catalogStore = catalogStore
        self.client = client
        sourceResolver = AudioSourceResolver(proxyBaseURL: proxyBaseURL)

        let loadedTasks = catalogStore.load()
        tasks = Dictionary(loadedTasks.map { ($0.songID, $0) }, uniquingKeysWith: { _, latest in latest })

        // Same fallback `KeychainTokenStore`/`AppLogger` already use — there's
        // no bundle-identifier accessor on `AppConfiguration` to read a
        // static xcconfig value from instead, and the runtime bundle id
        // already reflects any per-environment suffix (`.dev`/`.staging`)
        // that a static `APP_BUNDLE_ID_BASE` wouldn't.
        let backgroundSessionIdentifier = (Bundle.main.bundleIdentifier ?? "com.hallelujah.user")
            + Self.backgroundSessionIdentifierSuffix

        let delegate = DownloadSessionDelegate(downloadsDirectory: catalogStore.downloadsDirectory)
        sessionDelegate = delegate

        let configuration = URLSessionConfiguration.background(withIdentifier: backgroundSessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        urlSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)

        // Set once, synchronously, before this initializer returns — no
        // background delegate callback can possibly fire before that, so
        // `engine` needs no lock of its own despite being read from the
        // delegate queue later (see `DownloadSessionDelegate`'s own note).
        delegate.engine = self
        failCompletedDownloadsWithoutAudio()
        vault.removeLeftovers(in: catalogStore.downloadsDirectory)

        Task { [weak self] in
            // Let launch finish first: the migration is not urgent.
            try? await Task.sleep(for: .seconds(20))
            await self?.encryptOlderDownloads()
        }

        Task { [weak self] in
            await self?.reconcileWithExistingTasks()
            await self?.removeNoLongerAllowed()
        }
    }

    // MARK: - Public control surface

    func enqueue(song: Song, quality: AudioQuality) async {
        // Matches Dart's own `enqueue` no-op-if-present behavior
        // (`DownloaderBloc`'s `_onEnqueueDownload` checks `state.tasks[songId]`
        // first) — one download per song, callers that want a different
        // quality re-download by cancelling first.
        guard tasks[song.id] == nil else { return }

        songs[song.id] = song
        let now = Date()
        tasks[song.id] = DownloadTask(
            songID: song.id,
            state: .queued,
            quality: quality,
            bytesWritten: 0,
            totalBytes: nil,
            localFileName: nil,
            createdAt: now,
            updatedAt: now,
            urlSessionTaskIdentifier: nil,
            songTitle: song.title ?? "Untitled",
            songArtworkPath: song.displayImage,
            songArtworkVariants: song.displayImageVariants,
            songGenreName: song.primaryGenre?.name,
            songDurationSeconds: song.duration,
            songType: song.type,
            songPrimaryArtists: song.primaryArtists,
            songFeaturedArtists: song.featuredArtists
        )
        persist()
        Self.keepArtworkForOffline(path: song.displayImage, variants: song.displayImageVariants)
        await startNextQueuedIfNeeded()
    }

    /// The thumbnail the Downloads list shows (`CreatorSongRow`, `.sm`), kept
    /// on disk while we're still online so it survives going offline.
    /// Every size the app shows a song at — list rows (`.sm`), the lock
    /// screen (`.md`), the full player (`.lg`) — so a downloaded song has its
    /// artwork everywhere offline, not only in the Downloads list.
    static func keepArtworkForOffline(path: String?, variants: String?) {
        let resolver = ArtworkURLResolver()
        let urls = Set([ImageVariant.sm, .md, .lg].compactMap {
            resolver.resolve(path: path, variant: $0, allowedVariants: variants)
        })
        guard !urls.isEmpty else { return }
        Task.detached {
            for url in urls { await ArtworkImageCache.keepForOffline(url) }
        }
    }

    func pause(songID: String) {
        guard var task = tasks[songID], task.state == .downloading else { return }
        task.state = .paused
        task.updatedAt = Date()
        tasks[songID] = task
        persist()

        // A `.paused` task no longer counts toward `downloadingCount()` (see
        // that method), so pausing genuinely frees a concurrency slot — a
        // queued task waiting behind the cap should be promoted into it,
        // same as every other slot-freeing path below (`cancel`,
        // `handleDownloadCompleted`, `handleDownloadFailed`).
        Task { await startNextQueuedIfNeeded() }

        guard let downloadTask = activeDownloadTasks[songID] else { return }
        activeDownloadTasks[songID] = nil
        sessionDelegate.forget(taskIdentifier: downloadTask.taskIdentifier)
        // The resume-data completion handler fires on an arbitrary queue,
        // not the caller's — hop back before touching `resumeData`.
        downloadTask.cancel { [weak self] data in
            guard let data else { return }
            Task { @MainActor in
                self?.resumeData[songID] = data
            }
        }
    }

    func resume(songID: String) {
        guard var task = tasks[songID], task.state == .paused else { return }

        if let data = resumeData[songID], let fileName = task.localFileName {
            resumeData[songID] = nil
            let downloadTask = urlSession.downloadTask(withResumeData: data)
            startTracking(downloadTask, songID: songID, destinationFileName: fileName)
            task.state = .downloading
            task.urlSessionTaskIdentifier = downloadTask.taskIdentifier
            task.updatedAt = Date()
            tasks[songID] = task
            persist()
            downloadTask.resume()
            return
        }

        // No resume data on hand — most likely this process was relaunched
        // since the pause, since resume data (like `songs`, below) only
        // lives in memory. Re-queue so normal promotion restarts it from
        // scratch once a slot frees up, but only if this process still has
        // the `Song` needed to resolve a fresh source URL; otherwise this is
        // a no-op the caller has to work around by re-triggering `enqueue`
        // with a freshly-fetched `Song` (see this file's top doc comment).
        // Otherwise re-fetch the song (`DownloaderBloc` re-reads it from the
        // API when Realm lacks it) so the transfer can still restart.
        task.state = .queued
        task.updatedAt = Date()
        tasks[songID] = task
        persist()
        Task {
            await restoreSongIfNeeded(songID: songID)
            await startNextQueuedIfNeeded()
        }
    }

    func cancel(songID: String) {
        guard let task = tasks[songID] else { return }

        if let downloadTask = activeDownloadTasks[songID] {
            activeDownloadTasks[songID] = nil
            sessionDelegate.forget(taskIdentifier: downloadTask.taskIdentifier)
            downloadTask.cancel()
        }
        resumeData[songID] = nil
        songs[songID] = nil
        removeLocalFile(named: task.localFileName)
        discardVideo(songID: songID)
        tasks[songID] = nil
        persist()
        Task { await startNextQueuedIfNeeded() }
    }

    /// A REAL re-enqueue, unlike Dart's dead `retryDownload` (see top doc
    /// comment) — resets to `.queued` and lets normal promotion restart it.
    func retry(songID: String) async {
        guard tasks[songID]?.state == .failed else { return }
        await restoreSongIfNeeded(songID: songID)
        guard songs[songID] != nil else {
            logger.warning("retry requested for song \(songID) and the song could not be re-fetched; ignoring")
            return
        }
        guard var task = tasks[songID], task.state == .failed else { return }
        task.state = .queued
        task.bytesWritten = 0
        task.totalBytes = nil
        task.urlSessionTaskIdentifier = nil
        task.updatedAt = Date()
        tasks[songID] = task
        persist()
        await startNextQueuedIfNeeded()
    }

    func deleteDownload(songID: String) {
        guard let task = tasks[songID], task.state == .completed else { return }
        removeLocalFile(named: task.localFileName)
        discardVideo(songID: songID)
        tasks[songID] = nil
        songs[songID] = nil
        persist()
        CarIntegrationNotifier.downloadsChanged()
    }

    /// Called by `AppComposition`'s sign-out closure and the "delete all
    /// downloads" UI action alike — tears down every in-flight transfer too,
    /// not just completed files.
    func deleteAll() {
        for (_, videoTask) in activeVideoTasks {
            sessionDelegate.forget(taskIdentifier: videoTask.taskIdentifier)
            videoTask.cancel()
        }
        activeVideoTasks.removeAll()
        for (songID, downloadTask) in activeDownloadTasks {
            sessionDelegate.forget(taskIdentifier: downloadTask.taskIdentifier)
            downloadTask.cancel()
            resumeData[songID] = nil
        }
        activeDownloadTasks.removeAll()
        resumeData.removeAll()
        songs.removeAll()
        tasks.removeAll()

        let fileManager = FileManager.default
        if let contents = try? fileManager.contentsOfDirectory(
            at: catalogStore.downloadsDirectory,
            includingPropertiesForKeys: nil
        ) {
            for url in contents {
                try? fileManager.removeItem(at: url)
            }
        }
        OfflineArtworkStore.removeAll()
        persist()
        CarIntegrationNotifier.downloadsChanged()
    }

    func isDownloaded(songID: String) -> Bool {
        localFileURL(for: songID) != nil
    }

    /// `nil` unless `.completed` AND the file still genuinely exists on
    /// disk — catalog state alone isn't trusted, since an OS storage purge
    /// or a manual deletion can silently invalidate a `.completed` entry
    /// without this engine ever hearing about it. Used by T47 (offline
    /// playback source selection and offline library dimming).
    func localFileURL(for songID: String) -> URL? {
        guard let task = tasks[songID], task.state == .completed, let fileName = task.localFileName else {
            return nil
        }
        let url = catalogStore.downloadsDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// `AppDelegate`'s `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
    /// hands this straight through. Only the identifier this engine's own
    /// session was created with matters — a mismatched identifier means the
    /// relaunch was for some other background session, so the handler is
    /// dropped rather than fired early against the wrong session's events.
    func handleEventsForBackgroundURLSession(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == urlSession.configuration.identifier else { return }
        sessionDelegate.backgroundCompletionHandler = completionHandler
    }

    // MARK: - Queue promotion

    /// Requirement #5: at most `maxConcurrentDownloads` simultaneous
    /// `.downloading` tasks. Called after every completion/failure/
    /// cancellation/pause and after every fresh `enqueue`/`retry`/`resume`-
    /// via-requeue, so a freed slot (or a newly queued task) is always
    /// picked up promptly rather than only on the next unrelated call.
    private func startNextQueuedIfNeeded() async {
        while downloadingCount() < Self.maxConcurrentDownloads {
            guard let next = tasks.values
                .filter({ $0.state == .queued })
                .sorted(by: { $0.createdAt < $1.createdAt })
                .first
            else { return }

            guard let song = songs[next.songID] else {
                // No cached `Song` to resolve a source from (relaunch since
                // this was queued, and nothing has re-supplied it) — fail it
                // so it's visibly retryable rather than stuck `.queued`
                // forever, matching requirement #6's relaunch reconciliation
                // for the exact same underlying gap.
                var failed = next
                failed.state = .failed
                failed.updatedAt = Date()
                tasks[next.songID] = failed
                persist()
                continue
            }

            await startDownloadTask(songID: next.songID, song: song, quality: next.quality)
        }
    }

    private func downloadingCount() -> Int {
        tasks.values.filter { $0.state == .downloading }.count
    }

    /// Requirement #4: resolves the source URL — and attaches the auth
    /// header only if that resolution says to — at the moment the real
    /// `URLSessionDownloadTask` is created, not any earlier.
    private func startDownloadTask(songID: String, song: Song, quality: AudioQuality) async {
        // Take the slot before the token `await` below: two promotion loops
        // (two songs downloaded back to back) used to both pick this same
        // `.queued` task across that suspension and start it twice, past the
        // 3-transfer cap, with the second transfer orphaning the first.
        if var task = tasks[songID] {
            task.state = .downloading
            tasks[songID] = task
        }
        guard let resolved = sourceResolver.resolve(song: song, targetQuality: quality) else {
            logger.warning("no playable source for song \(songID); marking download failed")
            if var task = tasks[songID] {
                task.state = .failed
                task.updatedAt = Date()
                tasks[songID] = task
                persist()
            }
            return
        }

        var request = URLRequest(url: Self.markedForDownload(resolved.url))
        request.allowsCellularAccess = Self.allowsCellularDownloads()
        if resolved.requiresAuthHeader {
            // Tier-2 proxy only (tier-1 presigned CloudFront never needs
            // this). May go stale by the time the OS actually runs the
            // background task — acceptable per this task's own contract;
            // the user retries with a fresh token if that happens.
            let token = await tokenProvider.validAccessToken() ?? ""
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let destinationFileName = "\(songID).\(Self.fileExtension(for: resolved))"
        let downloadTask = urlSession.downloadTask(with: request)
        startTracking(downloadTask, songID: songID, destinationFileName: destinationFileName)

        // `await tokenProvider.validAccessToken()` above is a suspension
        // point another call (`cancel`/`pause`) could race across — if the
        // task entry vanished or was paused while we were suspended, tear
        // the OS task we just created back down rather than leaving an
        // orphaned transfer running for a song nothing tracks anymore.
        guard var task = tasks[songID], task.state == .downloading else {
            sessionDelegate.forget(taskIdentifier: downloadTask.taskIdentifier)
            activeDownloadTasks[songID] = nil
            downloadTask.cancel()
            return
        }

        task.state = .downloading
        task.quality = resolved.quality
        task.localFileName = destinationFileName
        task.urlSessionTaskIdentifier = downloadTask.taskIdentifier
        task.updatedAt = Date()
        tasks[songID] = task
        persist()

        downloadTask.resume()
    }

    /// After a relaunch the in-memory `songs` cache is empty, but resolving a
    /// fresh source URL needs the full `Song`. Re-fetch it (`saveSong` in
    /// `DownloaderBloc._load`) so a failed or paused download stays retryable.
    private func restoreSongIfNeeded(songID: String, forceRefetch: Bool = false) async {
        guard songs[songID] == nil || forceRefetch,
              let repository = DependencyContainer.current.resolveIfRegistered((any SongRepository).self),
              let song = try? await repository.fetchSong(id: songID)
        else { return }
        songs[songID] = song
    }

    /// `!(StorageService.getBoolean("download_wifi_only") == true)`.
    nonisolated static let wifiOnlyKey = "download_wifi_only"

    private static func allowsCellularDownloads() -> Bool {
        let store: any KeyValueStoring = DependencyContainer.current.resolve()
        return !store.bool(forKey: wifiOnlyKey)
    }

    private func startTracking(_ downloadTask: URLSessionDownloadTask, songID: String, destinationFileName: String) {
        activeDownloadTasks[songID] = downloadTask
        sessionDelegate.register(taskIdentifier: downloadTask.taskIdentifier, songID: songID, destinationFileName: destinationFileName)
    }

    // MARK: - Delegate callback handlers (hopped to @MainActor — see `DownloadSessionDelegate`)

    fileprivate func handleDownloadCompleted(songID: String, taskIdentifier: Int, fileName: String) async {
        guard var task = tasks[songID], task.urlSessionTaskIdentifier == taskIdentifier else { return }
        let completedSong = songs[songID]
        activeDownloadTasks[songID] = nil
        task.state = .completed
        task.localFileName = fileName
        if let totalBytes = task.totalBytes {
            task.bytesWritten = totalBytes
        }
        task.urlSessionTaskIdentifier = nil
        task.updatedAt = Date()
        tasks[songID] = task
        persist()
        songs[songID] = nil
        authRetried.remove(songID)

        notifyServerOfCompletedDownload(songID: songID)
        CarIntegrationNotifier.downloadsChanged()
        await startNextQueuedIfNeeded()
        if RemoteSettings.current.offlineEncryptDownloads {
            Task { [weak self] in await self?.encryptDownload(songID: songID) }
        }
        await downloadVideoIfNeeded(songID: songID, song: completedSong)
    }

    // MARK: - Encryption (OfflineMediaVault)

    /// Encrypts one completed download in place. Nil when there was nothing
    /// to do now: not completed, missing, already being encrypted, or loaded
    /// in the player (that one is done on a later pass).
    @discardableResult
    private func encryptDownload(songID: String) async -> OfflineMediaVault.EncryptResult? {
        guard !encrypting.contains(songID), isSongInUse?(songID) != true,
              let task = tasks[songID], task.state == .completed, let fileName = task.localFileName
        else { return nil }
        let url = catalogStore.downloadsDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        encrypting.insert(songID)
        let result = await vault.encrypt(url)
        encrypting.remove(songID)

        // Deleted (or replaced) while it was being encrypted: the rename put
        // a file back that nothing points to any more.
        if result == .encrypted, tasks[songID]?.state != .completed || tasks[songID]?.localFileName != fileName {
            try? FileManager.default.removeItem(at: url)
        }
        if result == .failed {
            logger.warning("could not encrypt the download of song \(songID); it stays playable as it is")
        }
        return result
    }

    /// Downloads saved before encryption existed keep playing as plain
    /// files; this encrypts them in the background, one at a time. A song
    /// loaded in the player is skipped and tried again on a later pass.
    /// Stops at once if the admin switch turns off, or if the Keychain
    /// cannot be read (the phone has not been unlocked since boot): the
    /// next launch picks it up.
    private func encryptOlderDownloads() async {
        for pass in 0..<3 {
            var skipped = false
            let songIDs = tasks.values.filter { $0.state == .completed }.map(\.songID).sorted()
            for songID in songIDs {
                guard RemoteSettings.current.offlineEncryptMigrate else { return }
                if isSongInUse?(songID) == true {
                    skipped = true
                    continue
                }
                switch await encryptDownload(songID: songID) {
                case .noKey:
                    return
                case .encrypted:
                    // Leave the disk and CPU to whatever the user is doing.
                    try? await Task.sleep(for: .milliseconds(250))
                default:
                    break
                }
            }
            guard skipped, pass < 2 else { return }
            try? await Task.sleep(for: .seconds(180))
        }
    }

    // MARK: - Silent video

    /// An episode's picture is a separate file from its audio (`Song.videoFile`, silent), streamed
    /// from the proxy while online. The audio download never included it, so offline the player had
    /// no video to open and the episode played as audio only. This fetches it beside the audio once
    /// the audio is safely on disk. Best effort by design: a failed video never fails or removes the
    /// audio download, the episode just stays audio-only offline.
    private func downloadVideoIfNeeded(songID: String, song: Song?) async {
        guard let task = tasks[songID], task.state == .completed, task.songVideoFile == nil,
              activeVideoTasks[songID] == nil else { return }
        var song = song
        if song == nil {
            // The completion arrived after a relaunch, so the in-memory `Song` is gone; we are online.
            await restoreSongIfNeeded(songID: songID)
            song = songs[songID]
            songs[songID] = nil
        }
        guard let song, song.hasVideo, let key = song.videoFile?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return }
        if localVideoURL(for: songID) != nil {
            markVideoAvailable(songID: songID, key: key)
            return
        }

        // 720p is sharp on a phone and a fraction of the original (which can be 4K); fall back to
        // whatever rung exists, and to the original only when the episode has none.
        let renditions = VideoQualitySelector.renditions(videoVariants: song.videoVariants, originalIsPlayable: true)
        let preferred = [VideoQuality.p720, .p480, .p1080, .p360].first { renditions.variantFileNames[$0] != nil }
        let url: URL?
        if let preferred, let fileName = renditions.variantFileNames[preferred] {
            url = sourceResolver.videoURL(forKey: key, variantFileName: fileName)
        } else {
            url = sourceResolver.videoURL(forKey: key)
        }
        guard let url else { return }

        var request = URLRequest(url: Self.markedForDownload(url))
        request.allowsCellularAccess = Self.allowsCellularDownloads()
        let token = await tokenProvider.validAccessToken() ?? ""
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let downloadTask = urlSession.downloadTask(with: request)
        // Survives a relaunch (unlike the delegate's in-memory map), so a transfer the OS finishes
        // while the app is not running can still be filed under the right episode.
        downloadTask.taskDescription = Self.videoTaskDescriptionPrefix + songID + "|" + key
        sessionDelegate.register(
            taskIdentifier: downloadTask.taskIdentifier, songID: songID,
            destinationFileName: Self.localVideoFileName(for: songID), videoKey: key
        )
        activeVideoTasks[songID] = downloadTask
        downloadTask.resume()
    }

    fileprivate func handleVideoDownloadCompleted(songID: String, key: String) {
        activeVideoTasks[songID] = nil
        markVideoAvailable(songID: songID, key: key)
    }

    fileprivate func handleVideoDownloadFailed(songID: String, statusCode: Int?) {
        activeVideoTasks[songID] = nil
        logger.warning("video download for song \(songID) failed (HTTP \(statusCode.map(String.init) ?? "n/a")); episode stays audio-only offline")
    }

    private func markVideoAvailable(songID: String, key: String) {
        // The audio download may have been deleted while the video was in flight.
        guard var task = tasks[songID], task.state == .completed else {
            removeLocalFile(named: Self.localVideoFileName(for: songID))
            return
        }
        task.songVideoFile = key
        task.updatedAt = Date()
        tasks[songID] = task
        persist()
    }

    /// Fixed name, so the player can find it knowing only the song id (`localVideoURL(songID:in:)`).
    nonisolated static func localVideoFileName(for songID: String) -> String { "\(songID).video.mp4" }
    fileprivate nonisolated static let videoTaskDescriptionPrefix = "video:"

    /// The downloaded silent video for `songID`, if it is on disk. Static and file-based so a view
    /// can ask without the main actor or the engine.
    nonisolated static func localVideoURL(songID: String, in directory: URL) -> URL? {
        let url = directory.appendingPathComponent(localVideoFileName(for: songID))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func localVideoURL(for songID: String) -> URL? {
        Self.localVideoURL(songID: songID, in: catalogStore.downloadsDirectory)
    }

    fileprivate func handleDownloadFailed(songID: String, taskIdentifier: Int, statusCode: Int? = nil) async {
        guard var task = tasks[songID], task.urlSessionTaskIdentifier == taskIdentifier else { return }
        if let statusCode {
            logger.warning("download for song \(songID) refused with HTTP \(statusCode)")
        }
        // A refused transfer (stale token, or an expired signed URL) gets
        // one automatic restart with a fresh token and a freshly resolved
        // source, instead of landing on "Downloading Failed".
        if let statusCode, [401, 403].contains(statusCode), !authRetried.contains(songID) {
            authRetried.insert(songID)
            activeDownloadTasks[songID] = nil
            _ = try? await tokenProvider.refreshIfNeeded()
            await restoreSongIfNeeded(songID: songID, forceRefetch: true)
            guard var queued = tasks[songID], queued.urlSessionTaskIdentifier == taskIdentifier else { return }
            removeLocalFile(named: queued.localFileName)
            queued.state = .queued
            queued.bytesWritten = 0
            queued.totalBytes = nil
            queued.localFileName = nil
            queued.urlSessionTaskIdentifier = nil
            queued.updatedAt = Date()
            tasks[songID] = queued
            persist()
            await startNextQueuedIfNeeded()
            return
        }
        activeDownloadTasks[songID] = nil
        removeLocalFile(named: task.localFileName)
        task.state = .failed
        task.bytesWritten = 0
        task.totalBytes = nil
        task.localFileName = nil
        task.urlSessionTaskIdentifier = nil
        task.updatedAt = Date()
        tasks[songID] = task
        persist()
        await startNextQueuedIfNeeded()
    }

    fileprivate func handleProgress(songID: String, taskIdentifier: Int, bytesWritten: Int64, totalBytes: Int64?) {
        guard var task = tasks[songID], task.state == .downloading, task.urlSessionTaskIdentifier == taskIdentifier else { return }
        task.bytesWritten = bytesWritten
        if let totalBytes, totalBytes > 0 {
            task.totalBytes = totalBytes
        }
        task.updatedAt = Date()
        tasks[songID] = task
        persistThrottled(songID: songID)
    }

    fileprivate func handleBackgroundSessionEventsFinished(_ completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    /// A "completed" entry whose file is missing or too small to be audio
    /// — what earlier builds saved when the server refused the transfer
    /// (the error body was kept as the song). Turned into a retryable
    /// failure, so those rows stop showing as downloaded but unplayable.
    private func failCompletedDownloadsWithoutAudio() {
        var didChange = false
        for task in Array(tasks.values) where task.state == .completed {
            let url = task.localFileName.map { catalogStore.downloadsDirectory.appendingPathComponent($0) }
            let size = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64 } ?? 0
            guard size < DownloadSessionDelegate.minimumAudioFileSize else { continue }
            logger.warning("download for song \(task.songID) has no audio on disk (\(size) bytes); marking failed")
            removeLocalFile(named: task.localFileName)
            var failed = task
            failed.state = .failed
            failed.bytesWritten = 0
            failed.totalBytes = nil
            failed.localFileName = nil
            failed.urlSessionTaskIdentifier = nil
            failed.updatedAt = Date()
            tasks[task.songID] = failed
            didChange = true
        }
        if didChange { persist() }
    }

    // MARK: - Relaunch reconciliation (requirement #6)

    private func reconcileWithExistingTasks() async {
        let existingTasks = await withCheckedContinuation { (continuation: CheckedContinuation<[URLSessionTask], Never>) in
            urlSession.getAllTasks { continuation.resume(returning: $0) }
        }
        let existingByIdentifier = Dictionary(uniqueKeysWithValues: existingTasks.map { ($0.taskIdentifier, $0) })

        var didChange = false
        for task in Array(tasks.values) {
            guard task.state == .downloading || task.state == .queued else { continue }

            if let identifier = task.urlSessionTaskIdentifier,
               let osTask = existingByIdentifier[identifier] as? URLSessionDownloadTask,
               let fileName = task.localFileName {
                activeDownloadTasks[task.songID] = osTask
                sessionDelegate.register(taskIdentifier: identifier, songID: task.songID, destinationFileName: fileName)
                continue
            }

            // Claims `.downloading`/`.queued` but no matching real OS task
            // survived the relaunch (or a `.queued` entry, which never had
            // one to begin with) — mark `.failed` so it's safely retryable
            // rather than stuck forever. `retry()` will in turn need a fresh
            // `Song` this process doesn't have yet, same gap noted throughout.
            var failedTask = task
            failedTask.state = .failed
            failedTask.bytesWritten = 0
            failedTask.totalBytes = nil
            failedTask.urlSessionTaskIdentifier = nil
            failedTask.updatedAt = Date()
            tasks[task.songID] = failedTask
            didChange = true
        }

        if didChange {
            persist()
        }
        await startNextQueuedIfNeeded()
    }

    // MARK: - Persistence

    private func persist() {
        do {
            try catalogStore.save(Array(tasks.values))
        } catch {
            logger.warning("failed to persist download catalog: \(error)")
        }
    }

    /// Requirement #8: `didWriteData` can fire many times a second per
    /// transfer, and with 3 concurrent transfers that's a lot of disk
    /// writes for a number the UI mostly just needs to look smooth — the
    /// in-memory `tasks` dict (and therefore the UI, via `@Observable`)
    /// still updates on every single callback; only the disk write is
    /// throttled, to roughly once/second per song. State-transition writes
    /// (`persist()`, called directly elsewhere) are never throttled.
    private func persistThrottled(songID: String) {
        let now = Date()
        if let last = lastPersistedProgressAt[songID], now.timeIntervalSince(last) < Self.progressPersistInterval {
            return
        }
        lastPersistedProgressAt[songID] = now
        persist()
    }

    // MARK: - Song downloads (backend docs/features/song-downloads.md)

    private static let permissionCheckKey = "download_permission_check_at"
    private static let permissionCheckEvery: TimeInterval = 6 * 3600

    /// Asks the server right before a download. `false` only on a clear "no";
    /// a network error or an older server (no such route) answers `true` and
    /// leaves the decision to the proxy, which refuses `purpose=download`.
    func downloadAllowed(songID: String) async -> Bool {
        guard let response = try? await client.send(.songDownloadAccess(songId: songID), silent: true) else { return true }
        if response.statusCode == 403 {
            DownloadPermissionStore.shared.note(songID: songID, downloadable: false)
            return false
        }
        guard response.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              let data = object["data"] as? [String: Any],
              let allowed = data["downloadable"] as? Bool else { return true }
        DownloadPermissionStore.shared.note(songID: songID, downloadable: allowed)
        return allowed
    }

    /// Removes downloads whose rights owner has since turned downloads off.
    /// At most every six hours, only online, and nothing is removed when the
    /// server cannot answer: a download is never deleted on a guess.
    func removeNoLongerAllowed(force: Bool = false) async {
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: Self.permissionCheckKey)
        let now = Date().timeIntervalSince1970
        guard force || now - last >= Self.permissionCheckEvery else { return }
        guard ReachabilityBroadcast.shared.isOnline else { return }
        let ids = Array(tasks.keys)
        guard !ids.isEmpty else { return }
        defaults.set(now, forKey: Self.permissionCheckKey)

        var blocked: [String] = []
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            guard let body = try? JSONSerialization.data(withJSONObject: ["songIds": chunk]),
                  let response = try? await client.send(.songsDownloadAccess, body: body, silent: true),
                  response.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                  let data = object["data"] as? [String: Any] else { return }
            for id in data["blocked"] as? [String] ?? [] {
                DownloadPermissionStore.shared.note(songID: id, downloadable: false)
                blocked.append(id)
            }
            for id in data["downloadable"] as? [String] ?? [] {
                DownloadPermissionStore.shared.note(songID: id, downloadable: true)
            }
        }
        guard !blocked.isEmpty else { return }
        for id in blocked { cancel(songID: id) }
        CarIntegrationNotifier.downloadsChanged()
        logger.info("removed \(blocked.count) download(s) the rights owner no longer allows")
        ToastCenter.shared.show(String(localized: "Some downloads were removed. Their owners no longer allow offline listening."))
    }

    /// The proxy refuses `purpose=download` for a song that may not be
    /// downloaded; streaming the same file is untouched. Only proxy links get
    /// it: a presigned CDN link has no server in front of it to ask.
    nonisolated static func markedForDownload(_ url: URL) -> URL {
        guard url.absoluteString.contains("/proxy?"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = components.queryItems ?? []
        guard !items.contains(where: { $0.name == "purpose" }) else { return url }
        items.append(URLQueryItem(name: "purpose", value: "download"))
        components.queryItems = items
        return components.url ?? url
    }

    // MARK: - Analytics (requirement #7)

    /// Fire-and-forget, matching Dart's own posture (`DioApi.instance
    /// .getData(EndPoints.songDownloaded(id))`, unawaited, in
    /// `DownloaderBloc`'s completion handling) — not awaited, not retried,
    /// and a failure here never reverts or fails the download itself.
    private func notifyServerOfCompletedDownload(songID: String) {
        Task { [client] in
            _ = try? await client.send(.songDownloadTracked(songId: songID))
        }
    }

    // MARK: - Helpers

    /// Stops an in-flight video transfer and deletes a finished one.
    private func discardVideo(songID: String) {
        if let videoTask = activeVideoTasks[songID] {
            activeVideoTasks[songID] = nil
            sessionDelegate.forget(taskIdentifier: videoTask.taskIdentifier)
            videoTask.cancel()
        }
        removeLocalFile(named: Self.localVideoFileName(for: songID))
    }

    private func removeLocalFile(named fileName: String?) {
        guard let fileName else { return }
        try? FileManager.default.removeItem(at: catalogStore.downloadsDirectory.appendingPathComponent(fileName))
    }

    /// Mirrors Dart's own `getExtensionFromVariant` (`s3_service.dart:189-197`):
    /// an optimized variant's URL/key always ends `.m4a`; an un-optimized
    /// original keeps whatever extension its own path has. Falling back to
    /// `"m4a"` also covers tier-2 proxy URLs, whose `/proxy?path=` query
    /// string leaves the URL's own `pathExtension` empty.
    private static func fileExtension(for resolved: AudioSourceResolver.ResolvedSource) -> String {
        let ext = resolved.url.pathExtension
        return ext.isEmpty ? "m4a" : ext
    }
}

// MARK: - DownloadSessionDelegate

/// The actual `URLSessionDownloadDelegate`/`URLSessionTaskDelegate`
/// conformer — deliberately NOT `DownloadEngine` itself (requirement #2):
/// these callbacks fire on an arbitrary background queue, never the main
/// thread, so `DownloadEngine`'s `@MainActor`-isolated state can't be
/// touched from inside them directly. This holds a `weak` back-reference
/// instead and hops to `@MainActor` for every callback before touching it.
///
/// `pending` tracks, per OS task identifier, which song/destination
/// filename a task belongs to — needed synchronously inside
/// `didFinishDownloadingTo` (requirement #3, see below) before any
/// `@MainActor` hop is possible, so it's plain `NSLock`-protected state
/// rather than something that lives on `DownloadEngine`.
private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private struct PendingDownload {
        let songID: String
        let destinationFileName: String
        /// Non-nil marks the episode's silent video (the `Song.videoFile` key it came from) rather
        /// than its audio: it reports through its own handlers and never touches the audio task.
        var videoKey: String? = nil
    }

    /// Set exactly once, synchronously, by `DownloadEngine.init` — right
    /// after both objects exist and strictly before the session this
    /// delegate is attached to can have fired a single callback. Never
    /// reassigned after that, so reading it from the delegate queue without
    /// the lock below is safe in practice; only `pending` needs one.
    weak var engine: DownloadEngine?
    var backgroundCompletionHandler: (() -> Void)?

    /// Smaller than any real song or episode (well under a second of
    /// audio), larger than any JSON/HTML error body the server returns.
    static let minimumAudioFileSize: Int64 = 16 * 1024

    private let downloadsDirectory: URL
    private let lock = NSLock()
    private var pending: [Int: PendingDownload] = [:]

    init(downloadsDirectory: URL) {
        self.downloadsDirectory = downloadsDirectory
    }

    func register(taskIdentifier: Int, songID: String, destinationFileName: String, videoKey: String? = nil) {
        lock.lock()
        pending[taskIdentifier] = PendingDownload(
            songID: songID, destinationFileName: destinationFileName, videoKey: videoKey
        )
        lock.unlock()
    }

    func forget(taskIdentifier: Int) {
        lock.lock()
        pending[taskIdentifier] = nil
        lock.unlock()
    }

    private func pendingDownload(for task: URLSessionTask) -> PendingDownload? {
        lock.lock()
        let known = pending[task.taskIdentifier]
        lock.unlock()
        if let known { return known }
        // A video transfer the OS finished while the app was not running: the in-memory map is gone,
        // but the description set when it was created still names the episode and the video key.
        guard let description = task.taskDescription,
              description.hasPrefix(DownloadEngine.videoTaskDescriptionPrefix) else { return nil }
        let body = description.dropFirst(DownloadEngine.videoTaskDescriptionPrefix.count)
        guard let separator = body.firstIndex(of: "|") else { return nil }
        let songID = String(body[..<separator])
        let key = String(body[body.index(after: separator)...])
        guard !songID.isEmpty, !key.isEmpty else { return nil }
        return PendingDownload(
            songID: songID, destinationFileName: DownloadEngine.localVideoFileName(for: songID), videoKey: key
        )
    }

    // MARK: URLSessionDownloadDelegate

    /// Requirement #3 — CRITICAL: the OS deletes `location` the instant this
    /// method returns, so the move to a durable destination must happen
    /// synchronously, right here, before returning — not inside a dispatched
    /// `Task`. Only once that move has actually succeeded does this hop to
    /// `@MainActor` to update `tasks` and persist.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let taskIdentifier = downloadTask.taskIdentifier
        guard let pendingDownload = pendingDownload(for: downloadTask) else { return }

        if let videoKey = pendingDownload.videoKey {
            finishVideo(downloadTask, at: location, pending: pendingDownload, key: videoKey)
            return
        }

        // URLSession calls this for ANY response, a 401/403/404 included:
        // the "download" is then the server's error body, and it used to be
        // saved as the song and marked complete — a downloaded row that
        // never plays. Only a 2xx carrying more than an error body counts.
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        guard (200..<300).contains(statusCode), size >= Self.minimumAudioFileSize else {
            forget(taskIdentifier: taskIdentifier)
            let reportedStatus: Int? = (200..<300).contains(statusCode) ? nil : statusCode
            Task { @MainActor [weak engine] in
                await engine?.handleDownloadFailed(
                    songID: pendingDownload.songID, taskIdentifier: taskIdentifier, statusCode: reportedStatus
                )
            }
            return
        }

        let destination = downloadsDirectory.appendingPathComponent(pendingDownload.destinationFileName)
        let fileManager = FileManager.default
        do {
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: location, to: destination)
        } catch {
            forget(taskIdentifier: taskIdentifier)
            Task { @MainActor [weak engine] in
                await engine?.handleDownloadFailed(songID: pendingDownload.songID, taskIdentifier: taskIdentifier)
            }
            return
        }

        forget(taskIdentifier: taskIdentifier)
        Task { @MainActor [weak engine] in
            await engine?.handleDownloadCompleted(
                songID: pendingDownload.songID,
                taskIdentifier: taskIdentifier,
                fileName: pendingDownload.destinationFileName
            )
        }
    }

    /// The silent video's counterpart of the audio completion above: same 2xx / not-an-error-body
    /// checks and the same synchronous move, but it only reports to the video handlers.
    private func finishVideo(_ downloadTask: URLSessionDownloadTask, at location: URL, pending: PendingDownload, key: String) {
        let taskIdentifier = downloadTask.taskIdentifier
        forget(taskIdentifier: taskIdentifier)
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        let destination = downloadsDirectory.appendingPathComponent(pending.destinationFileName)
        var moved = false
        if (200..<300).contains(statusCode), size >= Self.minimumAudioFileSize {
            try? FileManager.default.removeItem(at: destination)
            moved = (try? FileManager.default.moveItem(at: location, to: destination)) != nil
        }
        Task { @MainActor [weak engine] in
            if moved {
                engine?.handleVideoDownloadCompleted(songID: pending.songID, key: key)
            } else {
                engine?.handleVideoDownloadFailed(songID: pending.songID, statusCode: (200..<300).contains(statusCode) ? nil : statusCode)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskIdentifier = downloadTask.taskIdentifier
        guard let pendingDownload = pendingDownload(for: downloadTask), pendingDownload.videoKey == nil else { return }
        let totalBytes = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        Task { @MainActor [weak engine] in
            engine?.handleProgress(
                songID: pendingDownload.songID,
                taskIdentifier: taskIdentifier,
                bytesWritten: totalBytesWritten,
                totalBytes: totalBytes
            )
        }
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let taskIdentifier = task.taskIdentifier
        guard let pendingDownload = pendingDownload(for: task) else { return }

        if pendingDownload.videoKey != nil {
            forget(taskIdentifier: taskIdentifier)
            if (error as? URLError)?.code != .cancelled {
                Task { @MainActor [weak engine] in
                    engine?.handleVideoDownloadFailed(songID: pendingDownload.songID, statusCode: nil)
                }
            }
            return
        }

        // A deliberate `pause(songID:)` cancels the OS task too (after
        // already calling `forget` and swapping it for resume data), so by
        // the time that cancellation error actually arrives here `pending`
        // no longer has an entry for it and this whole branch is skipped —
        // this only ever reaches `handleDownloadFailed` for a genuine
        // network/server failure or a user-initiated `cancel(songID:)` that
        // raced ahead of `forget` (harmless: `handleDownloadFailed` itself
        // no-ops once the task is no longer in `tasks` at all).
        if let urlError = error as? URLError, urlError.code == .cancelled {
            forget(taskIdentifier: taskIdentifier)
            return
        }

        forget(taskIdentifier: taskIdentifier)
        Task { @MainActor [weak engine] in
            await engine?.handleDownloadFailed(songID: pendingDownload.songID, taskIdentifier: taskIdentifier)
        }
    }

    // MARK: URLSessionDelegate

    /// `AppDelegate`'s saved completion handler (via `handleEventsForBackgroundURLSession`)
    /// finally gets called here, once every queued delegate callback for this
    /// background session has been delivered — the system's own signal that
    /// it's safe to tell it this app is done processing them.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let completionHandler = backgroundCompletionHandler else { return }
        backgroundCompletionHandler = nil
        Task { @MainActor [weak engine] in
            engine?.handleBackgroundSessionEventsFinished(completionHandler)
        }
    }
}

// MARK: - Endpoint

extension Endpoint {
    /// `markAsSongDownloaded` (`dashboard.routes.js:215`, mounted at `/api`
    /// via `app.use("/api", userDashboardRoutes)` in `app.js`) —
    /// `GET /api/song/:id/download`, the same route Dart fires fire-and-forget
    /// on download completion (`EndPoints.songDownloaded`,
    /// `lib/utils/end_points.dart:235`). Analytics only — plain GET, no
    /// body, response ignored, never retried.
    ///
    /// Added here rather than in `Endpoint.swift`'s own extension only
    /// because this task is scoped to `DownloadEngine.swift` alone (T46) —
    /// Swift extensions compose across files with no functional difference,
    /// so this can be folded into `Endpoint.swift` directly next time that
    /// file is touched for something else.
    static func songDownloadTracked(songId: String) -> Endpoint {
        .get("/song/\(songId)/download")
    }

    /// `GET /api/song/:id/download-access` -> `{ data: { downloadable } }`.
    static func songDownloadAccess(songId: String) -> Endpoint {
        .get("/song/\(songId)/download-access")
    }

    /// `POST /api/song/download-access { songIds }` -> `{ data: { downloadable, blocked, unknown } }`.
    static let songsDownloadAccess = Endpoint.post("/song/download-access")
}
