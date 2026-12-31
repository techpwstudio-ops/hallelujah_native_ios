import Foundation
import Testing
@testable import Hallelujah

private final class CountingAppCheckSource: AppCheckTokenSource, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [String?]
    private(set) var fetches = 0

    init(_ tokens: [String?]) { queue = tokens }

    func currentToken() async -> String? { next() }

    /// Synchronous so the lock isn't taken from an async context.
    private func next() -> String? {
        lock.lock()
        defer { lock.unlock() }
        fetches += 1
        return queue.isEmpty ? nil : queue.removeFirst()
    }
}

/// A Firebase that takes `delay` to answer, counting how often it is asked.
private final class SlowAppCheckSource: AppCheckTokenSource, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let delay: Duration
    private let token: String?

    init(delay: Duration, token: String?) {
        self.delay = delay
        self.token = token
    }

    var fetches: Int { lock.lock(); defer { lock.unlock() }; return count }

    func currentToken() async -> String? {
        bump()
        try? await Task.sleep(for: delay)
        return token
    }

    private func bump() { lock.lock(); count += 1; lock.unlock() }
}

private final class InMemoryDeviceIDPersistence: DeviceIDPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    init(_ stored: String? = nil) { self.stored = stored }
    func load() -> String? { lock.lock(); defer { lock.unlock() }; return stored }
    func save(_ deviceID: String?) { lock.lock(); defer { lock.unlock() }; stored = deviceID }
}

struct RequestHeaderProviderTests {
    private let info = DeviceHeaderInfo(model: "iPhone15,2", appVersion: "2.4.0", buildNumber: "87", os: "ios")

    @Test func sendsEverythingBuildHeadersSends() async {
        let cache = AppCheckTokenCache(source: CountingAppCheckSource(["tok"]))
        _ = await cache.currentToken(maxWait: .seconds(1)) // a token is already cached
        let provider = RequestHeaderProvider(
            deviceIdentity: DeviceIdentityStore(persistence: InMemoryDeviceIDPersistence("dev-1")),
            appCheckCache: cache,
            deviceInfo: info
        )
        let headers = await provider.headers()
        #expect(headers["app-check-token"] == "tok")
        #expect(headers["device-id"] == "dev-1")
        #expect(headers["device-model"] == "iPhone15,2")
        #expect(headers["os"] == "ios")
        #expect(headers["app-version"] == "2.4.0")
        #expect(headers["build-number"] == "87")
    }

    @Test func missingDeviceIDAndAppCheckAreEmptyStrings() async {
        let provider = RequestHeaderProvider(
            deviceIdentity: DeviceIdentityStore(persistence: InMemoryDeviceIDPersistence()),
            appCheckCache: AppCheckTokenCache(),
            deviceInfo: info
        )
        let headers = await provider.headers()
        #expect(headers["app-check-token"] == "")
        #expect(headers["device-id"] == "")
    }

    @Test func appCheckTokenIsReusedForFortyFiveMinutes() async {
        let source = CountingAppCheckSource(["first", "second"])
        let cache = AppCheckTokenCache(source: source)
        let start = Date(timeIntervalSince1970: 1_000_000)

        #expect(await cache.currentToken(now: start) == "first")
        #expect(await cache.currentToken(now: start.addingTimeInterval(44 * 60)) == "first")
        #expect(source.fetches == 1)
        #expect(await cache.currentToken(now: start.addingTimeInterval(45 * 60 + 1)) == "second")
        #expect(source.fetches == 2)
    }

    @Test func failedRefreshKeepsServingThePreviousToken() async {
        let source = CountingAppCheckSource(["first", nil])
        let cache = AppCheckTokenCache(source: source)
        let start = Date(timeIntervalSince1970: 1_000_000)

        #expect(await cache.currentToken(now: start) == "first")
        #expect(await cache.currentToken(now: start.addingTimeInterval(3_600)) == "first")
    }

    @Test func aSlowFetchNeverHoldsTheRequestPastMaxWait() async {
        let source = SlowAppCheckSource(delay: .seconds(2), token: "late")
        let cache = AppCheckTokenCache(source: source)

        let clock = ContinuousClock()
        let started = clock.now
        let token = await cache.currentToken(maxWait: .milliseconds(100))
        #expect(token == nil) // sent without one rather than waiting
        #expect(clock.now - started < .seconds(1))

        // The late fetch still lands in the cache for the requests after it.
        try? await Task.sleep(for: .milliseconds(2300))
        #expect(await cache.currentToken(maxWait: .milliseconds(100)) == "late")
        #expect(source.fetches == 1)
    }

    @Test func anOrdinaryRequestNeverWaitsForAppCheck() async {
        let source = SlowAppCheckSource(delay: .seconds(2), token: "late")
        let cache = AppCheckTokenCache(source: source)
        let provider = RequestHeaderProvider(
            deviceIdentity: DeviceIdentityStore(persistence: InMemoryDeviceIDPersistence("dev-1")),
            appCheckCache: cache,
            deviceInfo: info
        )
        let clock = ContinuousClock()
        let start = clock.now
        let headers = await provider.headers()
        #expect(clock.now - start < .milliseconds(500))
        #expect(headers["app-check-token"] == "")
        // The fetch it started carries on and serves a later request.
        #expect(await cache.currentToken(maxWait: .seconds(3)) == "late")
    }

    @Test func concurrentRequestsShareOneFetch() async {
        let source = SlowAppCheckSource(delay: .milliseconds(200), token: "tok")
        let cache = AppCheckTokenCache(source: source)
        async let a = cache.currentToken(maxWait: .seconds(2))
        async let b = cache.currentToken(maxWait: .seconds(2))
        async let c = cache.currentToken(maxWait: .seconds(2))
        let tokens = await [a, b, c]
        #expect(tokens == ["tok", "tok", "tok"])
        #expect(source.fetches == 1)
    }

