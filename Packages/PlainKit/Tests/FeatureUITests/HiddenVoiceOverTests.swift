#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// What VoiceOver hears of hidden messages (hidden-rework; docs/research/hidden-rework.md,
/// "What VoiceOver hears"): a cover says who and when, never what; its actions; the message once
/// shown; the header's Show All and Hide Again; and where VoiceOver goes after each double tap.
/// The conversation is Ivy's on the made-up data (`.hidden`: its media hidden, two texts marked).
@MainActor
@Suite(.serialized)
struct HiddenVoiceOverTests {
    /// What the conversation told VoiceOver, with VoiceOver on and its focus where the test puts it.
    final class Heard {
        var focus: AnyObject?
        var posts: [(UIAccessibility.Notification, AnyObject?)] = []

        func saidLayoutChanged(to element: AnyObject) -> Bool {
            posts.contains { $0.0 == .layoutChanged && $0.1 === element }
        }
    }

    private func open() async throws -> (ConversationViewController, UIWindow, MessagesFixtureModel) {
        let model = MessagesFixtureModel(.hidden)
        let controller = ConversationViewController(conversation: MessagesFixtureModel.MediaConversation.ivy, model: model, host: Host())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        try await until("the history shows covers") { !covered(controller).isEmpty }
        return (controller, window, model)
    }

    private func cells(_ controller: ConversationViewController) -> [ChatMessageCell] {
        controller.collectionView.layoutIfNeeded()
        let area = controller.collectionView.bounds
        return controller.collectionView.visibleCells.compactMap { $0 as? ChatMessageCell }
            .filter { $0.message != nil && !$0.isHidden && $0.frame.intersects(area) }
            .sorted { $0.frame.minY < $1.frame.minY }
    }

    private func covered(_ controller: ConversationViewController) -> [ChatMessageCell] {
        cells(controller).filter { $0.message?.isCovered == true }
    }

    private func cell(_ id: UUID, in controller: ConversationViewController) -> ChatMessageCell? {
        cells(controller).first { $0.message?.id == id }
    }

