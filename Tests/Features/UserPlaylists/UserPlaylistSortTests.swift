import Foundation
import Testing
@testable import Hallelujah

struct UserPlaylistSortTests {
    @Test func playlistOrderSendsNoSort() {
        #expect(UserPlaylistSort.playlistOrder.queryValue == nil)
        #expect(Endpoint.userPlaylistSongs(playlistId: "p1", page: 2).path == "/library/user-playlist/p1/songs?page=2")
    }

    @Test func otherSortsSendTheServerValue() {
        #expect(UserPlaylistSort.addedNewest.queryValue == "added_desc")
        #expect(UserPlaylistSort.addedOldest.queryValue == "added_asc")
        #expect(
            Endpoint.userPlaylistSongs(playlistId: "p1", page: 1, sort: "title").path
                == "/library/user-playlist/p1/songs?page=1&sort=title"
        )
    }

    @Test func storeRemembersPerPlaylistAndClearsOnDefault() {
        let store = UserPlaylistSortStore()
        let id = "sort-test-\(UUID().uuidString)"
        let other = "sort-test-\(UUID().uuidString)"
        #expect(store.sort(for: id) == .playlistOrder)
        store.setSort(.artist, for: id)
        #expect(store.sort(for: id) == .artist)
        #expect(store.sort(for: other) == .playlistOrder)
        store.setSort(.playlistOrder, for: id)
        #expect(store.sort(for: id) == .playlistOrder)
        #expect(store.sort(for: nil) == .playlistOrder)
    }
}
