import Foundation

/// Resolves a `Song` to a playable URL at the best available quality.
/// Ports `S3Service`'s two-tier resolution (`s3_service.dart`):
///
/// 1. A still-valid pre-signed CloudFront URL from `song.audioUrls` — cheap,
///    no backend load, but expires ~3h after issue.
/// 2. The authenticated proxy, at the same quality cap, if that variant
///    exists on S3 at all (independent of whether a presigned URL for it is
///    currently valid).
///
/// Dart only ever reaches tier 2 reactively, after a play failure
/// (`_setPlayerSourcesWithRetry` just retries the identical dead URL twice
/// first) — a gap its own author flagged. This resolves tier 2 proactively
/// the first time tier 1 doesn't check out, and `AudioEngine` also calls
/// `resolveViaProxy` directly on an item playback failure.
struct AudioSourceResolver: Sendable {
    struct ResolvedSource: Sendable, Equatable {
        let url: URL
        let quality: AudioQuality
        let requiresAuthHeader: Bool
    }

    private let proxyBaseURL: URL

    init(proxyBaseURL: URL) {
        self.proxyBaseURL = proxyBaseURL
    }

    /// `nil` only when the song has no audio at all (no valid presigned URL
    /// of any kind and no `audioFile` to proxy) — callers should treat that
    /// as a genuine playback error, not retry.
    func resolve(song: Song, targetQuality: AudioQuality) -> ResolvedSource? {
        resolveCloudFront(song: song, targetQuality: targetQuality)
            ?? resolveViaProxy(song: song, targetQuality: targetQuality)
    }

    // MARK: - Tier 1: pre-signed CloudFront

    /// `resolveValidPresignedAudioUrlForQuality` (s3_service.dart:222-251):
    /// graceful degrade within the requested quality (high -> standard ->
    /// low; standard -> low; low only), each candidate gated on its own URL
    /// not being within 5 minutes of `Expires`. Falls to `.original` only
    /// when no optimized variant is available at all — the only case
    /// `SongAudioURLs.original` is ever populated (see its own doc comment).
    private func resolveCloudFront(song: Song, targetQuality: AudioQuality) -> ResolvedSource? {
        resolvePresigned(urls: song.audioUrls, duration: song.duration, targetQuality: targetQuality)
    }

    /// Tier 1 on any set of signed links: the song's own (from a list) or
    /// ones handed out at play time by `PlayLinkStore`
    /// (`GET /play-links`, backend docs/features/play-time-links.md). Once the
    /// server stops putting links in lists, `song.audioUrls` is empty and the
    /// play-time links are what this sees.
    func resolvePresigned(urls: SongAudioURLs, duration: Int?, targetQuality: AudioQuality) -> ResolvedSource? {
        let candidates: [(AudioQuality, URL?)] = switch targetQuality {
        case .high: [(.high, urls.high), (.standard, urls.standard), (.low, urls.low)]
        case .standard: [(.standard, urls.standard), (.low, urls.low)]
        case .low: [(.low, urls.low)]
        // A song from before the lite rung has none: `low` is the best
        // there is for a weak connection.
        case .lite: [(.lite, urls.lite), (.low, urls.low)]
        }
        for (quality, url) in candidates {
            if let url, Self.isPresignedURLValid(url, outlasting: duration) {
                return ResolvedSource(url: url, quality: quality, requiresAuthHeader: false)
            }
        }
        if let original = urls.original, Self.isPresignedURLValid(original, outlasting: duration) {
            return ResolvedSource(url: original, quality: targetQuality, requiresAuthHeader: false)
        }
        return nil
    }

    /// Whether the song's own list links can play it at `targetQuality`
    /// without a network call. False when the server sent no links.
    func hasUsableListLink(song: Song, targetQuality: AudioQuality) -> Bool {
        resolveCloudFront(song: song, targetQuality: targetQuality) != nil
    }

