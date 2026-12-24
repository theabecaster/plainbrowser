import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// The last section of a message's hold menu, what takes it away, per message state
/// (docs/state-rules.md, "Message menu"; owner, 2026-12-11: "Delete for Me on delivered messages:
/// yes, in the chat and the gallery"), and what Delete for Me leaves behind in the made-up world.
@Suite struct MessageMenuRemovalTests {
    static let me = ChatPerson(id: UUID(), name: "You", handle: "me")
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    static func message(
        own: Bool, delivery: ChatDelivery? = nil, kind: ChatMessage.Kind = .message, sent: Date = Date(), canUnsend: Bool = false
    ) -> ChatMessage {
        ChatMessage(
            id: UUID(), kind: kind, sender: own ? me : ana, isOwn: own, text: "Hi", date: sent,
            delivery: own ? delivery : nil, canUnsend: canUnsend
        )
    }

    @Test func aMessageThatLeftOffersDeleteForMe() {
        for delivery in [ChatDelivery.sent, .delivered, .read] {
            #expect(ChatMessageMenuRules.removals(for: Self.message(own: true, delivery: delivery)) == [.deleteForMe])
        }
        // Someone else's, text or media.
        #expect(ChatMessageMenuRules.removals(for: Self.message(own: false)) == [.deleteForMe])
        var photo = Self.message(own: false)
        photo.media = [ChatMedia(id: "m", index: 0, kind: .photo, aspect: 1, file: nil, state: .remote)]
        #expect(ChatMessageMenuRules.removals(for: photo) == [.deleteForMe])
    }

    /// A picture still going up past Undo Send's window, or never offering it: the menu cancels.
    @Test func ownPhotoOnItsWayOffersUndoSendElseCancelUpload() {
        let sent = Date()
        var own = Self.message(own: true, delivery: .sending, sent: sent, canUnsend: true)
        own.media = [ChatMedia(id: "m", index: 0, kind: .video, aspect: 1)]
        #expect(ChatMessageMenuRules.removals(for: own, now: sent) == [.undoSend])
        #expect(ChatMessageMenuRules.removals(for: own, now: sent.addingTimeInterval(FixedChoices.messagesUnsendWindow + 1)) == [.cancelUpload])
        #expect(ChatMessageMenuRules.removals(for: Self.message(own: true, delivery: .sending)) == [])
    }

    @Test func ownInsideUndoSendsWindowOffersBothUndoSendFirst() {
        let sent = Date()
        let own = Self.message(own: true, delivery: .delivered, sent: sent, canUnsend: true)
        #expect(ChatMessageMenuRules.removals(for: own, now: sent) == [.undoSend, .deleteForMe])
        // The window as it is when the menu opens: Undo Send goes, Delete for Me stays.
        #expect(ChatMessageMenuRules.removals(for: own, now: sent.addingTimeInterval(FixedChoices.messagesUnsendWindow + 1)) == [.deleteForMe])
        // Someone else's never has Undo Send, whatever the flag says.
        #expect(ChatMessageMenuRules.removals(for: Self.message(own: false, canUnsend: true), now: sent) == [.deleteForMe])
    }

    @Test func aMessageThatNeverLeftKeepsItsDeleteOnly() {
        #expect(ChatMessageMenuRules.removals(for: Self.message(own: true, delivery: .failed)) == [.delete])
        #expect(ChatMessageMenuRules.removals(for: Self.message(own: true, delivery: .waitingForAccept)) == [.delete])
        // Still sending: nothing to take away yet.
        #expect(ChatMessageMenuRules.removals(for: Self.message(own: true, delivery: .sending)).isEmpty)
    }

    @Test func conversationLinesAndCoversHaveNoDeleteForMe() {
        for kind in [ChatMessage.Kind.notice, .waiting, .keyChange] {
            #expect(ChatMessageMenuRules.removals(for: Self.message(own: false, kind: kind)).isEmpty)
        }
        var covered = Self.message(own: false)
        covered.isHidden = true
        covered.isCovered = true
        #expect(ChatMessageMenuRules.removals(for: covered).isEmpty)
    }

    /// Delete for Me in the made-up world, as the service does it: the message leaves the chat,
    /// a reply to it quotes it as gone, and the list's row shows the message before it.
    @MainActor @Test func deleteForMeLeavesAGoneQuoteAndANewPreview() async throws {
        let model = MessagesFixtureModel(.standard)
        let ana = MessagesFixtureModel.Conversation.ana
        let reply = try #require(model.messages(in: ana).first { $0.quote?.text != nil })
        let original = try #require(reply.quote?.messageID)
        #expect(await model.deleteForMe(original, in: ana, as: model.removalAccount))
        #expect(!model.messages(in: ana).contains { $0.id == original })
        let quote = try #require(model.messages(in: ana).first { $0.id == reply.id }?.quote)
        #expect(quote.text == nil)

        // The last message goes: the row's preview and time are the one before it.
        let last = try #require(model.messages(in: ana).last { $0.kind != .notice })
        let previous = try #require(model.messages(in: ana).last { $0.kind != .notice && $0.id != last.id })
        #expect(await model.deleteForMe(last.id, in: ana, as: model.removalAccount))
        #expect(model.messages(in: ana).last { $0.kind != .notice }?.id == previous.id)
        let summary = try #require(model.summary(ana))
        #expect(summary.preview == MessagesFixtureModel.preview(previous, inGroup: summary.isGroup, hidesMedia: summary.hidesMedia))
        #expect(summary.date == previous.date)
    }
}
