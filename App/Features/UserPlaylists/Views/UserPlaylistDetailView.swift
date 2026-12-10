import SwiftUI

/// Ports `UserPlaylistSongs` (`lib/views/library/user_playlist_songs.dart`):
/// a square full-bleed hero (scrim stops 0 / 0.35 / 0.7 / 1.0 to black, a
/// "more" menu top-right), an info block (title `headlineSmall`, visibility
/// glyph + "<Visibility> · <duration>" in `labelSmall` white60, an action row
/// with owner-only "add songs", Shuffle and Play), then the song list (8pt
/// side padding; the song menu offers remove-from-playlist for the owner).
/// The info block and the first 8 rows ease in (fade + slide, staggered over
/// 750ms like `_entranceController`). Empty states: "Playlist not found",
/// spinner, "No songs yet".
/// Non-owners get the Follow button (`FollowButton`: add-circle / green
/// check-circle, 30pt, unfollow leaves the page); everyone gets Share.
///
struct UserPlaylistDetailView: View {
    @State private var viewModel: UserPlaylistDetailViewModel
    @State private var queueController: QueueController = DependencyContainer.current.resolve()
    @State private var audioEngine: AudioEngine = DependencyContainer.current.resolve()
    @State private var eventBus: RealtimeEventBus = DependencyContainer.current.resolve()
    @State private var menuTarget: UserPlaylistMenuTarget?
    @State private var isSharePresented = false
    @State private var showsCollapsedTitle = false

    @Environment(AppNavigationCoordinator.self) private var coordinator
    @Environment(\.toastCenter) private var toastCenter

    private static let staggerCount = 8

    init(playlistID: String?) {
        _viewModel = State(initialValue: UserPlaylistDetailViewModel(playlistID: playlistID))
    }

    /// The header's own playlist, pulled out of `LoadState`.
    private var playlist: UserPlaylist? {
        switch viewModel.state {
        case .loaded(let playlist, _): playlist
        case .empty(let playlist): playlist
        case .loading, .failed: nil
        }
    }

    private var songs: [Song] {
        if case .loaded(_, let page) = viewModel.state { return page.items }
        return []
    }

