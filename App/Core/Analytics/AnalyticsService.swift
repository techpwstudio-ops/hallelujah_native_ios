import Foundation

final class AnalyticsService: AnalyticsTracking {
    private let store: AnalyticsEventStore
    private let engine: AnalyticsSyncEngine
    private let owner: AnalyticsOwner
    private let logger = AppLogger(category: .analytics)

    init(store: AnalyticsEventStore, engine: AnalyticsSyncEngine, owner: AnalyticsOwner) {
        self.store = store
        self.engine = engine
        self.owner = owner
    }

    func track(_ event: any AnalyticsEvent) {
        // Plays are recorded only for a signed-in user, and belong to them.
        // With nobody signed in there is no one to credit and nothing may be
        // sent, so the event is not stored at all.
        guard let ownerID = owner.current else { return }
        do {
            try store.enqueue(event, ownerID: ownerID)
        } catch {
            logger.warning("failed to enqueue \(event.eventName): \(error)")
            return
        }
        Task { await engine.syncIfNeeded() }
    }

    func flush() async {
        await engine.flush()
    }

    func syncIfNeeded() async {
        await engine.syncIfNeeded()
    }

    /// App went to the background: upload what's pending now (bounded inside
    /// the engine), so plays reach the server even if iOS later suspends or
    /// kills the app and the user doesn't reopen it for days.
    func syncForBackground() async {
        await engine.syncIfNeeded(bypassBatchWindow: true)
    }
}
