import SwiftUI
import UIKit

/// Displays artwork at an already-resolved `URL?` — CDN variant selection
/// lives in `App/Data/Media/ArtworkURLResolver`, kept out of this file so
/// DesignSystem stays free of any `AppConfiguration` dependency (D2).
///
/// Ports `LoadImage`'s decode behavior (`lib/widgets/image_loader.dart`),
/// not its full widget surface: no `assetPath`/`fallbackName` branch (this
/// app has no bundled-asset artwork case yet, and letter-tile fallback is
/// itself a *server-generated* URL in Dart — `S3Service.defaultThumbnailUrl`
/// — not client-drawn, so it needs no separate rendering path here, only a
/// resolved `URL?` like any other artwork). The behavior that matters is
/// preserved exactly: a plain, non-shimmering fill both while loading *and*
/// on a nil/failed URL (Dart's own default placeholder is a flat
/// `Container(color: Colors.white.withOpacity(0.1))`, used both for "no
/// path" and inside `errorBuilder` — not an animated shimmer; a whole
/// *screen's* worth of these gets wrapped in one `.shimmer()` at the call
/// site, per `ShimmerModifier`'s own "ONE Shimmer PER SECTION" rule, not
/// each artwork view wrapping itself).
///
/// Downsampling (`ArtworkImageCache`, `ImageIO`) is this file's actual
/// native contribution: `Image(url:)`/`AsyncImage` would decode at the
/// source's full resolution regardless of how small this view renders,
/// which is exactly the memory problem Dart's `ResizeImage` wrapping exists
/// to avoid.
///
/// ### Slow networks: never a blank box when a smaller copy exists
///
/// A CDN variant (`…/lg.webp`) has smaller siblings (`md.webp`, `sm.webp`;
/// see `ArtworkVariantLadder`). The load order is:
///
/// 1. The size asked for, from memory or disk → shown at once, no fade.
/// 2. Otherwise the best smaller copy already on the phone (memory/disk, no
///    network) → shown at once as a placeholder.
/// 3. Otherwise `sm` (~2 KB) is fetched IN PARALLEL with the real size, not
///    before it: on a slow link the tiny file lands first and fills the box,
///    and waiting for it first would only delay the real image by a round trip.
/// 4. The real size fades in over the placeholder. If it fails, the
///    placeholder stays — a soft cover beats an empty one.
///
/// There is deliberately no "try lg, time out, then try md, then sm" cascade:
/// every rung would wait out a timeout before starting another download, which
/// is the slowest possible way to show something on a bad connection.
///
/// In Low Data Mode `lg` is capped to `md` (`capsOnLowData`), except where the
/// caller needs the full size (the share card, which becomes an image file).
struct ArtworkView: View {
    let url: URL?
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat = Radius.md
    var contentMode: ContentMode = .fill
    /// Ask for `md` instead of `lg` when the user has Low Data Mode on.
    var capsOnLowData: Bool = true

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var loadedURL: URL?
    /// A smaller copy of `placeholderURL`'s artwork, shown under `image` until
    /// the real size arrives (or for good, if it never does).
    @State private var placeholder: UIImage?
    @State private var placeholderURL: URL?

