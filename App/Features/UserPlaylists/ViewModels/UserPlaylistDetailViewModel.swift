import Foundation
import Observation

/// T45 — a signed-in user's own playlist: header, paginated songs, and
/// owner-only admin actions (add/remove songs, rename, delete). Ports
/// `UserPlaylistSongs` (`lib/views/library/user_playlist_songs.dart`).
///
/// `LoadState` mirrors `PlaylistDetailViewModel`'s own enum shape, widened
/// to carry the playlist header alongside the song page: unlike
/// `PlaylistDetailViewModel`, which is handed an already-loaded `Playlist`
/// via init, this screen only ever has an id (`AppRoute.userPlaylistSongs`)
/// and fetches both together through `UserPlaylistSongsPage` — one round
/// trip, no separate `fetchPlaylist(id:)` call.
@Observable
@MainActor
final class UserPlaylistDetailViewModel {
    enum LoadState: Sendable, Equatable {
        case loading
        case loaded(playlist: UserPlaylist, songs: Paginated<Song>)
        case empty(playlist: UserPlaylist)
        case failed
    }

    let playlistID: String?
    private(set) var state: LoadState = .loading
    private(set) var isLoadingMore = false
    private(set) var isOwner = false
    /// Set with `.failed` when the request never got a response (offline,
    /// timed out): "Playlist not found" would be wrong, the playlist exists.
    private(set) var failureMessage: String?
    /// Follow state + share link for the action row (non-owner Follow button, Share).
    let actions: UserPlaylistActionsViewModel?
    /// The Sort menu's choice, remembered per playlist on this device. A view
    /// only: the server orders the pages, the playlist itself never changes.
    private(set) var sort: UserPlaylistSort
    /// True while a new sort order is being fetched (the rows dim meanwhile).
    private(set) var isResorting = false

    private let repository: any UserPlaylistRepository
    private let currentUserStore: CurrentUserStore
    private let logger = AppLogger(category: .content)
    private var loadTask: Task<Void, Never>?
    private var coverPollTask: Task<Void, Never>?
    private let sortStore = UserPlaylistSortStore()

    init(playlistID: String?, container: DependencyContainer = .current) {
        self.playlistID = playlistID
        repository = container.resolve()
        currentUserStore = container.resolve()
        actions = playlistID.map { UserPlaylistActionsViewModel(playlistID: $0, container: container) }
        sort = sortStore.sort(for: playlistID)
    }

    /// Remembers the choice and re-fetches page 1 in the new order. The header
    /// and the old rows stay on screen until the new order arrives (`load`
    /// would drop to `.loading` and blank the page). A page still loading in
    /// the old order is cancelled so it can't be appended to the new one.
    func setSort(_ newSort: UserPlaylistSort) async {
        guard newSort != sort else { return }
        sort = newSort
        sortStore.setSort(newSort, for: playlistID)
        loadTask?.cancel()
        loadTask = nil
        isLoadingMore = false
        guard let playlistID else { return }
        switch state {
        case .loaded, .empty: break
        case .loading, .failed:
            await load(page: 1)
            return
        }
        isResorting = true
        let task = Task {
            do {
                let result = try await repository.fetchSongs(playlistID: playlistID, page: 1, sort: newSort.queryValue)
                guard !Task.isCancelled, sort == newSort else { return }
                state = result.songs.items.isEmpty
                    ? .empty(playlist: result.playlist)
                    : .loaded(playlist: result.playlist, songs: result.songs)
            } catch {
                // Old rows stay; the menu still shows the new choice, so a
                // pull-to-refresh fetches it again.
                logger.warning("playlist \(playlistID) sort \(newSort.rawValue) failed: \(error)")
            }
        }
        loadTask = task
        await task.value
        if loadTask == task { loadTask = nil }
        if sort == newSort { isResorting = false }
    }

    func loadIfNeeded() async {
        guard case .loading = state, loadTask == nil else { return }
        await load(page: 1)
    }

    func refresh() async {
        await load(page: 1)
    }

    /// `users.playlist.updated` — the server finished compositing the cover
    /// after songs were added. Swaps only `image`/`imageVariants` into the
    /// already-loaded header, unlike `refresh()` which drops to `.loading` and
    /// would blank the whole screen (and reset pagination) for a cover change.
    /// Dart gets this for free: the event patches the Realm row and the page
    /// rebuilds off `updateTick` (`user_playlist_songs.dart`).
    func applyCoverUpdate() async {
        guard let playlistID else { return }
        let fresh: UserPlaylist
        do {
            fresh = try await repository.fetchPlaylist(id: playlistID)
        } catch {
            logger.warning("playlist \(playlistID) cover refresh failed: \(error)")
            return
        }
        // Re-read `state` after the await: a refresh may have replaced it.
        // Only assigned when the cover actually changed, so a re-check that
        // finds the same tile doesn't invalidate the whole screen.
        switch state {
        case .loaded(let playlist, let songs):
            let updated = playlist.replacingCover(with: fresh)
            if updated != playlist { state = .loaded(playlist: updated, songs: songs) }
        case .empty(let playlist):
            let updated = playlist.replacingCover(with: fresh)
            if updated != playlist { state = .empty(playlist: updated) }
        case .loading, .failed:
            break
        }
        startCoverPollIfNeeded()
    }

