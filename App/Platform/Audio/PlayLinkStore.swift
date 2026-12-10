import Foundation

/// Play-time links (backend `docs/features/play-time-links.md`).
///
/// Once the admin switches this platform on (Developer → Security → Play-time
/// links, "from build"), song lists arrive with `audioUrls` empty. A link is
/// then asked for when a song is about to play: one `GET /play-links?ids=`
/// for that song plus the next few in the queue, so the songs after it start
/// from memory with no request at all.
///
/// Performance rules this keeps:
/// - Never more than one request in flight for a song; a second caller waits
///   on the first one's answer.
/// - A caller waits at most `waitLimit` (2.5 s). Past that, or on any error,
///   it gets nil and the engine plays through the file proxy exactly as an
///   older build does, so a slow or failing endpoint can delay a start by at
///   most that much and never stops playback. The request keeps running and
///   its answer still fills the cache for the next songs.
/// - Links are held in memory only (never on disk: they are credentials) until
///   the server's `validUntil`, which leaves a quarter of the link's life
///   spare, and the resolver still checks each link's own `Expires`.
actor PlayLinkStore {
    struct Entry: Sendable, Equatable {
        let urls: SongAudioURLs
        let validUntil: Date
    }

    typealias Fetch = @Sendable (_ ids: [String]) async throws -> [String: Entry]

    /// The endpoint's own cap (`MAX_IDS` in the backend controller).
    static let maxBatch = 10
    static let defaultWaitLimit: Duration = .milliseconds(2500)

    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private let waitLimit: Duration
    private var cache: [String: Entry] = [:]
    private var inFlight: [String: Task<[String: Entry], Never>] = [:]

    init(
        waitLimit: Duration = PlayLinkStore.defaultWaitLimit,
        now: @escaping @Sendable () -> Date = { Date() },
        fetch: @escaping Fetch
    ) {
        self.fetch = fetch
        self.now = now
        self.waitLimit = waitLimit
    }

    /// The play-time links for `songID`, asking for `upcoming` in the same
    /// request when they are not already held. Nil when none could be had in
    /// time: the caller then uses the file proxy.
    func links(for songID: String, upcoming: [String] = []) async -> SongAudioURLs? {
        if let hit = held(songID) { return hit.urls }
        let task = inFlight[songID] ?? start(for: [songID] + upcoming)
        guard let answer = await Self.value(of: task, within: waitLimit) else { return nil }
        return answer[songID]?.urls
    }

    /// Ask now for songs about to play, without waiting for the answer.
    func prefetch(_ songIDs: [String]) {
        let wanted = songIDs.filter { held($0) == nil && inFlight[$0] == nil }
        guard !wanted.isEmpty else { return }
        _ = start(for: wanted)
    }

    /// Drop everything (sign-out, or a CDN switch made every link stale).
    func clear() {
        cache.removeAll()
    }

    /// Forget one song's link (the CDN refused it), so the next ask is fresh.
    func drop(_ songID: String) {
        cache[songID] = nil
    }

    // MARK: - Internals

    private func held(_ songID: String) -> Entry? {
        guard let entry = cache[songID] else { return nil }
        if entry.validUntil > now() { return entry }
        cache[songID] = nil
        return nil
    }

    private func start(for ids: [String]) -> Task<[String: Entry], Never> {
        var unique: [String] = []
        for id in ids where !id.isEmpty && !unique.contains(id) && held(id) == nil && inFlight[id] == nil {
            unique.append(id)
            if unique.count == Self.maxBatch { break }
        }
        let fetch = self.fetch
        let task = Task<[String: Entry], Never> {
            let answer = (try? await fetch(unique)) ?? [:]
            await self.finish(unique, answer: answer)
            return answer
        }
        for id in unique { inFlight[id] = task }
        return task
    }

    private func finish(_ ids: [String], answer: [String: Entry]) {
        for id in ids { inFlight[id] = nil }
        let current = now()
        for (id, entry) in answer where entry.validUntil > current { cache[id] = entry }
        // Keep the cache small: a long session can touch thousands of songs.
        if cache.count > 200 {
            cache = cache.filter { $0.value.validUntil > current }
        }
    }

    /// `task`'s answer, or nil once `limit` has passed. Awaiting a task's
    /// value inside a task group would hold the group open until the task
    /// ends, so the race is a continuation resumed once by whichever side
    /// finishes first.
    private static func value(of task: Task<[String: Entry], Never>, within limit: Duration) async -> [String: Entry]? {
        let gate = ResumeOnce<[String: Entry]?>()
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
            Task { gate.resume(await task.value) }
            Task {
                try? await Task.sleep(for: limit)
                gate.resume(nil)
            }
        }
    }
}

/// A continuation that is resumed at most once, from whichever caller gets
/// there first.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

// MARK: - Wire format

/// `GET /play-links?ids=a,b` →
/// `{ data: { links: { <id>: { audioUrls: {...}, validUntil: ISO } }, refused: [ids] } }`.
/// A refused id (over the hourly song budget) or one the server would not
/// sign is simply missing from `links`; the engine then uses the proxy.
struct PlayLinksResponseDTO: Decodable, Sendable {
    struct LinkDTO: Decodable, Sendable {
        let audioUrls: SongAudioURLsDTO?
        let validUntil: String?
    }

    struct DataDTO: Decodable, Sendable {
        let links: [String: LinkDTO]?
        let refused: [String]?
    }

    let data: DataDTO?

    func entries(now: Date = Date()) -> [String: PlayLinkStore.Entry] {
        var out: [String: PlayLinkStore.Entry] = [:]
        for (id, link) in data?.links ?? [:] {
            guard let dto = link.audioUrls else { continue }
            let urls = SongAudioURLs(
                original: dto.original.flatMap(URL.init(string:)),
                low: dto.low.flatMap(URL.init(string:)),
                standard: dto.standard.flatMap(URL.init(string:)),
                high: dto.high.flatMap(URL.init(string:)),
                lite: dto.lite.flatMap(URL.init(string:))
            )
            guard !urls.isEmpty else { continue }
            let until = link.validUntil.flatMap(Self.parseDate) ?? now.addingTimeInterval(600)
            out[id] = PlayLinkStore.Entry(urls: urls, validUntil: until)
        }
        return out
    }

    /// `Date.toISOString()` always carries milliseconds; plain seconds are
    /// accepted too.
    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}

extension Endpoint {
    /// Play-time links for up to `PlayLinkStore.maxBatch` songs.
    static func playLinks(ids: [String]) -> Endpoint {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+,")
        let encoded = ids.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }.joined(separator: ",")
        return .get("/play-links?ids=\(encoded)")
    }
}

extension PlayLinkStore {
    /// The production fetch: one silent GET (a 429 or 5xx must never raise
    /// the generic toast while music is starting).
    static func remoteFetch(client: HTTPClient) -> Fetch {
        { ids in
            guard !ids.isEmpty else { return [:] }
            let response = try await client.send(.playLinks(ids: ids), silent: true)
            guard (200..<300).contains(response.statusCode) else { return [:] }
            return try JSONDecoder().decode(PlayLinksResponseDTO.self, from: response.data).entries()
        }
    }
}
