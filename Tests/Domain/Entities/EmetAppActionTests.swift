import Foundation
import Testing
@testable import Hallelujah

/// Emet's app-action tool results (gs_nh_backend docs/features/emet-app-actions.md).
struct EmetAppActionTests {
    private func tool(_ name: String, _ json: String) throws -> AIToolResult {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        return AIToolResult(name: name, result: value)
    }

    @Test func bibleActionDecodesNumbersAndAutoOpens() throws {
        let result = try tool("openBibleVerse", """
        {"ok":true,"reference":"Genesis 5:17","appAction":{"kind":"bible","bookNumber":1,"chapterNumber":5,"verseNumber":17,"reference":"Genesis 5:17","title":"Genesis 5:17","autoOpen":true},"items":[]}
        """)
        let action = try #require(EmetAppAction.autoOpenAction(in: [result]))
        #expect(action.kind == .bible)
        #expect(action.bookNumber == 1)
        #expect(action.chapterNumber == 5)
        #expect(action.verseNumber == 17)
    }

    @Test func cardsPutTheMainActionFirstWithoutDuplicates() throws {
        let result = try tool("openContent", """
        {"ok":true,"appAction":{"kind":"creator","id":"c1","title":"Show","autoOpen":true},
         "items":[{"kind":"song","id":"s1","play":true,"title":"Ep 1","group":"related"},
                  {"kind":"creator","id":"c1","title":"Show"}]}
        """)
        let parsed = try #require(EmetAppAction.result(from: result))
        #expect(parsed.cards.map(\.cardID) == ["song:s1", "creator:c1"])
        #expect(parsed.cards.first?.play == true)
    }

    @Test func oneBadItemDoesNotHideTheOthers() throws {
        let result = try tool("recommendContent", """
        {"ok":true,"appAction":null,"items":[{"kind":"spaceship","id":"x"},{"kind":"song","id":"s2","title":"Song"}]}
        """)
        let parsed = try #require(EmetAppAction.result(from: result))
        #expect(parsed.cards.count == 1)
        #expect(EmetAppAction.autoOpenAction(in: [result]) == nil)
    }

    @Test func otherToolsAreIgnored() throws {
        let result = try tool("getVerseOfDay", #"{"found":true,"reference":"John 3:16","verseText":"..."}"#)
        #expect(EmetAppAction.result(from: result) == nil)
    }
}
