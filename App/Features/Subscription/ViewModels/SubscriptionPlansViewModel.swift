import Foundation
import Observation

/// Ports `_SubscriptionPlansPageState` (`lib/views/subscription/plans_screen.dart`)
/// — plan catalogue + purchase/restore, Apple/StoreKit rail only (T62 owns
/// Razorpay, T63 owns family-member management).
///
/// `selectedPlanID` mirrors Dart's own invariant exactly, down to its doc
/// comment: "Set only by an explicit tap. Never assigned during build — see
/// [_resolveSelectedId]" (`plans_screen.dart:56-58`). Every other card/CTA
/// derivation below reads `resolvedSelectedPlanID` instead, which — like
/// Dart's `_resolveSelectedId` — is a pure function of `plans`/`membership`,
/// never a stored, written property.
@MainActor
@Observable
final class SubscriptionPlansViewModel {
    enum LoadState: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    /// Where the primary CTA sends the user — a purchase, or (for an
    /// Apple-managed subscription that can only be upgraded/reactivated from
    /// the store itself) the App Store's manage-subscriptions screen.
    /// Mirrors `shouldOpenProviderManage`'s branch in Dart's `onPressed`
    /// (`plans_screen.dart:564-577`).
    enum PrimaryAction: Equatable {
        case purchase
        case openManageSubscriptions(URL)
        case disabled
    }

    static let appleManageSubscriptionURL = URL(string: "https://apps.apple.com/account/subscriptions")!

    private(set) var plans: [SubscriptionPlan] = []
    private(set) var membership: Membership?
    private(set) var loadState: LoadState = .loading
    private(set) var isRefreshing = false
    private(set) var errorMessage: String?

    /// Set only by `selectPlan(_:)`. See this type's own doc comment.
    private(set) var selectedPlanID: String?

    var purchaseStatus: StoreKitPurchaseManager.Status { purchaseManager.status }

    private let subscriptionRepository: any SubscriptionRepository
    private let purchaseManager: StoreKitPurchaseManager
    private let membershipStore: MembershipStore
    private let logger = AppLogger(category: .subscription)

    init(container: DependencyContainer = .current) {
        subscriptionRepository = container.resolve()
        purchaseManager = container.resolve()
        membershipStore = container.resolve()
    }

    func load() async {
        membership = await membershipStore.membership
        loadState = .loading
        await fetchPlans()
    }

    /// `ref.read(subscriptionPlanRef.notifier).refreshPlans()`
    /// (`plans_screen.dart:598`, the `RefreshIndicator.onRefresh`).
    func refresh() async {
        isRefreshing = true
        membership = await membershipStore.membership
        await fetchPlans()
        isRefreshing = false
    }

    private func fetchPlans() async {
        do {
            plans = try await subscriptionRepository.fetchPlans()
            loadState = .loaded
        } catch let error as SubscriptionError {
            loadState = .failed(error.message)
        } catch {
            logger.warning("fetch plans failed: \(error)")
            loadState = .failed(String(localized: "Something went wrong. Please try again."))
        }
    }

    /// `GestureDetector.onTap` (`plans_screen.dart:204-209`): a no-op re-tap
    /// of the already-selected plan skips the `setState`.
    func selectPlan(_ plan: SubscriptionPlan) {
        guard selectedPlanID != plan.id else { return }
        selectedPlanID = plan.id
        SubscriptionFunnelTracker.shared.track(.planSelected, plan: .init(plan))
    }

    // MARK: - Funnel events (`SubscriptionFunnelTracker`)

    /// The screen appeared: one funnel per visit. The plan list may not have
    /// loaded yet, so `paywall_viewed` carries no plan.
    func paywallAppeared() {
        SubscriptionFunnelTracker.shared.paywallOpened()
    }

    func paywallDisappeared() {
        SubscriptionFunnelTracker.shared.paywallClosed()
    }

    // MARK: - Derived state — pure, mirrors `plans_screen.dart`'s build-time derivations

    var subscription: Subscription? { membership?.subscription }
    var isPremiumUser: Bool { subscription?.isActive == true }
    var isCancelled: Bool { subscription?.isCanceled == true }
    /// `state.membership?.isOwner != false` (`plans_screen.dart:82`) — a user
    /// with no membership row at all still counts as an owner (there's
    /// nothing to be a family *member* of yet), so the action row stays
    /// visible for a first-time subscriber.
    var isOwner: Bool { membership?.isOwner != false }

