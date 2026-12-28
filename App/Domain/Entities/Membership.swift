import Foundation

/// Ports `Membership`/`Subscription` (`lib/models/dart/membership_model.dart`).
/// The wire shape is nested (`getUserMembershipDetails`,
/// `src/utils/users.helpers.js`): `subscription.plan.maxMembers` and
/// `subscription.provider.provider`, not flattened — confirmed directly
/// against the backend helper and re-confirmed against Dart's own
/// `Subscription.fromJson`, which reads those same two nested paths rather
/// than assuming the server ever flattens them.
struct Membership: Sendable, Equatable, Codable {
    let role: String
    let subscription: Subscription

    var isOwner: Bool { role == "owner" }
}

struct Subscription: Sendable, Equatable, Codable {
    let id: String
    let planId: String
    let planName: String
    /// `subscription.provider?.provider` — "APPLE"/"GOOGLE"/"RAZORPAY", or
    /// `nil` for a subscription with no provider row yet.
    let providerName: String?
    let ownerId: String
    let status: String
    let startDate: Date
    let endDate: Date
    /// Backend's last guaranteed moment of premium: the later of `endDate` and
    /// any payment grace window. `nil` when the response did not send it.
    let accessUntil: Date?
    let autoRenew: Bool
    let maxMembers: Int
    /// True while a Razorpay plan is in its free trial: cancelling then ends
    /// Premium at once, so the cancel sheets must not promise access to
    /// `endDate`. Store trials never set it. Absent on older responses.
    let freeTrial: Bool

    enum CodingKeys: String, CodingKey {
        case id, planId, planName, ownerId, status, startDate, endDate, autoRenew
        case accessUntil, freeTrial
        case plan, provider
    }

    /// `User.swift` carries this same fallback privately (Prisma's
    /// `DateTime` serializes WITH fractional seconds —
    /// `"2024-01-10T08:30:00.000Z"` — which `JSONDecoder`'s bare `.iso8601`
    /// strategy rejects); decoding `startDate`/`endDate` as raw strings
    /// through `Date.parseFlexibleISO8601` here instead of
    /// `container.decode(Date.self, ...)` makes this type self-contained
    /// regardless of which `JSONDecoder` a caller happens to use, rather
    /// than silently depending on the caller picking a decoder whose
    /// `dateDecodingStrategy` tolerates fractional seconds.
    nonisolated(unsafe) private static let isoFormatter = ISO8601DateFormatter()

    private enum PlanKeys: String, CodingKey {
        case maxMembers
    }

    private enum ProviderKeys: String, CodingKey {
        case provider
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        planId = try container.decode(String.self, forKey: .planId)
        planName = try container.decode(String.self, forKey: .planName)
        ownerId = try container.decode(String.self, forKey: .ownerId)
        status = try container.decode(String.self, forKey: .status)
        guard let decodedStartDate = Date.parseFlexibleISO8601(try container.decode(String.self, forKey: .startDate)) else {
            throw DecodingError.dataCorruptedError(forKey: .startDate, in: container, debugDescription: "Not a valid ISO 8601 date")
        }
        startDate = decodedStartDate
        guard let decodedEndDate = Date.parseFlexibleISO8601(try container.decode(String.self, forKey: .endDate)) else {
            throw DecodingError.dataCorruptedError(forKey: .endDate, in: container, debugDescription: "Not a valid ISO 8601 date")
        }
        endDate = decodedEndDate
        accessUntil = Date.parseFlexibleISO8601(try container.decodeIfPresent(String.self, forKey: .accessUntil))
        autoRenew = try container.decodeIfPresent(Bool.self, forKey: .autoRenew) ?? true
        freeTrial = (try? container.decodeIfPresent(Bool.self, forKey: .freeTrial)) ?? false

        let planContainer = try? container.nestedContainer(keyedBy: PlanKeys.self, forKey: .plan)
        maxMembers = (try planContainer?.decodeIfPresent(Int.self, forKey: .maxMembers)) ?? 0

        let providerContainer = try? container.nestedContainer(keyedBy: ProviderKeys.self, forKey: .provider)
        providerName = try providerContainer?.decodeIfPresent(String.self, forKey: .provider)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(planId, forKey: .planId)
        try container.encode(planName, forKey: .planName)
        try container.encode(ownerId, forKey: .ownerId)
        try container.encode(status, forKey: .status)
        try container.encode(Self.isoFormatter.string(from: startDate), forKey: .startDate)
        try container.encode(Self.isoFormatter.string(from: endDate), forKey: .endDate)
        try container.encodeIfPresent(accessUntil.map { Self.isoFormatter.string(from: $0) }, forKey: .accessUntil)
        try container.encode(autoRenew, forKey: .autoRenew)
        try container.encode(freeTrial, forKey: .freeTrial)

        var planContainer = container.nestedContainer(keyedBy: PlanKeys.self, forKey: .plan)
        try planContainer.encode(maxMembers, forKey: .maxMembers)

        if let providerName {
            var providerContainer = container.nestedContainer(keyedBy: ProviderKeys.self, forKey: .provider)
            try providerContainer.encode(providerName, forKey: .provider)
        }
    }
}

extension Subscription {
    /// Premium is granted until `accessUntil` when the backend sends it, so a
    /// payment in grace keeps access after `endDate` has passed. Falls back to
    /// `endDate` for responses without `accessUntil`.
    var isActive: Bool { (accessUntil ?? endDate) > Date() }

    /// Cancelled but still inside the paid period.
    var isCanceled: Bool { status == "cancelled" }

    var isExpired: Bool { !isActive }

    var willRenew: Bool { autoRenew }

    var remainingDays: Int {
        let diff = Calendar.current.dateComponents([.day], from: Date(), to: endDate).day ?? 0
        return max(diff, 0)
    }

    var displayStatus: String {
        if isActive, isCanceled {
            return String(localized: "Premium (Ends in \(remainingDays) days)")
        } else if isActive {
            return String(localized: "Premium")
        } else {
            return String(localized: "Explore Premium")
        }
    }
}