    var body: some View {
        Group {
            switch viewModel.state {
            case .loading:
                ParitySpinner(fills: true).frame(maxHeight: .infinity)
            case .failed:
                ParityEmptyText(text: viewModel.failureMessage.map { LocalizedStringKey($0) } ?? "Playlist not found")
                    .frame(maxHeight: .infinity)
            case .empty(let playlist):
                scroll(playlist: playlist, page: nil)
            case .loaded(let playlist, let page):
                scroll(playlist: playlist, page: page)
            }
        }
        .background(Color.black)
        .ignoresSafeArea(.container, edges: .top)
        .coordinateSpace(name: "playlistScroll")
        .onPreferenceChange(UserPlaylistHeroMaxYKey.self) { maxY in
            // `offset > expandedHeight - kToolbarHeight - 40`.
            let shouldShow = maxY < 150
            if shouldShow != showsCollapsedTitle { showsCollapsedTitle = shouldShow }
        }
        .appNavigationBarBackground(isVisible: showsCollapsedTitle)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationTitle("")
        .toolbar {
            if let playlist {
                ToolbarItem(placement: .principal) {
                    Text(playlist.title)
                        .font(.custom(Typography.fontFamily, size: 16).weight(.semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .opacity(showsCollapsedTitle ? 1 : 0)
                        .animation(.easeInOut(duration: 0.22), value: showsCollapsedTitle)
                }
                ToolbarItem(placement: .primaryAction) {
                    ParityIconButton(systemName: "ellipsis", rotation: 90, tooltip: "More") {
                        menuTarget = UserPlaylistMenuTarget(id: playlist.id, title: playlist.title, artworkURL: artworkURL(for: playlist))
                    }
                }
            }
        }
        .task { await viewModel.loadIfNeeded() }
        .onDisappear { viewModel.stopCoverPoll() }
        .onReceive(NotificationCenter.default.publisher(for: .userPlaylistCoverRebuildExpected)) { note in
            guard let id = note.object as? String else { return }
            viewModel.coverRebuildExpected(playlistID: id)
        }
        // `users.playlist.updated`: the server-composited cover has landed.
        .onChange(of: eventBus.playlistUpdateCount) { _, _ in
            guard let id = viewModel.playlistID, eventBus.lastUpdatedPlaylistID == id else { return }
            Task { await viewModel.applyCoverUpdate() }
        }
        .userPlaylistMenu(
            target: $menuTarget,
            onDeleted: { coordinator.pop() },
            onChanged: { Task { await viewModel.refresh() } },
            onUnfollowed: { _ in coordinator.pop() }
        )
        .appSheet(isPresented: $isSharePresented, detents: [.large]) {
            if let playlist {
                ShareSheetView(
                    target: .userPlaylist(id: playlist.id),
                    title: playlist.title,
                    subtitle: nil,
                    artworkURL: artworkURL(for: playlist)
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .userPlaylistVisibilityDidChange)) { note in
            guard (note.object as? String) == viewModel.playlistID else { return }
            viewModel.applyVisibility(note.userInfo?["visibility"] as? String)
        }
        // Songs added from the search page pushed by "+".
        .onReceive(NotificationCenter.default.publisher(for: .userPlaylistSongsDidChange)) { note in
            guard (note.object as? String) == viewModel.playlistID else { return }
            Task { await viewModel.refresh() }
        }
    }

    private func artworkURL(for playlist: UserPlaylist) -> URL? {
        ArtworkURLResolver().resolve(
            path: playlist.image,
            variant: .lg,
            allowedVariants: playlist.imageVariants,
            fallbackName: playlist.title
        )
    }

    private func scroll(playlist: UserPlaylist, page: Paginated<Song>?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ParityHeroImage(
                    url: ArtworkURLResolver().resolve(
                        path: playlist.image,
                        variant: .lg,
                        allowedVariants: playlist.imageVariants,
                        fallbackName: playlist.title
                    ),
                    aspect: 1,
                    stops: ParityHeroImage.playlistStops
                )
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: UserPlaylistHeroMaxYKey.self,
                            value: proxy.frame(in: .named("playlistScroll")).maxY
                        )
                    }
                )

                // Native-only tablet/Mac adaptation: the hero stays full
                // bleed (`ParityHeroImage`), the info block and songs sit in
                // a readable column.
                info(playlist: playlist)
                    .readableContentWidth()
                    .parityEntrance(delay: 0.0375, duration: 0.375, offset: 28)

                if let page {
                    songList(page: page)
                        .readableContentWidth()
                } else {
                    ParityEmptyText(text: "No songs yet")
                }
                Color.clear.frame(height: 16)
            }
        }
        .refreshable { await viewModel.refresh() }
    }

    // MARK: - Info

    private func info(playlist: UserPlaylist) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(playlist.title)
                .typography(ParityHeroText.headlineSmall)
                .foregroundStyle(Color.white)

            Spacer().frame(height: 6)
            if let ownerName = playlist.ownerName, !ownerName.isEmpty {
                Text(ownerName)
                    .typography(ParityHeroText.labelMedium)
                    .foregroundStyle(ParityColor.white60)
            }
            Spacer().frame(height: 8)

            HStack(spacing: 4) {
                Image(systemName: shownVisibility(of: playlist) == "public" ? "globe" : "lock.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(ParityColor.white60)
                Text(visibilityLine(for: playlist))
                    .typography(ParityHeroText.labelSmall)
                    .foregroundStyle(ParityColor.white60)
            }

            Spacer().frame(height: 4)

            HStack(spacing: 0) {
                if viewModel.isOwner {
                    ParityIconButton(systemName: "plus.circle", size: 24, tooltip: "Add songs", hitSize: 40) {
                        coordinator.push(.contentSearch(
                            userPlaylistID: playlist.id, tags: [], checkedContent: [], isSelect: true
                        ))
                    }
                }
                if !viewModel.isOwner, let actions = viewModel.actions {
                    followButton(actions: actions)
                }
                ParityIconButton(systemName: "square.and.arrow.up", size: 22, tooltip: "Share", hitSize: 40) {
                    isSharePresented = true
                }
                sortMenu
                Spacer(minLength: 0)
                ParityShuffleButton(isOn: queueController.isShuffled) {
                    Task { await queueController.toggleShuffle() }
                }
                Spacer().frame(width: 4)
                ParityPlayPauseButton(isPlaying: isPlaying) { togglePlayback() }
                    .opacity(songs.isEmpty ? 0.5 : 1)
            }

            Spacer().frame(height: 8)
        }
        .padding(.leading, Dimens.screenPaddingAll * 2)
        .padding(.trailing, Dimens.screenPaddingAll * 2)
        .padding(.top, 6)
    }

    /// Sort: a view only. The server orders every page, the choice is kept per
    /// playlist on this device, and Play / a row tap queue the order shown.
    private var sortMenu: some View {
        Menu {
            Picker(selection: Binding(
                get: { viewModel.sort },
                set: { newSort in Task { await viewModel.setSort(newSort) } }
            )) {
                ForEach(UserPlaylistSort.allCases) { option in
                    Text(option.label).tag(option)
                }
            } label: {
                Text("Sort")
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 20))
                .foregroundStyle(viewModel.sort == .playlistOrder ? Color.white : ParityColor.yellow500)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Sort"))
        .accessibilityValue(Text(viewModel.sort.label))
    }

    /// `FollowButton`: `Icons.add_circle_outline` / green `Icons.check_circle`,
    /// size 30. Following has no confirmation here (the menu row confirms);
    /// unfollowing from the page closes it, like Dart.
    private func followButton(actions: UserPlaylistActionsViewModel) -> some View {
        Button {
            Task {
                switch await actions.toggleFollow() {
                case .followed(let message):
                    toastCenter.show(message)
                case .unfollowed(let message):
                    toastCenter.show(message)
                    coordinator.pop()
                case .failed(let message):
                    toastCenter.show(message)
                }
            }
        } label: {
            Image(systemName: actions.isFollowing ? "checkmark.circle.fill" : "plus.circle")
                .font(.system(size: 30))
                .foregroundStyle(actions.isFollowing ? Color.green : Color.white)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(actions.isBusy)
        .accessibilityLabel(actions.isFollowing ? "Remove from library" : "Add to library")
    }

    private func shownVisibility(of playlist: UserPlaylist) -> String? {
        UserPlaylistVisibilityOverrides.shared.resolve(playlist.visibility, for: playlist.id)
    }

    private func visibilityLine(for playlist: UserPlaylist) -> String {
        let visibility = (shownVisibility(of: playlist) ?? "").parityCapitalized
        return visibility + " \u{00B7} " + parityDurationText(playlist.duration)
    }

    // MARK: - Playback

    private func attribution(playlist: UserPlaylist) -> QueueAttribution {
        QueueAttribution(playerType: .userPlaylist, id: playlist.id, title: playlist.title)
    }

    private var isThisPlaylistQueueActive: Bool {
        guard let playlist else { return false }
        return queueController.queue?.source.playerID == attribution(playlist: playlist).playerID
    }

    private var isPlaying: Bool {
        isThisPlaylistQueueActive && audioEngine.status == .playing
    }

    private func togglePlayback() {
        if isThisPlaylistQueueActive {
            togglePlayPause()
            return
        }
        play(startIndex: 0)
    }

    private func togglePlayPause() {
        if audioEngine.status == .playing {
            audioEngine.pause()
        } else {
            audioEngine.resume()
        }
    }

    /// Matches `PlayerBloc`'s `PlaySongEvent` early-return: tapping the row of
    /// the song already playing in THIS playlist's queue toggles play/pause.
    private func play(song: Song) {
        if isThisPlaylistQueueActive, queueController.queue?.currentSong?.id == song.id {
            togglePlayPause()
            return
        }
        guard let startIndex = songs.firstIndex(where: { $0.id == song.id }) else { return }
        play(startIndex: startIndex)
    }

    private func play(startIndex: Int) {
        guard let playlist, !songs.isEmpty else { return }
        let songsToPlay = songs
        Task {
            await queueController.play(songs: songsToPlay, startIndex: startIndex, source: attribution(playlist: playlist))
            coordinator.presentPlayer()
        }
    }

    // MARK: - Songs

    private func songList(page: Paginated<Song>) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(page.items.enumerated()), id: \.element.id) { index, song in
                row(song: song, index: index)
                    .onAppear {
                        guard index >= page.items.count - 2 else { return }
                        viewModel.loadMore()
                    }
            }
            if viewModel.isLoadingMore {
                ParitySpinner()
            }
        }
        .padding(.horizontal, Dimens.screenPaddingAll)
        .opacity(viewModel.isResorting ? 0.4 : 1)
        .animation(.easeInOut(duration: 0.2), value: viewModel.isResorting)
    }

    @ViewBuilder
    private func row(song: Song, index: Int) -> some View {
        let item = CreatorSongRow(
            song: song,
            userPlaylistID: viewModel.isOwner ? playlist?.id : nil,
            subtitleOverride: viewModel.sort.rowSubtitle(for: song)
        ) {
            play(song: song)
        }
        if index < Self.staggerCount {
            let start = min(max(0.2 + Double(index) * 0.07, 0), 0.75)
            item.parityEntrance(delay: start * 0.75, duration: 0.32 * 0.75, offset: 13)
        } else {
            item
        }
    }
}

private struct UserPlaylistHeroMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
