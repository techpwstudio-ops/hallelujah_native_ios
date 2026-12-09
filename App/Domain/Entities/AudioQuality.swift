import Foundation

/// Ports `AudioQuality` (`OurSession.selectedAudioQuality`, referenced from
/// `S3Service.effectiveAudioQuality`) — the user-facing playback quality
/// tiers, ordered lowest to highest so `Comparable` gives the "stricter cap
/// wins" comparison `selectBestVariant` (`s3_service.dart:148-176`) needs.
///
/// `lite` (48 kbps mono, 32 kbps for episodes) sits below `low` for very weak
/// connections. Only `NetworkQualityMonitor` ever picks it: the settings sheet
/// does not offer it, and songs encoded before it existed don't have it, in
/// which case the resolver falls back to `low`.
enum AudioQuality: String, Sendable, CaseIterable, Comparable, Codable {
    case lite, low, standard, high

    private var rank: Int {
        switch self {
        case .lite: 0
        case .low: 1
        case .standard: 2
        case .high: 3
        }
    }

    static func < (lhs: AudioQuality, rhs: AudioQuality) -> Bool {
        lhs.rank < rhs.rank
    }
}
