import BrowserCore
import DesignSystem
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
        #expect(visit.headerAction([a, b, c], hidesMedia: false) == .showAll)
        visit.confirm()
        visit.show([a.id])
        #expect(visit.apply([a, b, c], hidesMedia: false).map(\.isCovered) == [false, true, false])
        #expect(visit.mayShow && visit.headerAction([a, b, c], hidesMedia: false) == .hideAgain)
        // The end: everything covers, and the next show asks.
        let before = visit.generation
        visit.end()
        #expect(visit.apply([a, b, c], hidesMedia: false).map(\.isCovered) == [true, true, false])
        #expect(!visit.mayShow && visit.generation == before + 1)
    }

    /// The owner's answers (2026-12-10): a tap shows only the one tapped; a hidden message that
    /// arrives while others are shown comes covered.
    @Test func aTapShowsOnlyThatOneAndANewHiddenMessageArrivesCovered() {
        #expect(!FixedChoices.messagesHiddenTapShowsAll)
        let a = Self.text("one", hidden: true), b = Self.text("two", hidden: true)
        var visit = HiddenVisit()
        visit.confirm()
        visit.show([a.id])
        #expect(visit.apply([a, b], hidesMedia: false).map(\.isCovered) == [false, true])
        let later = Self.text("three", hidden: true)
        #expect(visit.apply([a, b, later], hidesMedia: false).map(\.isCovered) == [false, true, true])
        // Shown with no second ask: the visit may show.
        #expect(visit.mayShow)
        visit.show([later.id])
        #expect(visit.apply([a, b, later], hidesMedia: false).map(\.isCovered) == [false, true, false])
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

    /// An own send keeps the user's message visible under Hide Media without opening the visit
    /// (`showsAny`) or showing Hide Again.
    @Test(.timeLimit(.minutes(1)))
    func anOwnSendDuringAVisitNeitherOpensItNorShowsHideAgain() {
        var visit = HiddenVisit()
        var plain = Self.text("plain")
        plain.isOwn = true
        visit.sent([plain.id])
        #expect(!visit.showsAny)
        #expect(visit.headerAction([plain], hidesMedia: false) == .none)

        var photoVisit = HiddenVisit()
        var photo = Self.photo()
        photo.isOwn = true
        photoVisit.sent([photo.id])
        #expect(!photoVisit.showsAny)
        #expect(!photoVisit.isCovered(photo, hidesMedia: true))
        #expect(photoVisit.headerAction([photo], hidesMedia: true) != .hideAgain)
    }

    /// Hiding a message the user sent in this visit covers it at once.
    @Test(.timeLimit(.minutes(1)))
    func hidingAnOwnSendCoversIt() {
        var visit = HiddenVisit()
        var mine = Self.text("mine")
        mine.isOwn = true
        visit.sent([mine.id])
        visit.hide(mine.id)
        #expect(visit.isCovered(mine, hidesMedia: false))

        var photoVisit = HiddenVisit()
        var photo = Self.photo()
        photo.isOwn = true
        photoVisit.sent([photo.id])
        #expect(!photoVisit.isCovered(photo, hidesMedia: true))
        photoVisit.hide(photo.id)
        #expect(photoVisit.isCovered(photo, hidesMedia: true))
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

    /// The header's one word: none with nothing hidden, Show All while only covers show, Hide
    /// Again while anything hidden shows (hidden-rework).
    @Test func theHeaderSaysTheWayOut() {
        let a = Self.text("one", hidden: true), plain = Self.text("plain")
        var visit = HiddenVisit()
        #expect(visit.headerAction([plain], hidesMedia: false) == .none)
        #expect(visit.headerAction([a, plain], hidesMedia: false) == .showAll)
        visit.confirm()
        // Confirmed, nothing shown yet: still the way in.
        #expect(visit.headerAction([a, plain], hidesMedia: false) == .showAll)
        visit.show([a.id])
        #expect(visit.headerAction([a, plain], hidesMedia: false) == .hideAgain)
        // An own send shown here that is not hidden says nothing about hidden messages.
        var other = HiddenVisit()
        other.sent([plain.id])
        #expect(other.headerAction([a, plain], hidesMedia: false) == .showAll)
    }

    /// Once nothing hidden shows (the shown one hidden again), the next show asks again; an
    /// ask under way keeps its answer (the generation does not move).
    @Test func nothingShowingClosesTheChat() {
        let a = Self.text("one", hidden: true), b = Self.text("two", hidden: true)
        var visit = HiddenVisit()
        visit.confirm()
        visit.show([a.id], in: [a, b], hidesMedia: false)
        visit.closeIfNothingShows([a, b], hidesMedia: false)
        #expect(visit.mayShow)
        let generation = visit.generation
        visit.hide(a.id)
        visit.closeIfNothingShows([a, b], hidesMedia: false)
        #expect(!visit.mayShow && visit.generation == generation)
    }

    /// Unhide asks for its own lasting change: in a covered chat that ask opens nothing else, so
    /// the next cover still asks (Codex code round 3).
    @Test func anUnhideInACoveredChatLeavesItClosed() {
        let a = Self.text("one", hidden: true), b = Self.text("two", hidden: true)
        var visit = HiddenVisit()
        // The ask for Unhide confirmed the owner (`withOwner(always:)`), then the change.
        visit.confirm()
        visit.unhide(a.id)
        visit.closeIfNothingShows([a, b], hidesMedia: false)
        #expect(!visit.mayShow, "b stays behind its ask")
        // With something hidden on show, the chat was open already and stays so.
        var open = HiddenVisit()
        open.confirm()
        open.show([b.id], in: [a, b], hidesMedia: false)
        open.unhide(a.id)
        open.closeIfNothingShows([a, b], hidesMedia: false)
        #expect(open.mayShow)
    }

    #if os(iOS)
    /// A row shown or hidden keeps its top where it was; one opening past the bottom rises just
    /// enough to show whole, never past the top; the history never scrolls past its ends.
    @Test @MainActor func theRowActedOnStaysPut() {
        // In the middle with room below: nothing moves (top 300 pt down a 700 pt view, 200 tall).
        #expect(ConversationViewController.pinnedOffset(rowTop: 1300, rowHeight: 200, offset: -300, visible: 700, limit: 5000) == 1000)
        // Near the bottom: 500 tall from 400 down overflows by 200; it rises 200.
        #expect(ConversationViewController.pinnedOffset(rowTop: 1400, rowHeight: 500, offset: -400, visible: 700, limit: 5000) == 1200)
        // Taller than the view: its top goes to the view's top, no further.
        #expect(ConversationViewController.pinnedOffset(rowTop: 1400, rowHeight: 900, offset: -400, visible: 700, limit: 5000) == 1400)
        // Partly above the top already: it never moves down for the overflow.
        #expect(ConversationViewController.pinnedOffset(rowTop: 1400, rowHeight: 900, offset: 50, visible: 700, limit: 5000) == 1450)
        // A close at the end: the history cannot scroll past its end, so it comes down.
        #expect(ConversationViewController.pinnedOffset(rowTop: 1400, rowHeight: 44, offset: -400, visible: 700, limit: 900) == 900)
    }
    #endif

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

    /// A file's details that do not fit on one line at the largest text sizes take two, and the
    /// label shows both (design review 1, 17-ax3: "↓ XLSX · 48…" lost the size's unit).
    @Test @MainActor func aFilesDetailsWrapAtTheLargestTextSizes() {
        var m = ChatMessage(id: UUID(), sender: Self.ana, isOwn: false, text: "", date: Date())
        m.file = ChatFile(name: "Race results.xlsx", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", byteSize: 48_000)
        m.file?.state = .remote
        for category in [UIContentSizeCategory.large, .accessibilityExtraLarge, .accessibilityExtraExtraExtraLarge] {
            let fonts = ChatFonts(category: category)
            let layout = ChatMediaLayout(message: m, maxWidth: 300, expanded: false, fonts: fonts)
            let label = UILabel()
            label.font = fonts.cardMeta
            label.numberOfLines = 2
            label.text = "↓ " + layout.detailText
            let needed = label.sizeThatFits(CGSize(width: layout.fileDetail.width, height: .greatestFiniteMagnitude))
            let shown = label.textRect(forBounds: layout.fileDetail, limitedToNumberOfLines: 2)
            #expect(shown.height >= needed.height - 0.5, "\(category.rawValue): the frame holds every line the label needs")
            #expect(layout.size.height >= layout.fileDetail.maxY, "\(category.rawValue): inside the card")
        }
    }

    /// A photo's caption under an opening cover: its words wait for the outline to hold them
    /// (Codex design rounds 1 and 2), and only for an edge that has yet to pass them (round 7).
    @Test func aCaptionsWordsWaitOnlyForTheEdgesThatMustPassThem() {
        let words = CGRect(x: 20, y: 200, width: 120, height: 20)
        // Opening down and out from a small cover: the bottom edge has the farthest to go.
        let opening = ChatMessageCell.shareToHold(words, opening: CGRect(x: 10, y: 10, width: 60, height: 36), to: CGRect(x: 10, y: 10, width: 200, height: 220))
        #expect(abs(opening - (220.0 - 46) / (230 - 46)) < 0.0001)
        // Edges that stay put or move inward while staying past the words never delay them.
        #expect(ChatMessageCell.shareToHold(words, opening: CGRect(x: 0, y: 0, width: 300, height: 300), to: CGRect(x: 10, y: 10, width: 250, height: 250)) == 0)
        #expect(ChatMessageCell.shareToHold(words, opening: CGRect(x: 0, y: 0, width: 300, height: 300), to: CGRect(x: 0, y: 0, width: 300, height: 300)) == 0)
        // An outline that ends short of the words: they wait for the end.
        #expect(ChatMessageCell.shareToHold(words, opening: CGRect(x: 0, y: 0, width: 60, height: 36), to: CGRect(x: 0, y: 0, width: 100, height: 300)) == 1)
    }

    @Test @MainActor func theCoverIsOneSizeAtEveryTextSize() {
        for category in [UIContentSizeCategory.small, .large, .accessibilityExtraExtraExtraLarge] {
            let size = ChatRowLayout.coverSize(ChatFonts(category: category))
            #expect(abs(size.width - size.height * CGFloat(FixedChoices.messagesHiddenCoverAspect)) < 1.01)
        }
        #expect(ChatRowLayout.coverSize(ChatFonts(category: .accessibilityExtraExtraExtraLarge)).height
            > ChatRowLayout.coverSize(ChatFonts(category: .small)).height)
    }

    /// In the narrow pane beside the page (the Duo's inner screen), the header's controls keep
    /// their words on one line, inside the header, at every text size the header allows, and the
    /// title gives way (duo-inner capture, 2026-12-10; Codex code round 14).
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityMedium, .accessibilityExtraExtraExtraLarge])
    @MainActor func theHeadersWordsStayOnOneLineInANarrowPane(_ size: UIContentSizeCategory) throws {
        func lay(_ header: ChatHeaderView) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            window.traitOverrides.preferredContentSizeCategory = size
            window.addSubview(header)
            header.frame = CGRect(x: 0, y: 0, width: 300, height: 140)
            window.layoutIfNeeded()
            header.layoutIfNeeded()
            return window
        }
        func check(_ control: UIView, in header: ChatHeaderView, word: String? = nil) throws {
            let frame = control.convert(control.bounds, to: header)
            #expect(frame.width >= 44 && frame.minX >= 0 && frame.maxX <= header.bounds.width, "inside: \(frame)")
            guard let word else { return }
            let button = try #require(control as? UIButton)
            #expect(button.configuration?.title == word)
            let label = try #require(button.titleLabel)
            let line = label.font.lineHeight
            #expect(label.frame.height > 0 && label.frame.height < line * 1.5, "one line: \(label.frame.height) against \(line)")
            #expect(button.frame.width >= button.intrinsicContentSize.width - 0.5)
        }

        // The conversation: back, the person's avatar and name, and Hide Again.
        let conversation = ChatHeaderView()
        let title = ConversationTitleButton()
        title.show(ChatSummary(
            id: MessagesFixtureModel.id(990), title: "A name long enough to take the whole row and more",
            isGroup: false, people: [], preview: "", date: Date()
        ))
        conversation.setLeading(symbol: "chevron.backward", label: "Back", identifier: "back") {}
        conversation.setTitleView(title)
        conversation.setTrailing(title: MessagesWording.hideAgain, identifier: "chat.showAll") {}
        let window = lay(conversation)
        defer { withExtendedLifetime(window) {} }
        try check(conversation.trailingControl, in: conversation, word: MessagesWording.hideAgain)
        let titleFrame = title.convert(title.bounds, to: conversation)
        let wordFrame = conversation.trailingControl.convert(conversation.trailingControl.bounds, to: conversation)
        #expect(titleFrame.width > 0 && titleFrame.maxX <= wordFrame.minX + 0.5, "the title gives way: \(titleFrame) \(wordFrame)")

        // The list beside the page: New Message, Add Friends, the Passport and Done.
        let list = ChatHeaderView()
        list.setLeading(symbol: "square.and.pencil", label: MessagesWording.newMessage, identifier: "messages.new") {}
        list.addLeading(symbol: Glyph.addFriend.rawValue, label: MessagesWording.addFriend, identifier: "messages.addFriends") {}
        list.setTrailing(title: MessagesWording.done, identifier: "messages.done") {}
        _ = list.addTrailingAvatar(label: MessagesWording.passport, identifier: "messages.passport") {}
        let listWindow = lay(list)
        defer { withExtendedLifetime(listWindow) {} }
        func all(_ view: UIView) -> [UIView] { view.subviews + view.subviews.flatMap(all) }
        let controls = all(list).compactMap { $0 as? UIButton }.filter { !$0.isHidden }
        #expect(controls.count >= 4)
        let done = try #require(controls.first { $0.configuration?.title == MessagesWording.done })
        for control in controls { try check(control, in: list, word: control === done ? MessagesWording.done : nil) }
    }
    #endif
}
