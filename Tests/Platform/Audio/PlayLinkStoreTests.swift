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

/// A paused queue whose signed links lapsed is refreshed before it plays.
@MainActor
struct LinkExpiryTests {
    @Test func aLapsedLinkIsSeenAsExpired() {
        let now = Date()
        let lapsed = URL(string: "https://cdn.example.com/a/low.m4a?Expires=\(Int(now.timeIntervalSince1970) - 10)&Signature=x")!
        let fresh = URL(string: "https://cdn.example.com/a/low.m4a?Expires=\(Int(now.timeIntervalSince1970) + 3600)&Signature=x")!
        let soon = URL(string: "https://cdn.example.com/a/low.m4a?Expires=\(Int(now.timeIntervalSince1970) + 30)&Signature=x")!
        #expect(AudioEngine.linkHasExpired(lapsed, now: now))
        #expect(!AudioEngine.linkHasExpired(fresh, now: now))
        #expect(AudioEngine.linkHasExpired(soon, now: now)) // inside the 60 s margin
    }

    @Test func proxyAndLocalFilesNeverExpire() {
        #expect(!AudioEngine.linkHasExpired(URL(string: "https://api.example.com/api/proxy?path=a%2Flow.m4a")!))
        #expect(!AudioEngine.linkHasExpired(URL(fileURLWithPath: "/tmp/a.m4a")))
        #expect(!AudioEngine.linkHasExpired(URL(string: "hljenc://song/a")!))
    }
}

/// `drop` makes the next ask for that song go to the server again.
struct PlayLinkDropTests {
    private actor Count { var n = 0; func add() { n += 1 } }

    @Test func droppingALinkAsksAgain() async {
        let count = Count()
        let store = PlayLinkStore { ids in
            await count.add()
            let url = URL(string: "https://cdn.example.com/a/low.m4a?Expires=\(Int(Date().timeIntervalSince1970) + 3600)")!
            return Dictionary(uniqueKeysWithValues: ids.map {
                ($0, PlayLinkStore.Entry(urls: SongAudioURLs(original: nil, low: url, standard: nil, high: nil), validUntil: Date().addingTimeInterval(600)))
            })
        }
        _ = await store.links(for: "a")
        _ = await store.links(for: "a")
        await store.drop("a")
        _ = await store.links(for: "a")
        #expect(await count.n == 2)
    }
}
