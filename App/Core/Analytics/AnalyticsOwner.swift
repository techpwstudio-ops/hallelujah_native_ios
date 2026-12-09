import Foundation

/// The id of the signed-in user, readable synchronously from any thread.
///
/// `AnalyticsTracking.track(_:)` is synchronous and `CurrentUserStore` is an
/// actor, so the queue can't ask the store who is signed in at enqueue time.
/// This box is kept in step by `CurrentUserStore`'s change observer (and seeded
/// from the persisted user at launch, so a play restored at launch is owned).
///
/// nil = nobody signed in: nothing is recorded and nothing is uploaded.
final class AnalyticsOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var userID: String?

    init(initialUserID: String?) {
        userID = Self.normalized(initialUserID)
    }

    var current: String? {
        lock.lock(); defer { lock.unlock() }
        return userID
    }

    func set(_ id: String?) {
        lock.lock(); defer { lock.unlock() }
        userID = Self.normalized(id)
    }

    private static func normalized(_ id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        return id
    }
}
