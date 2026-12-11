import Foundation

/// Where a Firebase App Check token comes from. Kept as a protocol so
/// `Core/Networking` doesn't import Firebase (`FirebaseAppCheckTokenSource`
/// in `Core/Firebase` is the real one).
protocol AppCheckTokenSource: Sendable {
    func currentToken() async -> String?
}

/// `DioApi._getAppCheckToken` (`lib/services/DioService.dart`): a token is
/// reused until 5 minutes before its own `exp` (at most 45 minutes) and then
/// re-fetched; an expired one is never sent. A failed fetch keeps serving the previous token and an empty
/// string is sent when there has never been one.
///
/// The fetch is never allowed to hold a request up for long. It used to be
/// awaited with no limit before EVERY request, and a failure cached nothing,
/// so on a weak network each request paid for the Firebase round trip again.
/// The server only observes this header (`monitor` mode) and treats a missing
/// token as undecided, so sending without one loses nothing. Now: one shared
/// fetch at a time, at most `maxWait` of waiting for it (a late fetch still
/// fills the cache for the next request), and no new attempt for
/// `failureBackoff` after a failure. The analytics upload waits `patientWait`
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
    /// `_kAppCheckFailureBackoff`.
    static let failureBackoff: TimeInterval = 2 * 60

    private let lock = NSLock()
    private var source: (any AppCheckTokenSource)?
    private var token: String?
    private var cachedAt: Date?
    /// The token's own `exp` less 30 s, when it can be read. Past it the
    /// token is never sent: the server reads an expired token as a definite
    /// failure, a missing one only as undecided.
    private var expiresAt: Date?
    private var failedAt: Date?
    private var inFlight: Task<String?, Never>?

    init(source: (any AppCheckTokenSource)? = nil) {
        self.source = source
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

    /// When to fetch again: 5 minutes before expiry, never later than
    /// `timeToLive` after it was fetched.
    static func refreshAt(cachedAt: Date, expiresAt: Date?) -> Date {
        let byTTL = cachedAt.addingTimeInterval(timeToLive)
        guard let expiresAt else { return byTTL }
        return min(byTTL, expiresAt.addingTimeInterval(-5 * 60))
    }

    /// `DioApi.logout()` — the next request fetches a fresh token.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        token = nil
        cachedAt = nil
        expiresAt = nil
        failedAt = nil
    }

    /// nil when no fetch is wanted: a fresh token is cached, no source is
    /// installed yet, or the last fetch failed within `failureBackoff`.
    /// Otherwise the one shared fetch, started if none is running.
    private func fetchIfNeeded(now: Date) -> Task<String?, Never>? {
        lock.lock()
        defer { lock.unlock() }
        if token != nil, let cachedAt, now < Self.refreshAt(cachedAt: cachedAt, expiresAt: expiresAt) {
            return nil
        }
        guard let source else { return nil }
        if let failedAt, now.timeIntervalSince(failedAt) < Self.failureBackoff {
            return nil
        }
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
        defer { lock.unlock() }
        inFlight = nil
        if let fetched, !fetched.isEmpty {
            token = fetched
            cachedAt = now
            expiresAt = Self.expiry(of: fetched)
            failedAt = nil
        } else {
            failedAt = now
        }
        return usableToken(now: now)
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
