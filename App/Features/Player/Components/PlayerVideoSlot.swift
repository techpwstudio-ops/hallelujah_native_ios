import SwiftUI

/// Everything the artwork pager needs to lay an episode's silent video over its cover.
struct PlayerVideoContext {
    let mode: PlayerVideoModeStore
    let source: PlayerVideoSource
    /// Which rendition to play, and the menu that changes it.
    let quality: VideoQualityStore
    let clock: any AudioClock
    /// The episode the audio engine has loaded. A page of the pager shows video only for this one:
    /// the video follows the audio, so a page the listener has swiped to but the audio has not
    /// reached has no clock to follow.
    let playingSongId: String?
    /// The player is on screen and in front: the app is not in the background and no page is pushed
    /// over it. Sheets do not count, so the video keeps playing under one.
    let isVisible: Bool
    /// The video cannot be played. Called once per attempt.
    let onUnavailable: @MainActor () -> Void
    /// Video is locked behind a subscription for this listener (`PremiumFeature.videoMode`): no
    /// layer, whatever the mode says.
    var isLocked = false
    /// Opens the video full screen in landscape; `nil` draws no expand control.
    var onExpand: (@MainActor () -> Void)? = nil
    /// Hands the open player from a page's layer to the next layer for the same episode.
    /// Shuffle moves the playing episode to another page, which the pager builds afresh; without
    /// this the cover flashes while the new page opens the file again.
    var handoff: PlayerVideoLayerHandoff? = nil
    /// The video is open full screen, which is why `isVisible` is false. The layer then leaves its
    /// player on the handoff for the full-screen layer to take over, instead of releasing it, so
    /// neither entering nor leaving full screen reopens the file (a blank picture for seconds).
    var isHandedToFullScreen = false
}

/// One page's place for the silent video, over its cover: a layer when the listener has chosen
/// video, this episode has one, and the audio is playing this episode; nothing otherwise.
struct PlayerVideoSlot: View {
    let song: Song
    let context: PlayerVideoContext

    /// The three things that must all hold for a video to open. Any one turning false removes the
    /// layer, and that releases the player.
    static func showsLayer(modeShowsVideo: Bool, songHasSource: Bool, isPlayingThisSong: Bool) -> Bool {
        modeShowsVideo && songHasSource && isPlayingThisSong
    }

    var body: some View {
        if !context.isLocked, Self.showsLayer(
            modeShowsVideo: context.mode.showsVideo,
            songHasSource: song.hasVideo,
            isPlayingThisSong: context.playingSongId == song.id
        ) {
            layer
        }
    }

    @ViewBuilder
    private var layer: some View {
        if let choice = context.quality.choice(for: song) {
            layer(choice: choice)
        }
        // Auto is waiting for the first reading of the connection: nothing to draw yet, and not a
        // failure, so no `onUnavailable`.
    }

    @ViewBuilder
    private func layer(choice: VideoQualityChoice) -> some View {
        if let url = context.source.url(for: song, choice: choice) {
            let source = context.source
            PlayerVideoLayer(
                songId: song.id,
                url: url,
                clock: context.clock,
                modeShowsVideo: context.mode.showsVideo,
                isVisible: context.isVisible,
                makeHeaders: { await source.headers() },
                onUnavailable: context.onUnavailable,
                onExpand: context.onExpand,
                qualityMenu: PlayerVideoQualityMenu.Model(store: context.quality, song: song),
                handoff: context.handoff,
                keepsPlayerForFullScreen: context.isHandedToFullScreen
            )
            // Another episode is a new layer. Another quality is not: the layer swaps the file
            // itself, keeping the old picture up until the new one is in step.
            .id(song.id)
        } else {
            // A key that is there but cannot become a URL is a video that is not available.
            let onUnavailable = context.onUnavailable
            Color.clear.task { onUnavailable() }
        }
    }
}
