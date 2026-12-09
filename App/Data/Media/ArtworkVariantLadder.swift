import Foundation
import Network

/// The smaller copies of a CDN artwork variant, for showing *something* while
/// the size a view asked for is still on its way.
///
/// The backend's `ImageOptimizer` writes `sm.webp` (128 px), `md.webp` (320)
/// and `lg.webp` (640) side by side in one folder (`<dir>/<variant>.webp`), so
/// the smaller siblings of a resolved variant URL are a filename swap away —
/// no model field needed, which is why this works from the bare `URL` that
/// `ArtworkView` is handed at all 50-odd call sites.
///
/// Only a URL that is *already* a variant (`…/thumbnail-…/<sm|md|lg>.webp`,
/// no query string) gets a ladder. An original (`original.jpg`), a letter
/// tile, a proxy URL or an external one has no known siblings and returns
/// none, so nothing here ever asks for a file that was never generated.
enum ArtworkVariantLadder {
    /// The variant `url` points at, or nil when it is not a CDN variant.
    static func variant(of url: URL) -> ImageVariant? {
        guard url.query == nil else { return nil }
        let path = url.path
        guard path.contains("/thumbnail-") || path.contains("/thumbnails") else { return nil }
        let name = url.lastPathComponent
        guard name.hasSuffix(".webp") else { return nil }
        return ImageVariant(rawValue: String(name.dropLast(5)))
    }

    /// Smaller siblings of `url`, largest first: `lg` → `[md, sm]`,
    /// `md` → `[sm]`, anything else → `[]`.
    static func smallerSiblings(of url: URL) -> [URL] {
        guard let variant = variant(of: url) else { return [] }
        let smaller: [ImageVariant]
        switch variant {
        case .lg: smaller = [.md, .sm]
        case .md: smaller = [.sm]
        case .sm: smaller = []
        }
        return smaller.map(sibling(of: url, variant:))
    }

    /// `lg` → `md`; everything else unchanged. Used in Low Data Mode, where a
    /// 640 px cover on a phone-sized hero is not worth the bytes.
    static func capped(_ url: URL) -> URL {
        variant(of: url) == .lg ? sibling(of: url, variant: .md) : url
    }

    private static func sibling(of url: URL, variant: ImageVariant) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(variant.rawValue).webp")
    }
}

/// Whether the user has Low Data Mode on for the current network
/// (`NWPath.isConstrained`). Deliberately NOT "on cellular": most of our
/// listeners are on mobile data all day, and capping every hero to 320 px for
/// them would make the app look worse for everyone to save ~10 KB a cover.
/// Low Data Mode is the user explicitly asking us to spend less.
final class LowDataMode: @unchecked Sendable {
    static let shared = LowDataMode()

    private let lock = NSLock()
    private var constrained = false
    private let monitor = NWPathMonitor()

    var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return constrained
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.constrained = path.isConstrained
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "today.hallelujah.low-data-mode"))
    }
}