    var currentPlan: SubscriptionPlan? { plan(id: subscription?.planId) }
    private var isCurrentPlanFamilyPlan: Bool { (currentPlan?.maxMembers ?? 0) > 1 }

    var resolvedSelectedPlanID: String? {
        if let selectedPlanID, plan(id: selectedPlanID) != nil { return selectedPlanID }

        if isPremiumUser, let subscription {
            if isCancelled {
                // Cancelled but still inside the paid period: default to
                // their OWN plan so the CTA reads "Reactivate" and the order
                // goes out for the plan the backend will actually reactivate
                // (`plans_screen.dart:674-682`).
                if let own = plan(id: subscription.planId) { return own.id }
            } else {
                // Active: default to a genuine upgrade — more members than
                // the current plan, not merely a different plan
                // (`plans_screen.dart:683-692`).
                let currentMaxMembers = currentPlan?.maxMembers ?? subscription.maxMembers
                if let upgrade = plans.first(where: { $0.id != subscription.planId && $0.maxMembers > currentMaxMembers }) {
                    return upgrade.id
                }
            }
        }

        return plans.first?.id
    }

    var selectedPlan: SubscriptionPlan? { plan(id: resolvedSelectedPlanID) }
    var isCurrentSelectedPlan: Bool { resolvedSelectedPlanID == subscription?.planId }

    var isUpgrade: Bool {
        guard let selectedPlan else { return false }
        let baseline = currentPlan?.maxMembers ?? subscription?.maxMembers ?? 0
        return selectedPlan.maxMembers > baseline
    }

    var showRestoreButton: Bool { !isPremiumUser }
    var showCancelButton: Bool { isPremiumUser && !isCancelled && currentPlan != nil }

    /// `!isFamilyPlan || (isCancelled || !isPremiumUser)`
    /// (`plans_screen.dart:544-545`) — hides the primary CTA row entry while
    /// an active (non-cancelled) family-plan owner; managing that family's
    /// members is T63's screen, not this button's.
    var showPrimaryButton: Bool { !isCurrentPlanFamilyPlan || isCancelled || !isPremiumUser }

    private var isStoreManagedProvider: Bool {
        let provider = subscription?.providerName?.uppercased()
        return provider == "APPLE" || provider == "GOOGLE"
    }

    private var shouldOpenProviderManage: Bool {
        isPremiumUser && isStoreManagedProvider && (isUpgrade || (isCancelled && isCurrentSelectedPlan))
    }

    /// `_getButtonText` (`plans_screen.dart:634-650`), ported verbatim.
    var primaryButtonTitle: String {
        guard isPremiumUser else { return selectedPlan?.freeTrial != nil ? String(localized: "Activate Free Trial") : String(localized: "Subscribe") }
        if isCancelled {
            if isCurrentSelectedPlan { return String(localized: "Reactivate") }
            return isUpgrade ? String(localized: "Upgrade to Family") : String(localized: "Switch Plan")
        }
        if isUpgrade { return String(localized: "Upgrade to Family") }
        return isCurrentSelectedPlan ? String(localized: "Subscribed") : String(localized: "Switch Plan")
    }

    var primaryAction: PrimaryAction {
        guard selectedPlan != nil else { return .disabled }
        if shouldOpenProviderManage {
            // Only APPLE actually opens anything on this build — a GOOGLE-
            // provider subscription can reach this screen (e.g. a cross-
            // platform account), but this iOS build has no Play Store link
            // to hand it to; Dart's own `_googleManageSubscriptionUrl`
            // branch has no native counterpart here.
            guard subscription?.providerName?.uppercased() == "APPLE" else { return .disabled }
            return .openManageSubscriptions(Self.appleManageSubscriptionURL)
        }
        return .purchase
    }

    private func plan(id: String?) -> SubscriptionPlan? {
        guard let id else { return nil }
        return plans.first { $0.id == id }
    }

    // MARK: - Cancel button (`buildCancelButton`, `plans_screen.dart:605-629`)

    enum CancelAction: Equatable {
        case openManageSubscriptions(URL)
        /// RAZORPAY/`showCancelPlanSheet`: confirm in-app, then
        /// `cancelSubscription()`.
        case showCancelSheet
        /// Paid through Google Play (on an Android phone). Neither this app
        /// nor our server can cancel it: only Google can. Say so and offer
        /// Play's subscriptions page in Safari. This used to be a Cancel Plan
        /// button that did nothing at all when tapped.
        case explainGooglePlay(URL)
    }

