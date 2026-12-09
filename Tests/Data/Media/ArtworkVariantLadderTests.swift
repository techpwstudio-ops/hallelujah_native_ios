import Foundation
import Testing
@testable import Hallelujah

struct ArtworkVariantLadderTests {
    private let base = "https://cdn.example.com/hallelujah/assets/creators/c1/thumbnail-song/a1"

    private func url(_ file: String) -> URL { URL(string: "\(base)/\(file)")! }

    @Test func lg2FallsBackThroughBothGenerations() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("lg2.webp")) == ["lg", "md2", "md", "sm2", "sm"].map { url("\($0).webp") })
    }

    @Test func lgFallsBackToEverythingSmaller() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("lg.webp")) == ["md2", "md", "sm2", "sm"].map { url("\($0).webp") })
    }

    @Test func mdFallsBackToSmSizes() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("md.webp")) == [url("sm2.webp"), url("sm.webp")])
    }

    @Test func smHasNothingSmaller() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("sm.webp")).isEmpty)
    }

    /// An original has no known siblings: asking for `sm.webp` beside it could
    /// be a file that was never generated.
    @Test func originalsAndOtherUrlsGetNoLadder() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("original.jpg")).isEmpty)
        #expect(ArtworkVariantLadder.smallerSiblings(of: URL(string: "https://cdn.example.com/hallelujah/system/public/avatars/a.webp")!).isEmpty)
        #expect(ArtworkVariantLadder.smallerSiblings(of: URL(string: "https://api.example.com/proxy?path=x/thumbnail-song/lg.webp")!).isEmpty)
    }

    @Test func lowDataCapsOnlyLg() {
        #expect(ArtworkVariantLadder.capped(url("lg.webp")) == url("md.webp"))
        #expect(ArtworkVariantLadder.capped(url("lg2.webp")) == url("md2.webp"))
        #expect(ArtworkVariantLadder.capped(url("md.webp")) == url("md.webp"))
        #expect(ArtworkVariantLadder.capped(url("original.jpg")) == url("original.jpg"))
    }
}
