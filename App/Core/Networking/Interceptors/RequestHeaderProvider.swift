import Foundation

/// Where a Firebase App Check token comes from. Kept as a protocol so
/// `Core/Networking` doesn't import Firebase (`FirebaseAppCheckTokenSource`
/// in `Core/Firebase` is the real one).
protocol AppCheckTokenSource: Sendable {
    func currentToken() async -> String?
}

/// The one owner of the App Check token, like `AppCheckTokenManager` in the
/// Flutter app. Requests only READ it; nothing a screen does waits on Firebase.
///
/// - **Renewed early, in the background.** Once `startBackgroundRenewal()` is
///   called (`AppCheckTokenLifecycle`, at launch), a timer renews the token 5
///   minutes before its own `exp` (or `timeToLive` after it was fetched when
///   the expiry can't be read). A longer lifetime set in the Firebase console
///   therefore means fewer fetches, with no code change.
/// - **Offline: nothing is tried.** While the network is down no fetch is
///   attempted; the token held is still sent until it actually expires. When
///   the network returns, a due or missing token is fetched at once.
/// - **Failures back off** 30 s, 1, 2, 4 ... minutes, capped at 15, with
///   ±20 % jitter so phones coming back online don't all ask at once.
/// - **Suspended apps run no timers**, so the timer stops in the background
///   and the token is checked again on becoming active.
/// - An expired token is never sent; an empty string is sent when there is
///   no valid one.
///
/// The fetch is never allowed to hold a request up for long. It used to be
/// awaited with no limit before EVERY request, and a failure cached nothing,
/// so on a weak network each request paid for the Firebase round trip again.
/// The server only observes this header (`monitor` mode) and treats a missing
/// token as undecided, so sending without one loses nothing. Now: one shared
/// fetch at a time, at most `maxWait` of waiting for it (a late fetch still
/// fills the cache for the next request), and no new attempt while a
/// failure is backing off. The analytics upload waits `patientWait`
/// instead, because a play sent without a token is scored against it.
final class AppCheckTokenCache: @unchecked Sendable {
    /// `_kAppCheckTtl`.
    static let timeToLive: TimeInterval = 45 * 60
    /// `_kAppCheckMaxWait`: the default for a direct caller of `currentToken`.
    static let maxWait: Duration = .milliseconds(1500)
    /// `_kAppCheckUserWait`: what an ordinary request waits — nothing. The
    /// server only observes the header (`monitor`) and calls a missing token
    /// undecided, so a screen must never wait on Firebase. A token fetched
    /// at launch (`warmUp`) or by an earlier request is sent when there is
    /// one; the fetch a request starts lands in the cache for the next one.
    /// Revisit before App Check `enforce` mode: then a tokenless request is
    /// refused, and a short wait would beat a refusal.
    static let userFacingWait: Duration = .zero
    /// `_kAppCheckPatientWait` — background uploads the server scores.
    static let patientWait: Duration = .seconds(10)
    /// The first wait after a failed fetch; it doubles per failure in a row.
    static let firstBackoff: TimeInterval = 30
    /// The longest wait between failed fetches.
    static let maxBackoff: TimeInterval = 15 * 60
    /// How long before expiry a token is renewed.
    static let renewBefore: TimeInterval = 5 * 60

    private let lock = NSLock()
    private var source: (any AppCheckTokenSource)?
    private var token: String?
    private var cachedAt: Date?
    /// The token's own `exp` less 30 s, when it can be read. Past it the
    /// token is never sent: the server reads an expired token as a definite
    /// failure, a missing one only as undecided.
    private var expiresAt: Date?
    private var failures = 0
    private var retryAt: Date?
    private var inFlight: Task<String?, Never>?
    private var isOnline: @Sendable () -> Bool = { true }
    private var renewalEnabled = false
    private var renewalTask: Task<Void, Never>?
    private let jitter: @Sendable () -> Double

