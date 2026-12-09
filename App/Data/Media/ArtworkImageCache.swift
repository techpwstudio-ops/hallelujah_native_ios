import UIKit
import ImageIO

/// Fetches and downsamples artwork so the app never retains a full-resolution
/// decoded bitmap behind a thumbnail-sized view. Native equivalent of
/// `image_loader.dart`'s `ResizeImage` + `_decodeSize`, whose own comment
/// names exactly this problem: undownsampled decodes are "the main driver of
/// memory pressure / GC pauses behind the main-thread ANRs".
/// `CGImageSourceCreateThumbnailAtIndex` with
/// `kCGImageSourceThumbnailMaxPixelSize` is ImageIO's built-in equivalent of
/// Dart's decode-time resize: it downsamples *during* decode rather than
/// decoding full-size and scaling after, which is the whole point.
///
/// Dart passes `decodeWidth` *or* `decodeHeight` (never both, "so the aspect
/// ratio is preserved") — `kCGImageSourceThumbnailMaxPixelSize` already
/// bounds only the longer axis regardless of orientation, which is the same
/// one-axis intent expressed as ImageIO's own native idiom rather than a
/// direct port of Dart's width-or-height branch.
///
/// An `actor`, not `@MainActor`: decoding runs off the main thread deliberately
/// (this is the exact main-thread work Dart's comment blames for ANRs),
/// unlike this codebase's `@Observable @MainActor` view models.
actor ArtworkImageCache {
    static let shared = ArtworkImageCache()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        // `main()`: `imageCache.maximumSize = 1000` entries and
        // `maximumSizeBytes = 100 MB`. The ENTRY count belongs at 1000, not
        // the 200 it was dropped to alongside the byte cap: every decode is
        // downsampled to its display size, so entries are small and 200 of
        // them just evict artwork a scroll-back is about to ask for again,
        // while the byte ceiling is what actually bounds memory.
        cache.countLimit = 1000
        cache.totalCostLimit = 100 * 1024 * 1024
        return cache
    }()

    /// `AppImageCacheManager` (`lib/services/image_cache_manager.dart`): a
    /// dedicated disk cache for artwork. `URLSession.shared`'s default
    /// `URLCache` holds ~10 MB, which a single pass through the home feed
    /// overflows — from then on every scroll-back re-downloads artwork that
    /// was fetched seconds earlier, exactly the permanent-eviction problem
    /// the Dart manager exists to fix (2000 objects, 30 days). Variant files
    /// are small (2-20 KB), so 150 MB comfortably covers 2000+ entries; the
    /// OS reclaims it under pressure like any caches-directory content.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(
            memoryCapacity: 16 * 1024 * 1024,
            diskCapacity: 150 * 1024 * 1024,
            directory: nil // default: <Caches>/<bundle id>
        )
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        // Small files: a stalled image fetch should fail fast, not hold for the
        // 60 s URLSession default.
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()
    private var inFlight: [String: Task<SendableImage?, Never>] = [:]

    private init() {}

    /// `headers`: needed only for a proxy-fallback artwork URL (T32's Now
    /// Playing artwork, `NowPlayingCoordinator`) — the CDN-thumbnail path
    /// this cache was originally built for never needs any, per this file's
    /// own doc comment below. `nil` (the default) matches every call site
    /// that predates T32 exactly.
    func image(for url: URL, maxPixelSize: CGFloat, headers: [String: String]? = nil) async -> UIImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        if let existing = inFlight[key] {
            return (await existing.value)?.image
        }

        let task = Task<SendableImage?, Never> {
            // `??` takes an autoclosure, which can't contain an `await`.
            let resolvedHeaders: [String: String]?
            if let headers {
                resolvedHeaders = headers
            } else {
                resolvedHeaders = await Self.proxyAuthHeaders(for: url)
            }
            return await Self.fetchAndDownsample(url: url, maxPixelSize: maxPixelSize, headers: resolvedHeaders).map(SendableImage.init)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil

        if let result {
            store(result.image, forKey: key)
        }
        return result?.image
    }

    /// The image for `url` if it can be had WITHOUT the network: decoded in
    /// memory, or its bytes on disk (`OfflineArtworkStore` / `ArtworkDiskCache`).
    /// Never fetches. `ArtworkView` asks this first for the size it wants and
    /// then for each smaller variant, so a slow network shows the best copy
    /// already on the phone instantly instead of a grey box.
    func cachedImage(for url: URL, maxPixelSize: CGFloat) async -> UIImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        guard let result = await Self.decodeFromDisk(url: url, maxPixelSize: maxPixelSize) else { return nil }
        store(result.image, forKey: key)
        return result.image
    }

    /// Off the actor: a disk read plus a decode shouldn't queue every other
    /// artwork request behind it.
    private static func decodeFromDisk(url: URL, maxPixelSize: CGFloat) async -> SendableImage? {
        guard let data = OfflineArtworkStore.data(for: url) ?? ArtworkDiskCache.data(for: url) else { return nil }
        return downsample(data, maxPixelSize: maxPixelSize).map(SendableImage.init)
    }

    private func store(_ image: UIImage, forKey key: String) {
        // Cost in decoded bytes (4 per pixel) so `totalCostLimit` is a real
        // memory bound.
        let pixels = Int(image.size.width * image.scale * image.size.height * image.scale)
        cache.setObject(image, forKey: key as NSString, cost: pixels * 4)
    }

    /// `S3Service.headersFor` (`s3_service.dart:315-323`): a proxy URL needs
    /// the bearer token, a CDN URL must not get it. Every `ArtworkView` used
    /// to fetch proxy images bare, so private uploads (Emet chat image
    /// attachments, which are never CDN thumbnails) came back as an empty
    /// box.
    private static func proxyAuthHeaders(for url: URL) async -> [String: String]? {
        let container = DependencyContainer.current
        guard let configuration = container.resolveIfRegistered(AppConfiguration.self),
              let host = url.host, host == configuration.proxyBaseURL.host,
              let session = container.resolveIfRegistered(Session.self),
              let token = await session.validAccessToken() else { return nil }
        return ["Authorization": "Bearer \(token)"]
    }

    /// Fetches `url` once and keeps the bytes on disk so the image still
    /// loads with no connection — called when a song is downloaded.
    static func keepForOffline(_ url: URL) async {
        guard !OfflineArtworkStore.contains(url) else { return }
        var request = URLRequest(url: url)
        (await proxyAuthHeaders(for: url))?.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode ?? 200 == 200,
              !data.isEmpty else { return }
        OfflineArtworkStore.save(data, for: url)
    }

    private func cacheKey(url: URL, maxPixelSize: CGFloat) -> String {
        "\(url.absoluteString)#\(Int(maxPixelSize.rounded()))"
    }

    /// Direct `URLSession.shared`, not `HTTPClient`: `HTTPClient` builds
    /// JSON-API requests against `Endpoint`s resolved relative to
    /// `apiBaseURL`/`proxyBaseURL` (auth bearer token, `Content-Type:
    /// application/json`, `secure` header) — wrong shape for an
    /// unauthenticated `GET` of a fully-qualified CDN image URL. Dart draws
    /// the same line: `CachedNetworkImageProvider` never goes through
    /// `DioApi`, and `S3Service.headersFor` returns no headers at all for a
    /// direct CloudFront URL, only for the proxy-fallback path
    /// (`s3_service.dart:320-323`) — `headers` (T32) is that one exception,
    /// a plain per-request header dictionary rather than a second client.
    private static func fetchAndDownsample(url: URL, maxPixelSize: CGFloat, headers: [String: String]?) async -> UIImage? {
        // Disk first, network only on a miss — `cached_network_image`'s
        // order. A downloaded song's artwork (`keepForOffline`) and anything
        // seen in the last 30 days (`ArtworkDiskCache`) load with no
        // connection at all; before, every image went to the network first
        // and offline screens only had the Downloads list's thumbnails.
        var data = OfflineArtworkStore.data(for: url) ?? ArtworkDiskCache.data(for: url)
        if data == nil {
            var request = URLRequest(url: url)
            headers?.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            // An error status's body (a 403/404 page) isn't an image: treat
            // it as a failure so the caller's retry gets a turn.
            if let (fetched, response) = try? await session.data(for: request),
               (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 200),
               !fetched.isEmpty {
                data = fetched
                ArtworkDiskCache.save(fetched, for: url)
            }
        }
        guard let data else { return nil }
        return downsample(data, maxPixelSize: maxPixelSize)
    }

    /// Never upscales: ImageIO caps the thumbnail at the source's own size, so
    /// a 128 px `sm` asked for at a 1000 px box comes back at 128 px and is
    /// stretched by the view — cheap in memory, soft on screen, which is
    /// exactly what a placeholder should be.
    private static func downsample(_ data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// `UIImage` isn't declared `Sendable` in the SDK this was written against,
/// even though Apple documents it as safe to read from any thread once
/// created (immutable after init from a `CGImage`) — this box carries a
/// decoded thumbnail across the `Task` boundary above without losing that
/// (accurate) safety property to an unconfirmed compiler gap. Flag alongside
/// `GlassSurface`'s own unconfirmed-API note if a real build disagrees.
private struct SendableImage: @unchecked Sendable {
    let image: UIImage
}
