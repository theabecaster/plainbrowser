import Foundation
@testable import Messages
import Testing

/// Who a share goes to (Send in Plain's grid and the Share extension's): picks in tap order,
/// kept while a search hides them, and Send's words.
@Suite struct SharePicksTests {
    private struct Item: Identifiable, Equatable {
        let id: Int
        let title: String
    }

    @Test func aTapPicksAndASecondTapUnpicks() {
        var picks = SharePicks<Int>()
        #expect(picks.isEmpty)
        #expect(picks.toggle(3) == true)
        #expect(picks.toggle(1) == true)
        #expect(picks.ids == [3, 1], "in the order they were tapped")
        #expect(picks.toggle(3) == false)
        #expect(picks.ids == [1] && picks.count == 1 && !picks.contains(3))
    }

    @Test func picksOutliveTheSearchThatHidesThem() {
        let all = [Item(id: 1, title: "Ana"), Item(id: 2, title: "Leo"), Item(id: 3, title: "Mia")]
        var picks = SharePicks<Int>()
        picks.toggle(2)
        // A search shows only Mia; Leo stays picked and still goes.
        let shown = all.filter { $0.title == "Mia" }
        picks.toggle(shown[0].id)
        #expect(picks.picked(in: all).map(\.title) == ["Leo", "Mia"])
    }

    @Test func aChatThatLeftTheListLeavesThePicks() {
        var picks = SharePicks([1, 2, 2, 3])
        #expect(picks.ids == [1, 2, 3], "no pick twice")
        picks.keep([1, 3])
        #expect(picks.ids == [1, 3])
        #expect(picks.picked(in: [Item(id: 3, title: "Mia")]).map(\.id) == [3])
    }

    @Test func sendSaysWhoItGoesTo() {
        #expect(ShareTargets.sendTitle(names: []) == "Send")
        #expect(ShareTargets.sendTitle(names: [("Ana Reyes", false)]) == "Send to Ana")
        #expect(ShareTargets.sendTitle(names: [("Run club", true)]) == "Send to Run club")
        #expect(ShareTargets.sendTitle(names: [("Ana Reyes", false), ("Run club", true)]) == "Send to 2")
        #expect(ShareTargets.sendLabel([]) == nil)
        #expect(ShareTargets.sendLabel(["Ana Reyes"]) == "Send to Ana Reyes")
        #expect(ShareTargets.sendLabel(["Ana Reyes", "Leo Park"]) == "Send separately to Ana Reyes and Leo Park")
    }
}
