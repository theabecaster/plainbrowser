#if os(iOS)
@testable import FeatureUI
import Foundation
import Testing

/// Info's name field (bug audit W1): closing Info with the field untouched never renames the
/// group back over a rename another member made while it was open; a name typed still goes.
@MainActor
struct ChatInfoRenameTests {
    @Test func anUntouchedFieldNeverUndoesAnotherMembersRename() throws {
        let model = MessagesFixtureModel(.standard)
        let chat = MessagesFixtureModel.Conversation.runClub
        let before = try #require(model.summary(chat)?.title)
        #expect(model.summary(chat)?.isGroup == true)
        let state = ChatInfoState(model: model, conversation: chat)
        #expect(state.name == before)
        // Another member renames the group while Info is open.
        model.rename(chat, to: "Sunday Runners")
        state.rename()
        #expect(model.summary(chat)?.title == "Sunday Runners", "the other member's name stands")
    }

    @Test func aTypedNameStillRenames() throws {
        let model = MessagesFixtureModel(.standard)
        let chat = MessagesFixtureModel.Conversation.runClub
        let state = ChatInfoState(model: model, conversation: chat)
        model.rename(chat, to: "Sunday Runners")
        state.name = "Track Club"
        state.rename()
        #expect(model.summary(chat)?.title == "Track Club")
    }
}
#endif
