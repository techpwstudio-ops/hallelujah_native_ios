import Foundation
import Network
import UIKit

/// Connects the App Check token owner (`AppCheckTokenCache`) to the two things
/// it must react to and can't see from `Core/Networking`:
///
/// - **The network.** `NWPathMonitor`: while there is no usable path no fetch
///   is attempted; when one returns, a due or missing token is fetched at once
///   and the failure back-off is dropped (a failure while offline says nothing
///   about now). A transient blip during a Wi-Fi/cellular handoff only delays
///   a renewal, so the path status is trusted as it is, without a probe.
/// - **The app's lifecycle.** A suspended app runs no timers, so background
///   renewal runs while the app is active and stops when it leaves; on
///   becoming active again the token is checked and renewed if due.
///
/// Mirrors the network and lifecycle half of `AppCheckTokenManager` in the
/// Flutter app. Started once from `FirebaseBootstrap`.
final class AppCheckTokenLifecycle: @unchecked Sendable {
    static let shared = AppCheckTokenLifecycle()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "today.hallelujah.appcheck-network")
    private var monitor: NWPathMonitor?
    private var online = true
    private var observers: [NSObjectProtocol] = []

    func start(cache: AppCheckTokenCache) {
        lock.lock()
        guard monitor == nil else { lock.unlock(); return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        lock.unlock()

        cache.setOnlineCheck { [weak self] in self?.isOnline ?? true }

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let nowOnline = path.status == .satisfied
            self.lock.lock()
            let changed = nowOnline != self.online
            self.online = nowOnline
            self.lock.unlock()
            if changed { cache.networkChanged(online: nowOnline) }
        }
        monitor.start(queue: queue)

        let center = NotificationCenter.default
        let active = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in
            cache.startBackgroundRenewal()
        }
        let background = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in
            cache.stopBackgroundRenewal()
        }
        lock.lock()
        observers = [active, background]
        lock.unlock()
    }

    private var isOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }
}
