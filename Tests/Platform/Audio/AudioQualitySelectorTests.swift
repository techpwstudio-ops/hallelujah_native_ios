import CoreTelephony
import Foundation
import Testing
@testable import Hallelujah

struct AudioQualitySelectorTests {
    private func selector(
        stored: AudioQuality? = nil,
        lowBattery: Bool = false,
        connection: ConnectionType? = .wifi,
        network: NetworkQualityMonitor = NetworkQualityMonitor()
    ) -> AudioQualitySelector {
        let store = InMemoryKeyValueStore()
        let selector = AudioQualitySelector(
            keyValueStore: store,
            batteryMonitor: FakeBatteryMonitor(isLowBattery: lowBattery),
            connectivityType: FakeConnectivity(currentConnectionType: connection),
            networkQuality: network
        )
        if let stored { selector.setUserSelectedQuality(stored) }
        return selector
    }

    @Test func defaultsToStandardWhenNothingIsStored() async {
        #expect(await selector().userSelectedQuality == .standard)
    }

    @Test func rememberedChoiceRoundTrips() async {
        #expect(await selector(stored: .high).userSelectedQuality == .high)
        #expect(await selector(stored: .low).userSelectedQuality == .low)
    }

    @Test func wifiHonoursTheUsersChoice() async {
        #expect(await selector(stored: .high, connection: .wifi).targetQuality() == .high)
        #expect(await selector(stored: .low, connection: .wifi).targetQuality() == .low)
    }

    @Test func cellularCapsAtStandard() async {
        #expect(await selector(stored: .high, connection: .cellular).targetQuality() == .standard)
        #expect(await selector(stored: .low, connection: .cellular).targetQuality() == .low)
    }

    @Test func noConnectionDropsToLow() async {
        #expect(await selector(stored: .high, connection: ConnectionType.none).targetQuality() == .low)
    }

    @Test func lowBatteryForcesLowBeforeTheNetworkCap() async {
        #expect(await selector(stored: .high, lowBattery: true, connection: .wifi).targetQuality() == .low)
    }

    @Test func unknownConnectionLeavesTheChoiceUntouched() async {
        #expect(await selector(stored: .high, connection: nil).targetQuality() == .high)
    }

    @Test func stallsOnWifiLowerTheQualityAWifiTypeWouldAllow() async {
        let network = NetworkQualityMonitor()
        network.recordStall()
        #expect(await selector(stored: .high, connection: .wifi, network: network).targetQuality() == .standard)
        network.recordStall()
        #expect(await selector(stored: .high, connection: .wifi, network: network).targetQuality() == .low)
    }

    @Test func aSlowDownloadRateCapsTheQuality() async {
        let network = NetworkQualityMonitor()
        network.recordObservedBitrate(200_000) // 200 kbps: no room for 160 kbps
        #expect(await selector(stored: .high, connection: .wifi, network: network).targetQuality() == .low)
    }

    @Test func qualityIsOrderedLowToHigh() {
        #expect(AudioQuality.low < .standard)
        #expect(AudioQuality.standard < .high)
        #expect(AudioQuality.lite < .low)
        #expect(AudioQuality.allCases.sorted() == [.lite, .low, .standard, .high])
    }
}