    /// `jitter`: a factor in 0.8...1.2 applied to each back-off (fixed in tests).
    init(source: (any AppCheckTokenSource)? = nil, jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.8...1.2) }) {
        self.source = source
        self.jitter = jitter
    }

    /// Where the "is the device online" answer comes from (`AppCheckTokenLifecycle`).
    func setOnlineCheck(_ check: @escaping @Sendable () -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        isOnline = check
    }

    /// The network came back (or went away). Back online, a failure from
    /// while it was down says nothing about now, so the back-off is dropped
    /// and a due or missing token is fetched at once.
    func networkChanged(online: Bool, now: Date = Date()) {
        lock.lock()
        if online {
            failures = 0
            retryAt = nil
        } else {
            renewalTask?.cancel()
            renewalTask = nil
        }
        lock.unlock()
        if online {
            warmUp(now: now)
            scheduleRenewal()
        }
    }

    /// Keeps the token renewed with a timer from now on (the app is active).
    func startBackgroundRenewal(now: Date = Date()) {
        lock.lock()
        renewalEnabled = true
        lock.unlock()
        warmUp(now: now)
        scheduleRenewal()
    }

    /// The app went to the background: its timers won't run anyway.
    func stopBackgroundRenewal() {
        lock.lock()
        defer { lock.unlock() }
        renewalEnabled = false
        renewalTask?.cancel()
        renewalTask = nil
    }

    /// The wait after the `failures`th failure in a row, before jitter.
    static func backoff(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(maxBackoff, firstBackoff * pow(2, Double(min(failures - 1, 10))))
    }

    func install(_ source: any AppCheckTokenSource) {
        lock.lock()
        defer { lock.unlock() }
        self.source = source
    }

    /// Starts the first fetch at launch, so the first screens' requests
    /// usually already have a token without waiting for one.
    func warmUp(now: Date = Date()) {
        _ = fetchIfNeeded(now: now)
    }

    func currentToken(now: Date = Date(), maxWait: Duration = AppCheckTokenCache.maxWait) async -> String? {
        guard let fetch = fetchIfNeeded(now: now) else { return storedToken(now: now) }
        // No wait at all: the fetch just started runs on for the next request.
        if maxWait <= .zero { return storedToken(now: now) }
        if let value = await AsyncDeadline.value(of: fetch, within: maxWait) {
            return value ?? storedToken(now: now)
        }
        return storedToken(now: now)
    }

    /// When a token expires, from its `exp` claim, less 30 s. nil when the
    /// token can't be read (then the fixed `timeToLive` applies). The console
    /// lets the token lifetime be anything from 30 minutes to 7 days, so a
    /// fixed TTL alone can send expired tokens.
    static func expiry(of token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = payload["exp"] as? NSNumber
        else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue - 30)
    }

    /// When to fetch again: `renewBefore` the token's own expiry, or
    /// `timeToLive` after it was fetched when the expiry can't be read.
    static func refreshAt(cachedAt: Date, expiresAt: Date?) -> Date {
        guard let expiresAt else { return cachedAt.addingTimeInterval(timeToLive) }
        // A token that arrived nearly expired: renew at once, not in the past.
        return max(cachedAt, expiresAt.addingTimeInterval(-renewBefore))
    }

    /// `DioApi.logout()` — the next request fetches a fresh token.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        token = nil
        cachedAt = nil
        expiresAt = nil
        failures = 0
        retryAt = nil
    }

    /// nil when no fetch is wanted: a fresh token is cached, no source is
    /// installed yet, the device is offline, or a failed fetch is still
    /// backing off.
    /// Otherwise the one shared fetch, started if none is running.
    private func fetchIfNeeded(now: Date) -> Task<String?, Never>? {
        lock.lock()
        defer { lock.unlock() }
        if token != nil, let cachedAt, now < Self.refreshAt(cachedAt: cachedAt, expiresAt: expiresAt) {
            return nil
        }
        guard let source else { return nil }
        if let retryAt, now < retryAt { return nil }
        guard isOnline() else { return nil }
        if let inFlight { return inFlight }
        let task = Task { [self] () -> String? in
            let fetched = await source.currentToken()
            return self.finishFetch(fetched, at: now)
        }
        inFlight = task
        return task
    }

    private func finishFetch(_ fetched: String?, at now: Date) -> String? {
        lock.lock()
        inFlight = nil
        if let fetched, !fetched.isEmpty {
            token = fetched
            cachedAt = now
            expiresAt = Self.expiry(of: fetched)
            failures = 0
            retryAt = nil
        } else {
            failures += 1
            retryAt = now.addingTimeInterval(Self.backoff(afterFailures: failures) * jitter())
        }
        let value = usableToken(now: now)
        lock.unlock()
        scheduleRenewal()
        return value
    }

    /// Sleeps until the next renewal (or retry) is due, then renews. Only
    /// while `startBackgroundRenewal` is in force.
    private func scheduleRenewal() {
        lock.lock()
        defer { lock.unlock() }
        // Offline: the network coming back reschedules. A fetch running:
        // its end reschedules. Neither may spin a timer.
        guard renewalEnabled, source != nil, inFlight == nil, isOnline() else { return }
        let now = Date()
        var due = now
        if token != nil, let cachedAt {
            due = Self.refreshAt(cachedAt: cachedAt, expiresAt: expiresAt)
        }
        if let retryAt, retryAt > due { due = retryAt }
        let delay = max(due.timeIntervalSince(now), 1)
        renewalTask?.cancel()
        renewalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.warmUp()
            self.scheduleRenewal()
        }
    }

    private func storedToken(now: Date) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return usableToken(now: now)
    }

    /// Call with `lock` held.
    private func usableToken(now: Date) -> String? {
        if let expiresAt, now >= expiresAt { return nil }
        return token
    }
}

