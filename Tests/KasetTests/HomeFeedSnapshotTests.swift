import AppKit
import Testing
@testable import Kaset

/// Coverage for the snapshot Home's collection view applies.
@Suite(.serialized)
@MainActor
struct HomeFeedSnapshotTests {
    @Test("A shelf becomes a title section and a row of card items")
    func shelfBecomesTwoSections() {
        let section = TestFixtures.makeHomeSection(title: "Quick picks", itemCount: 4)
        let snapshot = HomeFeedSnapshot.make(sections: [section])

        #expect(snapshot.numberOfSections == 2)
        #expect(snapshot.itemIdentifiers(inSection: .header(section.id)).count == 1)
        // Every card is its own recycled item in the shelf's orthogonal section.
        #expect(snapshot.itemIdentifiers(inSection: .items(section.id)).count == 4)
    }

    @Test("The same item in two shelves keeps unique identifiers")
    func repeatedItemsStayUnique() {
        let first = TestFixtures.makeHomeSection(id: "first", title: "A", itemCount: 3)
        let second = HomeSection(id: "second", title: "B", items: first.items)
        let snapshot = HomeFeedSnapshot.make(sections: [first, second])

        let identifiers = snapshot.itemIdentifiers
        #expect(Set(identifiers).count == identifiers.count)
        // Two titles and three cards per shelf, with no identifier colliding across shelves.
        #expect(identifiers.count == 1 + 3 + 1 + 3)
    }

    @Test("Only a chart shelf ranks its cards")
    func chartsCarryRankingFlag() {
        let chart = TestFixtures.makeHomeSection(title: "Top songs", itemCount: 3, isChart: true)
        let plain = TestFixtures.makeHomeSection(title: "New releases", itemCount: 3)
        let snapshot = HomeFeedSnapshot.make(sections: [chart, plain])

        let chartRanks = snapshot.itemIdentifiers(inSection: .items(chart.id)).compactMap { item -> Int? in
            guard case let .card(_, _, rank) = item else { return nil }
            return rank
        }
        let plainRanks = snapshot.itemIdentifiers(inSection: .items(plain.id)).compactMap { item -> Int? in
            guard case let .card(_, _, rank) = item else { return nil }
            return rank
        }
        #expect(chartRanks == [1, 2, 3])
        #expect(plainRanks.isEmpty)
    }
}
