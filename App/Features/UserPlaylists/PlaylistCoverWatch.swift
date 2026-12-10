import Foundation

extension Notification.Name {
    /// Posted (on the main actor) when songs were added to or removed from a
    /// user playlist, so its collage is about to be rebuilt by the server.
    /// `object` is the playlist id.
    static let userPlaylistCoverRebuildExpected = Notification.Name("Hallelujah.userPlaylistCoverRebuildExpected")
}

/// Remembers which user playlists are waiting on a rebuilt cover.
///
/// Adding or removing songs makes the backend rebuild the playlist's collage
/// in a queue job (`user-playlist.generateImage`), seconds after the attach /
/// detach request has already answered with the OLD cover. The new cover
/// always lands under a NEW S3 key, and the only notice the handset gets is a
/// best-effort silent push (`users.playlist.updated`) that iOS throttles or
/// drops. The re-check that existed only covered a brand-new playlist still
/// showing its letter tile, so an existing playlist whose collage changed kept
/// the old picture until some other playlist action (create / delete /
/// visibility) happened to reload the list.
///
/// So the attach / detach call records the cover it was answered with here,
/// and every screen showing that playlist treats it as "cover pending" until
/// it reads back a different `image`, or `UserPlaylist.coverPollDelays` has
/// run out (an edit that leaves the first four covers unchanged never gets a
/// new image, and must not be polled forever).
@MainActor
final class PlaylistCoverWatch {
    static let shared = PlaylistCoverWatch()

    private struct Entry {
        /// The cover the attach / detach response still carried.
        let staleImage: String?
        let expiresAt: Date
    }

    private var entries: [String: Entry] = [:]

    /// A little longer than one full run of `UserPlaylist.coverPollDelays`
    /// (~75s), so a poll that starts a moment late still sees the entry.
    private static let lifetime: TimeInterval = 90

    /// Songs were attached to / detached from `playlistID`; `staleImage` is
    /// the `image` the response carried (the cover the job will replace).
    func expectRebuild(playlistID: String, staleImage: String?) {
        // Same normalisation the DTOs apply, so the comparison below matches.
        let trimmed = staleImage?.trimmingCharacters(in: .whitespaces)
        let stale = (trimmed?.isEmpty ?? true) || ["null", "undefined"].contains(trimmed?.lowercased() ?? "") ? nil : trimmed
        entries[playlistID] = Entry(staleImage: stale, expiresAt: Date().addingTimeInterval(Self.lifetime))
        NotificationCenter.default.post(name: .userPlaylistCoverRebuildExpected, object: playlistID)
    }

    /// Whether a screen that currently shows `image` for `playlistID` should
    /// keep re-checking. Clears the entry once the cover changed or it expired.
    func isPending(playlistID: String, image: String?) -> Bool {
        guard let entry = entries[playlistID] else { return false }
        if Date() >= entry.expiresAt || image != entry.staleImage {
            entries[playlistID] = nil
            return false
        }
        return true
    }
}
