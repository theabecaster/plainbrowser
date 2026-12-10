#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Round 2, package 4 (docs/research/messages-review-2026-12-06.md §7): New Message's routing,
/// drafts in read-only chats, the way to a held key change, and the setup's words.
@MainActor
@Suite struct MessagesNewPhoneUITests {
    private let ana = MessagesFixtureModel.id(1)
    private let leo = MessagesFixtureModel.id(2)
    private let mia = MessagesFixtureModel.id(3)

    // MARK: The setup card

    /// The setup card scrolls when its words and buttons outgrow the space (accessibility sizes
    /// on a short screen): nothing is squeezed. While it fits, it does not scroll.
    @Test func theSetupCardScrollsOnlyWhenItDoesNotFit() {
        let short = ListEmptyView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        short.show(setup: .keyMissing, joinAvailable: true)
        short.layoutIfNeeded()
        #expect(short.scroll.contentSize.height > short.scroll.bounds.height, "the card is squeezed into the space")
        let tall = ListEmptyView(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
        tall.show(setup: .keyMissing, joinAvailable: true)
        tall.layoutIfNeeded()
        #expect(tall.scroll.contentSize.height <= tall.scroll.bounds.height + 0.5, "a card that fits scrolls")
        let startFresh = Self.subview(of: tall, id: "messages.setup.startFresh")
        #expect(startFresh != nil)
        #expect((startFresh?.bounds.height ?? 0) >= Metrics.tapTarget, "Start Fresh is smaller than a tap target")
    }

    private static func subview(of view: UIView, id: String) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        for child in view.subviews { if let found = subview(of: child, id: id) { return found } }
        return nil
    }

    // MARK: New Message (owner, 2026-12-06)

    /// One tap on a person opens the conversation with them: no Start step.
    @Test func onePersonOpensAtOnce() {
        var picking = PeoplePicking(mode: .new, allowsGroups: true)
        #expect(!picking.picksSeveral)
        #expect(picking.offersGroup)
        #expect(picking.tap(ana) == .open(ana))
        #expect(picking.picked.isEmpty)
        #expect(!picking.canConfirm, "no confirm button stands between the tap and the conversation")
    }

    /// Return on the group's name creates the group once two people are picked; before that, and
    /// in Add People, it only closes the keyboard (owner: Return performs the form's action).
    @Test func returnOnTheGroupNameCreatesWithTwoPeople() {
        var picking = PeoplePicking(mode: .new, allowsGroups: true)
        picking.startGroup()
        #expect(!picking.returnCreates, "nobody picked: Return closes the keyboard")
        _ = picking.tap(ana)
        #expect(!picking.returnCreates, "one person: Return closes the keyboard")
        _ = picking.tap(leo)
        #expect(picking.returnCreates, "two people: Return is Create")
        var adding = PeoplePicking(mode: .add(excluding: [], room: 5), allowsGroups: true)
        _ = adding.tap(mia)
        #expect(!adding.returnCreates, "Add People has no name field")
    }

    /// Info opens tall in a short window (the iPhone SE, the Duo's screens) and at half height in
    /// a tall one (final batch, 2026-12-06: the Duo's inner screen showed only the avatar).
    @Test func infoOpensTallInAShortWindow() {
        #expect(InfoSheetHeight.opensTall(inWindowOfHeight: 667), "iPhone SE")
        #expect(InfoSheetHeight.opensTall(inWindowOfHeight: 668), "the Duo's inner screen")
        #expect(InfoSheetHeight.opensTall(inWindowOfHeight: 678), "the Duo's outer screen")
        #expect(!InfoSheetHeight.opensTall(inWindowOfHeight: 874), "iPhone 17")
        #expect(!InfoSheetHeight.opensTall(inWindowOfHeight: 956), "the largest iPhone")
        #expect(InfoSheetHeight.opensTall(inWindowOfHeight: 874, accessibilityText: true), "an accessibility text size")
    }

    /// In a tall window Info opens to the end of Mute's section and a margin, so no row is cut
    /// in half by the sheet's edge (design review, 2026-12-07); a little over half until it is
    /// measured, and never past the largest height.
    @Test func infoOpensToTheEndOfMute() {
        #expect(InfoSheetHeight.fold(measured: nil, maximum: 800) == (800 * InfoSheetHeight.foldBefore).rounded())
        #expect(InfoSheetHeight.fold(measured: 431.2, maximum: 800) == (431.2 + InfoSheetHeight.foldMargin).rounded(.up))
        #expect(InfoSheetHeight.fold(measured: 900, maximum: 800) == 800)
    }

    /// A group is its own step: New Group, then two or more people, then Create.
    @Test func aGroupStartsWithNewGroupAndTwoPeople() {
        var picking = PeoplePicking(mode: .new, allowsGroups: true)
        picking.startGroup()
        #expect(picking.isGroup)
        #expect(picking.picksSeveral)
        #expect(!picking.offersGroup)
        #expect(picking.tap(ana) == .toggled)
        #expect(!picking.canConfirm, "one person is a conversation, not a group")
        #expect(picking.tap(leo) == .toggled)
        #expect(picking.canConfirm)
        #expect(picking.tap(leo) == .toggled)
        #expect(picking.picked == [ana])
        // Back to New Message: the picks go, and a tap opens again.
        picking.leaveGroup()
        #expect(picking.picked.isEmpty)
        #expect(picking.tap(mia) == .open(mia))
    }

