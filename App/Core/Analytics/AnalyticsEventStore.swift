import Foundation
import GRDB

final class AnalyticsEventStore: Sendable {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func enqueue(_ event: any AnalyticsEvent, ownerID: String) throws {
        let payload = try JSONEncoder().encode(event)
        var record = QueuedAnalyticsEvent(
            id: nil,
            eventName: event.eventName,
            payload: payload,
            enqueuedAt: Date(),
            ownerID: ownerID
        )
        try database.queue.write { db in
            try record.insert(db)
        }
    }

    /// Oldest rows owned by `ownerID` only.
    func oldestBatch(limit: Int, ownerID: String) throws -> [QueuedAnalyticsEvent] {
        try database.queue.read { db in
            try QueuedAnalyticsEvent
                .filter(Column("ownerID") == ownerID)
                .order(Column("enqueuedAt"))
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// Rows queued before ownership was recorded are adopted by the user
    /// signed in now — what happened to them before, once. Rows owned by
    /// another account and older than `foreignCutoff` are dropped: they can
    /// never be sent under this token, and their owner has not been back.
    func reconcileOwnership(currentOwnerID: String, foreignCutoff: Date) throws {
        try database.queue.write { db in
            try db.execute(
                sql: "UPDATE queued_analytics_events SET ownerID = ? WHERE ownerID IS NULL",
                arguments: [currentOwnerID]
            )
            try db.execute(
                sql: "DELETE FROM queued_analytics_events WHERE ownerID != ? AND enqueuedAt < ?",
                arguments: [currentOwnerID, foreignCutoff]
            )
        }
    }

    func delete(ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        try database.queue.write { db in
            _ = try QueuedAnalyticsEvent.deleteAll(db, keys: ids)
        }
    }
}
