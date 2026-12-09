import Foundation

/// Where a Firebase App Check token comes from. Kept as a protocol so
/// `Core/Networking` doesn't import Firebase (`FirebaseAppCheckTokenSource`
/// in `Core/Firebase` is the real one).
protocol AppCheckTokenSource: Sendable {
    func currentToken() async -> String?
}

/// `DioApi._getAppCheckToken` (`lib/services/DioService.dart`): Firebase
/// tokens live about an hour, so one is reused for 45 minutes and then
/// re-fetched. A failed fetch keeps serving the previous token and an empty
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
    /// `_kAppCheckMaxWait`.
    static let maxWait: Duration = .milliseconds(1500)
    /// `_kAppCheckPatientWait` — background uploads the server scores.
    static let patientWait: Duration = .seconds(10)
    /// `_kAppCheckFailureBackoff`.
    static let failureBackoff: TimeInterval = 2 * 60

    private let lock = NSLock()
    private var source: (any AppCheckTokenSource)?
    private var token: String?
    private var cachedAt: Date?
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

    func currentToken(now: Date = Date(), maxWait: Duration = AppCheckTokenCache.maxWait) async -> String? {
        guard let fetch = fetchIfNeeded(now: now) else { return storedToken() }
        if let value = await AsyncDeadline.value(of: fetch, within: maxWait) {
            return value ?? storedToken()
        }
        return storedToken()
    }

    /// `DioApi.logout()` — the next request fetches a fresh token.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        token = nil
        cachedAt = nil
        failedAt = nil
    }

    /// nil when no fetch is wanted: a fresh token is cached, no source is
    /// installed yet, or the last fetch failed within `failureBackoff`.
    /// Otherwise the one shared fetch, started if none is running.
    private func fetchIfNeeded(now: Date) -> Task<String?, Never>? {
        lock.lock()
        defer { lock.unlock() }
        if token != nil, let cachedAt, now < cachedAt.addingTimeInterval(Self.timeToLive) {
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
            failedAt = nil
        } else {
            failedAt = now
        }
        return token
    }

    private func storedToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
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
    }

    /// Sign-out: the next request fetches a fresh App Check token.
    func reset() {
        appCheckCache.reset()
    }

    /// `patientAppCheck`: wait `AppCheckTokenCache.patientWait` for a token
    /// instead of `maxWait` (the analytics upload; see `AppCheckTokenCache`).
    func headers(patientAppCheck: Bool = false) async -> [String: String] {
        let appCheckWait = patientAppCheck ? AppCheckTokenCache.patientWait : AppCheckTokenCache.maxWait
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
