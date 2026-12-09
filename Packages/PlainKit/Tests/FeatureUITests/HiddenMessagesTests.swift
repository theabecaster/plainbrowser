import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// Hidden messages' rules (docs/state-rules.md, "Messages: hidden messages"): what is hidden, what
/// a cover keeps, and one visit's shows.
@Suite struct HiddenMessagesTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    static func text(_ words: String, hidden: Bool = false) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date())
        m.isHidden = hidden
        m.reactions = [ChatReaction(emoji: "❤️", count: 1, isMine: true)]
        m.isEdited = true
        m.editHistory = ["before"]
        return m
    }

    static func photo(caption: String = "") -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: caption, date: Date())
        m.media = [ChatMedia(id: "p/0", index: 0, kind: .photo, aspect: 1, thumb: Data([1, 2, 3]), state: .ready)]
        return m
    }

    @Test func hiddenIsMarkedOrMediaInAHideMediaChat() {
        let plain = Self.text("hi"), marked = Self.text("secret", hidden: true), picture = Self.photo()
        #expect(!HiddenMessages.isHidden(plain, hidesMedia: true))
        #expect(HiddenMessages.isHidden(marked, hidesMedia: false))
        #expect(!HiddenMessages.isHidden(picture, hidesMedia: false))
        #expect(HiddenMessages.isHidden(picture, hidesMedia: true))
        #expect(HiddenMessages.isHiddenByChat(picture, hidesMedia: true) && !HiddenMessages.isHiddenByChat(marked, hidesMedia: true))
        // A notice is never hidden, whatever its chat.
        var notice = Self.text("Ana unsent a message.", hidden: true)
        notice.kind = .notice
        #expect(!HiddenMessages.isHidden(notice, hidesMedia: true))
    }

    @Test func aCoverKeepsWhoWhenAndTheSendButNothingItHolds() {
        var m = Self.photo(caption: "the view")
        m.quote = ChatQuote(messageID: UUID(), author: "You", text: "where?")
        m.card = PostCard(url: URL(string: "https://example.com/p")!, platform: nil, authorName: "x", caption: "c", title: "t")
        m.file = ChatFile(name: "secret.pdf", mimeType: "application/pdf", byteSize: 10)
        m.delivery = .failed
        m.canUnsend = true
        let cover = HiddenMessages.covered(m)
        #expect(cover.isCovered && cover.id == m.id && cover.sender == m.sender && cover.date == m.date && cover.delivery == .failed)
        #expect(cover.text.isEmpty && cover.media.isEmpty && cover.card == nil && cover.file == nil && cover.quote == nil)
        #expect(cover.reactions.isEmpty && !cover.isEdited && cover.editHistory.isEmpty && !cover.canEdit)
        // Undo Send stays: taking a message back never shows it.
        #expect(cover.canUnsend)
    }

    @Test func aVisitShowsOneThenAllAndEndsCovered() {
        let a = Self.text("one", hidden: true), b = Self.text("two", hidden: true), c = Self.text("plain")
        var visit = HiddenVisit()
        #expect(visit.apply([a, b, c], hidesMedia: false).map(\.isCovered) == [true, true, false])
        #expect(!visit.offersHideAgain([a, b, c], hidesMedia: false))
        visit.confirm()
        visit.show([a.id])
        #expect(visit.apply([a, b, c], hidesMedia: false).map(\.isCovered) == [false, true, false])
        #expect(visit.mayShow && visit.offersHideAgain([a, b, c], hidesMedia: false))
        // The end: everything covers, and the next show asks.
        let before = visit.generation
        visit.end()
        #expect(visit.apply([a, b, c], hidesMedia: false).map(\.isCovered) == [true, true, false])
        #expect(!visit.mayShow && visit.generation == before + 1)
    }

    @Test func showAllLeavesLaterArrivalsCovered() {
        let a = Self.text("one", hidden: true)
        var visit = HiddenVisit()
        visit.confirm()
        visit.show([a.id])
        let later = Self.photo()
        #expect(visit.apply([a, later], hidesMedia: true).map(\.isCovered) == [false, true])
        // A tap on it shows it without asking: the visit may show.
        #expect(visit.mayShow)
    }

    @Test func hideCoversAtOnceAndUnhideUncoversBeforeTheModelCatchesUp() {
        var a = Self.text("one")
        var visit = HiddenVisit()
        visit.hide(a.id)
        #expect(visit.apply([a], hidesMedia: false)[0].isCovered)
        a.isHidden = true
        visit.settle([a])
        #expect(visit.apply([a], hidesMedia: false)[0].isCovered)
        visit.unhide(a.id)
        #expect(!visit.apply([a], hidesMedia: false)[0].isCovered)
        // A Hide of a shown message covers it again.
        visit.show([a.id])
        visit.hide(a.id)
        #expect(visit.apply([a], hidesMedia: false)[0].isCovered)
    }

    @Test func aQuoteOfACoveredMessageSaysOnlyThat() {
        let target = Self.text("secret", hidden: true)
        var reply = Self.text("answer")
        reply.quote = ChatQuote(messageID: target.id, author: "Ana", text: "secret", isHidden: true)
        var visit = HiddenVisit()
        let shown = visit.apply([target, reply], hidesMedia: false)
        #expect(shown[1].quote?.text == MessagesWording.hiddenMessage && shown[1].quote?.isHidden == true)
        visit.show([target.id])
        #expect(visit.apply([target, reply], hidesMedia: false)[1].quote?.text == "secret")
    }

    @Test func ownSendsHereStayShown() {
        var visit = HiddenVisit()
        var mine = Self.photo()
        mine.isOwn = true
        visit.sent([mine.id])
        #expect(!visit.apply([mine], hidesMedia: true)[0].isCovered)
    }

    @Test func aHideFromElsewhereCoversWhatWasShown() {
        // An own send in a Hide Media chat stays shown; a Hide of it from another device covers it.
        var visit = HiddenVisit()
        var mine = Self.text("mine")
        mine.isOwn = true
        visit.sent([mine.id])
        #expect(visit.coverRehidden([mine], hidesMedia: true).isEmpty)
        mine.isHidden = true
        #expect(visit.coverRehidden([mine], hidesMedia: true) == [mine.id])
        #expect(visit.apply([mine], hidesMedia: true)[0].isCovered)
        // Shown, unhidden elsewhere, then hidden again elsewhere: covered again.
        var other = Self.text("secret", hidden: true)
        visit.show([other.id])
        #expect(visit.coverRehidden([other], hidesMedia: false).isEmpty)
        other.isHidden = false
        #expect(visit.coverRehidden([other], hidesMedia: false).isEmpty)
        other.isHidden = true
        #expect(visit.coverRehidden([other], hidesMedia: false) == [other.id])
        #expect(visit.apply([other], hidesMedia: false)[0].isCovered)
        // An own photo in a Hide Media chat, then marked from a phone that hadn't Hide Media yet.
        var visit2 = HiddenVisit()
        var photo = Self.photo()
        photo.isOwn = true
        visit2.sent([photo.id])
        #expect(visit2.coverRehidden([photo], hidesMedia: true).isEmpty)
        photo.isHidden = true
        #expect(visit2.coverRehidden([photo], hidesMedia: true) == [photo.id])
    }

    @Test func aQuoteIsJudgedByItsTargetAsItIsNow() {
        // A reply made before its target was hidden (its quote says nothing of it), and one of a
        // photo in a chat that turned Hide Media on since.
        let target = Self.text("secret", hidden: true)
        var reply = Self.text("answer")
        reply.quote = ChatQuote(messageID: target.id, author: "Ana", text: "secret")
        #expect(HiddenVisit().apply([target, reply], hidesMedia: false)[1].quote?.text == MessagesWording.hiddenMessage)
        let photo = Self.photo(caption: "the view")
        var answer = Self.text("nice")
        answer.quote = ChatQuote(messageID: photo.id, author: "Ana", text: "the view")
        #expect(HiddenVisit().apply([photo, answer], hidesMedia: true)[1].quote?.text == MessagesWording.hiddenMessage)
        #expect(HiddenVisit().apply([photo, answer], hidesMedia: false)[1].quote?.text == "the view")
    }

    @Test func theFirstChangeAfterAShowIsJudgedAgainstTheShow() {
        // Shown while hidden by the chat; the next change marks it too: covered again.
        var photo = Self.photo()
        var visit = HiddenVisit()
        visit.show([photo.id], in: [photo], hidesMedia: true)
        photo.isHidden = true
        #expect(visit.coverRehidden([photo], hidesMedia: true) == [photo.id])
        // Shown while marked; the next change turns Hide Media on: covered again.
        var marked = Self.photo()
        marked.isHidden = true
        var other = HiddenVisit()
        other.show([marked.id], in: [marked], hidesMedia: false)
        #expect(other.coverRehidden([marked], hidesMedia: true) == [marked.id])
    }

    @Test func theVisitEndsWhenNothingHiddenIsLeft() {
        let a = Self.text("one", hidden: true)
        var visit = HiddenVisit()
        visit.confirm()
        visit.endIfNothingHidden([a], hidesMedia: false)
        #expect(visit.mayShow)
        visit.endIfNothingHidden([Self.text("plain")], hidesMedia: false)
        #expect(!visit.mayShow)
    }

    @Test func aChatWithNothingHiddenIsShownAsItIs() {
        let messages = [Self.text("a"), Self.photo()]
        #expect(HiddenVisit().apply(messages, hidesMedia: false) == messages)
    }

    @Test func theListLineNamesOnlyTheKind() {
        #expect(MessagesFixtureModel.preview(Self.text("secret", hidden: true), inGroup: false) == MessagesWording.hiddenMessage)
        #expect(MessagesFixtureModel.preview(Self.photo(caption: "the view"), inGroup: false, hidesMedia: true) == "Photo")
        #expect(MessagesFixtureModel.preview(Self.photo(caption: "the view"), inGroup: false) == "the view")
    }

    #if os(iOS)
    /// Hide Again over a reply shown with its quote: the quote covers in that frame, though the
    /// store already marks it as a hidden message's (code review 5).
    @Test @MainActor func aShownQuoteCoversInPlace() throws {
        let target = Self.text("secret", hidden: true)
        var reply = Self.text("answer")
        reply.quote = ChatQuote(messageID: target.id, author: "Ana", text: "secret", isHidden: true)
        let timeline = ChatTimeline(messages: [target, reply], isGroup: false, now: Date())
        let rows = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: ChatFonts(category: .large))
        let row = try #require(rows.first { row in
            if case .bubble(_, let bubble) = row.row { bubble.message.id == reply.id } else { false }
        })
        guard case .bubble(_, let covered) = row.quoteCoveredInPlace().row else { Issue.record("not a bubble"); return }
        #expect(covered.message.quote?.text == MessagesWording.hiddenMessage)
        #expect(HiddenMessages.isCoveredQuote(try #require(covered.message.quote)))
        // Covered already: nothing to do.
        #expect(!HiddenMessages.isCoveredQuote(try #require(reply.quote)))
    }

    @Test @MainActor func theCoverIsOneSizeAtEveryTextSize() {
        for category in [UIContentSizeCategory.small, .large, .accessibilityExtraExtraExtraLarge] {
            let size = ChatRowLayout.coverSize(ChatFonts(category: category))
            #expect(abs(size.width - size.height * CGFloat(FixedChoices.messagesHiddenCoverAspect)) < 1.01)
        }
        #expect(ChatRowLayout.coverSize(ChatFonts(category: .accessibilityExtraExtraExtraLarge)).height
            > ChatRowLayout.coverSize(ChatFonts(category: .small)).height)
    }
    #endif
}
