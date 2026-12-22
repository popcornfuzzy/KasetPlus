import AppKit
import Testing
@testable import Kaset

/// Coverage for the snapshot Home's collection view applies.
@Suite(.serialized)
@MainActor
struct HomeFeedSnapshotTests {
    @Test("A shelf becomes a title section and a row section")
    func shelfBecomesTwoSections() {
        let section = TestFixtures.makeHomeSection(title: "Quick picks", itemCount: 4)
        let snapshot = HomeFeedSnapshot.make(sections: [section])

        #expect(snapshot.numberOfSections == 2)
        #expect(snapshot.itemIdentifiers(inSection: .header(section.id)).count == 1)
        // The whole shelf is one row item, hosted by one view and scrolled sideways inside it.
        #expect(snapshot.itemIdentifiers(inSection: .items(section.id)).count == 1)
    }

    @Test("The same item in two shelves keeps unique identifiers")
    func repeatedItemsStayUnique() {
        let first = TestFixtures.makeHomeSection(id: "first", title: "A", itemCount: 3)
        let second = HomeSection(id: "second", title: "B", items: first.items)
        let snapshot = HomeFeedSnapshot.make(sections: [first, second])

        let identifiers = snapshot.itemIdentifiers
        #expect(Set(identifiers).count == identifiers.count)
        #expect(identifiers.count == 2 + 2)
    }

    @Test("Only a chart shelf carries its ranking flag")
    func chartsCarryRankingFlag() {
        let chart = TestFixtures.makeHomeSection(title: "Top songs", itemCount: 3, isChart: true)
        let plain = TestFixtures.makeHomeSection(title: "New releases", itemCount: 3)
        let snapshot = HomeFeedSnapshot.make(sections: [chart, plain])

        let shelves = snapshot.itemIdentifiers.compactMap { item -> Bool? in
            guard case let .shelf(_, items, isChart) = item else { return nil }
            #expect(items.count == 3)
            return isChart
        }
        #expect(shelves == [true, false])
    }
}
