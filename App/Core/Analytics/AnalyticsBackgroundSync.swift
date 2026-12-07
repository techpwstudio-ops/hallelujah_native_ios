import UIKit

/// Uploads pending plays when the app goes to the background, inside a short
/// `beginBackgroundTask` window so iOS doesn't suspend the app mid-request.
///
/// The engine rate-limits this path (one attempt per 10 minutes, failure
/// backoff still applies), so backgrounding the app repeatedly does not cost
/// a radio wake-up each time. Nothing here schedules work while the app is
/// not running: plays recorded then stay queued until the next launch.
@MainActor
final class AnalyticsBackgroundSync {
    private let analytics: AnalyticsService
    private var observer: NSObjectProtocol?
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    init(analytics: AnalyticsService) {
        self.analytics = analytics
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { @Sendable [weak self] _ in
            Task { @MainActor in self?.didEnterBackground() }
        }
    }

    private func didEnterBackground() {
        guard taskID == .invalid else { return }
        taskID = UIApplication.shared.beginBackgroundTask(withName: "analytics-sync") { [weak self] in
            Task { @MainActor in self?.endTask() }
        }
        Task { [weak self, analytics] in
            await analytics.syncForBackground()
            self?.endTask()
        }
    }

    private func endTask() {
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
        taskID = .invalid
    }
}