    @Test func aFailedFetchBacksOffThirtySecondsThenDoubles() async {
        let source = CountingAppCheckSource([nil, nil, "tok"])
        let cache = AppCheckTokenCache(source: source, jitter: { 1 })
        let start = Date(timeIntervalSince1970: 1_000_000)

        #expect(await cache.currentToken(now: start) == nil)
        #expect(await cache.currentToken(now: start.addingTimeInterval(20)) == nil)
        #expect(source.fetches == 1) // no second attempt inside the back-off
        #expect(await cache.currentToken(now: start.addingTimeInterval(31)) == nil)
        #expect(source.fetches == 2)
        // Second failure: 60 s from then.
        #expect(await cache.currentToken(now: start.addingTimeInterval(80)) == nil)
        #expect(source.fetches == 2)
        #expect(await cache.currentToken(now: start.addingTimeInterval(92)) == "tok")
        #expect(source.fetches == 3)
    }

    @Test func backoffDoublesUpToFifteenMinutes() {
        #expect(AppCheckTokenCache.backoff(afterFailures: 1) == 30)
        #expect(AppCheckTokenCache.backoff(afterFailures: 2) == 60)
        #expect(AppCheckTokenCache.backoff(afterFailures: 3) == 120)
        #expect(AppCheckTokenCache.backoff(afterFailures: 20) == 15 * 60)
    }

    @Test func offlineNothingIsTriedAndTheHeldTokenIsStillSent() async {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let token = Self.jwt(exp: start.addingTimeInterval(60 * 60))
        let source = CountingAppCheckSource([token, "next"])
        let cache = AppCheckTokenCache(source: source)
        #expect(await cache.currentToken(now: start) == token)

        cache.setOnlineCheck { false }
        // Due for renewal, but offline: no fetch, and the still-valid token goes out.
        #expect(await cache.currentToken(now: start.addingTimeInterval(57 * 60), maxWait: .seconds(1)) == token)
        #expect(source.fetches == 1)
        // Past its own expiry: nothing, never the dead token.
        #expect(await cache.currentToken(now: start.addingTimeInterval(60 * 60)) == nil)
    }

    @Test func backOnlineDropsTheBackOffAndFetchesAtOnce() async {
        let source = CountingAppCheckSource([nil, "tok"])
        let cache = AppCheckTokenCache(source: source, jitter: { 1 })
        let start = Date(timeIntervalSince1970: 1_000_000)
        #expect(await cache.currentToken(now: start) == nil) // fails, backs off 30 s
        cache.networkChanged(online: true, now: start.addingTimeInterval(5))
        #expect(await cache.currentToken(now: start.addingTimeInterval(6), maxWait: .seconds(1)) == "tok")
        #expect(source.fetches == 2)
    }

    private static func jwt(exp: Date) -> String {
        func part(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object)
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(part(["alg": "RS256"])).\(part(["exp": Int(exp.timeIntervalSince1970)])).sig"
    }

    @Test func expiryComesFromTheTokenLessThirtySeconds() {
        let exp = Date(timeIntervalSince1970: 2_000_000)
        #expect(AppCheckTokenCache.expiry(of: Self.jwt(exp: exp)) == exp.addingTimeInterval(-30))
        #expect(AppCheckTokenCache.expiry(of: "tok") == nil)
    }

    @Test func aShortLivedTokenIsRefreshedFiveMinutesEarly() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let refresh = AppCheckTokenCache.refreshAt(cachedAt: start, expiresAt: start.addingTimeInterval(30 * 60))
        #expect(refresh == start.addingTimeInterval(25 * 60))
        // A longer console lifetime means fewer fetches: renewed 5 min before ITS expiry.
        let long = AppCheckTokenCache.refreshAt(cachedAt: start, expiresAt: start.addingTimeInterval(12 * 3_600))
        #expect(long == start.addingTimeInterval(12 * 3_600 - 5 * 60))
        // No readable expiry: 45 minutes.
        #expect(AppCheckTokenCache.refreshAt(cachedAt: start, expiresAt: nil) == start.addingTimeInterval(45 * 60))
    }

    @Test func anExpiredTokenIsNeverSent() async {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let token = Self.jwt(exp: start.addingTimeInterval(10 * 60))
        let source = CountingAppCheckSource([token, nil])
        let cache = AppCheckTokenCache(source: source)
        #expect(await cache.currentToken(now: start) == token)
        // Past its expiry, and the refetch fails: nothing rather than the dead token.
        #expect(await cache.currentToken(now: start.addingTimeInterval(11 * 60)) == nil)
    }

    @Test func resetForcesAFreshFetch() async {
        let source = CountingAppCheckSource(["a", "b"])
        let cache = AppCheckTokenCache(source: source)
        #expect(await cache.currentToken() == "a")
        cache.reset()
        #expect(await cache.currentToken() == "b")
    }
}

struct DeviceIdentityStoreTests {
    @Test func nilOrEmptyDoesNotOverwriteTheStoredID() {
        let store = DeviceIdentityStore(persistence: InMemoryDeviceIDPersistence("dev-1"))
        store.update(nil)
        store.update("")
        #expect(store.deviceID == "dev-1")
    }

    @Test func newIDIsPersisted() {
        let persistence = InMemoryDeviceIDPersistence()
        let store = DeviceIdentityStore(persistence: persistence)
        #expect(store.deviceID == nil)
        store.update("dev-2")
        #expect(store.deviceID == "dev-2")
        #expect(persistence.load() == "dev-2")
    }
}
