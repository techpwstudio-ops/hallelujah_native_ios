import Foundation
import Testing
@testable import Hallelujah

struct PlayedSongCacheTests {
    private let fp = "abcd1234"

    private func name(_ id: String, _ quality: AudioQuality, _ fingerprint: String? = nil) -> String {
        PlayedSongCache.fileName(songID: id, quality: quality, fingerprint: fingerprint ?? fp, ext: "m4a")
    }

    @Test func fingerprintIsStableAndFollowsTheAudio() {
        let a = PlayedSongCache.fingerprint(audioFile: "songs/1/audio.mp3", audioVariants: "low.m4a,standard.m4a")
        #expect(a == PlayedSongCache.fingerprint(audioFile: "songs/1/audio.mp3", audioVariants: "low.m4a,standard.m4a"))
        #expect(a.count == 8)
        #expect(a != PlayedSongCache.fingerprint(audioFile: "songs/1/audio-v2.mp3", audioVariants: "low.m4a,standard.m4a"))
    }

    @Test func fingerprintMatchesTheFlutterApp() {
        // Same FNV-1a as AudioCacheManager.fingerprint in the Flutter app.
        #expect(PlayedSongCache.fingerprint(audioFile: nil, audioVariants: nil) == "f90c4a3b")
    }

    @Test func exactQualityWins() {
        #expect(PlayedSongCache.pick(names: [name("s1", .standard)], songID: "s1", fingerprint: fp, wanted: .standard) == name("s1", .standard))
    }

    @Test func smallestBetterCopyIsUsed() {
        let names = [name("s1", .high), name("s1", .standard)]
        #expect(PlayedSongCache.pick(names: names, songID: "s1", fingerprint: fp, wanted: .low) == name("s1", .standard))
    }

    @Test func worseCopyIsNeverUsed() {
        #expect(PlayedSongCache.pick(names: [name("s1", .lite)], songID: "s1", fingerprint: fp, wanted: .standard) == nil)
    }

    @Test func otherSongsOldUploadsAndPartialFilesAreIgnored() {
        let names = [name("s2", .standard), name("s1", .standard, "ffff0000"), name("s1", .standard) + ".tmp"]
        #expect(PlayedSongCache.pick(names: names, songID: "s1", fingerprint: fp, wanted: .standard) == nil)
    }

    @Test func saveRules() {
        #expect(PlayedSongCache.shouldSave(unmetered: true, saveData: false, heardBefore: false))
        #expect(!PlayedSongCache.shouldSave(unmetered: false, saveData: false, heardBefore: false))
        #expect(PlayedSongCache.shouldSave(unmetered: false, saveData: false, heardBefore: true))
        #expect(!PlayedSongCache.shouldSave(unmetered: true, saveData: true, heardBefore: true))
    }

    @Test func secondListenIsRecognised() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = PlayedSongCache(directory: dir, store: InMemoryKeyValueStore())
        let now = Date()
        #expect(await cache.noteListen(songID: "s1", now: now) == false)
        #expect(await cache.noteListen(songID: "s1", now: now.addingTimeInterval(3600)) == true)
        #expect(await cache.noteListen(songID: "s1", now: now.addingTimeInterval(3600 + PlayedSongCache.replayWindow + 1)) == false)
    }
}
