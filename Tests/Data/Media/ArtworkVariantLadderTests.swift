import Foundation
import Testing
@testable import Hallelujah

struct ArtworkVariantLadderTests {
    private let base = "https://cdn.example.com/hallelujah/assets/creators/c1/thumbnail-song/a1"

    private func url(_ file: String) -> URL { URL(string: "\(base)/\(file)")! }

    @Test func lgFallsBackToMdThenSm() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("lg.webp")) == [url("md.webp"), url("sm.webp")])
    }

    @Test func mdFallsBackToSm() {
        #expect(ArtworkVariantLadder.smallerSiblings(of: url("md.webp")) == [url("sm.webp")])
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
        #expect(ArtworkVariantLadder.capped(url("md.webp")) == url("md.webp"))
        #expect(ArtworkVariantLadder.capped(url("original.jpg")) == url("original.jpg"))
    }
}
