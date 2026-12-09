import Foundation
import Testing
@testable import Hallelujah

/// The `lite` rung exists only on songs encoded (or backfilled) after it was
/// added. Asking for it must never fall through to the full-size original.
struct LiteRungResolverTests {
    private let resolver = AudioSourceResolver(proxyBaseURL: URL(string: "https://api.example.com/api")!)

    @Test func liteIsServedWhenTheSongHasIt() throws {
        let song = Song.fixture(audioFile: "a/original.wav", audioVariants: "low.m4a,standard.m4a,high.m4a,lite.m4a")
        let source = try #require(resolver.resolveViaProxy(song: song, targetQuality: .lite))
        #expect(source.quality == .lite)
        #expect(source.url.absoluteString.hasSuffix("a/lite.m4a"))
    }

    @Test func aSongFromBeforeLiteFallsBackToLowNotTheOriginal() throws {
        let song = Song.fixture(audioFile: "a/original.wav", audioVariants: "low.m4a,standard.m4a,high.m4a")
        let source = try #require(resolver.resolveViaProxy(song: song, targetQuality: .lite))
        #expect(source.quality == .low)
        #expect(source.url.absoluteString.hasSuffix("a/low.m4a"))
    }

    @Test func aHigherTargetNeverPicksLite() throws {
        let song = Song.fixture(audioFile: "a/original.wav", audioVariants: "low.m4a,standard.m4a,high.m4a,lite.m4a")
        let source = try #require(resolver.resolveViaProxy(song: song, targetQuality: .standard))
        #expect(source.quality == .standard)
    }
}
