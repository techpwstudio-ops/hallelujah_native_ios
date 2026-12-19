import Foundation
import Testing
@testable import Hallelujah

/// `SubscriptionFunnelTracker` — the client's half of the subscription
/// funnel (`POST /premium/subscription/events`).
@MainActor
struct SubscriptionFunnelTrackerTests {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Data] = []
        var bodies: [Data] { lock.withLock { stored } }
        func append(_ body: Data) { lock.withLock { stored.append(body) } }
    }

    private func events(in box: Box) -> [[String: Any]] {
        box.bodies.flatMap { body -> [[String: Any]] in
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            return json?["events"] as? [[String: Any]] ?? []
        }
    }

    private func makeTracker(_ box: Box) -> SubscriptionFunnelTracker {
        let tracker = SubscriptionFunnelTracker()
        tracker.sender = { body in box.append(body) }
        return tracker
    }

    @Test func oneVisitSharesOneFunnelAndClosingSendsIt() async throws {
        let box = Box()
        let tracker = makeTracker(box)
        tracker.paywallOpened(source: "settings")
        tracker.track(.planSelected, plan: .init(planId: "p1", planName: "Individual", amount: 99, currency: "INR"))
        tracker.paywallClosed()
        try await Task.sleep(for: .milliseconds(200))

        let sent = events(in: box)
        #expect(sent.map { $0["event"] as? String } == ["paywall_viewed", "plan_selected", "paywall_closed"])
        #expect(Set(sent.compactMap { $0["funnelId"] as? String }).count == 1)
        #expect(Set(sent.compactMap { $0["clientEventId"] as? String }).count == 3)
        #expect(sent[1]["amount"] as? Double == 99)
        #expect(sent[1]["platform"] as? String == "ios")
        #expect(sent[0]["source"] as? String == "settings")
        #expect(sent[2]["durationMs"] != nil)
    }

    @Test func aNewVisitStartsANewFunnel() async throws {
        let box = Box()
        let tracker = makeTracker(box)
        tracker.paywallOpened()
        tracker.paywallClosed()
        tracker.paywallOpened()
        tracker.paywallClosed()
        try await Task.sleep(for: .milliseconds(200))

        #expect(Set(events(in: box).compactMap { $0["funnelId"] as? String }).count == 2)
    }

    @Test func batchesAreCappedAtTwenty() async throws {
        let box = Box()
        let tracker = makeTracker(box)
        for _ in 0..<25 { tracker.track(.planSelected) }
        tracker.flushNow()
        try await Task.sleep(for: .milliseconds(200))

        #expect(events(in: box).count == 25)
        #expect(box.bodies.allSatisfy { body in
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            return ((json?["events"] as? [Any])?.count ?? 0) <= 20
        })
    }
}
