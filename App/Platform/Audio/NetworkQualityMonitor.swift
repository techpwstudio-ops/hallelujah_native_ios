import Foundation

/// The highest audio quality the connection is actually carrying right now.
///
/// The rung used to be chosen from the connection TYPE alone: any Wi-Fi meant
/// `.high` (256 kbps), any cellular `.standard` (160 kbps). A weak 3G or a
/// congested Wi-Fi carries less, so playback stalled every few seconds while
/// the 96 kbps `low` file sat unused on the CDN. Streaming apps choose from
/// what the connection delivers; the evidence this app has is the player:
///
/// - **Stalls and slow starts** (`PlaybackStallDetector`): each one lowers the
///   cap one rung. The lowered cap is held for `stallHold` after the last bad
///   event; a clean play, or a hold that runs out, raises it one rung again.
/// - **AVPlayer's own download rate** (`observedBitrate` from the item's access
///   log), averaged. CloudFront serves the file, so unlike an API timing it is
///   not inflated by server work. Below about 2x a rung's bitrate there is no
///   room to build a buffer, so the cap stops there.
///
/// A change of network starts over. With no evidence the cap is `.high`, so the
/// other caps (the user's setting, low battery, connection type) decide alone,
/// exactly as before. Mirrors `NetworkQualityService` in the Flutter app.
final class NetworkQualityMonitor: @unchecked Sendable {
    static let shared = NetworkQualityMonitor()

    /// A bad event keeps the lowered cap at least this long.
    static let stallHold: TimeInterval = 10 * 60
    /// A first sound later than this counts as a stall.
    static let slowStart: TimeInterval = 4
    /// A bitrate reading older than this no longer says anything.
    static let bitrateMaxAge: TimeInterval = 10 * 60
    /// Weight of the newest bitrate reading.
    private static let alpha = 0.3

    private let lock = NSLock()
    private var stallCap: AudioQuality = .high
    private var lastChangeAt: Date?
    private var bitrateKbps: Double?
    private var bitrateAt: Date?
    private var network: ConnectionType?
    private var onLowered: (@Sendable (AudioQuality) -> Void)?

    init() {}

    /// Called with the new cap whenever it gets LOWER, so the player can move
    /// a stalling track down now instead of at the next one.
    func setLoweredHandler(_ handler: @escaping @Sendable (AudioQuality) -> Void) {
        lock.lock()
        onLowered = handler
        lock.unlock()
    }

    /// The highest quality the evidence allows at `now`.
    func cap(now: Date = Date()) -> AudioQuality {
        lock.lock()
        defer { lock.unlock() }
        return min(currentStallCap(now: now), bitrateCap(now: now))
    }

    /// A network change wipes the evidence about the old one.
    func noteConnection(_ type: ConnectionType?) {
        lock.lock()
        defer { lock.unlock() }
        if let network, network != type {
            stallCap = .high
            lastChangeAt = nil
            bitrateKbps = nil
            bitrateAt = nil
        }
        network = type
    }

    func recordStall(now: Date = Date()) {
        lock.lock()
        let before = min(currentStallCap(now: now), bitrateCap(now: now))
        stallCap = Self.lower(currentStallCap(now: now))
        lastChangeAt = now
        let after = min(stallCap, bitrateCap(now: now))
        let handler = onLowered
        lock.unlock()
        if after < before { handler?(after) }
    }

    func recordCleanPlay(now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        let current = currentStallCap(now: now)
        if current < .high {
            stallCap = Self.raise(current)
            lastChangeAt = now
        }
    }

