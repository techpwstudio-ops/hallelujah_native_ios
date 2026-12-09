import Foundation

/// Resolves a raw storage `path` (as stored on a song/creator/playlist model)
/// to a fully-qualified image URL. Mirrors `S3Service.getFileUrl`'s image
/// thumbnail branch (`lib/services/s3_service.dart:65-126`) exactly: same
/// `/thumbnail-`/`/thumbnails` path-pattern check, same `allowedVariants`
/// substring test (a plain `contains`, not a split/tokenized list — that's
/// only how the sibling audio-variant branch works, which this resolver does
/// not implement), same system-avatar bypass, same `<variant>.webp` filename
/// rewrite, same `proxy?path=` fallback for anything else. Audio-variant
/// selection is out of scope here.
///
/// Lives under `App/Data/Media/`, not `DesignSystem/Components/Media/`:
/// `ArtworkView` (the DesignSystem side) takes an already-resolved `URL?`
/// and has no dependency on `AppConfiguration` — this is the one piece that
/// does (per D2's layering), the same way `S3Service` itself lives in Dart's
/// services layer rather than inside a widget. No `Media/` folder was
/// pre-scaffolded under `App/Data` the way `Components/Media` was under
/// DesignSystem (see T12's Status log) — added here to keep the two layers'
/// folder names symmetric with the DesignSystem side.
///
/// `cdnHost` is derived from `RemoteSettings.current.cdnUrl` (T15), falling
/// back to `AppConfiguration`'s compile-time xcconfig value only if that URL
/// somehow fails to parse a host. This now matches Dart's own
/// `EndPoints.cloudFrontUrl` -> `SettingsService.instance.cdnUrl` indirection
/// (`lib/utils/end_points.dart`) — see `RemoteSettings`'s doc comment for why
/// that value is a launch-time default rather than a live fetch today, same
/// as it effectively is in Dart on a cold start.
struct ArtworkURLResolver: Sendable {
    private let fallbackCDNHost: String
    private let proxyBaseURL: URL

    init(configuration: AppConfiguration = .current) {
        self.fallbackCDNHost = configuration.cdnHost
        self.proxyBaseURL = configuration.proxyBaseURL
    }

    /// Read on every resolve rather than captured at init: Dart's
    /// `EndPoints.cloudFrontUrl` is a live getter over
    /// `SettingsService.instance.cdnUrl`, so a `cdnUrl` that arrives with
    /// `/dashboard/init` (after this resolver was built at launch) applies
    /// to the very next image.
    private var cdnHost: String {
        URL(string: RemoteSettings.current.cdnUrl)?.host ?? fallbackCDNHost
    }

    /// - Parameters:
    ///   - path: Raw storage path from the model, e.g. the path backing
    ///     `Song.imageVariants` (`lib/models/song.dart`).
    ///   - variant: The size to request.
    ///   - allowedVariants: The comma-ish string of variants the backend
    ///     says this asset actually has, from the same model field Dart
    ///     passes to `getFileUrl(allowedVariants:)`. `nil`, or not
    ///     containing `variant`, falls back to the untransformed thumbnail
    ///     path — exactly what the Dart branch does.
    func resolve(path: String?, variant: ImageVariant, allowedVariants: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }

        // Shared letter tiles (`hallelujah/system/public/avatars/<x>.webp`) —
        // the cover every new playlist gets — have no `/thumbnail-` segment,
        // so they used to take the proxy fallback below: an authenticated hop
        // to the API, a Redis lookup and a 302 before the CDN was asked, on
        // the proxy's shared per-IP rate limit. That hop is why a just-created
        // playlist's thumbnail took seconds to appear. CloudFront serves this
        // prefix unsigned (backend `src/services/ads/assetUrl.service.js`), so
        // go straight there; the tile has no variants. Mirrors the same change
        // in `S3Service.getFileUrl`.
        if isSystemImage(path) {
            return URL(string: "https://\(cdnHost)/\(path)")
        }

        if path.contains("/thumbnail-") || path.contains("/thumbnails") {
            if let file = Self.variantFile(variant, allowedVariants: allowedVariants), !isSystemImage(path) {
                let rewritten = rewritingFileName(in: path, to: "\(file).webp")
                return URL(string: "https://\(cdnHost)/\(rewritten)")
            }
            return URL(string: "https://\(cdnHost)/\(path)")
        }

        if path.hasPrefix("https://") {
            return URL(string: path)
        }

        return proxyURL(path: path)
    }

    /// The variant FILE served for `variant`, or nil (load the original).
    ///
    /// The backend writes a second, sharper generation beside the first
    /// (`sm2`/`md2`/`lg2` = 192/480/1080 px for square art, vs 128/320/640)
    /// and lists it in `imageVariants`. Variants are cached as immutable, so a
    /// new size is a new NAME, never a rewrite of `lg.webp`: prefer
    /// `<variant>2` when listed (exact token), else the old name with the
    /// same substring test as before, so nothing that worked changes.
    /// Mirrors `S3Service.imageVariantFile` in the Flutter app.
    static func variantFile(_ variant: ImageVariant, allowedVariants: String?) -> String? {
        guard let allowedVariants, !allowedVariants.isEmpty else { return nil }
        let upgraded = "\(variant.rawValue)2"
        let tokens = allowedVariants.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if tokens.contains(upgraded) { return upgraded }
        return allowedVariants.contains(variant.rawValue) ? variant.rawValue : nil
    }

    private func isSystemImage(_ path: String) -> Bool {
        path.contains("hallelujah/system/public/avatars")
    }

    /// Replaces only the last path component, matching Dart's
    /// `path.replaceFirst(fileName, '$variant.webp')` where `fileName` is
    /// `path.split('/').last` — implemented as a slice-and-append instead of
    /// a string search-and-replace so a filename that happens to recur
    /// earlier in the path is never touched, which is what "replace the
    /// filename" actually means here.
    private func rewritingFileName(in path: String, to newFileName: String) -> String {
        guard let lastSlash = path.lastIndex(of: "/") else { return newFileName }
        return String(path[path.startIndex...lastSlash]) + newFileName
    }

    /// `$s3BucketUrl$path` in Dart, where `s3BucketUrl` is itself
    /// `'${EndPoints.proxyUrl}/proxy?path='` (`s3_service.dart:326`) — not a
    /// literal string concatenation here, so `path` (which may contain `/`
    /// and other reserved characters) gets properly percent-encoded as a
    /// query value instead of pasted in raw.
    private func proxyURL(path: String) -> URL? {
        guard var components = URLComponents(
            url: proxyBaseURL.appendingPathComponent("proxy"),
            resolvingAgainstBaseURL: false
        ) else { return nil }
        components.queryItems = [URLQueryItem(name: "path", value: path)]
        return components.url
    }
}