    /// Returns as soon as `condition` holds; the deadline only guards against a hang (our own
    /// pipeline: 30 s, docs/testing.md).
    private func until(_ what: String, timeout: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let clock = ContinuousClock(), end = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < end else {
                Issue.record("timed out: \(what)")
                return
            }
            // The poll's interval (a measure runs off the main thread, then a spring).
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func actionNames(_ cell: ChatMessageCell) -> [String] {
        (cell.accessibilityCustomActions ?? []).map(\.name)
    }

    /// The words the model holds for a message: never in what a cover says.
    private func words(of id: UUID, _ model: MessagesFixtureModel) -> [String] {
        guard let message = model.messages(in: MessagesFixtureModel.MediaConversation.ivy).first(where: { $0.id == id }) else { return [] }
        let all: [String] = [message.text] + message.media.map(\.id) + [message.file?.name ?? ""]
        return all.filter { !$0.isEmpty }
    }

    @Test func aCoverSaysWhoAndWhenNeverWhatAndOffersItsActions() async throws {
        let (controller, window, model) = try await open()
        defer { withExtendedLifetime(window) {} }
        // The header (back, name, its word) is read before the history, the composer last. A
        // modal card over the conversation (the quick reactions here, the reactions' card too) is
        // the only element while it is open: the fixed order used to lead VoiceOver past it to the
        // header and the composer (reaction-who, 2026-12-16; it replaces Codex code round 11's
        // "what comes later is read too"). Its escape gesture closes it, the one way out, and the
        // full order is back.
        func order() -> [String] {
            (controller.view.accessibilityElements ?? []).map { "\(type(of: $0))" }
        }
        #expect(order() == ["ChatHeaderView", "UICollectionView", "JumpToLatestButton", "ChatComposerView"], "\(order())")
        let focus = try #require(covered(controller).first)
        let picker = ChatTapbackView(emojis: FixedChoices.messagesQuickReactions, selected: nil)
        picker.show(over: focus, in: controller.view, own: false)
        #expect(order() == ["ChatTapbackView"], "\(order())")
        #expect(picker.accessibilityViewIsModal, "VoiceOver stays in the picker while it is open")
        UIView.performWithoutAnimation {
            #expect(picker.accessibilityPerformEscape(), "the escape gesture closes the picker")
        }
        try await until("the picker is gone") { picker.superview == nil }
        #expect(order() == ["ChatHeaderView", "UICollectionView", "JumpToLatestButton", "ChatComposerView"], "\(order())")
        for cover in covered(controller) {
            let label = try #require(cover.accessibilityLabel)
            #expect(cover.isAccessibilityElement)
            #expect(label.hasPrefix(MessagesWording.hiddenMessage + ", "), "\(label)")
            let message = try #require(cover.message)
            #expect(label.contains(message.isOwn ? MessagesWording.youName : message.sender.name), "who: \(label)")
            for word in words(of: message.id, model) { #expect(!label.contains(word), "a cover never says \(word)") }
            #expect(cover.accessibilityValue == nil)
            #expect(cover.accessibilityHint == MessagesWording.showHint)
            #expect(cover.accessibilityTraits.contains(.button))
            #expect(cover.accessibilityIdentifier == "chat.cover")
            let names = actionNames(cover)
            // Show All says that it lasts until you leave, as the menu's second line does.
            #expect(names.contains("\(MessagesWording.showAll), \(MessagesWording.untilYouLeave)"), "\(names)")
            // Nothing that opens or reads what it holds.
            for name in names {
                #expect(name != MessagesWording.open && name != MessagesWording.tapToLoad && !name.hasPrefix(MessagesWording.reply), "\(name)")
            }
        }
        // A text marked hidden offers Unhide, which lasts, with its second line too.
        let history = model.messages(in: MessagesFixtureModel.MediaConversation.ivy)
        for cover in covered(controller) {
            guard let source = history.first(where: { $0.id == cover.message?.id }), source.isHidden,
                  !HiddenMessages.isHiddenByChat(source, hidesMedia: true) else { continue }
            #expect(actionNames(cover).contains("\(MessagesWording.unhide), \(MessagesWording.onAllYourDevices)"))
        }
        // The header's word.
        let word = controller.header.trailingControl
        #expect(word.isAccessibilityElement && !word.accessibilityElementsHidden)
        #expect(word.accessibilityLabel == MessagesWording.showAll)
        #expect(word.accessibilityTraits.contains(.button))
    }

    @Test func aDoubleTapOnACoverReadsTheMessageThenHideAgainReadsShowAll() async throws {
        let heard = Heard()
        let (controller, window, model) = try await open()
        defer { withExtendedLifetime(window) {} }
        controller.voiceOver = .init(isRunning: { true }, focused: { heard.focus }, post: { heard.posts.append(($0, $1.map { $0 as AnyObject })) })
        // The simulator has no passcode to ask with; confirmed, as after Face ID.
        controller.hiddenVisit.confirm()

        // VoiceOver on a cover, double tap: the message shows and VoiceOver reads it there.
        let cover = try #require(covered(controller).first)
        let id = try #require(cover.message?.id)
        heard.focus = cover
        #expect(cover.accessibilityActivate())
        try await until("the message shows") { cell(id, in: controller)?.message?.isCovered == false }
        let shown = try #require(cell(id, in: controller))
        try await until("VoiceOver is sent to the shown message") { heard.saidLayoutChanged(to: shown) }
        let label = try #require(shown.accessibilityLabel)
        #expect(!label.hasPrefix(MessagesWording.hiddenMessage), "\(label)")
        let message = try #require(shown.message)
        #expect(label.hasPrefix(message.isOwn ? MessagesWording.youName : message.sender.name), "who first: \(label)")
        if !message.text.isEmpty { #expect(label.contains(message.text), "what it holds: \(label)") }
        #expect(shown.accessibilityHint == nil)
        #expect(shown.accessibilityIdentifier == (message.isOwn ? "chat.bubble.own" : "chat.bubble.theirs"))
        // Its actions now: a marked one offers Unhide; one the chat hides offers neither.
        let names = actionNames(shown)
        let source = model.messages(in: MessagesFixtureModel.MediaConversation.ivy).first { $0.id == id }
        if source?.isHidden == true, let source, !HiddenMessages.isHiddenByChat(source, hidesMedia: true) {
            #expect(names.contains("\(MessagesWording.unhide), \(MessagesWording.onAllYourDevices)"), "\(names)")
        }
        #expect(!names.contains { $0.hasPrefix(MessagesWording.showAll) }, "\(names)")
        // The header now says the way out.
        let word = controller.header.trailingControl
        #expect(word.accessibilityLabel == MessagesWording.hideAgain)
        #expect(!heard.saidLayoutChanged(to: word), "VoiceOver stays on the message, not the header")

        // VoiceOver on Hide Again, double tap: every message covers, the word reads Show All.
        heard.focus = word
        heard.posts = []
        try #require(word as? UIButton).sendActions(for: .primaryActionTriggered)
        try await until("everything covers again") { cells(controller).allSatisfy { cell in cell.message?.id != id || cell.message?.isCovered == true } }
        #expect(word.accessibilityLabel == MessagesWording.showAll)
        #expect(heard.saidLayoutChanged(to: word), "VoiceOver reads the header's new word")
        let again = try #require(cell(id, in: controller))
        #expect(again.accessibilityLabel?.hasPrefix(MessagesWording.hiddenMessage + ", ") == true)
        #expect(again.accessibilityHint == MessagesWording.showHint)
        for word in words(of: id, model) { #expect(again.accessibilityLabel?.contains(word) == false) }

        // VoiceOver on Show All, double tap: everything shows, the word reads Hide Again, and
        // VoiceOver stays on it (no message was pointed at).
        controller.hiddenVisit.confirm()
        heard.posts = []
        try #require(word as? UIButton).sendActions(for: .primaryActionTriggered)
        try await until("everything shows") { covered(controller).isEmpty }
        #expect(word.accessibilityLabel == MessagesWording.hideAgain)
        #expect(heard.saidLayoutChanged(to: word))
        #expect(heard.posts.allSatisfy { $0.1 === word }, "nothing else is announced")
    }

    @Test func aDoubleTapOnTheUsersOwnCoverShowsIt() async throws {
        let (controller, window, _) = try await open()
        defer { withExtendedLifetime(window) {} }
        controller.hiddenVisit.confirm()
        let cover = try #require(covered(controller).first { $0.message?.isOwn == true }, "a covered own message in the fixture")
        let id = try #require(cover.message?.id)
        let bubble = try #require(cover.focusView)
        let point = cover.accessibilityActivationPoint
        let bubbleFrame = UIAccessibility.convertToScreenCoordinates(bubble.bounds, in: bubble)
        #expect(bubbleFrame.contains(point), "activation point \(point) lies inside bubble \(bubbleFrame)")
        #expect(cover.accessibilityActivate())
        try await until("the message shows") { cell(id, in: controller)?.message?.isCovered == false }
    }

    /// VoiceOver may keep a shown message's actions: after Hide Again none of them runs.
    @Test func aShownMessagesActionsDoNothingOnceItIsCovered() async throws {
        let (controller, window, _) = try await open()
        defer { withExtendedLifetime(window) {} }
        controller.hiddenVisit.confirm()
        let cover = try #require(covered(controller).first)
        let id = try #require(cover.message?.id)
        #expect(cover.accessibilityActivate())
        try await until("the message shows") { cell(id, in: controller)?.message?.isCovered == false }
        let held = try #require(cell(id, in: controller)?.accessibilityCustomActions)
        #expect(!held.isEmpty)
        controller.endHiddenVisit("hideAgain")
        try await until("covered again") { cell(id, in: controller)?.message?.isCovered == true }
        // Who has read it is said on a cover too (its faces stay): that one may run.
        for action in held where action.name != MessagesWording.seenByTitle { #expect(action.actionHandler?(action) == false, "\(action.name) runs on a covered message") }
    }

    @Test func voiceOverOffAnnouncesNothing() async throws {
        let heard = Heard()
        let (controller, window, _) = try await open()
        defer { withExtendedLifetime(window) {} }
        controller.voiceOver = .init(isRunning: { false }, focused: { heard.focus }, post: { heard.posts.append(($0, $1.map { $0 as AnyObject })) })
        controller.hiddenVisit.confirm()
        let cover = try #require(covered(controller).first)
        let id = try #require(cover.message?.id)
        #expect(cover.accessibilityActivate())
        try await until("the message shows") { cell(id, in: controller)?.message?.isCovered == false }
        // Nothing happens: a short wait first, which a slow Mac only makes pass.
        try await Task.sleep(for: .milliseconds(300))
        #expect(heard.posts.isEmpty)
    }
}

/// The header's word changing in place while the control comes and goes (Codex code round 4):
/// one fade owns its opacity, and the word that shows at rest is the last one set.
@MainActor
@Suite(.serialized)
struct HiddenHeaderWordTests {
    /// The fades are real Core Animation: a host with animations off would run every
    /// completion at once, and these tests would check nothing of the order (Codex code round 6).
    private func header() throws -> (ChatHeaderView, UIWindow) {
        try #require(UIView.areAnimationsEnabled, "the fades run as they do in the app")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 120))
        let header = ChatHeaderView(frame: CGRect(x: 0, y: 0, width: 402, height: 60))
        window.addSubview(header)
        window.isHidden = false
        header.setTrailing(title: MessagesWording.hideAgain, identifier: "chat.hideAgain") {}
        header.setTrailingShown(true, animated: false)
        header.layoutIfNeeded()
        return (header, window)
    }

    private func word(_ header: ChatHeaderView) -> String? {
        (header.trailingControl as? UIButton)?.configuration?.attributedTitle.map { String($0.characters) }
    }

    /// Returns once the word is `expected` at `alpha` and nothing animates it; the deadline only
    /// guards a hang, and reaching it fails the test.
    private func reach(_ header: ChatHeaderView, _ expected: String, alpha: CGFloat) async throws {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        func done() -> Bool {
            word(header) == expected && header.trailingControl.alpha == alpha
                && (header.trailingControl.layer.animationKeys() ?? []).isEmpty
        }
        while !done() {
            guard clock.now < end else {
                Issue.record("the word never settled on \(expected) at \(alpha): \(word(header) ?? "-") at \(header.trailingControl.alpha)")
                return
            }
            // The poll's interval.
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func aWordChangeEndsOnTheNewWordShown() async throws {
        let (header, window) = try header()
        defer { withExtendedLifetime(window) {} }
        header.retitleTrailing(MessagesWording.showAll, identifier: "chat.showAll", animated: true) {}
        #expect(header.trailingControl.accessibilityLabel == MessagesWording.showAll, "VoiceOver hears the new word at once")
        #expect(word(header) == MessagesWording.hideAgain, "the old word fades out first")
        // Shown again while it fades (the header's own update): the fade keeps its course.
        header.setTrailingShown(true, animated: true)
        #expect(header.trailingControl.alpha == 0)
        try await reach(header, MessagesWording.showAll, alpha: 1)
    }

    @Test func goingAwayMidChangeSetsTheWordUnseen() async throws {
        let (header, window) = try header()
        defer { withExtendedLifetime(window) {} }
        header.retitleTrailing(MessagesWording.showAll, identifier: "chat.showAll", animated: true) {}
        header.setTrailingShown(false, animated: true)
        #expect(word(header) == MessagesWording.showAll, "the new word is set while nothing shows")
        #expect(header.trailingControl.alpha == 0)
        try await reach(header, MessagesWording.showAll, alpha: 0)
        header.setTrailingShown(true, animated: true)
        try await reach(header, MessagesWording.showAll, alpha: 1)
    }

    @Test func goingAndComingBackMidChangeEndsShown() async throws {
        let (header, window) = try header()
        defer { withExtendedLifetime(window) {} }
        // A tenth of the speed: the old word's 0.08 s fade out lasts long enough to be caught in
        // its middle on a loaded Mac (Codex code rounds 8 and 9).
        window.layer.speed = 0.1
        header.retitleTrailing(MessagesWording.showAll, identifier: "chat.showAll", animated: true) {}
        // Mid change as drawn: the old word is partly faded and still the one drawn.
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        func opacity() -> Float { header.trailingControl.layer.presentation()?.opacity ?? 1 }
        while !(opacity() > 0 && opacity() < 1) {
            guard clock.now < end else { Issue.record("the old word never began to fade"); return }
            // The poll's interval.
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(word(header) == MessagesWording.hideAgain, "caught mid fade out, the old word still drawn")
        header.setTrailingShown(false, animated: true)
        header.setTrailingShown(true, animated: true)
        // Whatever it draws from here on is the new word: it is set before the fade in starts,
        // and it fades in rather than snapping (Codex code rounds 6 and 7). The first drawn frame
        // with any ink shows the new word.
        #expect(word(header) == MessagesWording.showAll)
        #expect(!(header.trailingControl.layer.animationKeys() ?? []).isEmpty)
        while (header.trailingControl.layer.presentation()?.opacity ?? 0) <= 0 {
            guard clock.now < end else { Issue.record("the word never began to show"); return }
            // The poll's interval.
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(word(header) == MessagesWording.showAll, "the first frame with ink shows the new word")
        try await reach(header, MessagesWording.showAll, alpha: 1)
        #expect(header.trailingControl.isAccessibilityElement)
    }

    @Test func aNewerWordOvertakesTheFade() async throws {
        let (header, window) = try header()
        defer { withExtendedLifetime(window) {} }
        header.retitleTrailing(MessagesWording.showAll, identifier: "chat.showAll", animated: true) {}
        header.retitleTrailing(MessagesWording.hideAgain, identifier: "chat.hideAgain", animated: true) {}
        try await reach(header, MessagesWording.hideAgain, alpha: 1)
        #expect(header.trailingControl.accessibilityIdentifier == "chat.hideAgain")
    }
}

@MainActor
private final class Host: ConversationHost {
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {}
    func conversation(_ conversation: ConversationViewController, openLink url: URL) {}
    func conversationShowInfo(_ conversation: ConversationViewController) {}
    func conversationGoBack(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, say text: String) {}
    func conversationDidDeliverSend(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] { [] }
    var conversationCanCheckCode: Bool { false }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) {}
}
#endif
