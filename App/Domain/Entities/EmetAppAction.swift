import Foundation

/// One thing Emet can open in the app: a Bible verse, a screen, a song, a
/// playlist, a podcast (creator), or a search. The server's app-action tools
/// (`openBibleVerse`, `openAppScreen`, `openContent`, `recommendContent`)
/// return `{ ok, appAction, items }` inside a reply's tool data, where
/// `appAction` is what to open as soon as the reply ends and `items` are
/// cards the user can tap. Both are this same shape, so a tapped card and the
/// auto-opened action go through the same code (`EmetActionRouter`).
///
/// Contract: gs_nh_backend `docs/features/emet-app-actions.md`.
struct EmetAppAction: Decodable, Sendable, Equatable, Identifiable {
    enum Kind: String, Decodable, Sendable {
        case song
        case playlist
        case companyPlaylist
        case userPlaylist
        case creator
        case bible
        case screen
        case search
    }

    let kind: Kind
    let id: String?
    let play: Bool
    let songType: String?
    let title: String
    let subtitle: String?
    let image: String?
    let imageVariants: String?
    let songsCount: Int?
    let creatorID: String?
    let creatorName: String?
    let bookNumber: Int?
    let chapterNumber: Int?
    let verseNumber: Int?
    let verseEnd: Int?
    let reference: String?
    let screen: String?
    let query: String?
    /// `match`, `related` or `suggestion` — only used to head the card list.
    let group: String?
    let autoOpen: Bool

    /// Stable enough for `ForEach`: kind + id (or the screen / verse / query).
    var cardID: String {
        [kind.rawValue, id ?? screen ?? reference ?? query ?? title].joined(separator: ":")
    }

    private enum CodingKeys: String, CodingKey {
        case kind, id, play, songType, title, subtitle, image, imageVariants, songsCount
        case creatorID = "creatorId"
        case creatorName, bookNumber, chapterNumber, verseNumber, verseEnd, reference
        case screen, query, group, autoOpen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        id = Self.string(c, .id)
        play = (try? c.decodeIfPresent(Bool.self, forKey: .play)) ?? false
        songType = Self.string(c, .songType)
        title = Self.string(c, .title) ?? ""
        subtitle = Self.string(c, .subtitle)
        image = Self.string(c, .image)
        imageVariants = Self.string(c, .imageVariants)
        songsCount = Self.int(c, .songsCount)
        creatorID = Self.string(c, .creatorID)
        creatorName = Self.string(c, .creatorName)
        bookNumber = Self.int(c, .bookNumber)
        chapterNumber = Self.int(c, .chapterNumber)
        verseNumber = Self.int(c, .verseNumber)
        verseEnd = Self.int(c, .verseEnd)
        reference = Self.string(c, .reference)
        screen = Self.string(c, .screen)
        query = Self.string(c, .query)
        group = Self.string(c, .group)
        autoOpen = (try? c.decodeIfPresent(Bool.self, forKey: .autoOpen)) ?? false
    }

    /// Numbers come through `JSONValue.number(Double)` and are re-encoded, so
    /// accept `3`, `3.0` and `"3"` alike.
    private static func int(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int? {
        if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return value }
        if let value = try? c.decodeIfPresent(Double.self, forKey: key) { return Int(value) }
        if let value = try? c.decodeIfPresent(String.self, forKey: key) { return Int(value) }
        return nil
    }

    private static func string(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
        if let value = try? c.decodeIfPresent(String.self, forKey: key), !value.isEmpty { return value }
        if let value = try? c.decodeIfPresent(Double.self, forKey: key) {
            return value == value.rounded() ? String(Int(value)) : String(value)
        }
        return nil
    }
}

/// What one app-action tool result carries.
struct EmetAppActionResult: Sendable, Equatable {
    let main: EmetAppAction?
    let items: [EmetAppAction]
    /// Main first (when it isn't already in `items`), then the cards —
    /// what the card list shows.
    var cards: [EmetAppAction] {
        var list = items
        if let main, !items.contains(where: { $0.cardID == main.cardID }) {
            list.insert(main, at: 0)
        }
        return list
    }
}

extension EmetAppAction {
    /// The four tool names whose results follow this contract.
    static let toolNames: Set<String> = ["openBibleVerse", "openAppScreen", "openContent", "recommendContent"]

    private struct Envelope: Decodable {
        let appAction: EmetAppAction?
        let items: [EmetAppAction]?

        private enum CodingKeys: String, CodingKey { case appAction, items }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            appAction = try? c.decodeIfPresent(EmetAppAction.self, forKey: .appAction)
            // One bad entry must not hide the rest.
            if var list = try? c.nestedUnkeyedContainer(forKey: .items) {
                var decoded: [EmetAppAction] = []
                while !list.isAtEnd {
                    if let entry = try? list.decode(EmetAppAction.self) {
                        decoded.append(entry)
                    } else {
                        _ = try? list.decode(JSONValue.self)
                    }
                }
                items = decoded
            } else {
                items = nil
            }
        }
    }

    /// nil when `tool` is not an app-action tool or carries nothing to show.
    static func result(from tool: AIToolResult) -> EmetAppActionResult? {
        guard toolNames.contains(tool.name),
              let data = try? JSONEncoder().encode(tool.result),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        let result = EmetAppActionResult(main: envelope.appAction, items: envelope.items ?? [])
        return result.cards.isEmpty ? nil : result
    }

    /// The one action a finished reply opens by itself: the first tool
    /// result's `appAction` that the server marked `autoOpen`.
    static func autoOpenAction(in toolData: [AIToolResult]?) -> EmetAppAction? {
        for tool in toolData ?? [] {
            if let main = result(from: tool)?.main, main.autoOpen { return main }
        }
        return nil
    }
}
