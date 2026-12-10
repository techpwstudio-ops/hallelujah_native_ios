import Foundation
import SwiftUI

/// The Sort menu on a user playlist. Sorting is a VIEW: the server orders the
/// pages (`GET /library/user-playlist/:id/songs?sort=`, backend
/// `docs/features/user-playlist-sorting.md`) and nothing about the playlist is
/// saved. The songs are paginated, so the order has to come from the server:
/// sorting here would only sort the pages already loaded.
enum UserPlaylistSort: String, CaseIterable, Sendable, Identifiable {
    /// The playlist's own order (no `sort` sent: the old request, unchanged).
    case playlistOrder = "default"
    case title
    case artist
    case album
    case addedNewest = "added_desc"
    case addedOldest = "added_asc"

    var id: String { rawValue }

    /// The `sort` query value; nil for the playlist's own order.
    var queryValue: String? { self == .playlistOrder ? nil : rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .playlistOrder: "Playlist order"
        case .title: "Title"
        case .artist: "Artist"
        case .album: "Album"
        case .addedNewest: "Date added (newest first)"
        case .addedOldest: "Date added (oldest first)"
        }
    }

    /// The line under a song's title while this sort is on, so the order is
    /// readable (the row normally shows the genre). Nil keeps the normal line.
    func rowSubtitle(for song: Song) -> String? {
        switch self {
        case .artist:
            let line = song.artistLine
            if !line.isEmpty { return line }
            return song.creator?.displayName ?? song.creator?.name ?? ""
        case .album:
            return song.playlistTitles.first ?? ""
        case .playlistOrder, .title, .addedNewest, .addedOldest:
            return nil
        }
    }
}

/// The sort chosen for each playlist, kept on this device only.
struct UserPlaylistSortStore: Sendable {
    private static let keyPrefix = "userPlaylistSort."

    func sort(for playlistID: String?) -> UserPlaylistSort {
        guard let playlistID,
              let raw = UserDefaults.standard.string(forKey: Self.keyPrefix + playlistID),
              let sort = UserPlaylistSort(rawValue: raw) else { return .playlistOrder }
        return sort
    }

    func setSort(_ sort: UserPlaylistSort, for playlistID: String?) {
        guard let playlistID else { return }
        let key = Self.keyPrefix + playlistID
        if sort == .playlistOrder {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(sort.rawValue, forKey: key)
        }
    }
}
