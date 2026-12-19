import Foundation

/// Client-side steps of the subscription funnel that the server never sees on
/// its own: the paywall opened, a plan tapped, the App Store sheet opened, the
/// user backing out of it. Sent to `POST /premium/subscription/events` and
/// shown in the admin panel next to the server's own subscription audit rows
/// (SUBSCRIBE / PAYMENT_FAILED / ...), which stay the source of truth.
///
/// Fire and forget: events are batched for a moment and sent in the
/// background. A failed send is dropped — it must never block a purchase or
/// show the user an error. The store-screen tap is NOT sent from here:
/// `recordManageSubscriptionOpened` already records it server-side.
///
/// One `funnelId` per paywall visit, so the admin can group a visit's steps.
/// A purchase that starts with no paywall open (a background redelivery)
/// gets a funnel of its own.
@MainActor
final class SubscriptionFunnelTracker {
    static let shared = SubscriptionFunnelTracker()

    enum Event: String {
        case paywallViewed = "paywall_viewed"
        case paywallClosed = "paywall_closed"
        case planSelected = "plan_selected"
        case checkoutStarted = "checkout_started"
        case storeSheetOpened = "store_sheet_opened"
        case paymentCancelled = "payment_cancelled"
        case paymentPending = "payment_pending"
        case paymentFailed = "payment_failed"
        case paymentSucceeded = "payment_succeeded"
        case verifyFailed = "verify_failed"
        case restoreStarted = "restore_started"
        case restoreSucceeded = "restore_succeeded"
        case restoreFailed = "restore_failed"
    }

    /// The plan an event is about. Amount is the price shown on the paywall,
    /// in major units (99.0, not 9900).
    struct PlanInfo: Equatable {
        var planId: String?
        var planName: String?
        var productId: String?
        var amount: Double?
        var currency: String?

        init(planId: String? = nil, planName: String? = nil, productId: String? = nil, amount: Double? = nil, currency: String? = nil) {
            self.planId = planId
            self.planName = planName
            self.productId = productId
            self.amount = amount
            self.currency = currency
        }

        init(_ plan: SubscriptionPlan) {
            self.init(planId: plan.id, planName: plan.name, productId: plan.providerPlanId, amount: plan.price, currency: plan.currency)
        }
    }

    private struct Payload: Encodable {
        let event: String
        let clientEventId: String
        let funnelId: String
        let occurredAt: String
        let platform: String
        let appVersion: String?
        let buildNumber: String?
        let provider: String?
        let planId: String?
        let planName: String?
        let productId: String?
        let amount: Double?
        let currency: String?
        let source: String?
        let reason: String?
        let errorCode: String?
        let errorMessage: String?
        let durationMs: Int?
        let orderId: String?
        let transactionId: String?
        let storeEnvironment: String?
    }

    private struct Batch: Encodable {
        let events: [Payload]
    }

    private static let maxBatch = 20
    private static let flushDelay: Duration = .seconds(2)

    private var funnelId: String?
    private var paywallOpenedAt: Date?
    private var source: String?
    private var pending: [Payload] = []
    private var flushTask: Task<Void, Never>?

    /// Injected for tests; the app sends through `SubscriptionRepository`.
    var sender: (@Sendable (Data) async -> Void)?

    private let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    private let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: - Paywall visit

    /// The plans screen appeared. Starts a new funnel.
    func paywallOpened(source: String? = nil) {
        // A visit that never reported its close (appear fired twice).
        if paywallOpenedAt != nil { paywallClosed() }
        funnelId = UUID().uuidString
        paywallOpenedAt = Date()
        self.source = source
        track(.paywallViewed)
    }

    /// The plans screen went away. Sends what is queued right away.
    func paywallClosed() {
        guard funnelId != nil else { return }
        let durationMs = paywallOpenedAt.map { Int(Date().timeIntervalSince($0) * 1000) }
        track(.paywallClosed, durationMs: durationMs)
        funnelId = nil
        paywallOpenedAt = nil
        source = nil
        flushNow()
    }

    // MARK: - Events

    func track(
        _ event: Event,
        plan: PlanInfo? = nil,
        provider: String? = "APPLE",
        reason: String? = nil,
        error: (any Error)? = nil,
        durationMs: Int? = nil,
        orderId: String? = nil,
        transactionId: String? = nil,
        storeEnvironment: String? = nil
    ) {
        let funnel = funnelId ?? {
            let id = UUID().uuidString
            funnelId = id
            return id
        }()
        pending.append(Payload(
            event: event.rawValue,
            clientEventId: UUID().uuidString,
            funnelId: funnel,
            occurredAt: isoFormatter.string(from: Date()),
            platform: "ios",
            appVersion: appVersion,
            buildNumber: buildNumber,
            provider: provider,
            planId: plan?.planId,
            planName: plan?.planName,
            productId: plan?.productId,
            amount: plan?.amount,
            currency: plan?.currency,
            source: source,
            reason: reason,
            errorCode: error.map(Self.errorCode(for:)),
            errorMessage: error.map { String(Self.errorMessage(for: $0).prefix(300)) },
            durationMs: durationMs,
            orderId: orderId,
            transactionId: transactionId,
            storeEnvironment: storeEnvironment
        ))
        if pending.count >= Self.maxBatch {
            flushNow()
        } else {
            scheduleFlush()
        }
    }

    // MARK: - Sending

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.flushDelay)
            self?.flushNow()
        }
    }

    /// Sends everything queued, in the background. Never throws.
    func flushNow() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        let events = pending
        pending.removeAll()
        let send = sender ?? Self.repositorySender()
        guard let send else { return }
        var batches: [[Payload]] = []
        var index = 0
        while index < events.count {
            batches.append(Array(events[index..<min(index + Self.maxBatch, events.count)]))
            index += Self.maxBatch
        }
        let bodies = batches.compactMap { try? JSONEncoder().encode(Batch(events: $0)) }
        Task.detached(priority: .utility) {
            for body in bodies { await send(body) }
        }
    }

    private static func repositorySender() -> (@Sendable (Data) async -> Void)? {
        guard let repository = DependencyContainer.current.resolveIfRegistered((any SubscriptionRepository).self) else { return nil }
        return { body in await repository.sendSubscriptionEvents(body: body) }
    }

    private static func errorMessage(for error: any Error) -> String {
        switch error {
        case let error as StoreKitPurchaseManager.PurchaseError: error.displayMessage
        case let error as SubscriptionError: error.message
        default: String(describing: error)
        }
    }

    private static func errorCode(for error: any Error) -> String {
        switch error {
        case let error as StoreKitPurchaseManager.PurchaseError:
            switch error {
            case .iapUnavailable: "iap_unavailable"
            case .productUnavailable: "product_unavailable"
            case .failedVerification: "failed_verification"
            }
        case let error as SubscriptionError:
            "http_\(error.statusCode)"
        default:
            String(describing: type(of: error))
        }
    }
}
