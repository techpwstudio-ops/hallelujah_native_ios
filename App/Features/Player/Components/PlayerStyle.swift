import SwiftUI

/// Literal colours and metrics the Flutter player surfaces hard-code
/// (`ColorTheme.*`, `Colors.white.withValues(alpha:)`, per-widget sizes).
/// D12 requires exact parity, so they live here — scoped to the player
/// feature — rather than in the shared token files. The Flutter app is
/// dark-only, so these are intentionally fixed values, not theme-adaptive.
enum PlayerStyle {
    // MARK: Colours (`lib/theme/colors.dart`)

    static let white = Color.white
    static let black = Color.black
    static func whiteAlpha(_ opacity: Double) -> Color { Color.white.opacity(opacity) }
    /// `ColorTheme.fillColor` (0xFF1D1D1D).
    static let fill = Color(red: 29.0 / 255, green: 29.0 / 255, blue: 29.0 / 255)
    /// `ColorTheme.darkSurface` (0xFF1C1C1C).
    static let darkSurface = Color(red: 28.0 / 255, green: 28.0 / 255, blue: 28.0 / 255)
    /// `ColorTheme.bottomSheetBgColor` (0xFF111111).
    static let bottomSheetBackground = Color(red: 17.0 / 255, green: 17.0 / 255, blue: 17.0 / 255)
    /// Sleep-timer accent (`_kAccent`, 0xFF9B8FFF).
    static let sleepAccent = Color(red: 155.0 / 255, green: 143.0 / 255, blue: 255.0 / 255)
    /// `Vx.yellow500` — the active row title in `BaseMediaListTile`.
    static let activeYellow = Color(red: 1.0, green: 235.0 / 255, blue: 59.0 / 255)
    /// A tappable timestamp in the description (a chapter start). Readable on black.
    static let timestampLink = Color(red: 62.0 / 255, green: 166.0 / 255, blue: 1.0)
    /// `ColorTheme.darkGold` (0xFFB8861B): the word being said, in the lyrics and the transcript.
    static let wordGold = Color(red: 184.0 / 255, green: 134.0 / 255, blue: 27.0 / 255)
    /// `Colors.redAccent` (0xFFFF5252).
    static let redAccent = Color(red: 1.0, green: 82.0 / 255, blue: 82.0 / 255)
    /// `Colors.grey` (0xFF9E9E9E) — inactive shuffle / loop glyph.
    static let grey = Color(red: 158.0 / 255, green: 158.0 / 255, blue: 158.0 / 255)
    /// `Colors.grey.shade400` / `shade600` (ad Skip chip).
    static let greySubtle = Color(red: 189.0 / 255, green: 189.0 / 255, blue: 189.0 / 255)
    static let greyMuted = Color(red: 117.0 / 255, green: 117.0 / 255, blue: 117.0 / 255)
    /// `shadowOpacity` (`lib/theme/values.dart`).
    static let shadowOpacity: Double = 0.06
    /// What a loading spinner sits on over the artwork, so it reads over light covers too.
    static let loadingBackdrop = Color.black.opacity(0.45)

    // MARK: Typography (`AppTextStyles` + per-call-site overrides)

    static let titleMediumBold = TypographyToken(size: 16, weight: .bold, lineHeightMultiple: 1.4)
    static let titleMediumSemibold = TypographyToken(size: 16, weight: .semibold, lineHeightMultiple: 1.4)
    static let lyricsLine = TypographyToken(size: 16, weight: .bold, lineHeightMultiple: 1.4)
    static let timeLabel = TypographyToken(size: 12, weight: .regular, lineHeightMultiple: 1.5)
    static let playingFromLabel = TypographyToken(size: 9, weight: .semibold, lineHeightMultiple: 1.2, tracking: 0.9)

    // MARK: Layout (`audio_player_screen.dart` / `player_controls.dart`)

    static let pageSidePadding: CGFloat = 20
    static let playButtonDiameter: CGFloat = 58
    static let playGlyphSize: CGFloat = 32
    static let seekGlyphSize: CGFloat = 22
    /// An episode's back / forward 10 seconds glyph; larger than the previous / next one so the "10" reads.
    static let skipGlyphSize: CGFloat = 30
    static let controlGlyphPadding: CGFloat = 12
    static let toggleGlyphSize: CGFloat = 24
    static let seekBarHeight: CGFloat = 6
    static let thumbRadius: CGFloat = 6
    static let toolbarHeight: CGFloat = 56
    /// The queue / share row's buttons (Queue, video / audio switch, Share): a 20 pt glyph in a
    /// 44 pt box.
    static let queueRowGlyphSize: CGFloat = 20
    static let queueRowBox: CGFloat = 44
    /// The full-screen arrows in the video's corner.
    static let videoExpandGlyphSize: CGFloat = 18
    /// The loading spinner's backing square, its corners, and the spinner's scale inside it.
    static let loadingBackdropSize: CGFloat = 56
    static let loadingBackdropRadius: CGFloat = 14
    static let loadingSpinnerScale: CGFloat = 1.2
}

/// Press feedback of `_SeekButton`: `AnimatedScale` to 0.75, 100 ms easeOut.
struct PlayerPressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.75 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// `PlayPauseIconFilled`'s disc: white circle, dark `play_arrow_rounded` /
/// `pause_rounded`, glyph swap scales over 200 ms easeInOut (`icons.dart`).
///
/// `isPlaying` is the listener's INTENT (`AudioEngine.intendsToPlay`), so a
/// tapped song that is still loading shows pause, with a spinning ring inside
/// the edge while `isLoading` — what Spotify and Apple Music do. It used to be
/// a play glyph dimmed to 40%, which read as a disabled button.
struct PlayerPlayPauseDisc: View {
    let isPlaying: Bool
    let isLoading: Bool
    var diameter: CGFloat = PlayerStyle.playButtonDiameter
    var glyphSize: CGFloat = PlayerStyle.playGlyphSize

    var body: some View {
        ZStack {
            Circle().fill(PlayerStyle.white)
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: glyphSize * 0.8))
                .foregroundStyle(PlayerStyle.black)
                // Swap the glyph in place. The old `.id` + `.transition(.scale)`
                // removed one image before inserting the other, leaving an
                // empty white disc for a frame on every song change.
                .contentTransition(.symbolEffect(.replace))
            if isLoading {
                PlayerLoadingRing()
                    .padding(3)
                    .transition(.opacity)
            }
        }
        .frame(width: diameter, height: diameter)
        .animation(.easeInOut(duration: 0.2), value: isPlaying)
        .animation(.easeInOut(duration: 0.2), value: isLoading)
    }
}

/// An indeterminate ring, the play disc's "buffering" state: a quarter arc
/// turning once a second (`CircularProgressIndicator` on Flutter).
private struct PlayerLoadingRing: View {
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(PlayerStyle.black, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
    }
}