    var body: some View {
        ZStack {
            // `LoadImage`'s placeholder, loading or failed alike:
            // `Colors.white.withOpacity(0.1)`. Translucent, so it reads as
            // a lighter tint of whatever is behind it (the share card's
            // colour, the black list) rather than a grey box or a shimmer.
            Rectangle()
                .fill(Color.white.opacity(0.1))
                .frame(width: width, height: height)
            if let placeholder {
                artwork(placeholder)
            }
            if let image {
                artwork(image)
                    .transition(.opacity)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: url) {
            await load()
        }
    }

    private func artwork(_ uiImage: UIImage) -> some View {
        Image(uiImage: uiImage)
            .resizable()
            .aspectRatio(contentMode: contentMode)
            .frame(width: width, height: height)
            .clipped()
    }

    private func load() async {
        // Keep what's showing until something replaces it: blanking first
        // made every reload (a page rebuilt by a skip or play tap) flash, and
        // a fetch that then failed left it black for good.
        // A different URL (the next song, the share card swapping to the
        // server's card image) keeps the old picture until the new one — or a
        // smaller copy of it — is decoded, instead of flashing an empty box.
        guard let url else {
            image = nil
            loadedURL = nil
            placeholder = nil
            placeholderURL = nil
            return
        }

        // One axis only, matching `_decodeSize`'s "preserve aspect ratio"
        // intent — `kCGImageSourceThumbnailMaxPixelSize` bounds the longer
        // dimension, so the *rendered* box's larger side is what's asked for.
        let maxPixelSize = max(width, height) * displayScale
        guard maxPixelSize.isFinite, maxPixelSize > 0 else { return }

        let requestedURL = url
        let targetURL = capsOnLowData && LowDataMode.shared.isOn
            ? ArtworkVariantLadder.capped(requestedURL)
            : requestedURL
        let cache = ArtworkImageCache.shared

        // 1. Already on the phone at the size we want: show it, no fade.
        if let hit = await cache.cachedImage(for: targetURL, maxPixelSize: maxPixelSize) {
            guard !Task.isCancelled else { return }
            image = hit
            loadedURL = requestedURL
            dropPlaceholder(unlessFor: requestedURL)
            return
        }

        // 2./3. Something smaller to stand in while the real size downloads.
        var placeholderFetch: Task<Void, Never>?
        defer { placeholderFetch?.cancel() }
        if loadedURL != requestedURL, placeholderURL != requestedURL {
            let smaller = ArtworkVariantLadder.smallerSiblings(of: targetURL)
            var found = false
            for candidate in smaller {
                if let copy = await cache.cachedImage(for: candidate, maxPixelSize: maxPixelSize) {
                    guard !Task.isCancelled else { return }
                    showPlaceholder(copy, for: requestedURL)
                    found = true
                    break
                }
            }
            if !found, let tiniest = smaller.last {
                // Parallel with the real fetch below, never ahead of it.
                placeholderFetch = Task {
                    guard let copy = await cache.image(for: tiniest, maxPixelSize: maxPixelSize),
                          !Task.isCancelled,
                          loadedURL != requestedURL else { return }
                    showPlaceholder(copy, for: requestedURL)
                }
            }
        }

        // 4. The real size. Right after the phone wakes, the first requests
        // often fail on a dropped connection; one failure used to leave the
        // artwork black until the screen was rebuilt. Try again a couple of
        // times.
        for delay in [0, 1, 3] {
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled else { return }
            let decoded = await cache.image(for: targetURL, maxPixelSize: maxPixelSize)
            // `.task(id:)` cancels this when `url` changes (fast scroll reusing
            // this view's identity for a different row), but the awaited call
            // can still return after a new one starts; this drops the stale
            // result instead of flashing the wrong artwork for a frame.
            guard !Task.isCancelled, self.url == requestedURL else { return }
            if let decoded {
                placeholderFetch?.cancel()
                if image == nil {
                    withAnimation(.easeOut(duration: 0.25)) { image = decoded }
                } else {
                    image = decoded
                }
                loadedURL = requestedURL
                dropPlaceholder(unlessFor: requestedURL)
                return
            }
        }
        // Never leave another item's picture standing in for this one; a
        // smaller copy of THIS item's artwork stays.
        if loadedURL != requestedURL { image = nil }
        dropPlaceholder(unlessFor: requestedURL)
    }

    /// A previous item's placeholder would show through a transparent cover.
    private func dropPlaceholder(unlessFor requestedURL: URL) {
        guard placeholderURL != requestedURL else { return }
        placeholder = nil
        placeholderURL = nil
    }

    /// Swaps in a smaller copy of `requestedURL`'s artwork. Drops whatever
    /// full-size picture was up (the previous item's) so the placeholder shows.
    private func showPlaceholder(_ copy: UIImage, for requestedURL: URL) {
        placeholder = copy
        placeholderURL = requestedURL
        if loadedURL != requestedURL { image = nil }
    }
}