    /// `AVPlayerItemAccessLogEvent.observedBitrate`, in bits per second.
    func recordObservedBitrate(_ bitsPerSecond: Double, now: Date = Date()) {
        guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return }
        let kbps = bitsPerSecond / 1000
        lock.lock()
        let before = min(currentStallCap(now: now), bitrateCap(now: now))
        if let previous = bitrateKbps, let at = bitrateAt, now.timeIntervalSince(at) < Self.bitrateMaxAge {
            bitrateKbps = previous + Self.alpha * (kbps - previous)
        } else {
            bitrateKbps = kbps
        }
        bitrateAt = now
        let after = min(currentStallCap(now: now), bitrateCap(now: now))
        let handler = onLowered
        lock.unlock()
        if after < before { handler?(after) }
    }

    /// Pure: the rung a download rate can sustain with room to buffer.
    static func cap(forKbps kbps: Double) -> AudioQuality {
        if kbps < 200 { return .lite }
        if kbps < 350 { return .low }
        if kbps < 600 { return .standard }
        return .high
    }

    /// Tests only.
    func reset() {
        lock.lock()
        stallCap = .high
        lastChangeAt = nil
        bitrateKbps = nil
        bitrateAt = nil
        network = nil
        lock.unlock()
    }

    // MARK: - Under `lock`

    private func currentStallCap(now: Date) -> AudioQuality {
        if stallCap < .high, let lastChangeAt, now.timeIntervalSince(lastChangeAt) > Self.stallHold {
            // The hold ran out with nothing bad since: one rung up, and the
            // clock restarts so the next rung also has to earn its place.
            stallCap = Self.raise(stallCap)
            self.lastChangeAt = now
        }
        return stallCap
    }

    private func bitrateCap(now: Date) -> AudioQuality {
        guard let bitrateKbps, let bitrateAt, now.timeIntervalSince(bitrateAt) < Self.bitrateMaxAge else {
            return .high
        }
        return Self.cap(forKbps: bitrateKbps)
    }

    private static func lower(_ quality: AudioQuality) -> AudioQuality {
        switch quality {
        case .high: .standard
        case .standard: .low
        case .low, .lite: .lite
        }
    }

    private static func raise(_ quality: AudioQuality) -> AudioQuality {
        switch quality {
        case .lite: .low
        case .low: .standard
        case .standard, .high: .high
        }
    }
}

/// What `PlaybackStallDetector` concluded from a player state change.
enum PlaybackHealthEvent: Equatable, Sendable {
    case stall, slowStart, cleanPlay
}

/// Turns the player's state into the evidence `NetworkQualityMonitor` works
/// from. Pure: it reads no clock and no player, so every rule is testable.
/// Same rules as `PlaybackStallDetector` in the Flutter app:
///
/// - **stall**: waiting to play, while meant to be playing, for at least
///   `minStall` after the track already made sound. Shorter blips (a seek, a
///   track boundary) are ignored.
/// - **slowStart**: no sound `NetworkQualityMonitor.slowStart` after a track
///   meant to be playing started.
/// - **cleanPlay**: `cleanPlayAfter` of sound with no stall.
///
/// Tracks played from a downloaded file are ignored: a disk read says nothing
/// about the network.
struct PlaybackStallDetector: Sendable {
    static let minStall: TimeInterval = 1.5
    static let cleanPlayAfter: TimeInterval = 60

    private var track: String?
    private var isLocal = false
    private var wantedSince: Date?
    private var firstSoundAt: Date?
    private var waitingSince: Date?
    private var stalledThisTrack = false
    private var slowStartReported = false
    private var stallReported = false
    private var cleanReported = false

    init() {}

    /// `playing`: the user wants sound (not paused). `sounding`: sound is
    /// actually coming out (`timeControlStatus == .playing`).
    mutating func update(track: String?, isLocal: Bool, playing: Bool, sounding: Bool, now: Date) -> [PlaybackHealthEvent] {
        var events: [PlaybackHealthEvent] = []

        if track != self.track {
            if cleanCandidate(now: now) { events.append(.cleanPlay) }
            self = PlaybackStallDetector()
            self.track = track
            self.isLocal = isLocal
            wantedSince = playing ? now : nil
        }
        guard self.track != nil, !self.isLocal else { return events }

        guard playing else {
            closeStall(now: now, into: &events)
            if firstSoundAt == nil { wantedSince = nil }
            return events
        }

        if wantedSince == nil { wantedSince = now }

        if firstSoundAt == nil {
            if sounding {
                firstSoundAt = now
            } else if !slowStartReported, let wantedSince,
                      now.timeIntervalSince(wantedSince) >= NetworkQualityMonitor.slowStart {
                slowStartReported = true
                stalledThisTrack = true
                events.append(.slowStart)
            }
            return events
        }

        if sounding {
            closeStall(now: now, into: &events)
            if cleanCandidate(now: now) {
                cleanReported = true
                events.append(.cleanPlay)
            }
        } else {
            if waitingSince == nil { waitingSince = now }
            if !stallReported, let waitingSince, now.timeIntervalSince(waitingSince) >= Self.minStall {
                stallReported = true
                stalledThisTrack = true
                events.append(.stall)
            }
        }
        return events
    }

    private mutating func closeStall(now: Date, into events: inout [PlaybackHealthEvent]) {
        if let waitingSince, !stallReported, now.timeIntervalSince(waitingSince) >= Self.minStall {
            stalledThisTrack = true
            events.append(.stall)
        }
        waitingSince = nil
        stallReported = false
    }

    private func cleanCandidate(now: Date) -> Bool {
        guard !isLocal, !cleanReported, !stalledThisTrack, let firstSoundAt else { return false }
        return now.timeIntervalSince(firstSoundAt) >= Self.cleanPlayAfter
    }
}