    static let googleManageSubscriptionURL = URL(string: "https://play.google.com/store/account/subscriptions")!

    /// Where "Cancel Plan" sends the user, by the rail they PAID with — not
    /// the device they are on.
    static func cancelAction(forProvider provider: String?) -> CancelAction {
        switch provider?.trimmingCharacters(in: .whitespaces).uppercased() {
        case "APPLE": .openManageSubscriptions(appleManageSubscriptionURL)
        case "GOOGLE": .explainGooglePlay(googleManageSubscriptionURL)
        default: .showCancelSheet
        }
    }

    var cancelAction: CancelAction { Self.cancelAction(forProvider: subscription?.providerName) }

    /// `PaymentService.cancel` — `true` once the server accepted it.
    func cancelSubscription() async -> Bool {
        errorMessage = nil
        do {
            // A 200 with no membership means the cancel ended Premium now (a
            // Razorpay free trial): clear it, or the app keeps acting premium
            // until the next /users/me. It used to be skipped when nil.
            let membership = try await subscriptionRepository.cancelSubscription()
            await membershipStore.setMembership(membership)
            self.membership = membership
            return true
        } catch {
            errorMessage = Self.message(for: error)
            return false
        }
    }

    // MARK: - Purchase / restore

    /// Both run under `GlobalLoader` (Dart's `Loader.instance`) from the tap
    /// until they settle: the order, StoreKit's product lookup, the payment
    /// sheet opening and the backend verification can each take seconds,
    /// and `AppStore.sync()` may first ask the user to sign in. Apple's sheet
    /// covers the loader while it is up.
    func purchaseSelectedPlan() async {
        guard let selectedPlan else { return }
        errorMessage = nil
        GlobalLoader.shared.show()
        defer { GlobalLoader.shared.hide() }
        do {
            if let membership = try await purchaseManager.purchase(plan: selectedPlan) {
                self.membership = membership
            }
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    func restoreTapped() async {
        errorMessage = nil
        GlobalLoader.shared.show()
        defer { GlobalLoader.shared.hide() }
        do {
            if let membership = try await purchaseManager.restorePurchases() {
                self.membership = membership
            }
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    // MARK: - Returning from the App Store's subscription screen

    /// What changed while the user was in the store. Cancel / upgrade /
    /// reactivate for an Apple subscription happen there, and the app used to
    /// say nothing on return ("no confirmation after cancelling").
    enum StoreReturnOutcome: Equatable {
        case cancelled
        case changed
    }

    private var subscriptionBeforeStore: Subscription?

    /// Call just before presenting the store's subscription screen.
    func willOpenStore(intent: String) {
        subscriptionBeforeStore = subscription
        let store = subscription?.providerName?.uppercased() ?? "APPLE"
        let repository = subscriptionRepository
        Task { await repository.recordManageSubscriptionOpened(store: store, intent: intent) }
    }

    /// Re-reads `/users/me` a few times (0s, 3s, 8s): the App Store's server
    /// notification usually reaches our backend within seconds, but not always
    /// before the user is back. Nil when nothing changed (they only looked).
    func checkAfterStore() async -> StoreReturnOutcome? {
        guard let before = subscriptionBeforeStore else { return nil }
        subscriptionBeforeStore = nil
        let auth = DependencyContainer.current.resolveIfRegistered((any AuthRepository).self)
        var outcome: StoreReturnOutcome?
        for wait in [0, 3, 8] {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            _ = try? await auth?.fetchCurrentUser()
            membership = await membershipStore.membership
            outcome = Self.storeChange(from: before, to: subscription)
            if outcome != nil { break }
        }
        return outcome
    }

    /// Picks up a membership refreshed elsewhere (the app-wide foreground
    /// refresh): this screen keeps its own copy, which used to go stale.
    func syncMembership() async {
        membership = await membershipStore.membership
    }

    static func storeChange(from before: Subscription, to after: Subscription?) -> StoreReturnOutcome? {
        guard let after else { return nil }
        if before.planId != after.planId { return .changed }
        let wasRenewing = !before.isCanceled && before.autoRenew
        let isRenewing = !after.isCanceled && after.autoRenew
        if wasRenewing && !isRenewing { return .cancelled }
        if !wasRenewing && isRenewing { return .changed }
        return nil
    }

    private static func message(for error: any Error) -> String {
        if let error = error as? StoreKitPurchaseManager.PurchaseError { return error.displayMessage }
        if let error = error as? SubscriptionError { return error.message }
        return String(localized: "Something went wrong. Please try again.")
    }
}
