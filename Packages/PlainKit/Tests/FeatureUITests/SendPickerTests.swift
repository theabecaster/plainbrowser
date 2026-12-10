#if os(iOS)
import DesignSystem
import Foundation
import Testing
@testable import FeatureUI

/// Send in Plain's grid without its views: who it lists, in which order, what a search finds,
/// and how many faces fit a row (owner feedback, 2026-12-07).
@MainActor
@Suite struct SendPickerTests {
    private static func person(_ n: Int, _ name: String, _ handle: String) -> ChatPerson {
        ChatPerson(id: MessagesFixtureModel.id(n), name: name, handle: handle)
    }

    private static func chat(_ n: Int, _ title: String, people: [ChatPerson], hoursAgo: Double, group: Bool = false, readOnly: Bool = false)
        -> ChatSummary {
        var summary = ChatSummary(
            id: MessagesFixtureModel.id(100 + n), title: title, isGroup: group, people: people, preview: "Ana said hi",
            date: Date(timeIntervalSince1970: 1_800_000_000 - hoursAgo * 3600)
        )
        summary.isReadOnly = readOnly
        summary.isPinned = n == 4
        return summary
    }

    private static let lucia = person(1, "Lucía Fernández", "lucia")
    private static let leo = person(2, "Leo Park", "leo")
    private static let mia = person(3, "Mia Chen", "mia.c")
    private static let chats = [
        chat(4, "Leo Park", people: [leo], hoursAgo: 30),
        chat(1, "Lucía Fernández", people: [lucia], hoursAgo: 2),
        chat(2, "Run club", people: [leo, mia], hoursAgo: 5, group: true),
        chat(3, "Book club", people: [mia], hoursAgo: 1, group: true, readOnly: true),
        chat(5, "Mia Chen", people: [mia], hoursAgo: 5),
    ]

    @Test func recentChatsComeFirstAndOnlyWhereSomethingCanBeSent() {
        let order = SendPicker.order(Self.chats).map(\.title)
        #expect(order == ["Lucía Fernández", "Run club", "Mia Chen", "Leo Park"], "newest first, a pin moves nothing, ties keep their order")
    }

    @Test func searchFindsNamesAndUsernamesWithoutAccentsNeverMessageText() {
        let all = SendPicker.order(Self.chats)
        #expect(SendPicker.search(all, "lucia").map(\.title) == ["Lucía Fernández"])
        #expect(SendPicker.search(all, "@MIA.C").map(\.title) == ["Run club", "Mia Chen"], "a person's username finds their groups too")
        #expect(SendPicker.search(all, "club").map(\.title) == ["Run club"])
        #expect(SendPicker.search(all, "hi").isEmpty, "the last message's words are not who someone is")
        #expect(SendPicker.search(all, "  ").count == all.count)
    }

    @Test func aRowHoldsThreeFacesOnAPhoneTwoAtAccessibilitySizesMoreWhenWide() {
        #expect(ShareGrid.columns(width: 343, accessible: false) == 3, "an SE inside the margins")
        #expect(ShareGrid.columns(width: 408, accessible: false) == 3, "the largest phone")
        #expect(ShareGrid.columns(width: 343, accessible: true) == 2)
        #expect(ShareGrid.columns(width: 588, accessible: false) == 5, "the Duo's inner sheet")
        #expect(ShareGrid.columns(width: 2000, accessible: false) == ShareGrid.maxColumns)
        #expect(ShareGrid.columns(width: 0, accessible: false) == 3, "before the first layout")
        #expect(ShareGrid.nameLines(accessible: false) == 1 && ShareGrid.nameLines(accessible: true) == 2)
        // The Share extension's denser grid: four to a row on every phone, five on the Duo's
        // outer screen, two at the accessibility sizes, as the larger grid.
        let card = ShareGrid.Card.minColumnWidth
        #expect(ShareGrid.columns(width: 343, accessible: false, narrowest: card) == 4, "an SE inside the margins")
        #expect(ShareGrid.columns(width: 370, accessible: false, narrowest: card) == 4, "an iPhone 17")
        #expect(ShareGrid.columns(width: 408, accessible: false, narrowest: card) == 4, "the Pro Max")
        #expect(ShareGrid.columns(width: 434, accessible: false, narrowest: card) == 5, "the Duo's outer screen")
        #expect(ShareGrid.columns(width: 343, accessible: true, narrowest: card) == 2)
    }

    @Test func aFaceHasTheSameWashAsInMessages() {
        for n in 0..<20 {
            let id = MessagesFixtureModel.id(n)
            #expect(ShareGrid.wash(for: id) == MessagesDesign.avatarTint(for: id))
        }
    }

    @Test func theCrowdScenarioFillsTheGrid() {
        let model = MessagesFixtureModel(.crowd)
        #expect(SendPicker.order(model.conversations).count >= 20)
    }
}
#endif
