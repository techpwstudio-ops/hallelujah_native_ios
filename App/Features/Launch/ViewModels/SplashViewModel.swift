import Foundation
import Observation

/// Ports `_FlashScreenState._initAuthAndNavigate()` /
/// `_resolveDestination()` (`lib/views/launch/flash.dart`).
///
/// Dropped from the Dart version, deliberately: `AnalyticsTrackingDataUtils()
/// .init()` / screen-view tracking — no FirebaseAnalytics event pipeline is
/// wired yet (declared as a T15 dependency, wired in T38).
///
/// One simplification the two-destination model used to buy, now closed by
/// T24: Dart's `_resolveDestination` returns `null` when `refreshIfNeeded()`
/// already logged out and navigated away out-of-band, and the caller has to
/// check for that. Here, `Session.logout()` clears the stored tokens
/// synchronously as part of that same failure path (and — since T24 wires
/// `Session.setOnLogout` in `AppComposition` — clears `CurrentUserStore` too),
/// so re-checking `currentAccessToken()`/`currentUserStore.user` after the
/// refresh attempt is sufficient — no separate "someone already navigated"
/// signal is needed.
@Observable
@MainActor
final class SplashViewModel {
    private(set) var destination: LaunchDestination?
    private(set) var availableUpdate: AppStoreVersionInfo?
    /// A sign-out that landed while `destination` was still `nil` — see
    /// `handleSignedOut()`.
    private var signedOutBeforeResolved = false

    /// Deliberately NOT Dart's `_minSplashDuration` (`Duration(seconds: 0)`):
    /// the native splash plays a logo animation (`SplashView`), which needs
    /// roughly one entrance plus one glow breath on screen to read as an
    /// animation rather than a flash. This is the only cost to cold-start time
    /// — the session check runs concurrently with it, not after it. Set back to
    /// `.seconds(0)` to drop the hold (the animation then only plays when the
    /// session check is slow).
    private static let minimumDuration: Duration = .milliseconds(1500)
    /// Matches `_resolveDestination`'s `.timeout(const Duration(seconds: 6))`
    /// around `refreshIfNeeded()` — a slow network can never hold the splash
    /// past this.
    private static let refreshTimeout: Duration = .seconds(6)

    private let session: Session
    private let currentUserStore: CurrentUserStore
    private let authRepository: any AuthRepository
    private let versionChecker: any AppStoreVersionChecking
    private let realtimeConnectionManager: RealtimeConnectionManager
    private let logger = AppLogger(category: .launch)

    init(container: DependencyContainer = .current) {
        session = container.resolve()
        currentUserStore = container.resolve()
        authRepository = container.resolve()
        versionChecker = container.resolve()
        realtimeConnectionManager = container.resolve()
    }

    /// Runs the minimum-duration timer concurrently with destination
    /// resolution, same as Dart's `minDurationTimer` / `_resolveDestination`
    /// pair — the session check never makes the splash slower than the logo
    /// animation already is on its own. The version check is fire-and-forget
    /// and never gates navigation.
    func start() async {
        logger.debug("splash: resolving launch destination")
        Task { self.availableUpdate = await self.versionChecker.checkForUpdate() }

        async let resolved = resolveDestination()
        try? await Task.sleep(for: Self.minimumDuration)
        let resolvedDestination = await resolved
        // The background `/me` check (`resolveDestination()`) can end the
        // session before this point — an expired session whose refresh token
        // was also refused. That must win over the destination resolved from
        // the cached session.
        let signedOut = signedOutBeforeResolved
        signedOutBeforeResolved = false
        let finalDestination: LaunchDestination = signedOut ? .authentication : resolvedDestination
        logger.debug("splash: resolved to \(finalDestination)")
        destination = finalDestination
    }

    private func resolveDestination() async -> LaunchDestination {
        guard await session.currentAccessToken() != nil, let cachedUser = await currentUserStore.user else {
            return .authentication
        }

        if await session.isAccessTokenExpired() {
            await refreshWithTimeout()
            // Re-checks both, not just the token: `refreshIfNeeded()`'s
            // internal `logout()` clears `CurrentUserStore` too (via the
            // `onLogout` hook `AppComposition` wires up), so either going nil
            // means the refresh failed and routed to auth out-of-band.
            guard await session.currentAccessToken() != nil, await currentUserStore.user != nil else {
                return .authentication
            }
        }

        // `unawaited(session.fetchUserDetails(background: true))` — verifies
        // account status and refreshes the cached user/membership without
        // blocking startup; `fetchCurrentUser()` already logs out on a
        // 403/404 the same way, so a deleted/blocked account is still caught.
        Task { try? await self.authRepository.fetchCurrentUser() }

        // T67 — mirrors Dart's cold-start `WebSocketService.instance.init(token)`:
        // a valid cached session reconnects the socket without blocking startup.
        Task { await self.realtimeConnectionManager.connect() }

        return cachedUser.needsAccountSetup ? .accountSetup : .app
    }

    func dismissAvailableUpdate() {
        availableUpdate = nil
    }

    /// `AuthenticationPage._navigateToNextScreen` — the OTP/social flow just
    /// finished and handed back whether the account still owes setup.
    func handleAuthenticationSuccess(requiresAccountSetup: Bool) {
        destination = requiresAccountSetup ? .accountSetup : .app
    }

    /// `AccountSetupPageState._finishLanguages` reaching
    /// `NavigationService.offAll(DashBoardContainer.routeName)`.
    func handleAccountSetupComplete() {
        destination = .app
    }

    /// T26 — `RootView` calls this when `SignOutSignal` fires, forcing the
    /// UI back to the sign-in flow from wherever it currently is. Matches
    /// `session.dart`'s `logout()` reaching
    /// `NavigationService.offAll(AuthenticationPage.routeName)`
    /// unconditionally, regardless of what screen was on top.
    ///
    /// While `destination` is still `nil` this only records the sign-out, and
    /// `start()` applies it once its minimum-duration animation is done — so
    /// the splash isn't cut short. Two cold-launch paths fire the signal that
    /// early: `resolveDestination()`'s own `refreshWithTimeout()` (which also
    /// re-checks the token itself and resolves to `.authentication`), and the
    /// background `/me` check, whose 403 → refresh → retry can finish before the
    /// animation does. Dropping that second one used to strand a signed-out
    /// user on Home.
    func handleSignedOut() {
        guard destination != nil else {
            signedOutBeforeResolved = true
            return
        }
        destination = .authentication
    }

    /// Races the refresh against `refreshTimeout` and returns as soon as
    /// either finishes. This used to be a task group, which cannot return
    /// until every child has finished: `cancelAll()` only asks the refresh to
    /// stop, so a refresh stuck in a non-cancellable await (a logout flush, a
    /// lock) held the splash on its spinner long past the 6 s cap.
    private func refreshWithTimeout() async {
        let session = self.session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ResumeOnce(continuation)
            Task {
                _ = try? await session.refreshIfNeeded()
                gate.resume()
            }
            Task {
                try? await Task.sleep(for: Self.refreshTimeout)
                gate.resume()
            }
        }
    }
}

/// Resumes a continuation exactly once, from whichever racer gets there first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
