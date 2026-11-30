import Testing
@testable import Hallelujah

struct ArtworkURLResolverTests {
    private let resolver = ArtworkURLResolver(configuration: .staging)

    @Test func missingOrEmptyPathResolvesToNil() {
        #expect(resolver.resolve(path: nil, variant: .sm, allowedVariants: nil) == nil)
        #expect(resolver.resolve(path: "", variant: .sm, allowedVariants: nil) == nil)
    }

    @Test func absoluteHTTPSURLsPassThroughUntouched() {
        let url = resolver.resolve(path: "https://example.com/a.png", variant: .md, allowedVariants: nil)
        #expect(url?.absoluteString == "https://example.com/a.png")
    }

    @Test func bareStoragePathsGoThroughTheProxy() {
        let url = resolver.resolve(path: "songs/1/cover.png", variant: .md, allowedVariants: nil)
        #expect(url?.host == AppConfiguration.staging.proxyBaseURL.host)
        #expect(url?.path.hasSuffix("/proxy") == true)
        #expect(url?.query == "path=songs/1/cover.png")
    }

    @Test func thumbnailPathsUseTheRequestedVariantWhenAllowed() {
        let url = resolver.resolve(path: "x/thumbnails/original.webp", variant: .sm, allowedVariants: "sm,md")
        #expect(url?.lastPathComponent == "sm.webp")
    }

    @Test func thumbnailPathsKeepTheOriginalWhenTheVariantIsNotAllowed() {
        let url = resolver.resolve(path: "x/thumbnails/original.webp", variant: .lg, allowedVariants: "sm,md")
        #expect(url?.lastPathComponent == "original.webp")
    }

    @Test func systemAvatarsNeverRewriteToAVariant() {
        let path = "hallelujah/system/public/avatars/thumbnails/a.webp"
        let url = resolver.resolve(path: path, variant: .sm, allowedVariants: "sm")
        #expect(url?.lastPathComponent == "a.webp")
    }

    /// A new playlist's letter tile used to go through the proxy (an
    /// authenticated API hop + 302), which is why its cover showed late.
    @Test func letterTilesLoadStraightFromTheCDN() {
        let path = DefaultThumbnail.path(for: "Worship")
        for variant in [ImageVariant.sm, .md] {
            let url = resolver.resolve(path: path, variant: variant, allowedVariants: "sm,md,lg")
            #expect(url?.host != AppConfiguration.staging.proxyBaseURL.host)
            #expect(url?.query == nil)
            #expect(url?.path == "/hallelujah/system/public/avatars/w.webp")
        }
        let fallback = resolver.resolveDefaultThumbnail(name: "Worship")
        #expect(fallback?.path == "/hallelujah/system/public/avatars/w.webp")
        #expect(fallback?.query == nil)
    }
}