    /// `isPresignedUrlValid` (s3_service.dart:202-213): parses CloudFront's
    /// `Expires` query param (Unix seconds); valid only if it's still more
    /// than 5 minutes away.
    /// `outlasting`: the song's length in seconds. AVPlayer keeps fetching
    /// byte ranges for the whole song, so a URL that is valid now but lapses
    /// mid-song was refused partway through — songs queued from a list
    /// loaded a couple of hours earlier stopped mid-play. Such a URL now
    /// goes to the proxy up front.
    private static func isPresignedURLValid(_ url: URL, outlasting duration: Int? = nil) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let expiresValue = components.queryItems?.first(where: { $0.name == "Expires" })?.value,
              let expires = TimeInterval(expiresValue)
        else { return false }
        return expires > Date().timeIntervalSince1970 + 300 + TimeInterval(max(duration ?? 0, 0))
    }

    // MARK: - Tier 2: authenticated proxy

    /// `getFileUrlForQuality` (s3_service.dart:265-291): swaps the filename
    /// in `audioFile`'s S3 key for the resolved variant's own filename (e.g.
    /// `songs/abc/original.m4a` -> `songs/abc/high.m4a`), still capped at
    /// `targetQuality`. Needs `audioVariants`'s raw wire string here (unlike
    /// tier 1, which only needs `audioUrls`) because the proxy derives the
    /// key itself rather than using a pre-issued URL. That string is
    /// `"low.m4a,standard.m4a,high.m4a"`-shaped — confirmed against the
    /// backend's own `audioOptimizer.job.js:186-190` comment ("existingVariants
    /// ... derived by stripping the file extension from the stored
    /// low.m4a,... string"); `SONG_RESPONSE_SHAPE.md`'s extension-less
    /// `"low,standard,high"` example is stale.
    func resolveViaProxy(song: Song, targetQuality: AudioQuality) -> ResolvedSource? {
        guard let audioFile = song.audioFile, !audioFile.isEmpty else { return nil }

        if let variant = Self.bestVariantToken(audioVariants: song.audioVariants, targetQuality: targetQuality) {
            let key = Self.replacingFileName(in: audioFile, with: variant.fileName)
            guard let url = Self.proxyURL(for: key, base: proxyBaseURL) else { return nil }
            return ResolvedSource(url: url, quality: variant.quality, requiresAuthHeader: true)
        }

        // No optimized variants at all (not yet processed) — proxy the
        // original file untouched, same "proxy if audioUrls is null
        // entirely" fallback `SONG_RESPONSE_SHAPE.md`'s Audio URL Rules call
        // for, just reached via the proxy rather than a presigned original.
        guard let url = Self.proxyURL(for: audioFile, base: proxyBaseURL) else { return nil }
        return ResolvedSource(url: url, quality: targetQuality, requiresAuthHeader: true)
    }

    // MARK: - Silent video

    /// The URL of an episode's silent video, through the same authenticated proxy as the audio
    /// and encoded the same way. `key` is `Song.videoFile`, a storage key taken as it comes (the
    /// audio path does not rewrite a bare key either); `nil` when it is blank or cannot be encoded.
    /// Headers are the caller's: see `ProxyRequestHeaders`.
    func videoURL(forKey key: String) -> URL? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Self.proxyURL(for: trimmed, base: proxyBaseURL)
    }

    /// The URL of one encoded rendition of the video. A rendition lives in the same folder as
    /// `videoFile` (`<directory of videoFile>/720p.mp4`), exactly as the audio variants sit beside
    /// `audioFile`, so it is the key with its last component swapped, then proxied and encoded like
    /// any other. `nil` for a blank key or file name.
    func videoURL(forKey key: String, variantFileName: String) -> URL? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileName = variantFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !fileName.isEmpty else { return nil }
        return Self.proxyURL(for: Self.replacingFileName(in: trimmed, with: fileName), base: proxyBaseURL)
    }

    /// `selectBestVariant` (s3_service.dart:148-176): among tokens at or
    /// below `targetQuality`'s rank, the highest-quality one wins.
    private static func bestVariantToken(
        audioVariants: String?,
        targetQuality: AudioQuality
    ) -> (quality: AudioQuality, fileName: String)? {
        guard let audioVariants, audioVariants.contains(".") else { return nil }
        let tokens = audioVariants.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let ranked: [(AudioQuality, String)] = tokens.compactMap { token in
            guard let name = token.split(separator: ".").first,
                  let quality = AudioQuality(rawValue: String(name))
            else { return nil }
            return (quality, token)
        }
        // Nothing at or below the target (`lite` asked of a song encoded before
        // it existed): the smallest variant there is, never the original.
        let pick = ranked.filter { $0.0 <= targetQuality }.max { $0.0 < $1.0 }
            ?? ranked.min { $0.0 < $1.0 }
        return pick.map { (quality: $0.0, fileName: $0.1) }
    }

    private static func replacingFileName(in key: String, with fileName: String) -> String {
        guard let lastSlash = key.lastIndex(of: "/") else { return fileName }
        return String(key[..<key.index(after: lastSlash)]) + fileName
    }

    /// `s3BucketUrl` (s3_service.dart:326): `{proxyBase}/proxy?path={key}`.
    /// Plain string concatenation for the base, same as `HTTPClient
    /// .makeRequest`'s own doc comment explains — `URL(string:relativeTo:)`
    /// would drop `proxyBaseURL`'s own path component instead of appending.
    private static func proxyURL(for key: String, base: URL) -> URL? {
        var allowedCharacters = CharacterSet.urlQueryAllowed
        allowedCharacters.remove(charactersIn: "&=+")
        guard let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowedCharacters) else { return nil }
        return URL(string: base.absoluteString + "/proxy?path=\(encodedKey)")
    }
}
