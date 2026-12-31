import CoreTelephony
import Foundation
import Network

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
/// - **What the system already knows** (`ConnectionHintObserver`): Low Data
///   Mode caps at `.low` (Data Saver); a 3G radio at `.low`; a 2G radio at
///   `.lite`. This is what makes the FIRST song on a bad connection start low,
///   instead of stalling for `slowStart` before anything reacts. The hint is a
///   live reading: it lifts the moment the condition clears.
///
/// The user's Settings choice is always the ceiling: nothing here ever plays
/// ABOVE it, only below it while the connection can't carry it. Picking a
/// quality again in Settings (`userChoseQuality`) wipes the stall and bitrate
/// evidence, so the choice gets a fresh try; if it stalls again it drops again.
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
    /// From `ConnectionHintObserver`; `.high` = no hint.
    private var hintCap: AudioQuality = .high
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
        return combined(now: now)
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

    /// `playing`: the quality the stalling item was actually built at. The
    /// stall says THAT quality is too much, so the cap goes one rung below it.
    /// Lowering from the abstract cap instead wasted the first stall: a
    /// listener on the default Standard has a cap of `.high`, the first stall
    /// lowered it to `.standard`, and nothing they heard changed until a
    /// second stall.
    func recordStall(playing: AudioQuality? = nil, now: Date = Date()) {
        lock.lock()
        let before = combined(now: now)
        let from = min(currentStallCap(now: now), playing ?? .high)
        stallCap = Self.lower(from)
        lastChangeAt = now
        let after = combined(now: now)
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
        let before = combined(now: now)
        if let previous = bitrateKbps, let at = bitrateAt, now.timeIntervalSince(at) < Self.bitrateMaxAge {
            bitrateKbps = previous + Self.alpha * (kbps - previous)
        } else {
            bitrateKbps = kbps
        }
        bitrateAt = now
        let after = combined(now: now)
        let handler = onLowered
        lock.unlock()
        if after < before { handler?(after) }
    }

    /// `ConnectionHintObserver`'s reading of the current path.
    func setConnectionHint(_ cap: AudioQuality, now: Date = Date()) {
        lock.lock()
        let before = combined(now: now)
        hintCap = cap
        let after = combined(now: now)
        let handler = onLowered
        lock.unlock()
        if after < before { handler?(after) }
    }

    /// The user just picked a quality in Settings: give it a fresh try. Only
    /// the player's evidence is wiped; Low Data Mode and a 2G/3G radio are
    /// facts about the connection and still apply.
    func userChoseQuality() {
        lock.lock()
        stallCap = .high
        lastChangeAt = nil
        bitrateKbps = nil
        bitrateAt = nil
        lock.unlock()
    }

    /// Pure: what the system's own view of the path allows. Wi-Fi and wired
    /// paths ignore the radio (it still reports one while on Wi-Fi).
    static func hintCap(isConstrained: Bool, isCellular: Bool, radio: String?) -> AudioQuality {
        var cap: AudioQuality = isConstrained ? .low : .high
        guard isCellular, let radio else { return cap }
        if radio2G.contains(radio) {
            cap = min(cap, .lite)
        } else if radio3G.contains(radio) {
            cap = min(cap, .low)
        }
        return cap
    }

    private static let radio2G: Set<String> = [
        CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyCDMA1x,
    ]
    private static let radio3G: Set<String> = [
        CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA,
        CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA,
        CTRadioAccessTechnologyCDMAEVDORevB, CTRadioAccessTechnologyeHRPD,
    ]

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
        hintCap = .high
        lock.unlock()
    }

    // MARK: - Under `lock`

    private func combined(now: Date) -> AudioQuality {
        min(currentStallCap(now: now), bitrateCap(now: now), hintCap)
    }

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

/// Feeds `NetworkQualityMonitor.setConnectionHint` from the system's own view
/// of the connection: Low Data Mode (`NWPath.isConstrained`, the user's own
/// switch in iOS Settings) and, on cellular, the radio generation of the data
/// SIM. Both are free to read and need no permission. Started once, by
/// `AudioEngine`, and left running (one kernel-backed path monitor, like
/// `NWPathConnectivityTypeProvider`).
final class ConnectionHintObserver: @unchecked Sendable {
    static let shared = ConnectionHintObserver()

    private let lock = NSLock()
    private var started = false
    private var isConstrained = false
    private var isCellular = false
    private var isExpensive = true
    private let monitor = NWPathMonitor()
    private let telephony = CTTelephonyNetworkInfo()
    private var radioObserver: NSObjectProtocol?

    private init() {}

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            lock.lock()
            isConstrained = path.status == .satisfied && path.isConstrained
            isCellular = path.status == .satisfied && path.usesInterfaceType(.cellular)
            isExpensive = path.status != .satisfied || path.isExpensive
            lock.unlock()
            publish()
        }
        monitor.start(queue: DispatchQueue(label: "today.hallelujah.connection-hint"))
        radioObserver = NotificationCenter.default.addObserver(
            forName: .CTServiceRadioAccessTechnologyDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.publish()
        }
    }

    /// Low Data Mode: the listener asked the phone to save data, so nothing
    /// optional is fetched.
    var saveData: Bool { lock.withLock { isConstrained } }

    /// Wi‑Fi or a cable that iOS does not mark as expensive (a personal
    /// hotspot is). False until the first path update.
    var unmetered: Bool { lock.withLock { !isExpensive } }

    private func currentRadio() -> String? {
        let all = telephony.serviceCurrentRadioAccessTechnology
        if let id = telephony.dataServiceIdentifier, let radio = all?[id] { return radio }
        return all?.values.first
    }

    private func publish() {
        lock.lock()
        let constrained = isConstrained
        let cellular = isCellular
        lock.unlock()
        let cap = NetworkQualityMonitor.hintCap(isConstrained: constrained, isCellular: cellular, radio: currentRadio())
        NetworkQualityMonitor.shared.setConnectionHint(cap)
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
