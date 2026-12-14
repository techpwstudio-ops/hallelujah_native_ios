import Foundation

/// Opens an `EmetAppAction` — the thing Emet found or the user tapped on one
/// of Emet's cards. Content goes through `DeepLinkService.openShareable`,
/// the same code a notification tap or a share link uses, so a song plays,
/// a creator / podcast opens its page and an album / season / company
/// playlist opens its song list exactly as everywhere else in the app.
///
/// Pushes land on the tab the user is on (usually Emet), so Back returns to
/// the chat. Tab switches leave the chat's stack alone.
@MainActor
enum EmetActionRouter {
    static func open(_ action: EmetAppAction, coordinator: AppNavigationCoordinator) {
        switch action.kind {
        case .song:
            guard let id = action.id else { return }
            Task { await DeepLinkService.shared.playSong(id: id) }

        case .creator, .userPlaylist:
            guard let id = action.id else { return }
            DeepLinkService.shared.openShareable(
                shareableType: action.kind.rawValue,
                item: ["id": id],
                coordinator: coordinator
            )

        case .playlist, .companyPlaylist:
            guard let id = action.id else { return }
            var item: [String: Any] = ["id": id, "title": action.title]
            if let image = action.image { item["image"] = image }
            if let variants = action.imageVariants { item["imageVariants"] = variants }
            if let count = action.songsCount { item["songsCount"] = count }
            if let creatorID = action.creatorID { item["creatorId"] = creatorID }
            DeepLinkService.shared.openShareable(
                shareableType: action.kind.rawValue,
                item: item,
                coordinator: coordinator
            )

        case .bible:
            guard let book = action.bookNumber, let chapter = action.chapterNumber else { return }
            // Not `resetToRoot`: that would also close the chat the user is in.
            coordinator.dismissFullScreen()
            coordinator.popToRoot(in: .read)
            coordinator.selectedTab = .read
            var item: [String: Any] = ["bookNumber": book, "chapterNumber": chapter]
            if let verse = action.verseNumber { item["verseNumber"] = verse }
            ReaderVerseOpener.open(from: item)

        case .search:
            openSearch(query: action.query, coordinator: coordinator)

        case .screen:
            openScreen(action.screen ?? "", query: action.query, coordinator: coordinator)
        }
    }

    private static func openSearch(query: String?, coordinator: AppNavigationCoordinator) {
        let text = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            coordinator.selectedTab = .search
            return
        }
        // `tags` carries the opening query outside select mode
        // (`AppShellView`'s `.contentSearch` case).
        coordinator.push(.contentSearch(userPlaylistID: nil, tags: [text], checkedContent: [], isSelect: false))
    }

    /// Keys are `SCREENS` in gs_nh_backend `openAppScreen.tool.js`.
    private static func openScreen(_ key: String, query: String?, coordinator: AppNavigationCoordinator) {
        switch key {
        case "home": coordinator.selectedTab = .home
        case "search": openSearch(query: query, coordinator: coordinator)
        case "emet": coordinator.selectedTab = .aiAssistant
        case "library": coordinator.selectedTab = .library
        case "bible": coordinator.selectedTab = .read
        case "settings": coordinator.push(.settings)
        case "profile": coordinator.push(.profile)
        case "notificationSettings": coordinator.push(.notificationSettings)
        case "subscription": coordinator.push(.subscriptionPlans)
        case "familyMembers": coordinator.push(.manageFamilyMembers)
        case "contentLanguage":
            coordinator.push(.contentLanguage(label: String(localized: "Choose Content Language"), canPop: true))
        case "appLanguage": coordinator.push(.appLanguage)
        case "help": coordinator.push(.helpSupportDashboard)
        case "faqs": coordinator.push(.faqs)
        case "feedback": coordinator.push(.feedback)
        case "podcasts": coordinator.push(.episodes)
        case "genres": coordinator.push(.genreSearch)
        case "downloads": coordinator.push(.downloads(type: "music"))
        case "likedSongs":
            coordinator.push(.favouriteSongs(type: "music", label: String(localized: "Liked Music"), asset: "liked_musics"))
        case "likedEpisodes":
            coordinator.push(.favouriteSongs(type: "episode", label: String(localized: "Liked Episodes"), asset: "liked_episode"))
        case "followedArtists": coordinator.push(.favouriteArtists(songType: "music"))
        case "followedPodcasts": coordinator.push(.favouriteArtists(songType: "episode"))
        case "emetHistory": coordinator.push(.aiHistory)
        case "createPlaylist": coordinator.push(.createPlaylist(userPlaylistID: nil, songType: nil, songID: nil))
        case "nowPlaying":
            if coordinator.isPlaybackActive {
                coordinator.presentPlayer()
            } else {
                ToastCenter.shared.show(String(localized: "Nothing is playing right now."))
            }
        default:
            // A screen this build doesn't know (a newer server): do nothing
            // rather than guess.
            break
        }
    }
}