    /// A visibility toggle from any menu: patched in place, no refetch (a
    /// refresh blanks the screen and could read back the old value).
    func applyVisibility(_ visibility: String?) {
        switch state {
        case .loaded(let playlist, let songs):
            state = .loaded(playlist: playlist.replacingVisibility(with: visibility), songs: songs)
        case .empty(let playlist):
            state = .empty(playlist: playlist.replacingVisibility(with: visibility))
        case .loading, .failed:
            break
        }
        actions?.setVisibility(visibility)
    }

    /// Cancels the cover re-checks; the view calls this when it leaves screen.
    func stopCoverPoll() {
        coverPollTask?.cancel()
        coverPollTask = nil
    }

    /// A playlist that has songs but still shows the letter tile is waiting on
    /// its server-built cover. Re-checks on `UserPlaylist.coverPollDelays`
    /// instead of relying on the best-effort `users.playlist.updated` push alone.
    /// Also while songs were just added / removed and the header still shows
    /// the cover it had before (`PlaylistCoverWatch`) — a collage being
    /// rebuilt, which is not a letter tile and so used to go unpolled. That
    /// case covers `.empty` too: removing the last song swaps the collage for
    /// the letter tile.
    private var hasCoverPending: Bool {
        switch state {
        case .loaded(let playlist, _):
            return PlaylistCoverWatch.shared.isPending(playlistID: playlist.id, image: playlist.image)
                || DefaultThumbnail.isLetterTile(path: playlist.image)
        case .empty(let playlist):
            return PlaylistCoverWatch.shared.isPending(playlistID: playlist.id, image: playlist.image)
        case .loading, .failed:
            return false
        }
    }

    /// Songs were added to / removed from this playlist somewhere: re-check
    /// until the rebuilt cover lands.
    func coverRebuildExpected(playlistID id: String) {
        guard id == playlistID else { return }
        startCoverPollIfNeeded()
    }

    private func startCoverPollIfNeeded() {
        guard coverPollTask == nil, hasCoverPending else { return }
        coverPollTask = Task { [weak self] in
            for delay in UserPlaylist.coverPollDelays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                await self.applyCoverUpdate()
                if !self.hasCoverPending { break }
            }
            // A cancelled run was already cleared (and maybe replaced) by
            // `stopCoverPoll()`; only a run that finished on its own clears itself.
            if !Task.isCancelled { self?.coverPollTask = nil }
        }
    }

    func loadMore() {
        guard let playlistID, case .loaded(let playlist, let page) = state, page.hasMore, loadTask == nil else { return }
        isLoadingMore = true
        loadTask = Task {
            defer {
                isLoadingMore = false
                loadTask = nil
            }
            do {
                let next = try await repository.fetchSongs(playlistID: playlistID, page: page.page + 1, sort: sort.queryValue)
                // The sort changed while this page was in flight.
                guard !Task.isCancelled else { return }
                state = .loaded(playlist: playlist, songs: Paginated(
                    items: page.items + next.songs.items, page: next.songs.page, perPage: next.songs.perPage,
                    total: next.songs.total, totalPages: next.songs.totalPages, hasMore: next.songs.hasMore
                ))
            } catch {
                logger.warning("playlist \(playlistID) page \(page.page + 1) failed: \(error)")
                // Leaves the already-loaded rows on screen; the user's own
                // scroll-triggered retry (calling `loadMore()` again) can
                // try once more.
            }
        }
    }

    /// `detachSongs` plus a full reload — `UserPlaylistRepository`'s own doc
    /// comment is why this doesn't try to reconcile a mutated playlist in
    /// place instead.
    func removeSong(id: String) async {
        guard let playlistID else { return }
        do {
            try await repository.detachSongs(playlistID: playlistID, songIDs: [id])
            await refresh()
        } catch {
            logger.warning("remove song \(id) from playlist \(playlistID) failed: \(error)")
        }
    }

    /// Whether the delete succeeded, so the view only pops on success.
    func deletePlaylist() async -> Bool {
        guard let playlistID else { return false }
        do {
            try await repository.deletePlaylist(id: playlistID)
            return true
        } catch {
            logger.warning("delete playlist \(playlistID) failed: \(error)")
            return false
        }
    }

    private func load(page: Int) async {
        guard let playlistID else {
            // No id to fetch with — defensive, matches
            // `GenreSongsViewModel.loadMoreSongs()`'s identical nil-id
            // guard. `.failed` rather than spinning forever: unlike that
            // view model's bare item list, `LoadState` here has no "loaded,
            // no playlist" case to fall into, so this is the closest
            // equivalent "stop and let the view show a retry" state.
            state = .failed
            return
        }
        state = .loading
        failureMessage = nil
        loadTask = Task {
            defer { loadTask = nil }
            do {
                let result = try await repository.fetchSongs(playlistID: playlistID, page: page, sort: sort.queryValue)
                // Replaced by a load in another sort order.
                guard !Task.isCancelled else { return }
                isOwner = result.playlist.isOwned(by: await currentUserStore.user?.id)
                actions?.setVisibility(result.playlist.visibility)
                if !isOwner { await actions?.loadFollowState() }
                state = result.songs.items.isEmpty
                    ? .empty(playlist: result.playlist)
                    : .loaded(playlist: result.playlist, songs: result.songs)
            } catch {
                if Task.isCancelled { return }
                logger.warning("playlist \(playlistID) page \(page) failed: \(error)")
                if UserFacingError.isTransportFailure(error) {
                    failureMessage = UserFacingError.message(for: error)
                }
                state = .failed
            }
        }
        await loadTask?.value
        startCoverPollIfNeeded()
    }
}