    /// Where groups can't be made there is no New Group, and a tap opens.
    @Test func noGroupsNoGroupStep() {
        var picking = PeoplePicking(mode: .new, allowsGroups: false)
        #expect(!picking.offersGroup)
        picking.startGroup()
        #expect(!picking.isGroup)
        #expect(picking.tap(ana) == .open(ana))
    }

    /// Add People picks as many as the group has room for.
    @Test func addPeoplePicksUpToTheRoom() {
        var picking = PeoplePicking(mode: .add(excluding: [], room: 1), allowsGroups: true)
        #expect(picking.picksSeveral)
        #expect(!picking.offersGroup)
        #expect(picking.tap(ana) == .toggled)
        #expect(picking.canConfirm)
        #expect(picking.isFull)
        #expect(picking.cannotPick(leo))
        #expect(picking.tap(leo) == .refused)
    }

    // MARK: The setup's words (review N4)

    /// Every setup state says what is happening and what to do, in one place for every screen.
    @Test func everySetupStateHasItsWords() {
        for setup in [ChatSetup.publishing, .waitingForKey, .keyMissing, .tooManyDevices] {
            #expect(!MessagesWording.setupTitle(setup).isEmpty)
        }
        // While setup works the title says it all; otherwise one line says what decides.
        for setup in [ChatSetup.publishing, .waitingForKey] { #expect(MessagesWording.setupDetail(setup) == nil) }
        for setup in [ChatSetup.keyMissing, .tooManyDevices] { #expect(MessagesWording.setupDetail(setup)?.hasSuffix(".") == true) }
        #expect(ChatSetup(.waitingForKey).waits)
        #expect(!ChatSetup(.keyMissing).waits)
    }

    /// The fixtures' new phone shows the setup in place of an empty list's silence.
    @Test func theNewPhoneFixtureIsSettingUp() {
        #expect(MessagesFixtureModel(.setupWaiting).setup == .waitingForKey)
        #expect(MessagesFixtureModel(.setupWaiting).conversations.isEmpty)
        #expect(MessagesFixtureModel(.setupMissing).setup == .keyMissing)
        #expect(MessagesFixtureModel(.setupFresh).setup == .keyMissing)
        #expect(MessagesFixtureModel(.setupFresh).conversations.isEmpty)
        #expect(MessagesFixtureModel(.standard).setup == nil)
    }

    // MARK: Read-only chats (review N11)

    /// A read-only composer takes no text and never sends: a saved draft can't hide the reason.
    @Test func aReadOnlyComposerTakesNoDraftAndNeverSends() {
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        var sent = 0
        composer.onSend = { _, _ in sent += 1 }
        composer.text = "Running late"
        composer.setReadOnly(true, reason: .removed)
        #expect(composer.text.isEmpty, "the draft goes with the field")
        composer.text = "A draft coming back"
        #expect(composer.text.isEmpty, "a saved draft does not come back over the reason")
        composer.textView.onHardwareReturn()
        #expect(sent == 0)
        composer.setReadOnly(false)
        composer.text = "Back in"
        composer.textView.onHardwareReturn()
        #expect(sent == 1)
    }

    /// A chat that becomes read-only drops its saved draft, on the model too.
    @Test func aConversationThatBecomesReadOnlyDropsItsDraft() async throws {
        let model = MessagesFixtureModel(.standard)
        let id = try #require(model.conversations.first { $0.isGroup }?.id)
        model.setDraft("See you there", in: id)
        let controller = ConversationViewController(conversation: id, model: model, host: NoHost())
        controller.loadViewIfNeeded()
        model.markReadOnly(id, reason: .removed)
        // The model's change reaches the screen on the next turn.
        for _ in 0..<50 where !model.draft(in: id).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.draft(in: id).isEmpty)
        #expect(controller.composer.text.isEmpty)
    }

    // MARK: The way to a held key change (review N6)

    /// "Not delivered to Leo" carries Review: the footer is the way to the key change row.
    @Test func aHeldMessageSaysReview() {
        var message = ChatMessage(
            id: MessagesFixtureModel.id(700), sender: ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe"),
            isOwn: true, text: "In.", date: MessagesFixtureModel.referenceNow, delivery: .delivered
        )
        message.notDeliveredTo = ["Leo"]
        let timeline = ChatTimeline(messages: [message], isGroup: true, now: MessagesFixtureModel.referenceNow)
        let rows = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: true, fonts: ChatFonts(category: .large))
        let footer = rows.compactMap(\.footerText).first
        #expect(footer == MessagesWording.notDelivered(to: ["Leo"]) + " · " + MessagesWording.review)
    }
}

@MainActor
private final class NoHost: ConversationHost {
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