/// Waiting for async work without being held hostage by it.
enum AsyncDeadline {
    /// `task`'s value, or nil if it takes longer than `limit`. `task` is never
    /// cancelled: it carries on, and whatever it stores is there next time.
    static func value<T: Sendable>(of task: Task<T, Never>, within limit: Duration) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = ResumeOnce(continuation)
            Task { once.resume(await task.value) }
            Task {
                try? await Task.sleep(for: limit)
                once.resume(nil)
            }
        }
    }

    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?

        init(_ continuation: CheckedContinuation<T?, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: T?) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
}

/// The device/app facts `buildHeaders` reads from
/// `AnalyticsTrackingDataUtils.getTrackData()`.
struct DeviceHeaderInfo: Sendable, Equatable {
    var model: String
    var appVersion: String
    var buildNumber: String
    var os: String

    /// `device_model` is `utsname.machine` (e.g. `iPhone15,2`), same as the
    /// analytics payload; `app_version`/`build_number` are
    /// `CFBundleShortVersionString`/`CFBundleVersion` (`package_info_plus`).
    static let current: DeviceHeaderInfo = {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) { pointer -> String in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let info = Bundle.main.infoDictionary ?? [:]
        return DeviceHeaderInfo(
            model: machine,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "",
            buildNumber: info["CFBundleVersion"] as? String ?? "",
            // Hardcoded literal, not a per-platform switch — this target
            // only ships iOS (see `HTTPClient`'s history for why the
            // backend needs it: `req.headers["os"]` picks the store).
            os: "ios"
        )
    }()
}

/// `DioApi.buildHeaders` (`lib/services/DioService.dart`): the per-request
/// headers every call carries on top of `Authorization`/`secure` —
/// `app-check-token`, `device-id`, `device-model`, `os`, `app-version`,
/// `build-number`.
///
/// A shared instance (`RequestHeaderProvider.shared`) because every
/// `HTTPClient` — there are many, built all over `AppComposition` — needs the
/// same App Check cache and device id without each call site threading them
/// through. `FirebaseBootstrap.configure()` installs the App Check source once
/// Firebase exists.
final class RequestHeaderProvider: Sendable {
    static let shared = RequestHeaderProvider()

    private let deviceIdentity: DeviceIdentityStore
    private let appCheckCache: AppCheckTokenCache
    private let deviceInfo: DeviceHeaderInfo

    init(
        deviceIdentity: DeviceIdentityStore = .shared,
        appCheckCache: AppCheckTokenCache = AppCheckTokenCache(),
        deviceInfo: DeviceHeaderInfo = .current
    ) {
        self.deviceIdentity = deviceIdentity
        self.appCheckCache = appCheckCache
        self.deviceInfo = deviceInfo
    }

    /// The App Check token owner, for `AppCheckTokenLifecycle`.
    var appCheckTokens: AppCheckTokenCache { appCheckCache }

    func installAppCheckSource(_ source: any AppCheckTokenSource) {
        appCheckCache.install(source)
        appCheckCache.warmUp()
    }

    /// Sign-out: the next request fetches a fresh App Check token.
    func reset() {
        appCheckCache.reset()
    }

    /// `patientAppCheck`: wait `AppCheckTokenCache.patientWait` for a token
    /// instead of none at all (the analytics upload; see `AppCheckTokenCache`).
    func headers(patientAppCheck: Bool = false) async -> [String: String] {
        let appCheckWait = patientAppCheck ? AppCheckTokenCache.patientWait : AppCheckTokenCache.userFacingWait
        return [
            "app-check-token": await appCheckCache.currentToken(maxWait: appCheckWait) ?? "",
            "device-id": deviceIdentity.deviceID ?? "",
            "device-model": deviceInfo.model,
            "os": deviceInfo.os,
            "app-version": deviceInfo.appVersion,
            "build-number": deviceInfo.buildNumber,
        ]
    }
}
