import Foundation
import Testing
@testable import Hallelujah

/// "Cancel Plan" goes where the plan was PAID, whatever device the user is on.
@MainActor
struct SubscriptionCancelActionTests {
    @Test func appleOpensTheAppStoreManageScreen() {
        #expect(SubscriptionPlansViewModel.cancelAction(forProvider: "APPLE")
            == .openManageSubscriptions(SubscriptionPlansViewModel.appleManageSubscriptionURL))
    }

    @Test func googleExplainsPlayInsteadOfDoingNothing() {
        #expect(SubscriptionPlansViewModel.cancelAction(forProvider: "google ")
            == .explainGooglePlay(SubscriptionPlansViewModel.googleManageSubscriptionURL))
    }

    @Test func razorpayAndUnknownCancelInTheApp() {
        #expect(SubscriptionPlansViewModel.cancelAction(forProvider: "RAZORPAY") == .showCancelSheet)
        #expect(SubscriptionPlansViewModel.cancelAction(forProvider: nil) == .showCancelSheet)
    }
}
