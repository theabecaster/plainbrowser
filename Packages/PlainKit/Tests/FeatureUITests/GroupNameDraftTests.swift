import Testing
@testable import FeatureUI

@MainActor
@Suite struct GroupNameDraftTests {
    @Test func untouchedNameNeverSends() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.follow("Lisbon trip")

        #expect(draft.text == "Lisbon trip")
        #expect(draft.outgoing(title: "Lisbon trip", isGroup: true) == nil)
    }

    @Test func untouchedNameDoesNotOverwriteRemoteRename() {
        var draft = GroupNameDraft()
        draft.follow("Trip")

        #expect(draft.outgoing(title: "Lisbon trip", isGroup: true) == nil)
    }

    @Test func editedNameSends() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")

        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
        #expect(draft.outgoing(title: "Trip", isGroup: true) == nil)
    }

    @Test func editedNameStaysAfterRemoteRename() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")
        draft.follow("Lisbon trip")

        #expect(draft.text == "Rome")
        #expect(draft.outgoing(title: "Lisbon trip", isGroup: true) == "Rome")
    }

    @Test func refocusAllowsResend() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")

        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
        draft.refocus()
        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
    }

    @Test func blankAndSameNamesDoNotSend() {
        var draft = GroupNameDraft()
        draft.edit("  ")
        #expect(draft.outgoing(title: "Trip", isGroup: true) == nil)

        draft.edit("Trip")
        #expect(draft.outgoing(title: "Trip", isGroup: true) == nil)
    }

    @Test func directChatNeverSends() {
        var draft = GroupNameDraft()
        draft.edit("x")

        #expect(draft.outgoing(title: "Trip", isGroup: false) == nil)
    }

    @Test func editThenRevertIsNotAnEdit() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")
        draft.edit("Trip")
        draft.follow("Lisbon trip")

        #expect(draft.text == "Lisbon trip")
        #expect(draft.outgoing(title: "Lisbon trip", isGroup: true) == nil)
    }

    @Test func sentThenRemoteRenameIsNotOverwritten() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")

        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
        draft.follow("Rome")
        draft.refocus()
        draft.follow("Lisbon trip")

        #expect(draft.text == "Lisbon trip")
        #expect(draft.outgoing(title: "Lisbon trip", isGroup: true) == nil)
    }

    @Test func failedRenameIsSendableAfterRefocus() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")

        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
        draft.refocus()

        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
    }

    @Test func titleCatchingUpToDraftEndsTheEdit() {
        var draft = GroupNameDraft()
        draft.follow("Trip")
        draft.edit("Rome")

        #expect(draft.outgoing(title: "Trip", isGroup: true) == "Rome")
        draft.refocus()
        draft.follow("Rome")
        draft.follow("Lisbon")

        #expect(draft.text == "Lisbon")
        #expect(draft.outgoing(title: "Lisbon", isGroup: true) == nil)
    }
}
