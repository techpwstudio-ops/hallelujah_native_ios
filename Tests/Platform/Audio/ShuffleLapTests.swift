import Foundation
import Testing
@testable import Hallelujah

/// Repeat-all under shuffle replayed the identical shuffled order every lap.
@MainActor
struct ShuffleLapTests {
    private let songs = (0..<12).map { Song.fixture(id: "s\($0)") }

    @Test func everySongSurvivesExactlyOnce() {
        let lap = QueueController.nextShuffleLap(songs, justPlayedID: "s5")
        #expect(lap.count == songs.count)
        #expect(Set(lap.map(\.id)) == Set(songs.map(\.id)))
    }

    @Test func theSongJustPlayedGoesLastSoTheLapNeverOpensOnIt() {
        let lap = QueueController.nextShuffleLap(songs, justPlayedID: "s11")
        #expect(lap.last?.id == "s11")
        #expect(lap.first?.id != "s11")
    }

    @Test func lapsDoNotAllComeOutInTheSameOrder() {
        let orders = Set((0..<10).map { _ in
            QueueController.nextShuffleLap(songs, justPlayedID: "s11").map(\.id)
        })
        #expect(orders.count > 1)
    }

    @Test func degenerateQueuesAreLeftAlone() {
        #expect(QueueController.nextShuffleLap([], justPlayedID: "x").isEmpty)
        #expect(QueueController.nextShuffleLap([.fixture(id: "a")], justPlayedID: "a").map(\.id) == ["a"])
        #expect(QueueController.nextShuffleLap(songs, justPlayedID: "nope").count == songs.count)
    }
}
