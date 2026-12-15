import Foundation
import Testing
@testable import Hallelujah

/// `SongDTO.downloadable` (backend `docs/features/song-downloads.md`): additive
/// and lenient, so an older server or a bad value never costs the song, and
/// "not told" never hides the Download row.
struct SongDownloadableDTOTests {
    private func decode(_ id: String, _ fields: String) throws -> Song {
        let json = Data("""
        {"data": {"id": "\(id)", "title": "Song", "type": "music", "transcripts": []\(fields)}}
        """.utf8)
        return try JSONDecoder().decode(SongDetailResponseDTO.self, from: json).data.toDomain()
    }

    @Test func readsTrueAndFalse() throws {
        #expect(try decode("dl-yes", #", "downloadable": true"#).downloadable == true)
        let blocked = try decode("dl-no", #", "downloadable": false"#)
        #expect(blocked.downloadable == false)
        #expect(DownloadPermissionStore.shared.isBlocked(songID: "dl-no"))
    }

    @Test func missingOrOddMeansNotTold() throws {
        #expect(try decode("dl-missing", "").downloadable == nil)
        #expect(try decode("dl-odd", #", "downloadable": "yes""#).downloadable == nil)
        #expect(!DownloadPermissionStore.shared.isBlocked(songID: "dl-missing"))
    }

    @Test func onlyProxyLinksAreMarkedForDownload() {
        let proxy = URL(string: "https://proxy.test/api/proxy?path=a%2Fb.m4a")!
        let marked = DownloadEngine.markedForDownload(proxy)
        #expect(marked.absoluteString.hasSuffix("&purpose=download"))
        #expect(DownloadEngine.markedForDownload(marked) == marked)
        let cdn = URL(string: "https://cdn.test/a/b.m4a?Expires=1")!
        #expect(DownloadEngine.markedForDownload(cdn) == cdn)
    }
}
