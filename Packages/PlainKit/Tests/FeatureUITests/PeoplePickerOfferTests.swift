#if os(iOS)
import Foundation
import Testing
@testable import FeatureUI

/// Who New Message offers (lead, 2026-12-16): Plain Team for a new chat with one person while it
/// can be reached (the model gives none when it cannot: no anchor, not trusted, blocked), never
/// twice, and never for a group or Add Members.
struct PeoplePickerOfferTests {
    private let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")
    private let ben = ChatPerson(id: UUID(), name: "Ben", handle: "ben")
    private let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")

    @Test func aNewChatOffersPlainTeam() {
        let offered = PeoplePickerView.offered(friends: [ana, ben], requested: [], plainTeam: team, picksSeveral: false)
        #expect(offered.map(\.handle) == ["ana", "ben", "plain.team"])
    }

    @Test func neverTwice() {
        let offered = PeoplePickerView.offered(friends: [ana, team], requested: [], plainTeam: team, picksSeveral: false)
        #expect(offered.filter { $0.id == team.id }.count == 1)
    }

    @Test func notWhenItCannotBeReached() {
        // No anchor, not trusted or blocked: the model gives no Plain Team.
        #expect(PeoplePickerView.offered(friends: [ana], requested: [], plainTeam: nil, picksSeveral: false).map(\.handle) == ["ana"])
    }

    @Test func neverForAGroupOrAddMembers() {
        // A new group and Add Members both pick several.
        let offered = PeoplePickerView.offered(friends: [ana], requested: [ben], plainTeam: team, picksSeveral: true)
        #expect(!offered.contains { $0.id == team.id })
        #expect(offered.map(\.handle) == ["ana", "ben"])
    }
}
#endif