struct NetworkQualityMonitorTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func noEvidenceMeansNoLimit() {
        #expect(NetworkQualityMonitor().cap(now: t0) == .high)
    }

    @Test func eachStallLowersOneRungNeverBelowLite() {
        let monitor = NetworkQualityMonitor()
        monitor.recordStall(now: t0)
        #expect(monitor.cap(now: t0) == .standard)
        monitor.recordStall(now: t0)
        #expect(monitor.cap(now: t0) == .low)
        monitor.recordStall(now: t0)
        monitor.recordStall(now: t0)
        #expect(monitor.cap(now: t0) == .lite)
    }

    @Test func theLoweredCapIsHeldThenClimbsOneRungPerHold() {
        let monitor = NetworkQualityMonitor()
        monitor.recordStall(now: t0)
        monitor.recordStall(now: t0)
        #expect(monitor.cap(now: t0.addingTimeInterval(NetworkQualityMonitor.stallHold)) == .low)
        let later = t0.addingTimeInterval(NetworkQualityMonitor.stallHold + 1)
        #expect(monitor.cap(now: later) == .standard)
        #expect(monitor.cap(now: later.addingTimeInterval(60)) == .standard)
    }

    @Test func aCleanPlayClimbsBack() {
        let monitor = NetworkQualityMonitor()
        monitor.recordStall(now: t0)
        monitor.recordCleanPlay(now: t0.addingTimeInterval(1))
        #expect(monitor.cap(now: t0.addingTimeInterval(1)) == .high)
    }

    @Test func aNetworkChangeForgetsTheOldNetwork() {
        let monitor = NetworkQualityMonitor()
        monitor.noteConnection(.cellular)
        monitor.recordStall(now: t0)
        monitor.noteConnection(.wifi)
        #expect(monitor.cap(now: t0) == .high)
    }

    @Test func bitrateThresholdsLeaveRoomToBuffer() {
        #expect(NetworkQualityMonitor.cap(forKbps: 120) == .lite)
        #expect(NetworkQualityMonitor.cap(forKbps: 250) == .low)
        #expect(NetworkQualityMonitor.cap(forKbps: 400) == .standard)
        #expect(NetworkQualityMonitor.cap(forKbps: 2_000) == .high)
    }

    @Test func aStallDropsOneRungBelowWhatWasPlaying() {
        // Default Standard listener: the first stall must reach Data Saver.
        let monitor = NetworkQualityMonitor()
        monitor.recordStall(playing: .standard, now: t0)
        #expect(monitor.cap(now: t0) == .low)
    }

    @Test func connectionHintCapsAndLiftsAtOnce() {
        let monitor = NetworkQualityMonitor()
        monitor.setConnectionHint(.low, now: t0)
        #expect(monitor.cap(now: t0) == .low)
        monitor.setConnectionHint(.high, now: t0)
        #expect(monitor.cap(now: t0) == .high)
    }

    @Test func aManualChoiceWipesPlayerEvidenceButNotTheHint() {
        let monitor = NetworkQualityMonitor()
        monitor.recordStall(playing: .standard, now: t0)
        monitor.userChoseQuality()
        #expect(monitor.cap(now: t0) == .high)
        monitor.setConnectionHint(.low, now: t0)
        monitor.userChoseQuality()
        #expect(monitor.cap(now: t0) == .low)
    }

    @Test func hintRules() {
        #expect(NetworkQualityMonitor.hintCap(isConstrained: false, isCellular: false, radio: nil) == .high)
        #expect(NetworkQualityMonitor.hintCap(isConstrained: true, isCellular: false, radio: nil) == .low)
        #expect(NetworkQualityMonitor.hintCap(isConstrained: false, isCellular: true, radio: CTRadioAccessTechnologyEdge) == .lite)
        #expect(NetworkQualityMonitor.hintCap(isConstrained: false, isCellular: true, radio: CTRadioAccessTechnologyHSDPA) == .low)
        #expect(NetworkQualityMonitor.hintCap(isConstrained: false, isCellular: true, radio: CTRadioAccessTechnologyLTE) == .high)
        // On Wi-Fi the radio still reports, and must be ignored.
        #expect(NetworkQualityMonitor.hintCap(isConstrained: false, isCellular: false, radio: CTRadioAccessTechnologyEdge) == .high)
    }
}

struct PlaybackStallDetectorTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    @Test func noSoundAfterFourSecondsIsOneSlowStart() {
        var detector = PlaybackStallDetector()
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: false, now: at(0)).isEmpty)
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: false, now: at(4.1)) == [.slowStart])
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: false, now: at(5)).isEmpty)
    }

    @Test func aShortBlipIsIgnoredALongWaitIsOneStall() {
        var detector = PlaybackStallDetector()
        _ = detector.update(track: "a", isLocal: false, playing: true, sounding: true, now: at(0))
        _ = detector.update(track: "a", isLocal: false, playing: true, sounding: false, now: at(10))
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: true, now: at(10.8)).isEmpty)
        _ = detector.update(track: "a", isLocal: false, playing: true, sounding: false, now: at(20))
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: false, now: at(21.6)) == [.stall])
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: true, now: at(23)).isEmpty)
    }

    @Test func downloadedAndPausedTracksNeverStall() {
        var local = PlaybackStallDetector()
        _ = local.update(track: "a", isLocal: true, playing: true, sounding: false, now: at(0))
        #expect(local.update(track: "a", isLocal: true, playing: true, sounding: false, now: at(9)).isEmpty)

        var paused = PlaybackStallDetector()
        _ = paused.update(track: "a", isLocal: false, playing: true, sounding: true, now: at(0))
        #expect(paused.update(track: "a", isLocal: false, playing: false, sounding: false, now: at(9)).isEmpty)
    }

    @Test func aMinuteWithoutAStallIsOneCleanPlay() {
        var detector = PlaybackStallDetector()
        _ = detector.update(track: "a", isLocal: false, playing: true, sounding: true, now: at(0))
        #expect(detector.update(track: "a", isLocal: false, playing: true, sounding: true, now: at(61)) == [.cleanPlay])
        #expect(detector.update(track: "b", isLocal: false, playing: true, sounding: true, now: at(62)).isEmpty)
    }
}
