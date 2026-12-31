import SwiftUI

/// The cards under an Emet reply for what it opened or found: a verse, a
/// screen, songs, episodes, albums, playlists, podcasts. Each row opens
/// through `EmetActionRouter`, the same code the auto-open uses.
struct EmetActionCards: View {
    let result: EmetAppActionResult

    @Environment(AppNavigationCoordinator.self) private var coordinator
    @State private var audioEngine: AudioEngine = DependencyContainer.current.resolve()

    private static let artworkSize: CGFloat = 44
    private static let cardRadius: CGFloat = 14

    var body: some View {
        let cards = result.cards
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(cards.enumerated()), id: \.element.cardID) { index, action in
                if let heading = heading(for: action, previous: index > 0 ? cards[index - 1] : nil) {
                    Text(heading)
                        .font(AIColors.font(11, .semibold))
                        .tracking(0.6)
                        .foregroundStyle(AIColors.white54)
                        .padding(.horizontal, 12)
                        .padding(.top, index == 0 ? 10 : 14)
                        .padding(.bottom, 4)
                }
                row(action)
                if index < cards.count - 1 {
                    Rectangle()
                        .fill(AIColors.white12)
                        .frame(height: 0.5)
                        .padding(.leading, 12 + Self.artworkSize + 12)
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AIColors.fill)
        .clipShape(RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)
                .strokeBorder(AIColors.white12, lineWidth: 0.8)
        }
        .padding(.bottom, 10)
    }

    /// A heading only where the group changes; the first block of direct
    /// matches has none.
    private func heading(for action: EmetAppAction, previous: EmetAppAction?) -> String? {
        guard action.group != previous?.group else { return nil }
        switch action.group {
        case "related": return String(localized: "Related")
        case "suggestion": return String(localized: "You may like")
        default: return previous == nil ? nil : String(localized: "More matches")
        }
    }

    private func row(_ action: EmetAppAction) -> some View {
        Button {
            // The song already loaded in the player: the row is its play /
            // pause button, the same toggle as the mini player. Any other
            // song (or a different kind of card) opens as before.
            if isCurrentSong(action) {
                audioEngine.togglePlayPause()
            } else {
                EmetActionRouter.open(action, coordinator: coordinator)
            }
        } label: {
            HStack(spacing: 12) {
                leading(action)
                VStack(alignment: .leading, spacing: 2) {
                    Text(action.title.isEmpty ? fallbackTitle(action) : action.title)
                        .font(AIColors.font(14, .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                    if let subtitle = subtitle(action) {
                        Text(subtitle)
                            .font(AIColors.font(12))
                            .foregroundStyle(AIColors.white54)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                trailing(action)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityText(action)))
    }

    private func isCurrentSong(_ action: EmetAppAction) -> Bool {
        guard action.kind == .song, let id = action.id, !id.isEmpty else { return false }
        return audioEngine.currentSong?.id == id
    }

    @ViewBuilder
    private func trailing(_ action: EmetAppAction) -> some View {
        if action.kind == .song {
            let current = isCurrentSong(action)
            let loading = current && audioEngine.status == .loading
            ZStack {
                if loading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.white)
                } else {
                    Image(systemName: current && audioEngine.intendsToPlay ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 28, height: 28)
            .animation(.easeInOut(duration: 0.2), value: current && audioEngine.intendsToPlay)
            .animation(.easeInOut(duration: 0.2), value: loading)
        } else {
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AIColors.white38)
        }
    }

    @ViewBuilder
    private func leading(_ action: EmetAppAction) -> some View {
        if let url = artworkURL(action) {
            ArtworkView(
                url: url,
                width: Self.artworkSize,
                height: Self.artworkSize,
                cornerRadius: action.kind == .creator ? Self.artworkSize / 2 : 6
            )
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AIColors.darkFill)
                Image(systemName: symbol(action))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(AIColors.white70)
            }
            .frame(width: Self.artworkSize, height: Self.artworkSize)
        }
    }

    private func artworkURL(_ action: EmetAppAction) -> URL? {
        guard let image = action.image, !image.isEmpty else { return nil }
        return ArtworkURLResolver().resolve(path: image, variant: .sm, allowedVariants: action.imageVariants)
    }

    private func symbol(_ action: EmetAppAction) -> String {
        switch action.kind {
        case .bible: "book.fill"
        case .search: "magnifyingglass"
        case .screen: "arrow.up.forward.app"
        case .creator: action.songType == "episode" ? "mic.fill" : "person.fill"
        case .song: action.songType == "episode" ? "mic.fill" : "music.note"
        case .playlist, .companyPlaylist, .userPlaylist: "music.note.list"
        }
    }

    private func fallbackTitle(_ action: EmetAppAction) -> String {
        switch action.kind {
        case .search: action.query ?? String(localized: "Search")
        case .bible: action.reference ?? String(localized: "Bible")
        default: String(localized: "Open")
        }
    }

    private func subtitle(_ action: EmetAppAction) -> String? {
        if let subtitle = action.subtitle, !subtitle.isEmpty { return subtitle }
        switch action.kind {
        case .bible: return String(localized: "Open in Bible")
        case .search: return String(localized: "Search in Hallelujah")
        case .screen: return String(localized: "Open")
        case .creator: return action.songType == "episode" ? String(localized: "Podcast") : String(localized: "Artist")
        case .song: return action.songType == "episode" ? String(localized: "Episode") : String(localized: "Song")
        case .playlist: return action.songType == "episode" ? String(localized: "Season") : String(localized: "Album")
        case .companyPlaylist, .userPlaylist: return String(localized: "Playlist")
        }
    }

    private func accessibilityText(_ action: EmetAppAction) -> String {
        let title = action.title.isEmpty ? fallbackTitle(action) : action.title
        return [title, subtitle(action)].compactMap { $0 }.joined(separator: ", ")
    }
}
