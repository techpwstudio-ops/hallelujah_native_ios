import Foundation
import Testing
@testable import Hallelujah

/// Play-time links: one request covers a song and the next few, a second
/// caller never makes a second request, a slow server costs at most the wait
/// limit, and an expired link is asked for again.
struct PlayLinkStoreTests {
    private actor Calls {
        var batches: [[String]] = []
        func add(_ ids: [String]) { batches.append(ids) }
    }

    private static func signed(_ name: String, expiresIn seconds: TimeInterval = 3600) -> URL {
        URL(string: "https://cdn.example.com/a/\(name).m4a?Expires=\(Int(Date().timeIntervalSince1970 + seconds))&Signature=x")!
    }

    private static func entry(validFor seconds: TimeInterval = 600) -> PlayLinkStore.Entry {
        PlayLinkStore.Entry(
            urls: SongAudioURLs(original: nil, low: signed("low"), standard: signed("standard"), high: signed("high")),
            validUntil: Date().addingTimeInterval(seconds)
        )
    }

    @Test func oneRequestCoversTheSongAndTheNextOnes() async {
        let calls = Calls()
        let store = PlayLinkStore { ids in
            await calls.add(ids)
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, Self.entry()) })
        }
        #expect(await store.links(for: "a", upcoming: ["b", "c"]) != nil)
        #expect(await store.links(for: "b") != nil)
        #expect(await store.links(for: "c") != nil)
        #expect(await calls.batches == [["a", "b", "c"]])
    }

    @Test func aBatchNeverPassesTheEndpointCap() async {
        let calls = Calls()
        let store = PlayLinkStore { ids in
            await calls.add(ids)
            return [:]
        }
        _ = await store.links(for: "s0", upcoming: (1...20).map { "s\($0)" })
        #expect(await calls.batches.first?.count == PlayLinkStore.maxBatch)
    }

    @Test func aSlowServerFallsBackWithinTheWaitLimit() async {
        let store = PlayLinkStore(waitLimit: .milliseconds(100)) { ids in
            try await Task.sleep(for: .seconds(2))
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, Self.entry()) })
        }
        let started = Date()
        let urls = await store.links(for: "a")
        #expect(urls == nil)
        #expect(Date().timeIntervalSince(started) < 1.5)
    }

    @Test func aFailureGivesNilAndIsAskedAgainNextTime() async {
        let calls = Calls()
        let store = PlayLinkStore { ids in
            await calls.add(ids)
            throw URLError(.notConnectedToInternet)
        }
        #expect(await store.links(for: "a") == nil)
        #expect(await store.links(for: "a") == nil)
        #expect(await calls.batches.count == 2)
    }

    @Test func anExpiredEntryIsAskedForAgain() async {
        let calls = Calls()
        let store = PlayLinkStore { ids in
            await calls.add(ids)
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, Self.entry(validFor: -1)) })
        }
        _ = await store.links(for: "a")
        _ = await store.links(for: "a")
        #expect(await calls.batches.count == 2)
    }

    @Test func refusedSongsAreMissingNotErrors() throws {
        let json = """
        {"success":true,"data":{"links":{"a":{"audioUrls":{"low":"https://cdn.example.com/a/low.m4a?Expires=9999999999","standard":null,"high":null,"original":null},
        "validUntil":"2099-01-01T00:00:00.000Z"}},"refused":["b"]}}
        """
        let decoded = try JSONDecoder().decode(PlayLinksResponseDTO.self, from: Data(json.utf8))
        let entries = decoded.entries()
        #expect(entries.keys.sorted() == ["a"])
        #expect(entries["a"]?.urls.low?.host == "cdn.example.com")
        #expect(entries["a"]?.validUntil == PlayLinksResponseDTO.parseDate("2099-01-01T00:00:00Z"))
    }

    @Test func theResolverPlaysAPlayLinkWithoutTheProxy() throws {
        let resolver = AudioSourceResolver(proxyBaseURL: URL(string: "https://api.example.com/api")!)
        let song = Song.fixture(audioFile: "a/original.wav", audioVariants: "low.m4a,standard.m4a,high.m4a")
        #expect(!resolver.hasUsableListLink(song: song, targetQuality: .standard))
        let source = try #require(resolver.resolvePresigned(urls: Self.entry().urls, duration: 200, targetQuality: .standard))
        #expect(source.quality == .standard)
        #expect(!source.requiresAuthHeader)
    }

    @Test func theEndpointEncodesIdsAsOneCommaList() {
        #expect(Endpoint.playLinks(ids: ["a1", "b2"]).path == "/play-links?ids=a1,b2")
    }
}
