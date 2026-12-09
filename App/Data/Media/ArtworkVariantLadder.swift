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
    /// Every variant file the backend writes, smallest first. Two generations
    /// interleave: square art is `sm` 128, `sm2` 192, `md` 320, `md2` 480,
    /// `lg` 640, `lg2` 1080 px (16:9 and genre art keep the same order).
    static let bySize = ["sm", "sm2", "md", "md2", "lg", "lg2"]

    /// The variant file name `url` points at (`"lg2"`), or nil when it is not
    /// a CDN variant.
    static func file(of url: URL) -> String? {
        guard url.query == nil else { return nil }
        let path = url.path
        guard path.contains("/thumbnail-") || path.contains("/thumbnails") else { return nil }
        let name = url.lastPathComponent
        guard name.hasSuffix(".webp") else { return nil }
        let file = String(name.dropLast(5))
        return bySize.contains(file) ? file : nil
    }

    /// Smaller sibling files of `url`, largest first:
    /// `lg2` → `[lg, md2, md, sm2, sm]`, `lg` → `[md2, md, sm2, sm]`.
    ///
    /// Generation-2 names are included under a generation-1 URL (and vice
    /// versa) because either may already be on disk; only the LAST entry —
    /// always `sm`, which every row with variants has — is ever fetched from
    /// the network, the rest are cache lookups. A missing sibling just misses.
    static func smallerSiblings(of url: URL) -> [URL] {
        guard let file = file(of: url), let index = bySize.firstIndex(of: file) else { return [] }
        return bySize[..<index].reversed().map { sibling(of: url, file: $0) }
    }

    /// `lg`/`lg2` → `md`/`md2`; everything else unchanged. Used in Low Data
    /// Mode, where the largest cover on a phone-sized hero is not worth it.
    static func capped(_ url: URL) -> URL {
        switch file(of: url) {
        case "lg": return sibling(of: url, file: "md")
        case "lg2": return sibling(of: url, file: "md2")
        default: return url
        }
    }

    private static func sibling(of url: URL, file: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(file).webp")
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
