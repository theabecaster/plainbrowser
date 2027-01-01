#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The view follows the newest message while it is at the end, or after a send; it keeps the rows
/// under the eye while the person reads further up. The real screen is in a window, and its rows
/// change the ways the service does: one message at a time, or the store's answer in one change
/// (the 60-message window slides as a message comes in). The keyboard is played by the window's
/// height: the composer rides the keyboard's guide, so the history's room changes the same way.
@MainActor
@Suite(.serialized) struct ConversationPinTests {
    private let conversation = MessagesFixtureModel.Conversation.runClub
    private let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")
    private let ivy = ChatPerson(id: MessagesFixtureModel.id(6), name: "Ivy Tran", handle: "ivy")
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private static let phoneHeight: CGFloat = 844
    /// With its suggestions bar.
    private static let keyboard: CGFloat = 336

    private struct Screen {
        let controller: ConversationViewController
        let model: MessagesFixtureModel
        let window: UIWindow
        var list: UICollectionView { controller.collectionView }
        var distanceFromEnd: CGFloat { controller.layout.contentHeight - list.contentOffset.y - list.bounds.height }
    }

    /// Three voices, short lines and long ones, a minute and a half apart.
    private func history(_ count: Int, startingAt first: Int = 0) -> [ChatMessage] {
        let lines = [
            "On my way", "Did you see the route?", "Yes", "Not yet, tonight",
            "That makes sense. I think the second loop is better, because it keeps us off the main road until the bridge.",
            "Ha", "Okay", "Let me check and get back to you in a bit", "👍", "Where are you?", "Two minutes away",
        ]
        let start = MessagesFixtureModel.referenceNow.addingTimeInterval(-90 * Double(count + first + 10))
        return (first..<(first + count)).map { index in
            let person = [sam, ivy, me][index % 3]
            return ChatMessage(
                id: MessagesFixtureModel.id(50_000 + index), sender: person, isOwn: person == me, text: lines[index % lines.count],
                date: start.addingTimeInterval(90 * Double(index)), delivery: person == me ? .read : nil
            )
        }
    }

    private func incoming(_ number: Int, from person: ChatPerson? = nil, text: String = "Coffee after?") -> ChatMessage {
        ChatMessage(
            id: MessagesFixtureModel.id(70_000 + number), sender: person ?? sam, isOwn: false, text: text,
            date: Date().addingTimeInterval(Double(number))
        )
    }

    /// It is the person's own from then on, and goes on when they leave the chat
    /// (`MessagesEngine.loadAttachment`).
    @Test func aTapOnALoadingVideoAsksForIt() async throws {
        var video = incoming(1, text: "")
        video.media = [ChatMedia(id: "v/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 60, state: .loading)]
        let screen = try await open(history(6) + [video])
        screen.controller.tappedMedia(.item(0), of: video, cell: ChatMessageCell(frame: .zero))
        #expect(screen.model.loadsForTests == [video.id])
    }

    /// Its newest message at the bottom, the keyboard up. `chat`: another conversation of the
    /// fixture's `scenario` (the group by default).
    private func open(
        _ messages: [ChatMessage], keyboardUp: Bool = true, in chat: UUID? = nil, scenario: MessagesFixtureModel.Scenario = .standard
    ) async throws -> Screen {
        let chat = chat ?? conversation
        let model = MessagesFixtureModel(scenario, sendDelay: .seconds(600))
        model.replaceHistory(messages, in: chat)
        let controller = ConversationViewController(conversation: chat, model: model, host: PinHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - (keyboardUp ? Self.keyboard : 0)))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        try await settle(screen) { $0.controller.rowCount >= messages.count }
        let expectedOffset = max(0, screen.controller.layout.contentHeight - screen.list.bounds.height)
        #expect(abs(screen.list.contentOffset.y - expectedOffset) < 0.5, "opens on the newest message: \(describe(screen))")
        return screen
    }

    /// The next turn; a long history is measured off the main thread. Then the layout that follows.
    private func settle(_ screen: Screen, until done: (Screen) -> Bool) async throws {
        // The deadline only guards against a hang (docs/testing.md).
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(screen), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            screen.controller.view.layoutIfNeeded()
        }
        let arrived = done(screen)
        #expect(arrived, "the rows did not arrive")
        for _ in 0..<5 {
            await Task.yield()
            screen.controller.view.layoutIfNeeded()
        }
        // The rule's own check (`messages.followBroken`) never fired.
        #expect(screen.controller.followBreaks == 0, "the view stopped following the newest message: \(describe(screen)); \(screen.controller.followBreakLogForTests.joined(separator: " || "))")
    }

    private func lastRowIs(_ id: UUID) -> (Screen) -> Bool {
        { $0.controller.rows.last?.id.message == id }
    }

    private func scroll(_ screen: Screen, toDistanceFromEnd distance: CGFloat) {
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - distance)
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    /// The history's room changes with it.
    private func setKeyboard(_ screen: Screen, up: Bool) {
        screen.window.frame.size.height = Self.phoneHeight - (up ? Self.keyboard : 0)
        screen.controller.view.frame = screen.window.bounds
        screen.controller.view.layoutIfNeeded()
    }

    private func shows(_ screen: Screen, _ message: UUID) -> Bool {
        guard let index = screen.controller.indexByMessage[message], let frame = screen.controller.layout.frame(at: index) else { return false }
        let top = screen.list.contentOffset.y, bottom = top + screen.list.bounds.height
        return frame.maxY <= bottom + 0.5 && frame.minY >= top - 0.5
    }

    /// A package test has no display, so UIKit's animation never ends by itself.
    private func landGlide(_ screen: Screen) {
        screen.controller.landGlideForTests()
    }

    /// And how far its top is under the view's top.
    private func rowUnderTheEye(_ screen: Screen) throws -> (id: ChatTimeline.RowID, onScreen: CGFloat) {
        let top = screen.list.contentOffset.y
        let index = try #require(screen.controller.rows.indices.first { (screen.controller.layout.frame(at: $0)?.maxY ?? 0) > top })
        return (screen.controller.rows[index].id, try #require(screen.controller.layout.frame(at: index)).minY - top)
    }

    /// Since `before`.
    private func moved(_ screen: Screen, _ before: (id: ChatTimeline.RowID, onScreen: CGFloat)) throws -> CGFloat {
        let index = try #require(screen.controller.rows.firstIndex { $0.id == before.id })
        return try #require(screen.controller.layout.frame(at: index)).minY - screen.list.contentOffset.y - before.onScreen
    }

    private func describe(_ screen: Screen) -> String {
        "\(screen.distanceFromEnd) pt of history under the composer, offset \(screen.list.contentOffset.y), view \(screen.list.bounds.height), content \(screen.controller.layout.contentHeight)"
    }

    private func send(_ screen: Screen, _ text: String) -> UUID? {
        screen.controller.composer.text = text
        screen.controller.composer.send()
        return screen.model.messages(in: conversation).last { $0.isOwn && $0.text == text }?.id
    }

    // MARK: Sends

    /// The store's answer puts the new message before the waiting one (stored first, then the
    /// unstored), not at the end.
    @Test func aSendBeforeAMessageStillWaitingShowsTheMessage() async throws {
        var messages = history(60)
        let waiting = ChatMessage(id: MessagesFixtureModel.id(71_000), sender: me, isOwn: true, text: "Earlier, not stored yet", date: Date(), delivery: .failed)
        messages.append(waiting)
        let screen = try await open(messages)
        scroll(screen, toDistanceFromEnd: 200)
        let id = try #require(send(screen, "And this one"))
        // In the same turn: the window slid, the new message stored before the one still waiting.
        let sent = try #require(screen.model.messages(in: conversation).first { $0.id == id })
        screen.model.replaceHistory(messages.dropFirst(2).filter { $0.id != waiting.id } + [sent, waiting], in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[id] != nil }
        #expect(shows(screen, id), "\(describe(screen))")
    }

    /// The store's answer comes as one change: the window of 60 slid, its oldest message left as
    /// the sent one came in.
    @Test func aSendWhileReadingAboveShowsTheMessageWhenTheStoreAnswersInOneChange() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 200)
        for text in ["On my way", "Start without me", "Actually, wait for me"] {
            let window = screen.model.messages(in: conversation)
            screen.controller.composer.text = text
            screen.controller.composer.send()
            let sent = try #require(screen.model.messages(in: conversation).last)
            screen.model.replaceHistory(Array(window.dropFirst()) + [sent], in: conversation)
            try await settle(screen, until: lastRowIs(sent.id))
            #expect(shows(screen, sent.id), "\(text): the sent message is under the composer: \(describe(screen))")
            #expect(abs(screen.distanceFromEnd) < 0.5, "\(text): the view follows the newest message: \(describe(screen))")
        }
    }

    /// Earlier pages are loaded, so the rows are measured off the main thread and the store's
    /// answer can come before the send's own rows are ready. Only the answer's rows then show: a
    /// window that slid, never a plain append.
    @Test func aSendInALongLoadedHistoryShowsTheMessageWhenTheStoreAnswersFirst() async throws {
        let screen = try await open(history(260))
        scroll(screen, toDistanceFromEnd: 160)
        let window = screen.model.messages(in: conversation)
        let id = try #require(send(screen, "Running late"))
        // In the same turn: the screen only ever sees the slid window.
        let sent = try #require(screen.model.messages(in: conversation).last)
        let gone = try #require(window.first?.id)
        screen.model.replaceHistory(Array(window.dropFirst()) + [sent], in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[gone] == nil && $0.controller.rows.last?.id.message == id }
        #expect(shows(screen, id), "the sent message is under the composer: \(describe(screen))")
        // It ends when the row shows, though it came as a window that slid.
        #expect(!screen.controller.sendSignpostOpen, "messages.send is still open")
    }

    /// The send's own rows show first, then the store's answer slides the window.
    @Test func aSendInALongLoadedHistoryStaysInViewWhenTheStoreAnswersAfter() async throws {
        let screen = try await open(history(260))
        scroll(screen, toDistanceFromEnd: 160)
        let window = screen.model.messages(in: conversation)
        let id = try #require(send(screen, "Running late"))
        try await settle(screen, until: lastRowIs(id))
        #expect(shows(screen, id), "the send's own rows: \(describe(screen))")
        let sent = try #require(screen.model.messages(in: conversation).last)
        let gone = try #require(window.first?.id)
        screen.model.replaceHistory(Array(window.dropFirst()) + [sent], in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[gone] == nil }
        #expect(shows(screen, id), "the store's answer: \(describe(screen))")
    }

    /// As in a busy group.
    @Test func aSendAndAnArrivalTogetherShowTheNewest() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 120)
        let window = screen.model.messages(in: conversation)
        let id = try #require(send(screen, "Same"))
        let sent = try #require(screen.model.messages(in: conversation).last)
        let theirs = incoming(1)
        screen.model.replaceHistory(Array(window.dropFirst(2)) + [sent, theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(shows(screen, id), "the sent message is under the composer: \(describe(screen))")
        #expect(shows(screen, theirs.id), "the newest message is under the composer: \(describe(screen))")
    }

    /// The bubble at once, then the store's window.
    @Test func aSendAtTheEndStaysInViewThroughBothSteps() async throws {
        let screen = try await open(history(60))
        let window = screen.model.messages(in: conversation)
        let id = try #require(send(screen, "Here"))
        try await settle(screen, until: lastRowIs(id))
        #expect(shows(screen, id), "the bubble at once: \(describe(screen))")
        let sent = try #require(screen.model.messages(in: conversation).last)
        screen.model.replaceHistory(Array(window.dropFirst()) + [sent], in: conversation)
        try await settle(screen) { $0.controller.rows.first?.id.message != window.first?.id }
        #expect(shows(screen, id), "after the store's window: \(describe(screen))")
        #expect(abs(screen.distanceFromEnd) < 0.5, "\(describe(screen))")
    }

    /// They leave with the move, never in one frame with the chat blank until the video arrives.
    @Test func whatATallSendPushesAwayLeavesWithTheMove() async throws {
        let screen = try await open(history(60))
        let controller = screen.controller
        let before = screen.list.contentOffset.y
        let last = try #require(controller.rows.last?.id)
        var video = ChatMessage(id: MessagesFixtureModel.id(71_120), sender: me, isOwn: true, text: "", date: Date(), delivery: .sending)
        video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22)]
        // The move lasts a moment only.
        var leaving: [ChatTimeline.RowID: CGFloat] = [:]
        var attached = true
        controller.onRowsShownForTests = { shown in
            guard leaving.isEmpty else { return }
            leaving = shown.leavingRowsForTests.mapValues(\.center.y)
            // They start where the eye saw them.
            attached = shown.leavingRowsForTests.values.allSatisfy { $0.superview === screen.list && ConversationViewController.transformMoves($0) }
        }
        defer { controller.onRowsShownForTests = nil }
        screen.model.replaceHistory(screen.model.messages(in: conversation) + [video], in: conversation)
        try await settle(screen, until: lastRowIs(video.id))
        let shift = screen.list.contentOffset.y - before
        let top = screen.list.contentOffset.y
        let gone = controller.rows.indices.filter {
            guard controller.rows[$0].id.message != video.id, let frame = controller.layout.frame(at: $0) else { return false }
            return frame.maxY > before && frame.maxY <= top && frame.minY < before + screen.list.bounds.height
        }
        #expect(shift > 0 && !gone.isEmpty, "\(describe(screen))")
        #expect(controller.rows.contains { $0.id == last })
        #expect(Motion.prefersCrossfade || Set(leaving.keys) == Set(gone.map { controller.rows[$0].id }))
        for (id, place) in leaving {
            #expect(place == controller.rows.firstIndex { $0.id == id }.flatMap { controller.layout.frame(at: $0)?.midY })
        }
        #expect(attached)
        try await settle(screen) { $0.controller.leavingRowsForTests.isEmpty }
    }

    /// Its picture is sliding away under a finger.
    @Test func aChangedMessagesPictureNeverStays() async throws {
        let screen = try await open(history(60))
        let controller = screen.controller
        var video = ChatMessage(id: MessagesFixtureModel.id(71_121), sender: me, isOwn: true, text: "", date: Date(), delivery: .sending)
        video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22)]
        var held: Set<ChatTimeline.RowID> = []
        controller.onRowsShownForTests = { shown in
            guard held.isEmpty, !shown.leavingRowsForTests.isEmpty else { return }
            // The finger comes down in the same frame: nothing goes by itself.
            shown.fingerDown()
            held = Set(shown.leavingRowsForTests.keys)
        }
        defer { controller.onRowsShownForTests = nil }
        screen.model.replaceHistory(screen.model.messages(in: conversation) + [video], in: conversation)
        try await settle(screen, until: lastRowIs(video.id))
        guard !Motion.prefersCrossfade else { return }
        let id = try #require(held.first { $0.part == .message })
        #expect(Set(controller.leavingRowsForTests.keys) == held)
        screen.model.change(id.message, in: conversation) { $0.text = String($0.text.reversed()) }
        try await settle(screen) { $0.controller.leavingRowsForTests[id] == nil }
        controller.fingerUp()
        try await settle(screen) { $0.controller.leavingRowsForTests.isEmpty }
    }

    /// The keyboard goes down in between. A new width takes the pictures away at once.
    @Test func aSecondSendLeavesNoPictureBehind() async throws {
        guard !Motion.prefersCrossfade else { return }
        let screen = try await open(history(60))
        let controller = screen.controller
        func sendVideo(_ number: Int) async throws {
            var video = ChatMessage(
                id: MessagesFixtureModel.id(71_130 + number), sender: me, isOwn: true, text: "", date: Date().addingTimeInterval(Double(number)), delivery: .sending)
            video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22)]
            screen.model.replaceHistory(screen.model.messages(in: conversation) + [video], in: conversation)
            try await settle(screen, until: lastRowIs(video.id))
        }
        // The slide is slowed a hundredfold, so it still runs at the next step.
        var pictures: [UIView] = []
        controller.onRowsShownForTests = { pictures += $0.leavingRowsForTests.values }
        defer { controller.onRowsShownForTests = nil }
        screen.window.layer.speed = 0.01
        try await sendVideo(0)
        let first = controller.leavingRowsForTests
        #expect(!first.isEmpty)
        screen.window.frame.size.height = Self.phoneHeight
        controller.view.frame = screen.window.bounds
        controller.view.layoutIfNeeded()
        try await sendVideo(1)
        let second = controller.leavingRowsForTests
        #expect(first.contains { id, view in second[id].map { $0 !== view } ?? false }, "a row left twice")
        screen.window.layer.speed = 1
        try await settle(screen) { $0.controller.leavingRowsForTests.isEmpty }
        #expect(pictures.allSatisfy { $0.superview == nil })

        screen.window.layer.speed = 0.01
        try await sendVideo(2)
        #expect(!controller.leavingRowsForTests.isEmpty)
        screen.window.frame.size.width = 320
        controller.view.frame = screen.window.bounds
        controller.view.layoutIfNeeded()
        #expect(controller.leavingRowsForTests.isEmpty)
        #expect(pictures.allSatisfy { $0.superview == nil })
        screen.window.layer.speed = 1
    }

    /// Send empties the composer a frame or two before the message's row is measured: what is on
    /// screen stays and rises once, with the message.
    @Test(arguments: ["video", "long text"]) func theHistoryNeverDropsAsSendEmptiesTheComposer(_ what: String) async throws {
        guard !Motion.prefersCrossfade else { return }
        let screen = try await open(history(60))
        let controller = screen.controller, list = screen.list
        let newest = try #require(controller.rows.last?.id)
        if what == "video" {
            controller.composer.addAttachments([ChatAttachmentDraft(
                kind: .video, file: URL(filePath: "/nowhere/item/film.mp4"), name: "film.mp4", aspect: 0.5625, durationSeconds: 22)])
        } else {
            controller.composer.text = Array(repeating: "line", count: 5).joined(separator: "\n")
        }
        controller.view.layoutIfNeeded()
        /// Its cell, or its picture once it left.
        func foot() throws -> CGFloat {
            let index = try #require(controller.rows.firstIndex { $0.id == newest })
            let view = try #require(controller.leavingRowsForTests[newest] ?? list.cellForItem(at: IndexPath(item: index, section: 0)))
            return (view.layer.presentation() ?? view.layer).frame.maxY - list.contentOffset.y
        }
        let height = list.bounds.height
        let before = try foot()
        screen.window.layer.speed = 0.01
        defer { screen.window.layer.speed = 1 }
        controller.composer.send()
        let id = try #require(screen.model.messages(in: conversation).last?.id)
        controller.view.layoutIfNeeded()
        #expect(list.bounds.height > height + 20, "the composer gave its room back")
        #expect(controller.rows.last?.id == newest, "the message's row is still on its way")
        let emptied = try foot()
        #expect(abs(emptied - before) < 0.5, "it dropped: \(describe(screen))")
        try await settle(screen, until: lastRowIs(id))
        // At a hundredth of the speed the rise has only begun.
        let rising = try foot()
        #expect(abs(rising - before) < 12, "the rise begins where it was: \(rising), was \(before)")
        // An upright video with its bar is taller than what the keyboard leaves of the history: its
        // foot is what stands over the composer (the check below).
        if what != "video" { #expect(shows(screen, id)) }
        #expect(abs(screen.distanceFromEnd) < 0.5, "\(describe(screen))")
    }

    /// The closed Duo with its keyboard up: a sent video is taller than what is left of the chat.
    /// The × is one tap away, never on the play sign.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge], [0.5625, 0.3])
    func theCancelOfASendStaysInSight(size: UIContentSizeCategory, aspect: Double) async throws {
        var video = ChatMessage(
            id: MessagesFixtureModel.id(80_001), sender: me, isOwn: true, text: "", date: MessagesFixtureModel.referenceNow, delivery: .sending)
        video.media = [ChatMedia(id: "v/0", index: 0, kind: .video, aspect: aspect, durationSeconds: 22)]
        let screen = try await open(history(20) + [video])
        let controller = screen.controller, list = screen.list
        screen.window.traitOverrides.preferredContentSizeCategory = size
        screen.window.frame.size = CGSize(width: 390, height: 316)
        controller.view.frame = screen.window.bounds
        controller.view.layoutIfNeeded()
        try await settle(screen) { $0.controller.view.traitCollection.preferredContentSizeCategory == size && $0.controller.rows.last?.id.message == video.id }
        func media() throws -> ChatMediaView {
            let cell = list.cellForItem(at: IndexPath(item: controller.rows.count - 1, section: 0)) as? ChatMessageCell
            return try #require(cell?.mediaViewIfLoaded)
        }
        /// From the top of what shows of the chat.
        func fromTop() throws -> CGFloat {
            let view = try media()
            return view.convert(view.cancelForTest, to: list).minY - list.bounds.minY
        }
        let picture = try media()
        try #require(picture.convert(picture.bounds, to: list).minY < list.bounds.minY - 8, "its top is out of sight: \(describe(screen))")
        #expect(abs(try fromTop() - 8) < 0.5)
        #expect(picture.part(at: CGPoint(x: picture.cancelForTest.midX, y: picture.cancelForTest.midY)) == .cancel)
        let end = list.contentOffset.y
        let top = picture.convert(picture.bounds, to: list).minY
        for offset in stride(from: end, through: top - 40, by: -7) {
            list.contentOffset.y = offset
            let view = try media(), disc = view.cancelForTest
            let corner = view.convert(view.bounds, to: list).minY + 8 - list.bounds.minY
            #expect(abs(try fromTop() - max(8, corner)) < 0.5, "at \(offset)")
            #expect(disc.maxX + 10 <= view.bounds.midX - 22, "its target is never on the play sign")
        }
        #expect(try media().cancelForTest.minY == 8, "whole on screen, it is in the corner")
        list.contentOffset.y = end
        screen.model.change(video.id, in: conversation) { $0.delivery = .sent }
        try await settle(screen) { _ in (try? media().cancelForTest.isNull) == true }
    }

    /// Nothing goes later by itself, and the video and the words are there on the way back.
    @Test(arguments: ["another surface", "back"]) func leavingTheChatEndsASendThatWaits(_ way: String) async throws {
        let screen = try await open(history(10))
        let composer = screen.controller.composer
        let count = screen.model.messages(in: conversation).count
        let place = ChatAttachmentDraft(kind: .video, file: URL(filePath: "/nowhere/item/reading"), name: "", isReading: true)
        composer.text = "Look at this"
        composer.addAttachments([place])
        composer.send()
        #expect(composer.sendsWhenRead)
        // As it begins to slide away, not once it is gone.
        if way == "back" { screen.controller.viewWillDisappear(false) } else { screen.controller.isSurfaceShown = false }
        #expect(!composer.sendsWhenRead)
        composer.fillAttachment(
            ChatAttachmentDraft(id: place.id, kind: .video, file: URL(filePath: "/nowhere/item/film.mp4"), name: "film.mp4", aspect: 0.5625), picture: nil)
        screen.controller.isSurfaceShown = true
        #expect(screen.model.messages(in: conversation).count == count)
        #expect(composer.attachments.map(\.id) == [place.id] && composer.text == "Look at this")
        #expect(composer.sendButton.isEnabled && composer.sendButton.alpha == 1)
    }

    // MARK: The composer and the keyboard

    /// Line by line, then empty on Send.
    @Test func theComposerGrowingAndEmptyingKeepsTheNewestInView() async throws {
        let screen = try await open(history(60))
        let newest = try #require(screen.model.messages(in: conversation).last?.id)
        var text = "Line"
        for _ in 0..<5 {
            text += "\nline"
            screen.controller.composer.text = text
            screen.controller.view.layoutIfNeeded()
            #expect(shows(screen, newest), "the field grew to \(screen.controller.composer.frame.height) pt: \(describe(screen))")
        }
        let id = try #require(send(screen, text))
        try await settle(screen, until: lastRowIs(id))
        screen.controller.view.layoutIfNeeded()
        #expect(shows(screen, id), "after Send emptied the field: \(describe(screen))")
        #expect(abs(screen.distanceFromEnd) < 0.5, "\(describe(screen))")
    }

    /// Both ways, at the end.
    @Test func theKeyboardMovingAtTheEndKeepsTheNewestInView() async throws {
        let screen = try await open(history(60), keyboardUp: false)
        let newest = try #require(screen.model.messages(in: conversation).last?.id)
        for up in [true, false, true] {
            setKeyboard(screen, up: up)
            #expect(shows(screen, newest), "keyboard \(up ? "up" : "down"): \(describe(screen))")
            #expect(abs(screen.distanceFromEnd) < 0.5, "\(describe(screen))")
        }
    }

    /// The messages under the eye stay where they were.
    @Test func theKeyboardMovingWhileReadingAboveKeepsThePlace() async throws {
        let screen = try await open(history(60), keyboardUp: false)
        scroll(screen, toDistanceFromEnd: 400)
        let before = screen.distanceFromEnd
        setKeyboard(screen, up: true)
        #expect(abs(screen.distanceFromEnd - before) < 0.5, "the newest message stays as far below: \(describe(screen))")
        setKeyboard(screen, up: false)
        #expect(screen.distanceFromEnd > 60, "still reading above: \(describe(screen))")
    }

    /// At the end the whole time.
    @Test func aKeyboardDragThatSpringsBackKeepsFollowing() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        // The keys follow the finger down, the history's room grows; the finger is at the end.
        for step in stride(from: CGFloat(60), through: Self.keyboard, by: 60) {
            screen.window.frame.size.height = Self.phoneHeight - Self.keyboard + step
            screen.controller.view.frame = screen.window.bounds
            screen.controller.view.layoutIfNeeded()
            screen.controller.scrollViewDidScroll(list)
            // UIKit may have pulled the offset in already as the room grew: never moved twice.
            #expect(abs(screen.distanceFromEnd) < 0.5, "keys \(step) pt down: \(describe(screen))")
        }
        setKeyboard(screen, up: true)
        #expect(abs(screen.distanceFromEnd) < 0.5, "keys back up: \(describe(screen))")
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        let window = screen.model.messages(in: conversation)
        let theirs = incoming(2)
        screen.model.replaceHistory(Array(window.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(shows(screen, theirs.id), "\(describe(screen))")
    }

    // MARK: Arrivals while reading

    /// Jump to Latest counts it. The store's answer slid the window, as in a long group.
    @Test func anArrivalWhileReadingAboveStaysBelowAndIsCounted() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 200)
        let top = screen.list.contentOffset.y
        let firstShown = try #require(screen.controller.rows.indices.first { (screen.controller.layout.frame(at: $0)?.maxY ?? 0) > top })
        let anchor = screen.controller.rows[firstShown].id
        let anchorOnScreen = try #require(screen.controller.layout.frame(at: firstShown)).minY - top
        let window = screen.model.messages(in: conversation)
        let theirs = incoming(3)
        screen.model.replaceHistory(Array(window.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        let index = try #require(screen.controller.rows.firstIndex { $0.id == anchor })
        let after = try #require(screen.controller.layout.frame(at: index)).minY - screen.list.contentOffset.y
        #expect(abs(after - anchorOnScreen) < 0.5, "the row under the eye moved by \(after - anchorOnScreen) pt")
        #expect(!shows(screen, theirs.id))
        #expect(screen.controller.newBelowCount == 1, "Jump to Latest counts the message below: \(screen.controller.newBelowCount)")
        // Back down by hand: the view follows again.
        scroll(screen, toDistanceFromEnd: 0)
        let next = incoming(4)
        screen.model.replaceHistory(Array(screen.model.messages(in: conversation).dropFirst()) + [next], in: conversation)
        try await settle(screen, until: lastRowIs(next.id))
        #expect(shows(screen, next.id), "\(describe(screen))")
    }

    /// Stored first, then the unstored: the send itself shows, not only the end.
    @Test func aSendBeforeTallWaitingMessagesShowsTheSend() async throws {
        var messages = history(60)
        let long = String(repeating: "This one did not go out, the signal dropped on the bridge. ", count: 5)
        let waiting = (0..<3).map { n in
            ChatMessage(id: MessagesFixtureModel.id(71_100 + n), sender: me, isOwn: true, text: long, date: Date(), delivery: .failed)
        }
        messages += waiting
        let screen = try await open(messages)
        scroll(screen, toDistanceFromEnd: 500)
        let id = try #require(send(screen, "Trying again"))
        let sent = try #require(screen.model.messages(in: conversation).first { $0.id == id })
        screen.model.replaceHistory(messages.dropFirst().filter { !waiting.map(\.id).contains($0.id) } + [sent] + waiting, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[id] != nil }
        #expect(shows(screen, id), "\(describe(screen))")
    }

    /// The send's own bubble first, last of all, then the store's answer puts it before the waiting
    /// ones. The view still follows, and someone's message after it shows.
    @Test func aSendBeforeTallWaitingMessagesStaysInViewWhenTheStoreReorders() async throws {
        var messages = history(60)
        let long = String(repeating: "This one did not go out, the signal dropped on the bridge. ", count: 5)
        let waiting = (0..<3).map { n in
            ChatMessage(id: MessagesFixtureModel.id(71_200 + n), sender: me, isOwn: true, text: long, date: Date(), delivery: .failed)
        }
        messages += waiting
        let screen = try await open(messages)
        scroll(screen, toDistanceFromEnd: 500)
        let id = try #require(send(screen, "Trying again"))
        try await settle(screen, until: lastRowIs(id))
        #expect(shows(screen, id), "its own bubble, last: \(describe(screen))")
        let sent = try #require(screen.model.messages(in: conversation).first { $0.id == id })
        let stored = messages.filter { !waiting.map(\.id).contains($0.id) }
        screen.model.replaceHistory(Array(stored.dropFirst()) + [sent] + waiting, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[stored[0].id] == nil }
        #expect(shows(screen, id), "the store's order: \(describe(screen))")
        #expect(screen.controller.followsNewest, "still following the newest message")
        let theirs = incoming(6)
        screen.model.replaceHistory(Array(stored.dropFirst(2)) + [sent, theirs] + waiting, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[theirs.id] != nil }
        #expect(shows(screen, theirs.id), "someone's message after it: \(describe(screen))")
    }

    // MARK: Under the finger

    /// The history is held a little above the newest message and rides the composer as far under it
    /// as it was.
    @Test func aKeyboardDragNearTheEndKeepsTheDistance() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = screen.controller.layout.contentHeight - list.bounds.height - 30
        screen.controller.scrollViewDidScroll(list)
        for step in stride(from: CGFloat(60), through: Self.keyboard, by: 60) {
            screen.window.frame.size.height = Self.phoneHeight - Self.keyboard + step
            screen.controller.view.frame = screen.window.bounds
            screen.controller.view.layoutIfNeeded()
            #expect(abs(screen.distanceFromEnd - 30) < 0.5, "keys \(step) pt down: \(describe(screen))")
        }
        setKeyboard(screen, up: true)
        #expect(abs(screen.distanceFromEnd - 30) < 0.5, "keys back up: \(describe(screen))")
    }

    /// Following a message that came in, the finger goes down near the end while a burst taller
    /// than the view comes in. Let go there, the view goes to the newest of them.
    @Test func aBurstUnderTheFingerShowsItsNewestOnRelease() async throws {
        let messages = history(60)
        let screen = try await open(messages)
        let first = incoming(8)
        screen.model.replaceHistory(messages + [first], in: conversation)
        try await settle(screen, until: lastRowIs(first.id))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidScroll(list)
        let resting = list.contentOffset.y
        let burst = (9..<18).map { incoming($0, text: "Look at this view, the whole valley is clear today and you can see the lake.") }
        screen.model.replaceHistory(messages + [first] + burst, in: conversation)
        let newest = try #require(burst.last?.id)
        try await settle(screen, until: lastRowIs(newest))
        #expect(abs(list.contentOffset.y - resting) < 0.5, "nothing moves under the finger: \(describe(screen))")
        #expect(!shows(screen, newest))
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(screen.controller.followsNewest, "\(describe(screen))")
        landGlide(screen)
        try await settle(screen) { abs($0.distanceFromEnd) < 0.5 }
        #expect(shows(screen, newest), "\(describe(screen))")
    }

    /// By Undo Send, while the finger carries the history well up.
    @Test func aMessageThatComesAndGoesUnderTheFingerDoesNotPullTheViewBack() async throws {
        let messages = history(60)
        let screen = try await open(messages)
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidScroll(list)
        let tall = incoming(7, text: String(repeating: "A long story about the route and the weather on the way. ", count: 8))
        screen.model.replaceHistory(messages + [tall], in: conversation)
        try await settle(screen, until: lastRowIs(tall.id))
        list.contentOffset.y -= 200
        screen.controller.scrollViewDidScroll(list)
        screen.model.replaceHistory(messages, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[tall.id] == nil }
        let resting = list.contentOffset.y
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(!screen.controller.followsNewest, "let go \(screen.distanceFromEnd) pt up: \(describe(screen))")
        #expect(!screen.controller.scrollAnimates && abs(list.contentOffset.y - resting) < 0.5, "the view stays: \(describe(screen))")
    }

    /// The finger holds the history far up: the bubble comes in below, and the view goes to it on
    /// the release.
    @Test func aSendUnderTheFingerShowsOnRelease() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - 400)
        screen.controller.scrollViewDidScroll(list)
        let eye = try rowUnderTheEye(screen)
        let id = try #require(send(screen, "Typed with the other thumb"))
        try await settle(screen, until: lastRowIs(id))
        let shift = try moved(screen, eye)
        #expect(abs(shift) < 0.5 && !shows(screen, id), "nothing moves under the finger: \(describe(screen))")
        // It runs until the message is in sight.
        #expect(screen.controller.sendSignpostOpen, "messages.send ended with the message out of sight")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(screen.controller.followsNewest, "\(describe(screen))")
        landGlide(screen)
        try await settle(screen) { abs($0.distanceFromEnd) < 0.5 }
        #expect(shows(screen, id), "\(describe(screen))")
        #expect(!screen.controller.sendSignpostOpen, "messages.send is still open")
        #expect(screen.controller.followsNewest)
    }

    /// The window slides too (its oldest message leaves above). Let go 30 pt up, the view stays
    /// there, and Jump to Latest shows the message that came in below.
    @Test func anArrivalUnderTheFingerMovesNothingUntilTheRelease() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = screen.controller.layout.contentHeight - list.bounds.height - 30
        screen.controller.scrollViewDidScroll(list)
        let eye = try rowUnderTheEye(screen)
        let theirs = incoming(5)
        screen.model.replaceHistory(Array(screen.model.messages(in: conversation).dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        let shift = try moved(screen, eye)
        #expect(abs(shift) < 0.5, "the row under the finger moved \(shift) pt: \(describe(screen))")
        let letGo = list.contentOffset.y
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }
        #expect(!screen.controller.followsNewest, "let go 30 pt up, the view reads where it was let go: \(describe(screen))")
        #expect(abs(list.contentOffset.y - letGo) < 0.5, "let go at \(letGo), the view moved to \(list.contentOffset.y): \(describe(screen))")
        #expect(screen.controller.newBelowCount >= 1, "the arrival counts as new below (\(screen.controller.newBelowCount)): \(describe(screen))")
        #expect(
            screen.controller.jumpButton.alpha > 0.5 && screen.controller.jumpButton.isUserInteractionEnabled,
            "Jump to Latest should show (alpha \(screen.controller.jumpButton.alpha), enabled \(screen.controller.jumpButton.isUserInteractionEnabled)): \(describe(screen))"
        )
    }

    /// An interactive dismiss let go: the newest message stays as far below.
    @Test func theKeyboardUnderTheFingerFarUpMovesNothing() async throws {
        let screen = try await open(history(60), keyboardUp: false)
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - 600)
        screen.controller.scrollViewDidScroll(list)
        let eye = try rowUnderTheEye(screen)
        setKeyboard(screen, up: true)
        let shift = try moved(screen, eye)
        #expect(abs(shift) < 0.5, "the row under the finger moved \(shift) pt: \(describe(screen))")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(!screen.controller.followsNewest && !screen.controller.scrollAnimates, "\(describe(screen))")
    }

    /// 26 pt is less than `FixedChoices.messagesFollowDistance`.
    @Test func aSlowDragUpFromTheBottomStaysWhereItIsLetGo() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        let bottom = list.contentOffset.y
        try #require(screen.controller.layout.contentHeight > list.bounds.height + 200, "history taller than the view: \(describe(screen))")
        try #require(screen.controller.followsNewest, "opens following at the bottom: \(describe(screen))")
        let releaseOffset = bottom - 26
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = releaseOffset
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }
        #expect(abs(list.contentOffset.y - releaseOffset) < 0.5, "slow drag up 26 pt should stay at \(releaseOffset): \(describe(screen))")
        #expect(!screen.controller.followsNewest, "slow drag up 26 pt should stop following: \(describe(screen))")
    }

    @Test func repeatedSlowDragsUpFromTheBottomAddUp() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        let bottom = list.contentOffset.y
        try #require(screen.controller.layout.contentHeight > list.bounds.height + 200, "history taller than the view: \(describe(screen))")
        try #require(screen.controller.followsNewest, "opens following at the bottom: \(describe(screen))")
        for _ in 0..<5 {
            screen.controller.scrollViewWillBeginDragging(list)
            list.contentOffset.y -= 26
            screen.controller.scrollViewDidScroll(list)
            screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
            landGlide(screen)
            try await settle(screen) { !$0.controller.scrollAnimates }
        }
        let expected = bottom - 130
        #expect(abs(list.contentOffset.y - expected) < 0.5, "five 26 pt drags up should end at \(expected): \(describe(screen))")
        #expect(!screen.controller.followsNewest, "after five slow drags up, the view should not follow: \(describe(screen))")
    }

    /// A drag from 300 pt up that stops 10 pt short.
    @Test func aDragDownThatStopsAHairShortOfTheEndStillFollows() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        try #require(screen.controller.layout.contentHeight > list.bounds.height + 400, "history taller than the view: \(describe(screen))")
        scroll(screen, toDistanceFromEnd: 300)
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }
        try #require(!screen.controller.followsNewest, "reading 300 pt above the end: \(describe(screen))")
        let bottom = screen.controller.followOffsetForTests
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, bottom - 10)
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }
        #expect(screen.controller.followsNewest, "a drag down stopping 10 pt short of the end should still follow: \(describe(screen))")
        #expect(
            abs(list.contentOffset.y - screen.controller.followOffsetForTests) < 0.5,
            "should rest at followOffset (\(screen.controller.followOffsetForTests)): \(describe(screen))"
        )
    }

    @Test func aStillPressAtTheBottomKeepsFollowing() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        let bottom = list.contentOffset.y
        try #require(screen.controller.followsNewest, "opens following at the bottom: \(describe(screen))")
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }
        #expect(screen.controller.followsNewest, "a still press at the bottom should keep following: \(describe(screen))")
        #expect(
            abs(list.contentOffset.y - bottom) < 0.5 && abs(list.contentOffset.y - screen.controller.followOffsetForTests) < 0.5,
            "should stay at the bottom (\(bottom)): \(describe(screen))"
        )
    }

    /// 4 pt, under the touch slop: a still press.
    @Test func aRestingThumbsJitterAtTheBottomKeepsFollowing() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        try #require(screen.controller.followsNewest, "opens following at the bottom: \(describe(screen))")
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y -= 4
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }
        #expect(screen.controller.followsNewest, "a resting thumb's 4 pt jitter at the bottom should keep following: \(describe(screen))")
        #expect(
            abs(list.contentOffset.y - screen.controller.followOffsetForTests) < 0.5,
            "should rest at followOffset (\(screen.controller.followOffsetForTests)): \(describe(screen))"
        )
    }

    // MARK: A long chat

    /// `dropEarlier`: each change costs one page again.
    @Test func backAtTheNewestTheEarlierPagesGo() async throws {
        let conversation = MessagesFixtureModel.Conversation.longGroup
        let model = MessagesFixtureModel(.scroll, sendDelay: .seconds(600))
        let controller = ConversationViewController(conversation: conversation, model: model, host: PinHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - Self.keyboard))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        let page = MessagesFixtureModel.windowPage
        try await settle(screen) { $0.model.messages(in: conversation).count >= page && $0.controller.rowCount >= page }
        // In the long group message n of 3,000 is id 200,000 + n; the first page holds the last 60.
        // The oldest page is checked half a page in: each message that comes in (one every 1.5 s)
        // slides the window by one, so its very first message leaves whatever the screen does.
        let oldest = MessagesFixtureModel.id(200_000 + 3000 - page * 3 + page / 2)
        for pages in 2...3 {
            let first = MessagesFixtureModel.id(200_000 + 3000 - page * pages + page / 2)
            screen.controller.scrollViewWillBeginDragging(screen.list)
            screen.list.contentOffset.y = 0
            screen.controller.scrollViewDidScroll(screen.list)
            screen.controller.scrollViewDidEndDragging(screen.list, willDecelerate: false)
            try await settle(screen) { $0.controller.indexByMessage[first] != nil }
        }
        let shownOldest = screen.controller.indexByMessage[oldest] != nil
        #expect(shownOldest, "three pages show")
        scroll(screen, toDistanceFromEnd: 0)
        try await settle(screen) { $0.controller.indexByMessage[oldest] == nil }
        #expect(screen.model.messages(in: conversation).count <= page + 1)
        #expect(abs(screen.distanceFromEnd) < 0.5, "still on the newest message: \(describe(screen))")
        model.setVisible(false, conversation: conversation)
    }

    /// Three pages read on the way up, the view `distance` above the newest message. `oldest`: a
    /// message half a page into the oldest page, because each message that comes in slides the
    /// window by one and the very first leaves whatever the screen does.
    private func openLongGroupReadFarUp(atDistance distance: CGFloat) async throws -> (Screen, oldest: UUID) {
        let conversation = MessagesFixtureModel.Conversation.longGroup
        let model = MessagesFixtureModel(.scroll, sendDelay: .seconds(600))
        let controller = ConversationViewController(conversation: conversation, model: model, host: PinHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - Self.keyboard))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        let page = MessagesFixtureModel.windowPage
        try await settle(screen) { $0.model.messages(in: conversation).count >= page && $0.controller.rowCount >= page }
        let oldest = MessagesFixtureModel.id(200_000 + 3000 - page * 3 + page / 2)
        for pages in 2...3 {
            let first = MessagesFixtureModel.id(200_000 + 3000 - page * pages + page / 2)
            scroll(screen, toDistanceFromEnd: screen.controller.layout.contentHeight)
            try await settle(screen) { $0.controller.indexByMessage[first] != nil }
        }
        scroll(screen, toDistanceFromEnd: distance)
        #expect(screen.controller.indexByMessage[oldest] != nil, "three pages show")
        #expect(!screen.controller.followsNewest, "reading far up")
        return (screen, oldest)
    }

    /// Not yet a drag: UIKit's begins some way into the move. On the lift the view settles on the
    /// newest message.
    @Test func aStillFingerKeepsTheHistoryUnderIt() async throws {
        let screen = try await open(history(60))
        #expect(screen.controller.followsNewest)
        let window = screen.model.messages(in: conversation)
        let under = try #require(window.last?.id)
        func onScreen() -> CGFloat? {
            guard let index = screen.controller.indexByMessage[under], let frame = screen.controller.layout.frame(at: index) else { return nil }
            return frame.minY - screen.list.contentOffset.y
        }
        let top = try #require(onScreen())
        screen.controller.fingerDown()
        let theirs = incoming(30)
        screen.model.replaceHistory(Array(window.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        let moved = try #require(onScreen()) - top
        #expect(abs(moved) < 0.5, "the history moved \(moved) pt under a still finger: \(describe(screen))")
        screen.controller.fingerUp()
        landGlide(screen)
        try await settle(screen) { abs($0.distanceFromEnd) < 0.5 }
        #expect(shows(screen, theirs.id), "after the lift, the newest message is not in sight: \(describe(screen))")
        #expect(screen.controller.followsNewest, "after the lift, the view no longer follows")
    }

    /// A link opens its tab: the keyboard goes while the finger is still on the history, or its
    /// release still glides. Opened again, there is no empty room under the newest message.
    @Test(arguments: [false, true]) func aChatLeftUnderAFingerStandsAtItsNewestMessage(lifted: Bool) async throws {
        let screen = try await open(history(60))
        screen.controller.fingerDown()
        screen.window.frame.size.height = Self.phoneHeight
        screen.controller.view.layoutIfNeeded()
        if lifted { screen.controller.fingerUp() }
        screen.controller.isSurfaceShown = false
        #expect(!screen.controller.scrollAnimates)
        screen.controller.isSurfaceShown = true
        screen.controller.view.layoutIfNeeded()
        #expect(abs(screen.distanceFromEnd) < 0.5, "\(describe(screen))")
        #expect(screen.controller.followsNewest)
    }

    /// The hold must not clamp to the shorter content.
    @Test func aStillFingerKeepsItsRowWhenTheContentShrinks() async throws {
        let screen = try await open(history(60))
        let window = screen.model.messages(in: conversation)
        let under = window[window.count - 4].id
        func onScreen() -> CGFloat? {
            guard let index = screen.controller.indexByMessage[under], let frame = screen.controller.layout.frame(at: index) else { return nil }
            return frame.minY - screen.list.contentOffset.y
        }
        let top = try #require(onScreen())
        screen.controller.fingerDown()
        let shorter = Array(window.dropLast())
        screen.model.replaceHistory(shorter, in: conversation)
        try await settle(screen, until: lastRowIs(try #require(shorter.last?.id)))
        let moved = try #require(onScreen()) - top
        #expect(abs(moved) < 0.5, "the history moved \(moved) pt under a still finger: \(describe(screen))")
        screen.controller.fingerUp()
        landGlide(screen)
        try await settle(screen) { abs($0.distanceFromEnd) < 0.5 }
        #expect(screen.controller.followsNewest, "after the lift, the view no longer follows")
    }

    /// Above a message still waiting. What the person looks at never moves.
    @Test(arguments: [0, 300] as [CGFloat])
    func aSentVideosRowClosesOnlyOnceTheFingerLifts(distance: CGFloat) async throws {
        var video = ChatMessage(id: MessagesFixtureModel.id(71_100), sender: me, isOwn: true, text: "", date: Date(), delivery: .sending)
        video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 1.5, durationSeconds: 22)]
        let text = ChatMessage(
            id: MessagesFixtureModel.id(71_101), sender: me, isOwn: true, text: "Did it arrive?", date: Date().addingTimeInterval(1), delivery: .sending
        )
        let screen = try await open(history(60) + [video, text])
        let controller = screen.controller
        func row(_ id: UUID) throws -> ChatRowLayout { controller.rows[try #require(controller.indexByMessage[id])] }
        let height = try row(video.id).height
        #expect(try row(video.id).footerBar != nil)
        #expect(try row(text.id).footerText == MessagesWording.waitingToSend)
        if distance > 0 { scroll(screen, toDistanceFromEnd: distance) }

        controller.fingerDown()
        let eye = try rowUnderTheEye(screen)
        screen.model.change(video.id, in: conversation) { $0.delivery = .delivered }
        try await settle(screen) { (try? row(video.id).footerBar) == .some(nil) && $0.controller.rowCount > 0 }
        #expect(try row(video.id).height == height, "the row closed under the finger")
        #expect(try row(text.id).footerText == MessagesWording.waitingToSend, "the words left before the message was sent")
        #expect(abs(try moved(screen, eye)) < 0.5, "\(describe(screen))")

        controller.fingerUp()
        landGlide(screen)
        let last = try #require(controller.rows.last?.id)
        func bottom() throws -> CGFloat { try #require(controller.layout.frame(at: controller.rows.count - 1)).maxY - screen.list.contentOffset.y }
        let end = try bottom()
        try await settle(screen) { _ in ((try? row(video.id).height) ?? height) < height }
        #expect(controller.rows.last?.id == last)
        if distance > 0 { #expect(abs(try moved(screen, eye)) < 0.5) } else { #expect(abs(try bottom() - end) < 0.5) }

        screen.model.change(text.id, in: conversation) { $0.delivery = .sent }
        try await settle(screen) { _ in (try? row(text.id).footerText) == MessagesWording.sent }
    }

    /// The server's wait held it for long: the words come under the last text by themselves, and go.
    @Test func aTextHeldForLongSaysItWaitsUntilItIsSent() async throws {
        let text = ChatMessage(
            id: MessagesFixtureModel.id(71_105), sender: me, isOwn: true, text: "Did it arrive?", date: Date().addingTimeInterval(-600), delivery: .sending
        )
        let screen = try await open(history(40) + [text])
        let controller = screen.controller
        func words() -> String? { controller.indexByMessage[text.id].flatMap { controller.rows[$0].footerText } }
        #expect(words() != MessagesWording.waitingToSend)
        screen.model.change(text.id, in: conversation) { $0.delivery = .waitingToSend }
        try await settle(screen) { _ in words() == MessagesWording.waitingToSend }
        screen.model.change(text.id, in: conversation) { $0.delivery = .sent }
        try await settle(screen) { _ in words() == MessagesWording.sent }
    }

    /// A photo the server has held for long: the words stand in for its bar, which comes back.
    @Test func aPhotoHeldForLongSaysItWaitsInPlaceOfItsBar() async throws {
        var photo = ChatMessage(
            id: MessagesFixtureModel.id(71_106), sender: me, isOwn: true, text: "", date: Date().addingTimeInterval(-600), delivery: .sending
        )
        photo.media = [ChatMedia(id: "\(photo.id.uuidString)/0", index: 0, kind: .photo, aspect: 1.5)]
        let screen = try await open(history(40) + [photo]), id = photo.id
        let controller = screen.controller
        func row() -> ChatRowLayout? { controller.indexByMessage[id].map { controller.rows[$0] } }
        #expect(row()?.footerBar != nil)
        screen.model.change(id, in: conversation) { $0.uploadWaits = true }
        try await settle(screen) { _ in row()?.footerText == MessagesWording.waitingToSend }
        #expect(row()?.footerBar == nil)
        screen.model.change(id, in: conversation) { $0.uploadWaits = false }
        try await settle(screen) { _ in row()?.footerBar != nil }
        #expect(row()?.footerText != MessagesWording.waitingToSend)
    }

    /// The upload is further up than the few rows measured for the new message's first frame.
    @Test func aSendBehindAnUploadSaysItWaitsFromItsFirstFrame() async throws {
        var video = ChatMessage(
            id: MessagesFixtureModel.id(71_110), sender: me, isOwn: true, text: "", date: Date().addingTimeInterval(-40), delivery: .sending
        )
        video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 1.5, durationSeconds: 22)]
        let between = (0..<30).map { incoming($0 - 31) }
        let screen = try await open(history(40) + [video] + between)
        var first: String?
        screen.controller.onRowsShownForTests = { controller in
            guard first == nil, case .bubble(_, let bubble)? = controller.rows.last?.row, bubble.message.text == "Did it arrive?" else { return }
            first = controller.rows.last?.footerText ?? "nothing"
        }
        let id = try #require(send(screen, "Did it arrive?"))
        try await settle(screen, until: lastRowIs(id))
        screen.controller.onRowsShownForTests = nil
        #expect(first == MessagesWording.waitingToSend)
    }

    /// Content above shrinks under a still finger, so the kept offset lies outside the bounds. The
    /// corrective bounce must claim scroll ownership (`glide` non-nil, `mayMove` false) and record
    /// the clamped target in `lastScrollTarget`.
    @Test func aCorrectiveReleaseAnimationClaimsScrollOwnership() async throws {
        try #require(!UIAccessibility.isReduceMotionEnabled, "the corrective release animates")
        let screen = try await open(history(60))
        let controller = screen.controller
        let list = screen.list
        // Well above the follow distance from the end.
        let topDistance = max(0, controller.layout.contentHeight - list.bounds.height - 20)
        scroll(screen, toDistanceFromEnd: topDistance)
        #expect(!controller.followsNewest, "reading above the end")
        #expect(abs(list.contentOffset.y - 20) < 0.5)

        // The anchored offset then sits past the top bound.
        controller.fingerDown()
        let window = screen.model.messages(in: conversation)
        let shorter = Array(window.dropFirst(2))
        screen.model.replaceHistory(shorter, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[window[0].id] == nil }
        try #require(list.contentOffset.y < -0.5, "offset stayed past the top bound under the still finger: \(list.contentOffset.y)")
        #expect(!controller.followsNewest, "still reading far from the end")

        controller.fingerUp()
        #expect(controller.scrollAnimates, "the corrective release animation left glide nil")
        #expect(!controller.mayMoveForTests, "mayMove stayed true during the corrective release animation")
        let target = controller.lastScrollTarget
        #expect(target.map { abs($0) < 0.5 } == true, "the clamped release target (0) was not recorded: \(String(describing: target))")
        landGlide(screen)
        #expect(!controller.scrollAnimates && controller.mayMoveForTests, "the corrective glide did not finish cleanly")
        #expect(abs(list.contentOffset.y) < 0.5, "the corrective glide did not land at the clamped bound: \(list.contentOffset.y)")
    }

    /// As a throw the finger catches. A message coming in leaves what is under the finger where it
    /// is, and the lift leaves the view where it rests.
    @Test func aFingerCatchesAJumpAndHoldsTheHistory() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 900)
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        #expect(screen.controller.scrollAnimates, "Jump to Latest glides")
        screen.controller.fingerDown()
        #expect(!screen.controller.scrollAnimates, "the glide goes on under the finger")
        let eye = try rowUnderTheEye(screen)
        let window = screen.model.messages(in: conversation)
        let theirs = incoming(31)
        screen.model.replaceHistory(Array(window.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(abs(try moved(screen, eye)) < 0.5, "the history moved under the finger: \(describe(screen))")
        screen.controller.fingerUp()
        let shift = try moved(screen, eye)
        #expect(!screen.controller.scrollAnimates && abs(shift) < 0.5, "the lift moved the history: \(describe(screen))")
        #expect(!screen.controller.followsNewest, "caught far from the end, it follows the newest message")
    }

    /// The lift settles on the newest message.
    @Test func aFingerCatchingAJumpNearTheEndFollowsOnTheLift() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 900)
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        // Most of the way: a package test has no display to run the animation.
        screen.list.contentOffset.y = screen.controller.layout.contentHeight - screen.list.bounds.height - 20
        screen.controller.fingerDown()
        let window = screen.model.messages(in: conversation)
        let theirs = incoming(32)
        screen.model.replaceHistory(Array(window.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        screen.controller.fingerUp()
        landGlide(screen)
        try await settle(screen) { abs($0.distanceFromEnd) < 0.5 }
        #expect(shows(screen, theirs.id), "after the lift, the newest message is not in sight: \(describe(screen))")
    }

    enum PersonHold: String, CaseIterable, CustomTestStringConvertible {
        /// Before UIKit calls it a drag.
        case stillFinger
        case drag
        case coastingThrow
        case fingerOnAGlide
        /// The glide to the top.
        case fingerOnAStatusBarScroll
        var testDescription: String { rawValue }
    }

    enum ScreenMove: String, CaseIterable, CustomTestStringConvertible {
        /// The window slides.
        case arrival
        case ownArrival
        /// A quote's original found, the gallery's Show in Chat.
        case jump
        /// A second line typed with another finger, at the newest message.
        case composerGrows
        /// At the newest message.
        case typingEnds
        /// The grid's top is above the view.
        case gridReveal
        var testDescription: String { rawValue }
    }

    /// While the person holds the history (a still finger, a drag, a throw, a finger on a glide)
    /// nothing of this screen's own moves what is under the eye. A move asked for under a finger
    /// runs on the release; one asked for during a throw takes the history over at once, as the
    /// person's newest wish.
    @Test(arguments: PersonHold.allCases, ScreenMove.allCases)
    func whileThePersonHoldsTheHistoryNothingMovesIt(_ held: PersonHold, _ move: ScreenMove) async throws {
        // That is the keyboard dragged with the finger: the newest message rides the composer, on
        // purpose (UIKit's drag, which a package test cannot make; `ChatSendScrollTests` covers
        // it).
        if held == .drag, move == .composerGrows { return }
        var messages = history(60)
        var pile: ChatMessage?
        if move == .gridReveal {
            var photos = messages[56]
            photos.text = ""
            photos.media = (0..<10).map { ChatMedia(id: "hold-pile/\($0)", index: $0, kind: .photo, aspect: 1) }
            messages[56] = photos
            pile = photos
        }
        let screen = try await open(messages)
        let controller = screen.controller, list = screen.list
        if move == .typingEnds {
            controller.animationsOffForTests = true
            screen.model.setTypingForTests([sam], in: conversation)
            try await settle(screen) { $0.controller.layout.footer > 0 && abs($0.distanceFromEnd) < 0.5 }
        }
        switch move {
        case .arrival, .ownArrival, .jump: scroll(screen, toDistanceFromEnd: 300)
        case .composerGrows, .typingEnds, .gridReveal: break
        }
        if let pile {
            let index = try #require(controller.indexByMessage[pile.id])
            let frame = try #require(controller.layout.frame(at: index))
            scroll(screen, toDistanceFromEnd: controller.layout.contentHeight - frame.minY - 40 - list.bounds.height)
        }
        // The grid opens before the hold; its reveal is the screen's move under the hold.
        if let pile { controller.openStackForTests(pile.id) }
        switch held {
        case .stillFinger:
            controller.fingerDown()
        case .drag:
            controller.scrollViewWillBeginDragging(list)
        case .coastingThrow:
            controller.scrollViewWillBeginDragging(list)
            controller.scrollViewDidEndDragging(list, willDecelerate: true)
        case .fingerOnAGlide:
            controller.jumpButton.sendActions(for: .touchUpInside)
            controller.fingerDown()
        case .fingerOnAStatusBarScroll:
            _ = controller.scrollViewShouldScrollToTop(list)
            controller.fingerDown()
        }
        let eye = try rowUnderTheEye(screen)
        let window = screen.model.messages(in: conversation)
        let target = window[20].id
        let mineID = MessagesFixtureModel.id(71_200)
        switch move {
        case .arrival:
            let theirs = incoming(33)
            screen.model.replaceHistory(Array(window.dropFirst()) + [theirs], in: conversation)
            try await settle(screen, until: lastRowIs(theirs.id))
        case .ownArrival:
            let mine = ChatMessage(id: mineID, sender: me, isOwn: true, text: "From my other phone", date: Date(), delivery: .sent)
            screen.model.replaceHistory(Array(window.dropFirst()) + [mine], in: conversation)
            try await settle(screen, until: lastRowIs(mine.id))
        case .jump:
            controller.jumpForTests(to: target)
        case .composerGrows:
            screen.window.frame.size.height -= 22
            controller.view.frame = screen.window.bounds
            controller.view.layoutIfNeeded()
        case .typingEnds:
            screen.model.setTypingForTests([], in: conversation)
            try await settle(screen) { $0.controller.layout.footer == 0 }
        case .gridReveal:
            try await settle(screen) { !$0.controller.measureInFlight }
        }
        let takesOver = held == .coastingThrow && move == .jump
        if takesOver {
            #expect(controller.scrollAnimates, "a jump asked for during a throw did not take it over")
        } else {
            #expect(!controller.scrollAnimates, "a move of the screen's own runs while the person holds the history")
            // An animation of the offset outside the glide (a model value already at its end) moves
            // the history all the same.
            #expect((list.layer.animationKeys() ?? []).isEmpty, "the offset animates under the hold: \(list.layer.animationKeys() ?? [])")
            #expect(abs(try moved(screen, eye)) < 0.5, "the history moved under the person's hold: \(describe(screen))")
        }
        // The release.
        switch held {
        case .stillFinger, .fingerOnAGlide, .fingerOnAStatusBarScroll:
            controller.fingerUp()
        case .drag:
            controller.scrollViewDidEndDragging(list, willDecelerate: false)
        case .coastingThrow:
            controller.scrollViewDidEndDecelerating(list)
        }
        #expect(!controller.userScrolls, "the hold never ended")
        if move == .jump {
            landGlide(screen)
            #expect(shows(screen, target), "the jump asked for under the hold never ran: \(describe(screen))")
        }
        if move == .ownArrival {
            // The release follows the user's own message, as it would with nothing held.
            landGlide(screen)
            #expect(shows(screen, mineID), "the user's own message stayed out of sight after the release: \(describe(screen))")
        }
    }

    /// The message rises into its place; the rows stop where the eye sees them, and glide on after
    /// the lift.
    @Test func aStillFingerStopsTheRowsRise() async throws {
        // Short of a window's page the arrival only adds a row (`.appended`, which rises).
        let screen = try await open(history(40))
        let controller = screen.controller
        let list = controller.collectionView
        var window = screen.model.messages(in: conversation)
        let theirs = incoming(34)
        window.append(theirs)
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        let rising = list.visibleCells.filter(ConversationViewController.transformMoves)
        let animations = list.visibleCells.suffix(3).map { cell in
            "keys \(cell.layer.animationKeys() ?? []) seen \(cell.layer.presentation()?.affineTransform().ty ?? .nan) model \(cell.transform.ty)"
        }
        try #require(
            !rising.isEmpty, "no row rose (the arrival's motion did not start): rises \(controller.risesForTests), cells \(animations)"
        )
        controller.fingerDown()
        let still = !list.visibleCells.contains(where: ConversationViewController.transformMoves)
        #expect(still, "rows went on moving under the still finger")
        /// The glide it stopped in included.
        func seen() -> [ChatTimeline.RowID: CGFloat] {
            var places: [ChatTimeline.RowID: CGFloat] = [:]
            for cell in list.visibleCells {
                guard let index = list.indexPath(for: cell)?.item, controller.rows.indices.contains(index) else { continue }
                places[controller.rows[index].id] = cell.center.y + cell.transform.ty - list.contentOffset.y
            }
            return places
        }
        let before = seen()
        // The rows reload into other cells.
        let next = incoming(35)
        window.append(next)
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(next.id))
        let after = seen()
        let shifts = before.compactMap { id, place in after[id].map { abs($0 - place) } }
        #expect(!shifts.isEmpty && shifts.allSatisfy { $0 < 0.5 }, "rows jumped under the still finger as a message came in: \(shifts)")
        controller.fingerUp()
        #expect(list.visibleCells.allSatisfy { $0.transform.isIdentity }, "the rows never went on to their places")
    }

    /// "Sent" glides the chat up by its line; an accepted request closes up the rows whose clocks
    /// leave. The chat goes on to its end after the lift.
    @Test(arguments: [false, true])
    func aStillFingerStopsTheRowsAsSentGlidesIn(accepted: Bool) async throws {
        try #require(UIView.areAnimationsEnabled && !UIAccessibility.isReduceMotionEnabled, "the line glides")
        func own(_ number: Int, _ delivery: ChatDelivery) -> ChatMessage {
            ChatMessage(
                id: MessagesFixtureModel.id(71_200 + number), sender: me, isOwn: true, text: "On the bridge",
                date: Date().addingTimeInterval(Double(number)), delivery: delivery
            )
        }
        let past = history(40)
        let screen = try await open(past + (accepted ? (1...3).map { own($0, .waitingForAccept) } : [own(3, .sending)]))
        let controller = screen.controller, list = screen.list
        screen.window.layer.speed = 0.1
        defer { screen.window.layer.speed = 1 }
        func tops(drawn: Bool) -> [ChatTimeline.RowID: CGFloat] {
            let offset = drawn ? list.layer.presentation()?.bounds.minY ?? .nan : list.contentOffset.y
            var places: [ChatTimeline.RowID: CGFloat] = [:]
            for cell in list.visibleCells {
                guard let index = list.indexPath(for: cell)?.item, controller.rows.indices.contains(index) else { continue }
                places[controller.rows[index].id] = (drawn ? cell.layer.presentation()?.frame ?? cell.frame : cell.frame).minY - offset
            }
            return places
        }
        func onTheirWay() -> Bool {
            let going = tops(drawn: false)
            return tops(drawn: true).contains { id, top in going[id].map { abs($0 - top) > 1 } ?? false }
        }
        screen.model.replaceHistory(past + (accepted ? 1...3 : 3...3).map { own($0, .sent) }, in: conversation)
        try await settle(screen) {
            $0.controller.rows.last?.footerText == MessagesWording.sent && onTheirWay()
        }
        try #require(onTheirWay(), "the rows were there before the finger")
        let seen = tops(drawn: true)

        controller.fingerDown()
        let stopped = tops(drawn: false)
        let jumps = seen.compactMap { id, top in stopped[id].map { abs($0 - top) } }
        // The clock runs on between the two looks: a fraction of a point at a tenth of the speed.
        #expect(!jumps.isEmpty && jumps.allSatisfy { $0 < 0.5 }, "rows moved as the finger came down: \(jumps)")
        let layers = [list.layer] + list.visibleCells.map(\.layer)
        let left = layers.flatMap { $0.animationKeys() ?? [] }.filter { key in ["bounds.origin", "transform"].contains { key.hasPrefix($0) } }
        #expect(left.isEmpty, "rows went on under the still finger: \(left)")
        let frozen = list.visibleCells.filter { !$0.transform.isIdentity }.flatMap { $0.layer.animationKeys() ?? [] }
        #expect(!frozen.contains { $0.hasPrefix("position") || $0.hasPrefix("bounds") }, "a stopped row went on: \(frozen)")
        #expect(accepted != controller.frozenRowsForTests.isEmpty, "the rows did not stop short of their places: \(controller.frozenRowsForTests)")
        controller.fingerUp()
        landGlide(screen)
        #expect(abs(list.contentOffset.y - (controller.layout.contentHeight - list.bounds.height)) < 0.6, "the chat never went on to its end")
        #expect(controller.frozenRowsForTests.isEmpty)
    }

    /// No new transform animation while the finger is down; the cells settle once it lifts.
    @Test func aDragDoesNotRestartFrozenRowMotionUnderTheFinger() async throws {
        try #require(UIView.areAnimationsEnabled && !UIAccessibility.isReduceMotionEnabled, "the arrival rise runs")
        // Short of a window's page the arrival only adds a row (`.appended`, which rises).
        let screen = try await open(history(40))
        let controller = screen.controller
        let list = controller.collectionView
        screen.window.layer.speed = 0.1
        defer { screen.window.layer.speed = 1 }
        var window = screen.model.messages(in: conversation)
        let theirs = incoming(92)
        window.append(theirs)
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        let rising = list.visibleCells.filter(ConversationViewController.transformMoves)
        try #require(!rising.isEmpty, "no row rose (the arrival's motion did not start)")

        controller.fingerDown()
        let frozenBefore = controller.frozenRowsForTests
        try #require(!frozenBefore.isEmpty, "fingerDown did not freeze the rising rows")
        let frozenCells: [(cell: UICollectionViewCell, transform: CGAffineTransform)] = list.visibleCells.compactMap { cell in
            guard let index = list.indexPath(for: cell)?.item, controller.rows.indices.contains(index),
                  frozenBefore[controller.rows[index].id] != nil else { return nil }
            return (cell, cell.transform)
        }
        try #require(!frozenCells.isEmpty, "no frozen visible cells to observe")

        controller.scrollViewWillBeginDragging(list)
        #expect(!controller.frozenRowsForTests.isEmpty, "starting a drag cleared frozenRows while the finger is still down")
        #expect(
            !frozenCells.contains { ConversationViewController.transformMoves($0.cell) },
            "starting a drag restarted row transform animation under the finger"
        )
        #expect(
            frozenCells.allSatisfy { $0.cell.transform == $0.transform },
            "starting a drag changed frozen cells' transforms while the finger is still down"
        )

        screen.window.layer.speed = 1
        controller.scrollViewDidEndDragging(list, willDecelerate: false)
        controller.fingerUp()
        #expect(controller.frozenRowsForTests.isEmpty, "frozenRows did not clear when the finger lifted")
        #expect(list.visibleCells.allSatisfy { $0.transform.isIdentity }, "the rows did not settle after the finger lifted")
    }

    /// Also a run of notices at the top of the history.
    @Test func theScreensLeaseIsItsFirstRowWhateverItIs() async throws {
        var messages = history(60)
        for index in 0..<10 {
            messages[index].kind = .notice
            messages[index].text = "Sam added Ana."
        }
        let screen = try await open(messages)
        let first = try #require(screen.controller.rows.first?.id.message)
        #expect(first == messages[0].id)
        #expect(screen.model.leasesForTests[screen.controller.leaseID] == [messages[0].id], "the screen does not hold the window by its first row")
    }

    /// A reconnect brings a whole window's worth of newer messages, none of the old rows staying,
    /// the user's own (from their other phone) last.
    @Test func aWholeNewerWindowAtOnceStillCountsWhatCameIn() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 300)
        #expect(!screen.controller.followsNewest, "reading above")
        let start = MessagesFixtureModel.referenceNow.addingTimeInterval(3600)
        var newer = (0..<64).map { index in
            ChatMessage(
                id: MessagesFixtureModel.id(71_000 + index), sender: sam, isOwn: false, text: "Back online \(index)",
                date: start.addingTimeInterval(Double(index) * 10)
            )
        }
        let own = ChatMessage(
            id: MessagesFixtureModel.id(71_100), sender: me, isOwn: true, text: "From my other phone",
            date: start.addingTimeInterval(700), delivery: .sent
        )
        newer.append(own)
        screen.model.replaceHistory(newer, in: conversation)
        try await settle(screen, until: lastRowIs(own.id))
        #expect(screen.controller.followsNewest, "the user's own message did not bring the view back: \(describe(screen))")
        #expect(shows(screen, own.id), "the user's own message is not in sight: \(describe(screen))")
    }

    /// Under a tab, or behind another window: another screen on the same chat may be reading them.
    @Test func offScreenTheEarlierPagesStay() async throws {
        let (screen, _) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        screen.controller.viewDidDisappear(false)
        scroll(screen, toDistanceFromEnd: 0)
        // The test brings the message: off screen the fixture's own arrivals stop
        // (`setVisible(false)` cancels them).
        let theirs = incoming(51)
        screen.model.replaceHistory(screen.model.messages(in: conversation) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(
            screen.model.messages(in: conversation).count > 2 * MessagesFixtureModel.windowPage,
            "the earlier pages went while off screen: \(screen.model.messages(in: conversation).count)"
        )
    }

    /// As for a scroll back down.
    @Test func aSendFarUpALongChatLetsTheEarlierPagesGo() async throws {
        let (screen, oldest) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        let text = "Back to the plan"
        screen.controller.composer.text = text
        screen.controller.composer.send()
        let id = try #require(screen.model.messages(in: conversation).last { $0.isOwn && $0.text == text }?.id)
        try await settle(screen) { $0.controller.indexByMessage[oldest] == nil && $0.controller.indexByMessage[id] != nil }
        #expect(screen.model.messages(in: conversation).count <= MessagesFixtureModel.windowPage + 2, "one page again")
        #expect(shows(screen, id), "\(describe(screen))")
    }

    /// The finger takes the history before the send's rows show.
    @Test func aSendThenADragFarUpKeepsTheEarlierPages() async throws {
        let (screen, oldest) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        let text = "Back to the plan"
        screen.controller.composer.text = text
        screen.controller.composer.send()
        let id = try #require(screen.model.messages(in: conversation).last { $0.isOwn && $0.text == text }?.id)
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidScroll(list)
        let eye = try rowUnderTheEye(screen)
        try await settle(screen) { $0.controller.indexByMessage[id] != nil }
        #expect(screen.controller.indexByMessage[oldest] != nil, "the earlier pages went from under the finger")
        #expect(screen.model.messages(in: conversation).count > 2 * MessagesFixtureModel.windowPage, "the earlier pages were let go under the finger")
        let shift = try moved(screen, eye)
        #expect(abs(shift) < 0.5, "the rows moved \(shift) pt under the finger: \(describe(screen))")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        landGlide(screen)
        try await settle(screen) { $0.controller.indexByMessage[oldest] == nil }
        #expect(screen.model.messages(in: conversation).count <= MessagesFixtureModel.windowPage + 2, "one page again")
        #expect(shows(screen, id), "\(describe(screen))")
    }

    /// The store's answer brings more than a page after the send: the view keeps the send in sight,
    /// and the earlier pages are not let go while it does.
    @Test func aSendWithMoreThanAPageAfterItKeepsTheSendAndThePages() async throws {
        let (screen, oldest) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        let text = "Back to the plan"
        screen.controller.composer.text = text
        screen.controller.composer.send()
        let id = try #require(screen.model.messages(in: conversation).last { $0.isOwn && $0.text == text }?.id)
        let sent = try #require(screen.model.messages(in: conversation).first { $0.id == id })
        var all = screen.model.allMessagesForTests(in: conversation).filter { $0.id != id }
        all.append(sent)
        all += (0..<70).map { incoming(100 + $0) }
        screen.model.replaceHistory(all, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[id] != nil && $0.controller.rows.last?.id.message == all.last?.id }
        #expect(shows(screen, id), "the send went out of sight: \(describe(screen))")
        #expect(screen.model.messages(in: conversation).count > MessagesFixtureModel.windowPage, "the pages were cut back to one while the send shows")
        _ = oldest
    }

    /// The finger catches the throw and drags far up: the view stays where the person put it.
    @Test func aDragThatCatchesAThrowStartsAfresh() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidScroll(list)
        _ = try #require(send(screen, "With the other thumb"))
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: true)
        // The first drag's send follows only until the throw is caught.
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - 1500)
        screen.controller.scrollViewDidScroll(list)
        let resting = list.contentOffset.y
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(!screen.controller.followsNewest && !screen.controller.scrollAnimates, "\(describe(screen))")
        #expect(abs(list.contentOffset.y - resting) < 0.5)
    }

    /// A busy chat on a slow phone: the rows must move on while the messages come, not only once
    /// they stop.
    @Test func messagesFasterThanAMeasureStillShow() async throws {
        let all = history(900)
        var shown = Array(all.prefix(600))
        let screen = try await open(shown)
        let first = screen.controller.rows.last?.id
        var movedWhileComing = false
        for step in 0..<300 {
            shown = Array(shown.dropFirst()) + [all[600 + step]]
            screen.model.replaceHistory(shown, in: conversation)
            // With no wait for its rows.
            let newest = all[600 + step].id
            while screen.controller.measuredMessages.last?.id != newest { await Task.yield() }
            if screen.controller.rows.last?.id != first { movedWhileComing = true }
        }
        #expect(movedWhileComing, "no row showed while the messages came")
        try await settle(screen, until: lastRowIs(all[899].id))
    }

    /// Hide Again comes before the arrival's measure is back: that measure, made with the message
    /// shown, never shows. Also with the gallery (the viewer) open on the hidden photo: it closes.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func hideAgainDuringAMeasureNeverShowsTheMessageAgain(withTheGalleryOpen gallery: Bool) async throws {
        var messages = history(260)
        messages[250].isHidden = true
        // A line with a bubble: emoji-only rows' covers are `HideCoverInPlaceTests`'.
        messages[250].text = "Running late, start without me"
        if gallery {
            messages[250].text = ""
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pin-gallery-\(UUID()).jpg")
            messages[250].media = [ChatMedia(id: "pin-gallery/0", index: 0, kind: .photo, aspect: 1, file: file)]
        }
        let hiddenID = messages[250].id
        let screen = try await open(messages)
        let controller = screen.controller
        func covered() -> Bool {
            controller.indexByMessage[hiddenID].map { controller.rows[$0].cover != nil } ?? true
        }
        #expect(covered(), "a hidden message opens covered")
        controller.hiddenVisit.confirm()
        controller.hiddenVisit.show([hiddenID], in: messages)
        controller.measure(controller.shownMessages(), width: controller.columnWidth)
        try await settle(screen) { _ in !covered() }
        if gallery {
            let shown = try #require(controller.shownMessages().first { $0.id == hiddenID })
            controller.openViewerForTests(message: shown, index: 0)
            #expect(controller.presentedViewController is MediaViewerController, "the gallery opens on the photo")
        }
        var exposedAfterHide = false
        var hidden = false
        controller.onRowsShownForTests = { _ in if hidden, !covered() { exposedAfterHide = true } }
        try await settle(screen) { !$0.controller.measureInFlight }
        // A barrier, so the overlap is certain on every run.
        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer { controller.measureBarrierForTests = nil }
        let theirs = incoming(41)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        await gate.untilReached()
        hidden = true
        controller.endHiddenVisit("again")
        #expect(covered(), "Hide Again covers at once")
        if gallery {
            // In a package test UIKit never finishes a presentation and refuses a dismissal
            // meanwhile, so the viewer stays the presented one here.
            let viewer = try #require(controller.presentedViewController as? MediaViewerController)
            #expect(viewer.view.alpha == 0, "the gallery still shows the photo after Hide Again")
            #expect(!controller.openedHidden.contains(hiddenID), "the gallery is still counted open on the hidden photo")
        }
        gate.release()
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(covered() && !exposedAfterHide, "the hidden message showed again after Hide Again")
        controller.onRowsShownForTests = nil
    }

    /// Reveal an older hidden message, start a reply to it (or edit it), and jump to the latest
    /// message so its page is cut (`dropEarlier`).
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func endingAHiddenVisitClearsComposerContextForAnUnloadedHiddenMessage(editing: Bool) async throws {
        let chat = MessagesFixtureModel.Conversation.longGroup
        let model = MessagesFixtureModel(.scroll, sendDelay: .seconds(600))
        let page = MessagesFixtureModel.windowPage
        var all = model.allMessagesForTests(in: chat)
        // Well inside the second page from the end: loaded after scrolling up, cut on Jump to
        // Latest.
        let targetIndex = all.count - page * 2 + 15
        let targetID = all[targetIndex].id
        let secret = "Secret note 4812"
        let now = Date()
        var hiddenMessage = ChatMessage(
            id: targetID, sender: me, isOwn: true, text: secret,
            date: now.addingTimeInterval(-Double(all.count - targetIndex) * 2),
            delivery: .read, canEdit: true, canUnsend: true
        )
        hiddenMessage.isHidden = true
        all[targetIndex] = hiddenMessage
        for index in (targetIndex + 1)..<all.count {
            all[index].date = now.addingTimeInterval(-Double(all.count - index) * 2)
        }
        model.replaceHistory(all, in: chat)

        let controller = ConversationViewController(conversation: chat, model: model, host: PinHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - Self.keyboard))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        defer { model.setVisible(false, conversation: chat) }
        try await settle(screen) { $0.model.messages(in: chat).count >= page && $0.controller.rowCount >= page }

        for pages in 2...3 {
            let probe = MessagesFixtureModel.id(200_000 + 3000 - page * pages + page / 2)
            scroll(screen, toDistanceFromEnd: screen.controller.layout.contentHeight)
            try await settle(screen) { $0.controller.indexByMessage[probe] != nil }
        }
        try await settle(screen) { !$0.controller.measureInFlight }
        #expect(controller.indexByMessage[targetID].map { controller.rows[$0].cover != nil } == true, "hidden message opens covered")

        let beforeRow = try #require(controller.indexByMessage[targetID])
        let beforeFrame = try #require(controller.layout.frame(at: beforeRow))
        scroll(screen, toDistanceFromEnd: max(0, controller.layout.contentHeight - beforeFrame.midY - screen.list.bounds.height / 2))
        screen.list.layoutIfNeeded()
        controller.hiddenVisit.confirm()
        controller.showHidden(targetID)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[targetID].map { screen.controller.rows[$0].cover == nil } == true
                && !screen.controller.measureInFlight
                && screen.controller.coverMovesRunning == 0
        }
        let targetRow = try #require(controller.indexByMessage[targetID])
        let targetFrame = try #require(controller.layout.frame(at: targetRow))
        scroll(screen, toDistanceFromEnd: max(0, controller.layout.contentHeight - targetFrame.midY - screen.list.bounds.height / 2))
        screen.list.layoutIfNeeded()
        let cell = try #require(screen.list.cellForItem(at: IndexPath(item: targetRow, section: 0)) as? ChatMessageCell)
        let actionTitle = editing ? MessagesWording.edit : MessagesWording.reply
        let action = try #require(cell.accessibilityCustomActions?.first { $0.name == actionTitle }, "missing \(actionTitle) action on revealed message")
        #expect(action.actionHandler?(action) == true, "could not start \(actionTitle)")
        controller.view.layoutIfNeeded()
        func allViews(in view: UIView) -> [UIView] { view.subviews + view.subviews.flatMap(allViews) }
        let contextRow = try #require(allViews(in: controller.composer).first { $0.accessibilityIdentifier == "chat.composer.context" })
        if editing {
            #expect(controller.editingMessage?.id == targetID)
            #expect(controller.composer.isEditingMessage)
            #expect(controller.composer.text == secret)
        } else {
            #expect(controller.replyingTo?.id == targetID)
        }
        #expect(!contextRow.isHidden, "the composer shows the \(actionTitle) preview before leaving")

        controller.jumpButton.sendActions(for: .touchUpInside)
        landGlide(screen)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[targetID] == nil
                && !screen.model.messages(in: chat).contains { $0.id == targetID }
                && !screen.controller.measureInFlight
        }

        // As backgrounding or leaving the screen does.
        controller.endHiddenVisit("background")
        controller.view.layoutIfNeeded()
        #expect(controller.replyingTo == nil, "the composer still holds a reply to a hidden message after the visit ended")
        #expect(controller.editingMessage == nil, "the composer still holds an edit of a hidden message after the visit ended")
        #expect(!controller.composer.isEditingMessage, "the composer is still in edit mode after the visit ended")
        #expect(contextRow.isHidden, "the composer still displays the hidden message's preview after the visit ended")
        #expect(!controller.composer.text.contains(secret), "the hidden message's words stayed in the composer after the visit ended")
    }

    /// The photo's message has slid out of the loaded window.
    @Test(.timeLimit(.minutes(1)))
    func endingAHiddenVisitClosesTheMediaViewerForAnUnloadedHiddenPhoto() async throws {
        var messages = history(60)
        // Another hidden text stays loaded, so the chat keeps its visit after the photo slides out.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pin-unloaded-gallery-\(UUID()).jpg")
        messages[0].text = ""
        messages[0].media = [ChatMedia(id: "pin-unloaded-gallery/0", index: 0, kind: .photo, aspect: 1, file: file)]
        messages[0].isHidden = true
        messages[59].isHidden = true
        messages[59].text = "Another hidden message still in the window"
        let photoID = messages[0].id

        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) { !$0.controller.measureInFlight }
        #expect(controller.indexByMessage[photoID].map { controller.rows[$0].cover != nil } == true, "hidden photo opens covered")

        controller.hiddenVisit.confirm()
        controller.showHidden(photoID)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[photoID].map { screen.controller.rows[$0].cover == nil } == true
                && !screen.controller.measureInFlight
                && screen.controller.coverMovesRunning == 0
        }
        let shown = try #require(controller.shownMessages().first { $0.id == photoID })
        controller.openViewerForTests(message: shown, index: 0)
        let viewer = try #require(controller.presentedViewController as? MediaViewerController, "the viewer opens on the hidden photo")
        #expect(viewer.view.alpha == 1)
        #expect(controller.openedHidden == [photoID], "only the hidden photo is in the viewer")

        let theirs = incoming(91)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[photoID] == nil
                && screen.controller.rows.last?.id.message == theirs.id
                && !screen.controller.measureInFlight
        }

        controller.endHiddenVisit("background")
        #expect(viewer.view.alpha == 0, "the media viewer still shows an unloaded hidden photo after the visit ended")
        #expect(!controller.openedHidden.contains(photoID), "the unloaded hidden photo is still counted open after the visit ended")
    }

    /// The edit stays open with its unsaved text: `HiddenVisit.sent` adds ordinary sends to
    /// `shown`, which `endHiddenVisit` passes to `revoke`.
    @Test(.timeLimit(.minutes(1)))
    func endingAHiddenVisitKeepsTheEditOfAnOrdinaryMessageSentDuringIt() async throws {
        var messages = history(60)
        messages[55].isHidden = true
        messages[55].text = "Hidden note"
        let hiddenID = messages[55].id
        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) { !$0.controller.measureInFlight }
        #expect(controller.indexByMessage[hiddenID].map { controller.rows[$0].cover != nil } == true, "hidden message opens covered")

        controller.hiddenVisit.confirm()
        controller.showHidden(hiddenID)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[hiddenID].map { screen.controller.rows[$0].cover == nil } == true
                && !screen.controller.measureInFlight
                && screen.controller.coverMovesRunning == 0
        }

        let original = "Meet at the bridge at six"
        let sentID = try #require(send(screen, original))
        try await settle(screen) { screen in
            screen.controller.rows.last?.id.message == sentID && !screen.controller.measureInFlight
        }
        try #require(shows(screen, sentID), "sent message is visible above the composer: \(describe(screen))")

        let sentRow = try #require(controller.indexByMessage[sentID])
        screen.list.layoutIfNeeded()
        let cell = try #require(screen.list.cellForItem(at: IndexPath(item: sentRow, section: 0)) as? ChatMessageCell)
        let editAction = try #require(
            cell.accessibilityCustomActions?.first { $0.name == MessagesWording.edit },
            "missing \(MessagesWording.edit) action on ordinary sent message"
        )
        #expect(editAction.actionHandler?(editAction) == true, "could not start \(MessagesWording.edit)")
        controller.view.layoutIfNeeded()
        func allViews(in view: UIView) -> [UIView] { view.subviews + view.subviews.flatMap(allViews) }
        let contextRow = try #require(allViews(in: controller.composer).first { $0.accessibilityIdentifier == "chat.composer.context" })
        try #require(controller.editingMessage?.id == sentID, "edit did not open for the sent message")
        try #require(controller.composer.isEditingMessage, "composer did not enter edit mode")
        try #require(controller.composer.text == original, "composer did not load the sent message's text")
        try #require(!contextRow.isHidden, "composer did not show the edit bar")

        let unsaved = "Meet at the bridge at seven instead"
        controller.composer.text = unsaved
        controller.view.layoutIfNeeded()
        try #require(controller.composer.text == unsaved)

        controller.endHiddenVisit("background")
        controller.view.layoutIfNeeded()
        #expect(controller.indexByMessage[hiddenID].map { controller.rows[$0].cover != nil } == true, "the hidden message should cover when the visit ends")
        #expect(controller.editingMessage?.id == sentID, "ending the hidden visit cancelled the edit of an ordinary message sent during it")
        #expect(controller.composer.isEditingMessage, "ending the hidden visit left edit mode for an ordinary message sent during it")
        #expect(controller.composer.text == unsaved, "ending the hidden visit lost the unsaved edit text of an ordinary message")
        #expect(!contextRow.isHidden, "ending the hidden visit hid the edit preview for an ordinary message")
    }

    /// So `hiddenModelChanged()` keeps its fast exit instead of walking the whole history on every
    /// model change.
    @Test(.timeLimit(.minutes(1)))
    func aSendWithNoVisitOpenLeavesTheHiddenVisitUntouched() async throws {
        let screen = try await open(history(60))
        let controller = screen.controller
        try await settle(screen) { !$0.controller.measureInFlight }
        try #require(controller.hiddenVisit == HiddenVisit(), "plain chat should open with an untouched hidden visit")

        let sentID = try #require(send(screen, "On my way"))
        #expect(controller.hiddenVisit == HiddenVisit(), "sending with no hidden visit open should leave hiddenVisit untouched")
        try await settle(screen) { screen in
            screen.controller.rows.last?.id.message == sentID && !screen.controller.measureInFlight
        }
        #expect(controller.hiddenVisit == HiddenVisit(), "hiddenVisit should stay untouched after the sent message settles")
    }

    /// A revealed message slides out of the loaded window while its rows still show (or are held in
    /// `rowsAfterMenu` under an open menu), waiting for the off-main measure. Every displayed row,
    /// visible cell and held row of it must cover at once.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aRevealedMessageThatSlidOutCoversAtOnceWhenTheVisitEnds(menuOpen: Bool) async throws {
        var messages = history(260)
        // Index 1, so an arrival under a menu can hold it in `rowsAfterMenu` before later arrivals
        // slide it out.
        messages[1].isHidden = true
        messages[1].text = "Hidden note near the oldest edge"
        let targetID = messages[1].id
        // The visit stays active after `targetID` slides out.
        messages[259].isHidden = true
        messages[259].text = "Another hidden note still loaded"
        let stayingHiddenID = messages[259].id

        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) {
            !$0.controller.measureInFlight && $0.controller.indexByMessage[targetID] != nil
        }
        #expect(controller.indexByMessage[targetID].map { controller.rows[$0].cover != nil } == true, "hidden message opens covered")

        // Confirm the visit and reveal the hidden messages.
        controller.hiddenVisit.confirm()
        controller.showAllHidden()
        try await settle(screen) { screen in
            screen.controller.indexByMessage[targetID].map { screen.controller.rows[$0].cover == nil } == true
                && screen.controller.indexByMessage[stayingHiddenID].map { screen.controller.rows[$0].cover == nil } == true
                && !screen.controller.measureInFlight
                && screen.controller.coverMovesRunning == 0
        }

        let targetIndex = try #require(controller.indexByMessage[targetID])
        let targetFrame = try #require(controller.layout.frame(at: targetIndex))
        scroll(screen, toDistanceFromEnd: max(0, controller.layout.contentHeight - targetFrame.midY - screen.list.bounds.height / 2))
        screen.list.layoutIfNeeded()
        try #require(shows(screen, targetID), "revealed hidden message is on screen")
        let visibleBefore = screen.list.visibleCells.compactMap { $0 as? ChatMessageCell }
            .filter { $0.layout?.id.message == targetID && $0.layout?.id.part == .message }
        try #require(!visibleBefore.isEmpty, "revealed hidden message has a visible cell")
        try #require(
            visibleBefore.allSatisfy { $0.layout?.cover == nil && $0.message?.isCovered == false && $0.debugCoverParts().cover == nil },
            "visible cell should show uncovered before the visit ends"
        )

        var window = messages
        if menuOpen {
            controller.holdRowsForTests()
            let underMenu = incoming(95, text: "Arrival while menu is open")
            window.append(underMenu)
            screen.model.replaceHistory(window, in: conversation)
            try await settle(screen) { screen in
                !screen.controller.measureInFlight
                    && (screen.controller.rowsAfterMenu?.contains { $0.id.message == underMenu.id } == true)
            }
            let heldBefore = (controller.rowsAfterMenu ?? []).filter { $0.id.message == targetID && $0.id.part == .message }
            try #require(!heldBefore.isEmpty, "revealed hidden message should be held in rowsAfterMenu")
            try #require(heldBefore.allSatisfy { $0.cover == nil }, "held row should start uncovered before the visit ends")
        }

        // So the slid-out message's rows stay displayed until the visit ends.
        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer {
            gate.release()
            controller.measureBarrierForTests = nil
        }

        let arrivals = [incoming(96, text: "First slide arrival"), incoming(97, text: "Second slide arrival")]
        let slid = Array(window.dropFirst(2)) + arrivals
        screen.model.replaceHistory(slid, in: conversation)
        await gate.untilReached()
        try #require(!screen.model.messages(in: conversation).contains { $0.id == targetID }, "target message slid out of the loaded window")
        try #require(controller.measureInFlight, "replacement measure is held at the barrier")

        controller.endHiddenVisit("background")
        screen.list.layoutIfNeeded()

        let displayedRows = controller.rows.filter { $0.id.message == targetID && $0.id.part == .message }
        try #require(!displayedRows.isEmpty, "displayed row of the slid-out message is still present while the measure waits")
        #expect(
            displayedRows.allSatisfy { $0.cover != nil },
            "ending the hidden visit left a displayed row of the slid-out hidden message uncovered"
        )
        let visibleCells = screen.list.visibleCells.compactMap { $0 as? ChatMessageCell }
            .filter { $0.layout?.id.message == targetID && $0.layout?.id.part == .message }
        try #require(!visibleCells.isEmpty, "visible cell of the slid-out message is still on screen while the measure waits")
        #expect(
            visibleCells.allSatisfy { cell in
                cell.layout?.cover != nil && cell.message?.isCovered == true && cell.debugCoverParts().cover != nil
            },
            "ending the hidden visit left a visible cell of the slid-out hidden message uncovered"
        )
        if menuOpen {
            let heldRows = (controller.rowsAfterMenu ?? []).filter { $0.id.message == targetID && $0.id.part == .message }
            try #require(!heldRows.isEmpty, "held row of the slid-out message is still in rowsAfterMenu while the menu is open")
            #expect(
                heldRows.allSatisfy { $0.cover != nil },
                "ending the hidden visit left a row held in rowsAfterMenu of the slid-out hidden message uncovered"
            )
        }

        gate.release()
        controller.measureBarrierForTests = nil
        try await settle(screen) { !$0.controller.measureInFlight }
    }

    /// The replacement measure brings both the send and a window slide: the screen follows the
    /// newest message, and does not snap back to the hidden one.
    @Test(.timeLimit(.minutes(1)))
    func aSendWhileAHiddenRevealMeasureIsInFlightFollowsTheSend() async throws {
        var messages = history(260)
        messages[100].isHidden = true
        messages[100].text = "Hidden note far up"
        let hiddenID = messages[100].id
        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) { !$0.controller.measureInFlight }

        let hiddenIndex = try #require(controller.indexByMessage[hiddenID])
        let hiddenFrame = try #require(controller.layout.frame(at: hiddenIndex))
        let distance = controller.layout.contentHeight - hiddenFrame.midY - screen.list.bounds.height / 2
        scroll(screen, toDistanceFromEnd: distance)
        screen.list.layoutIfNeeded()
        #expect(shows(screen, hiddenID), "the hidden message is on screen")
        #expect(!controller.followsNewest, "reading far above the end")

        // `hiddenAnchor` stays set on `hiddenID`.
        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer { controller.measureBarrierForTests = nil }
        controller.hiddenVisit.confirm()
        controller.showHidden(hiddenID)
        await gate.untilReached()
        try #require(controller.hiddenAnchor == hiddenID, "the reveal anchored on the hidden message")

        // The reveal's measure is voided (`inputsVersion`, bumped by `hiddenVisit.sent`), and the
        // replacement applies the slid window with the send.
        let sentID = try #require(send(screen, "Heading over now"))
        let sent = try #require(screen.model.messages(in: conversation).last { $0.id == sentID })
        screen.model.replaceHistory(Array(messages.dropFirst()) + [sent], in: conversation)
        gate.release()
        try await settle(screen) { screen in
            screen.controller.indexByMessage[sentID] != nil
                && screen.controller.indexByMessage[messages[0].id] == nil
                && !screen.controller.measureInFlight
        }
        #expect(controller.followsNewest, "a pending hidden anchor returned the screen to reading: \(describe(screen))")
        #expect(shows(screen, sentID), "the sent message is not visible above the composer: \(describe(screen))")
    }

    /// `ConversationViewController.inputsVersion`.
    enum MeasureInputChange: String, CaseIterable, CustomTestStringConvertible {
        case hideAgain
        /// As a message comes in: nothing is left hidden here, so the visit ends.
        case visitEndsAsItsMessageLeaves
        case hideHere
        case hideElsewhere
        case hideMediaOn
        /// The quoted message is not loaded: only the quote covers.
        case quoteHiddenElsewhere
        /// "Couldn't send" stays.
        case retryFailsAgain
        case editsClosed
        /// A held message's "Sends when ... accepts" names them by their new name only.
        case dmRenamed
        var testDescription: String { rawValue }
    }

    /// `measureBarrierForTests`.
    @MainActor private final class MeasureGate {
        private(set) var reached = false
        private var open = false
        private var waiting: CheckedContinuation<Void, Never>?
        private var arrivals: [CheckedContinuation<Void, Never>] = []
        func hold() async {
            guard !open else { return }
            reached = true
            for arrival in arrivals { arrival.resume() }
            arrivals = []
            await withCheckedContinuation { waiting = $0 }
        }
        /// The suite's time limit bounds the wait.
        func untilReached() async {
            guard !reached else { return }
            await withCheckedContinuation { arrivals.append($0) }
        }
        func release() {
            open = true
            waiting?.resume()
            waiting = nil
        }
    }

    /// From the change on, no set of rows shows what it covers, and the rows that follow are those
    /// of the history as it shows now. The measure is held at a barrier while the change lands, so
    /// the overlap is certain on every run.
    @Test(.timeLimit(.minutes(1)), arguments: MeasureInputChange.allCases)
    func aChangeToWhatMayShowVoidsEveryMeasureUnderWay(_ change: MeasureInputChange) async throws {
        var messages = history(260)
        // A group's held message names no one: this is Gabriela's DM, asked and not accepted yet.
        let chat = change == .dmRenamed ? MessagesFixtureModel.Conversation.gabriela : conversation
        // Hidden and shown in this visit, or plain on screen.
        var target = 250
        switch change {
        case .hideAgain:
            messages[target].isHidden = true
        case .visitEndsAsItsMessageLeaves:
            target = 0
            messages[target].isHidden = true
        case .hideHere, .hideElsewhere:
            break
        case .hideMediaOn:
            messages[target].text = ""
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pin-media-\(UUID()).jpg")
            messages[target].media = [ChatMedia(id: "pin-media/0", index: 0, kind: .photo, aspect: 1, file: file)]
        case .quoteHiddenElsewhere:
            messages[target].quote = ChatQuote(messageID: MessagesFixtureModel.id(49_999), author: "Sam Okafor", text: "Meet at the bridge at six")
        case .retryFailsAgain:
            // Message 101 is the user's own.
            target = 101
            messages[target].delivery = .failed
        case .editsClosed:
            messages[target].isEdited = true
            messages[target].editHistory = ["Running late"]
        case .dmRenamed:
            target = 101
            messages[target].delivery = .waitingForAccept
        }
        if [.hideAgain, .visitEndsAsItsMessageLeaves, .hideHere, .hideElsewhere].contains(change) {
            messages[target].text = "Running late, start without me"
        }
        let id = messages[target].id
        let screen = try await open(messages, in: chat, scenario: change == .dmRenamed ? .pending : .standard)
        let controller = screen.controller
        func row() -> ChatRowLayout? { controller.indexByMessage[id].map { controller.rows[$0] } }
        func exposed() -> Bool {
            switch change {
            case .hideAgain, .visitEndsAsItsMessageLeaves, .hideHere, .hideElsewhere, .hideMediaOn:
                guard let row = row() else { return false }
                return row.cover == nil
            case .quoteHiddenElsewhere:
                guard let row = row(), case .bubble(_, let bubble) = row.row, let quote = bubble.message.quote else { return false }
                return !HiddenMessages.isCoveredQuote(quote)
            case .retryFailsAgain:
                return !footers(screen, id).contains { $0.contains(MessagesWording.couldNotSend) }
            case .editsClosed:
                return !(row()?.edits.isEmpty ?? true)
            case .dmRenamed:
                // VoiceOver's words for a footer that shows no line.
                let old = MessagesWording.sendsWhenAccepted(by: "Gabriela")
                return controller.rows.contains { $0.id.message == id && [$0.footerText, $0.footerSpoken].contains { $0?.contains(old) == true } }
            }
        }
        // Before: what the change takes away shows.
        switch change {
        case .hideAgain:
            controller.hiddenVisit.confirm()
            controller.hiddenVisit.show([id], in: messages)
            controller.measure(controller.shownMessages(), width: controller.columnWidth)
        case .retryFailsAgain:
            controller.retry(messages[target])
            try await settle(screen) { self.delivery($0, id) == .sending }
        case .editsClosed:
            controller.toggleEditsForTests(id)
        default:
            break
        }
        let gate = MeasureGate()
        var window = Array(messages)
        try await settle(screen) { _ in change == .visitEndsAsItsMessageLeaves || exposed() }
        try await settle(screen) { !$0.controller.measureInFlight }
        switch change {
        case .visitEndsAsItsMessageLeaves:
            // The measure under way is the Show's own.
            controller.measureBarrierForTests = { await gate.hold() }
            controller.hiddenVisit.confirm()
            controller.hiddenVisit.show([id], in: messages)
            controller.measure(controller.shownMessages(), width: controller.columnWidth)
        default:
            controller.measureBarrierForTests = { await gate.hold() }
            window = Array(window.dropFirst()) + [incoming(50)]
            screen.model.replaceHistory(window, in: chat)
        }
        await gate.untilReached()
        // The change, while that measure is held.
        switch change {
        case .hideAgain:
            controller.endHiddenVisit("again")
        case .visitEndsAsItsMessageLeaves:
            window = Array(window.dropFirst()) + [incoming(50)]
            screen.model.replaceHistory(window, in: chat)
        case .hideHere:
            let message = try #require(controller.shownMessages().first { $0.id == id })
            controller.hide(message)
        case .hideElsewhere:
            screen.model.setHidden(true, message: id, in: chat)
        case .hideMediaOn:
            screen.model.setHidesMedia(true, for: chat)
        case .quoteHiddenElsewhere:
            let index = try #require(window.firstIndex { $0.id == id })
            window[index].quote?.isHidden = true
            screen.model.replaceHistory(window, in: chat)
        case .retryFailsAgain:
            let index = try #require(window.firstIndex { $0.id == id })
            window[index].delivery = .failed
            screen.model.replaceHistory(window, in: chat)
            controller.retrySettleWaitEnded(id)
        case .editsClosed:
            controller.toggleEditsForTests(id)
        case .dmRenamed:
            screen.model.rename(chat, to: "Gaby Hernández")
        }
        // The screen learns of a change made in the model on its next turn: until then the rows it
        // shows are those it had.
        var exposedAfter = false
        controller.onRowsShownForTests = { _ in if exposed() { exposedAfter = true } }
        gate.release()
        try await settle(screen) { $0.controller.rows.last?.id.message == MessagesFixtureModel.id(70_050) && !$0.controller.measureInFlight }
        #expect(!exposedAfter, "rows measured before the change showed what it took away (\(change.rawValue))")
        #expect(!exposed(), "the rows shown now show what the change took away (\(change.rawValue))")
        controller.onRowsShownForTests = nil
        controller.measureBarrierForTests = nil
    }

    /// The photo covers as it arrives (`revoke`), so the measure under way never showed it: its
    /// rows still show, or a busy chat's never would.
    @Test(.timeLimit(.minutes(1))) func aPhotoComingInCoveredLetsTheMeasureUnderWayShow() async throws {
        let screen = try await open(history(260))
        let controller = screen.controller
        // The barrier below must not take Hide Media's own measure for the arrival's. A history
        // with no media is not measured again (`HiddenPatch`): then there is none to wait for.
        var hideMediaShown = false
        controller.onRowsShownForTests = { _ in hideMediaShown = true }
        screen.model.setHidesMedia(true, for: conversation)
        try await settle(screen) { $0.controller.hiddenState.hidesMedia && (hideMediaShown || !$0.controller.measureInFlight) }
        controller.onRowsShownForTests = nil
        try await settle(screen) { !$0.controller.measureInFlight }
        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer { controller.measureBarrierForTests = nil }
        var window = screen.model.messages(in: conversation)
        let first = incoming(52)
        window = Array(window.dropFirst()) + [first]
        screen.model.replaceHistory(window, in: conversation)
        await gate.untilReached()
        var photo = incoming(53, text: "")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pin-media-\(UUID()).jpg")
        photo.media = [ChatMedia(id: "pin-arrival/0", index: 0, kind: .photo, aspect: 1, file: file)]
        window = Array(window.dropFirst()) + [photo]
        screen.model.replaceHistory(window, in: conversation)
        var shownFirst = false
        var shows: [String] = []
        controller.onRowsShownForTests = { controller in
            shows.append("\(controller.rows.count) first=\(controller.indexByMessage[first.id] != nil) photo=\(controller.indexByMessage[photo.id] != nil)")
            if controller.indexByMessage[first.id] != nil, controller.indexByMessage[photo.id] == nil { shownFirst = true }
        }
        defer { controller.onRowsShownForTests = nil }
        gate.release()
        try await settle(screen, until: lastRowIs(photo.id))
        #expect(shownFirst, "the measure under way was voided by a photo that came in covered: shown \(shows), not shown \(controller.measuresNotShownForTests)")
        let index = try #require(controller.indexByMessage[photo.id])
        #expect(controller.rows[index].cover != nil, "the photo that came in under Hide Media shows uncovered")
    }

    // MARK: What the screen watches

    private func footers(_ screen: Screen, _ id: UUID) -> [String] {
        screen.controller.rows.filter { $0.id.message == id }.compactMap(\.footerText)
    }

    private func delivery(_ screen: Screen, _ id: UUID) -> ChatDelivery? {
        guard let index = screen.controller.indexByMessage[id], case .bubble(_, let bubble) = screen.controller.rows[index].row else { return nil }
        return bubble.message.delivery
    }

    /// Cancelled, or deleted after it failed: no message that comes in later looks for it through
    /// the history.
    @Test(arguments: [60, 260])
    func aSendThatLeavesTheHistoryIsNoLongerWatched(count: Int) async throws {
        let screen = try await open(history(count))
        let id = try #require(send(screen, "Leaving in five"))
        try await settle(screen) { $0.controller.indexByMessage[id] != nil }
        #expect(screen.controller.sendsInFlight.contains(id), "a send under way is watched")
        screen.model.discard(id, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[id] == nil }
        #expect(!screen.controller.sendsInFlight.contains(id), "a send no longer in the history is still watched")
        screen.model.replaceHistory(screen.model.messages(in: conversation) + [incoming(43)], in: conversation)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_043)))
        #expect(screen.controller.sendsInFlight.isEmpty)
    }

    /// "Sending…" at once, "Couldn't send · Try Again" when it failed again, and its delivery once
    /// it went. The screen finds the message with each measure, never by a walk at every arrival.
    @Test func aRetryFarUpALongHistorySettlesAsMessagesComeIn() async throws {
        var messages = history(260)
        // Message 101 is the user's own.
        messages[101].delivery = .failed
        let failed = messages[101]
        let screen = try await open(messages)
        screen.controller.retry(failed)
        try await settle(screen) { self.footers($0, failed.id).contains { $0.hasPrefix(MessagesWording.sending) } }
        // The engine took it up.
        try await settle(screen) { self.delivery($0, failed.id) == .sending }
        var window = screen.model.messages(in: conversation)
        func answer(_ delivery: ChatDelivery, then number: Int) throws {
            let index = try #require(window.firstIndex { $0.id == failed.id })
            window[index].delivery = delivery
            window = Array(window.dropFirst()) + [incoming(number)]
            screen.model.replaceHistory(window, in: conversation)
        }
        // It failed again, with a message coming in.
        try answer(.failed, then: 44)
        try await settle(screen) { self.footers($0, failed.id).contains { $0.contains(MessagesWording.couldNotSend) } }
        // More come in: it stays failed again.
        try answer(.failed, then: 45)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_045)))
        #expect(footers(screen, failed.id).contains { $0.contains(MessagesWording.couldNotSend) }, "\(footers(screen, failed.id))")
        // Sent another way (the outbox): "Couldn't send" goes.
        try answer(.sent, then: 46)
        try await settle(screen) { $0.controller.rows.last?.id.message == MessagesFixtureModel.id(70_046) && self.delivery($0, failed.id) == .sent }
        try await settle(screen) { !self.footers($0, failed.id).contains { $0.contains(MessagesWording.couldNotSend) } }
    }

    /// A measure begun while it was still "Sending" never takes "Couldn't send" away. The wait's
    /// end is called in the rows' own moment, before the older measure's settle, so the order is
    /// the same on every run.
    @Test func aMeasureFromBeforeAFailedRetryKeepsCouldNotSend() async throws {
        var messages = history(260)
        messages[101].delivery = .failed
        let failed = messages[101]
        let screen = try await open(messages)
        screen.controller.retry(failed)
        try await settle(screen) { self.delivery($0, failed.id) == .sending }
        try await settle(screen) { self.footers($0, failed.id).contains { $0.hasPrefix(MessagesWording.sending) } }
        var window = screen.model.messages(in: conversation)
        // Its measure sees the send as "Sending".
        window = Array(window.dropFirst()) + [incoming(47)]
        let before = window
        var ended = false
        screen.controller.onRowsShownForTests = { controller in
            guard !ended, controller.rows.last?.id.message == MessagesFixtureModel.id(70_047) else { return }
            ended = true
            // Before that measure settles its Retries.
            var failedNow = before
            guard let index = failedNow.firstIndex(where: { $0.id == failed.id }) else { return }
            failedNow[index].delivery = .failed
            screen.model.replaceHistory(failedNow, in: conversation)
            controller.retrySettleWaitEnded(failed.id)
        }
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen) { _ in ended }
        screen.controller.onRowsShownForTests = nil
        try await settle(screen) { self.delivery($0, failed.id) == .failed }
        try await settle(screen) { !$0.controller.measureInFlight }
        #expect(
            footers(screen, failed.id).contains { $0.contains(MessagesWording.couldNotSend) },
            "an older measure took \"Couldn't send\" away: \(footers(screen, failed.id))"
        )
    }

    /// A message that comes in on the way, or after, never takes the view back to the end.
    @Test func theStatusBarsScrollToTheTopStaysThere() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        let delegate: any UIScrollViewDelegate = screen.controller
        #expect(delegate.scrollViewShouldScrollToTop?(list) ?? true, "the status bar's tap scrolls")
        // Part of the way: a package test has no display to run UIKit's animation.
        list.contentOffset.y = (screen.controller.layout.contentHeight - list.bounds.height) / 2
        screen.controller.scrollViewDidScroll(list)
        var window = screen.model.messages(in: conversation)
        window.append(incoming(48))
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_048)))
        #expect(screen.distanceFromEnd > 200, "a message on the way took the view back to the end: \(describe(screen))")
        list.contentOffset.y = -list.adjustedContentInset.top
        screen.controller.scrollViewDidScroll(list)
        delegate.scrollViewDidScrollToTop?(list)
        #expect(!screen.controller.followsNewest, "at the top, it still follows the newest message")
        window.append(incoming(49))
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_049)))
        #expect(!screen.controller.followsNewest && screen.distanceFromEnd > 200, "a message took the view back to the end: \(describe(screen))")
    }

    /// The rows held meanwhile show from a measure off the main thread, never from a plan for the
    /// whole history made on it.
    @Test func rowsHeldUnderAMenuShowWithoutAPlanMadeOnTheMainThread() async throws {
        let screen = try await open(history(260))
        let list = screen.list
        // UIKit calls this on the long press.
        var configuration: UIContextMenuConfiguration?
        search: for cell in list.visibleCells.compactMap({ $0 as? ChatMessageCell }) {
            guard let indexPath = list.indexPath(for: cell) else { continue }
            for x in stride(from: cell.frame.minX + 20, to: cell.frame.maxX - 20, by: 20) {
                let point = CGPoint(x: x, y: cell.frame.midY)
                if let found = screen.controller.collectionView(list, contextMenuConfigurationForItemsAt: [indexPath], point: point) {
                    configuration = found
                    break search
                }
            }
        }
        let menu = try #require(configuration, "no message could be pressed")
        let before = screen.controller.longPlansMadeHereForTests
        var window = screen.model.messages(in: conversation)
        window.append(incoming(50))
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen) { $0.controller.rowsAfterMenu != nil }
        screen.controller.collectionView(list, willEndContextMenuInteraction: menu, animator: nil)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_050)))
        #expect(
            screen.controller.longPlansMadeHereForTests == before,
            "a plan for the whole history was made on the main thread: \(screen.controller.longPlansMadeHereForTests - before)"
        )
    }

    /// The face glides to the newest message while a new one arrives: no walk of the whole history
    /// on the main thread, and the arrival's row shows once the move ends.
    @Test(.timeLimit(.minutes(1)))
    func anArrivalDuringAReadReceiptMoveBuildsNoWholeHistoryPlanOnTheMainThread() async throws {
        try #require(UIView.areAnimationsEnabled && !UIAccessibility.isReduceMotionEnabled, "the read-receipt spring runs")
        var messages = history(3000)
        // Message 2998 is Ivy's and 2999 is the user's: Sam's face stands on 2998, then moves to
        // 2999.
        messages[2998].seenBy = [sam]
        let lastID = messages[2999].id
        let screen = try await open(messages)
        try await settle(screen) { !$0.controller.measureInFlight }
        // So the read-receipt spring still runs while the 3,000-message arrival measures off the
        // main thread.
        screen.window.layer.speed = 0.05
        defer { screen.window.layer.speed = 1 }
        messages[2998].seenBy = []
        messages[2999].seenBy = [sam]
        screen.model.replaceHistory(messages, in: conversation)
        try await settle(screen) { screen in
            guard let index = screen.controller.indexByMessage[lastID],
                  case .bubble(_, let bubble) = screen.controller.rows[index].row else { return false }
            return bubble.message.seenBy.contains { $0.id == sam.id } && !screen.controller.measureInFlight
        }
        try #require(screen.controller.activeSeenGlide?.isEmpty == false, "the read-receipt move is still running")
        let before = screen.controller.longPlansMadeHereForTests
        let theirs = incoming(90)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        try await settle(screen) { screen in
            !screen.controller.measureInFlight
                && (screen.controller.rows.last?.id.message == theirs.id || screen.controller.rowsAfterMenu != nil)
        }
        screen.window.layer.speed = 1
        try await settle(screen) { screen in
            screen.controller.coverMovesRunning == 0
                && screen.controller.activeSeenGlide?.isEmpty != false
                && screen.controller.rows.last?.id.message == theirs.id
                && !screen.controller.measureInFlight
        }
        #expect(
            screen.controller.longPlansMadeHereForTests == before,
            "an arrival during a read-receipt move built a whole-history plan on the main thread: \(screen.controller.longPlansMadeHereForTests - before)"
        )
        #expect(shows(screen, theirs.id), "the arrival did not show once the read-receipt move ended: \(describe(screen))")
    }

    /// A message that comes in costs the rows in view, not every photo on its way.
    @Test func onlyMessagesOnScreenThatMoveAreWatched() async throws {
        var messages = history(260)
        func loading(_ index: Int) {
            messages[index].media = [ChatMedia(id: "\(messages[index].id)", index: 0, kind: .photo, aspect: 1.5, state: .loading)]
        }
        for index in stride(from: 0, to: 200, by: 10) { loading(index) }
        loading(259)
        let onScreen = messages[259].id
        let screen = try await open(messages)
        try await settle(screen) { $0.controller.transferWatch.ids == [onScreen] }
        var window = screen.model.messages(in: conversation)
        window.append(incoming(51))
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_051)))
        #expect(screen.controller.transferWatch.ids.isSubset(of: [onScreen]), "watched off screen: \(screen.controller.transferWatch.ids.count)")
    }

    /// The message places the view at the newest, and the cut-short glide must still let the pages
    /// go.
    @Test func aJumpCutShortByAnArrivalLetsTheEarlierPagesGo() async throws {
        let (screen, oldest) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        let last = screen.controller.rows.last?.id
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        #expect(screen.controller.followsNewest, "Jump to Latest follows")
        // The scenario's next arrival (one every 1.5 s): a package test has no display, so UIKit's
        // animation never ends by itself.
        try await settle(screen) { $0.controller.rows.last?.id != last && $0.controller.indexByMessage[oldest] == nil }
        #expect(screen.model.messages(in: conversation).count <= MessagesFixtureModel.windowPage + 2, "one page again")
        #expect(abs(screen.distanceFromEnd) < 0.5, "on the newest message: \(describe(screen))")
    }

    /// Before the glide ends.
    @Test func aJumpCutShortByTheKeyboardLetsTheEarlierPagesGo() async throws {
        let (screen, oldest) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        #expect(screen.controller.scrollAnimates, "the glide is under way")
        setKeyboard(screen, up: false)
        try await settle(screen) { $0.controller.indexByMessage[oldest] == nil }
        #expect(screen.model.messages(in: conversation).count <= MessagesFixtureModel.windowPage + 2, "one page again")
        #expect(abs(screen.distanceFromEnd) < 0.5, "on the newest message: \(describe(screen))")
    }

    /// Only later changes wait for the release, also when the time line at the top moves to the new
    /// first message.
    @Test func anEarlierPageShowsUnderTheFinger() async throws {
        let conversation = MessagesFixtureModel.Conversation.longGroup
        let model = MessagesFixtureModel(.scroll, sendDelay: .seconds(600))
        let controller = ConversationViewController(conversation: conversation, model: model, host: PinHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - Self.keyboard))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        defer { model.setVisible(false, conversation: conversation) }
        let page = MessagesFixtureModel.windowPage
        try await settle(screen) { $0.model.messages(in: conversation).count >= page && $0.controller.rowCount >= page }
        let first = MessagesFixtureModel.id(200_000 + 3000 - page * 2)
        screen.controller.scrollViewWillBeginDragging(screen.list)
        screen.list.contentOffset.y = 0
        screen.controller.scrollViewDidScroll(screen.list)
        try await settle(screen) { $0.controller.indexByMessage[first] != nil }
        #expect(screen.controller.indexByMessage[first] != nil, "the earlier page shows under the finger")
        screen.controller.scrollViewDidEndDragging(screen.list, willDecelerate: false)
    }

    /// The throw is over, and what comes in next shows.
    @Test func aJumpDuringAThrowEndsTheThrow() async throws {
        let messages = history(60)
        let screen = try await open(messages)
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - 500)
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: true)
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        if screen.controller.scrollAnimates {
            let end = max(0, screen.controller.layout.contentHeight - list.bounds.height)
            list.setContentOffset(CGPoint(x: 0, y: end), animated: false)
            screen.controller.scrollViewDidEndScrollingAnimation(list)
        }
        let theirs = incoming(20)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(screen.controller.followsNewest && !screen.controller.scrollAnimates, "\(describe(screen))")
        #expect(shows(screen, theirs.id), "\(describe(screen))")
    }

    /// An earlier page comes in above: the jump goes on to where that message is now.
    @Test func aQuoteJumpGoesOnToItsMessageWhenRowsComeAbove() async throws {
        let messages = history(60, startingAt: 40)
        let screen = try await open(messages)
        let target = messages[10].id
        screen.controller.jumpForTests(to: target)
        #expect(screen.controller.scrollAnimates, "the jump is under way")
        screen.model.replaceHistory(history(40) + messages, in: conversation)
        try await settle(screen) { $0.controller.rowCount >= 100 }
        let index = try #require(screen.controller.indexByMessage[target])
        let frame = try #require(screen.controller.layout.frame(at: index))
        let limit = max(0, screen.controller.layout.contentHeight - screen.list.bounds.height)
        let centered = min(limit, max(0, (frame.midY - screen.list.bounds.height / 2).rounded()))
        #expect(abs((screen.controller.lastScrollTarget ?? -1) - centered) < 0.5, "the jump ends on its message: \(describe(screen))")
    }

    /// The grid is taller than the view, which stays at its top when someone writes.
    @Test func aGridOpenedAtTheEndStaysWhenAMessageComes() async throws {
        var messages = history(60)
        var pile = ChatMessage(id: MessagesFixtureModel.id(71_300), sender: sam, isOwn: false, text: "", date: Date())
        pile.media = (0..<10).map { ChatMedia(id: "pile/\($0)", index: $0, kind: .photo, aspect: 1) }
        messages.append(pile)
        let screen = try await open(messages)
        let pileHeight = try #require(screen.controller.rows.last?.height)
        // Measured off the main thread, then the reveal glides to its top.
        screen.controller.openStackForTests(pile.id)
        try await settle(screen) { $0.controller.lastScrollTarget != nil && !$0.controller.measureInFlight }
        let opened = "glide \(screen.controller.scrollAnimates) target \(screen.controller.lastScrollTarget ?? .nan) follows \(screen.controller.followsNewest) \(describe(screen))"
        let target = try #require(screen.controller.lastScrollTarget)
        landGlide(screen)
        #expect(abs(screen.list.contentOffset.y - target) < 0.5, "the glide landed on the grid's top: \(describe(screen)); opened: \(opened)")
        let gridHeight = try #require(screen.controller.rows.last?.height)
        #expect(gridHeight > screen.list.bounds.height + 60 && gridHeight > pileHeight, "a grid taller than the view: \(gridHeight) pt, view \(screen.list.bounds.height)")
        let index = try #require(screen.controller.indexByMessage[pile.id])
        let top = try #require(screen.controller.layout.frame(at: index)).minY - screen.list.contentOffset.y
        #expect(!screen.controller.followsNewest, "the grid is what the person looks at: \(describe(screen)); opened: \(opened)")
        let theirs = incoming(21)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        let after = try #require(screen.controller.indexByMessage[pile.id].flatMap { screen.controller.layout.frame(at: $0) }).minY - screen.list.contentOffset.y
        #expect(abs(after - top) < 0.5, "the grid moved \(after - top) pt")
    }

    /// The finger takes the history before the grid's rows show.
    @Test func aGridRevealWaitingGivesWayToTheFinger() async throws {
        var messages = history(260)
        var pile = ChatMessage(id: MessagesFixtureModel.id(71_400), sender: sam, isOwn: false, text: "", date: Date())
        pile.media = (0..<10).map { ChatMedia(id: "pile/\($0)", index: $0, kind: .photo, aspect: 1) }
        messages.insert(pile, at: 240)
        let screen = try await open(messages)
        let pileIndex = try #require(screen.controller.indexByMessage[pile.id])
        let pileHeight = screen.controller.rows[pileIndex].height
        // The pile's top is under the header: a reveal would move the history to it.
        let pileTop = try #require(screen.controller.layout.frame(at: pileIndex)).minY
        let list = screen.list
        list.contentOffset.y = pileTop + 40
        screen.controller.openStackForTests(pile.id)
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y += 80
        screen.controller.scrollViewDidScroll(list)
        let eye = try rowUnderTheEye(screen)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[pile.id].map { screen.controller.rows[$0].height > pileHeight } ?? false
        }
        let shift = try moved(screen, eye)
        #expect(abs(shift) < 0.5, "the grid's reveal moved the history under the finger by \(shift) pt: \(describe(screen))")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    /// The send is the newer wish.
    @Test func aSendAfterAGridOpensKeepsTheSendInView() async throws {
        var messages = history(260)
        var pile = ChatMessage(id: MessagesFixtureModel.id(71_500), sender: sam, isOwn: false, text: "", date: Date())
        pile.media = (0..<10).map { ChatMedia(id: "pile/\($0)", index: $0, kind: .photo, aspect: 1) }
        messages.insert(pile, at: 258)
        let screen = try await open(messages)
        let pileIndex = try #require(screen.controller.indexByMessage[pile.id])
        let pileHeight = screen.controller.rows[pileIndex].height
        screen.controller.openStackForTests(pile.id)
        let id = try #require(send(screen, "Which one is the lake?"))
        try await settle(screen) { screen in
            screen.controller.indexByMessage[id] != nil
                && (screen.controller.indexByMessage[pile.id].map { screen.controller.rows[$0].height > pileHeight } ?? false)
        }
        #expect(shows(screen, id), "the grid's reveal took the view from the send: \(describe(screen))")
        #expect(screen.controller.followsNewest)
    }

    /// The view stays where the person stopped it, reading.
    @Test func aJumpToLatestCaughtByTheFingerStaysWhereItStopped() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 1200)
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        #expect(screen.controller.scrollAnimates, "the glide is under way")
        // A package test has no display: the glide stands where it began, far from the end.
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y -= 20
        screen.controller.scrollViewDidScroll(list)
        let resting = list.contentOffset.y
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(!screen.controller.followsNewest && !screen.controller.scrollAnimates, "\(describe(screen))")
        #expect(abs(list.contentOffset.y - resting) < 0.5)
    }

    /// Held a little above the end: there a real drag keeps the offset until the release, but a
    /// package test's drag is not UIKit's, which pulls the offset back itself.
    @Test func theTypingBubbleLeavingUnderTheFingerMovesNothing() async throws {
        let screen = try await open(history(60))
        screen.controller.animationsOffForTests = true
        screen.model.setTypingForTests([sam], in: conversation)
        try await settle(screen) { $0.controller.layout.footer > 0 && abs($0.distanceFromEnd) < 0.5 }
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y -= 100
        screen.controller.scrollViewDidScroll(list)
        let eye = try rowUnderTheEye(screen)
        let resting = list.contentOffset.y
        screen.model.setTypingForTests([], in: conversation)
        try await settle(screen) { $0.controller.layout.footer == 0 }
        let shift = try moved(screen, eye)
        #expect(abs(shift) < 0.5 && abs(list.contentOffset.y - resting) < 0.5, "the rows moved \(shift) pt under the finger: \(describe(screen))")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    /// At the bottom limit: UIKit's animated clamp for the shorter content is cancelled.
    @Test func theTypingBubbleLeavingUnderAStillFingerAtTheEndMovesNothing() async throws {
        let screen = try await open(history(60))
        screen.controller.animationsOffForTests = true
        screen.model.setTypingForTests([sam], in: conversation)
        try await settle(screen) { $0.controller.layout.footer > 0 && abs($0.distanceFromEnd) < 0.5 }
        let list = screen.list
        let bottomLimit = max(0, screen.controller.layout.contentHeight - list.bounds.height)
        try #require(abs(list.contentOffset.y - bottomLimit) < 0.5, "not at the bottom limit: \(describe(screen))")
        screen.controller.fingerDown()
        let eye = try rowUnderTheEye(screen)
        let resting = list.contentOffset.y
        screen.model.setTypingForTests([], in: conversation)
        try await settle(screen) { $0.controller.layout.footer == 0 }
        let afterHide = list.contentOffset.y
        #expect(abs(afterHide - resting) <= 0.5, "the offset moved at the hide: \(describe(screen))")
        let pumpDeadline = ContinuousClock.now + .milliseconds(600)
        try await settle(screen) { _ in ContinuousClock.now >= pumpDeadline }
        let shift = try moved(screen, eye)
        #expect(
            abs(list.contentOffset.y - afterHide) <= 0.5,
            "the offset drifted by \(list.contentOffset.y - afterHide) pt under the still finger: \(describe(screen))"
        )
        #expect(abs(shift) < 0.5, "the row at the eye moved \(shift) pt under the still finger: \(describe(screen))")
        screen.controller.fingerUp()
        landGlide(screen)
    }

    /// A rubber band: the offset is not clamped to the top.
    @Test func anArrivalDuringARubberBandMovesNothing() async throws {
        let messages = history(60)
        let screen = try await open(messages)
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = -40
        screen.controller.scrollViewDidScroll(list)
        let theirs = incoming(30)
        screen.model.replaceHistory(messages + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(abs(list.contentOffset.y + 40) < 0.5, "\(describe(screen))")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    /// The grid is the newer wish, and a later change does not start the jump again.
    @Test func aGridOpenedDuringAQuoteJumpEndsTheJump() async throws {
        var messages = history(60)
        var pile = ChatMessage(id: MessagesFixtureModel.id(71_600), sender: sam, isOwn: false, text: "", date: Date())
        pile.media = (0..<4).map { ChatMedia(id: "pile/\($0)", index: $0, kind: .photo, aspect: 1.5) }
        messages.append(pile)
        let screen = try await open(messages)
        screen.controller.jumpForTests(to: messages[5].id)
        #expect(screen.controller.scrollAnimates, "the jump is under way")
        let target = screen.controller.lastScrollTarget
        screen.controller.openStackForTests(pile.id)
        #expect(!screen.controller.scrollAnimates, "the jump is over")
        let theirs = incoming(31)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(!screen.controller.scrollAnimates && screen.controller.lastScrollTarget == target, "the old jump started again: \(describe(screen))")
    }

    /// The burst is taller than the view: the send shows, at the top.
    @Test func aSendWithATallBurstInOneChangeShowsTheSend() async throws {
        let messages = history(60)
        let screen = try await open(messages)
        scroll(screen, toDistanceFromEnd: 300)
        let id = try #require(send(screen, "Wait for me at the bridge"))
        let sent = try #require(screen.model.messages(in: conversation).first { $0.id == id })
        let burst = (40..<50).map { incoming($0, text: "Look at this view, the whole valley is clear today and you can see the lake from the top.") }
        screen.model.replaceHistory(Array(messages.dropFirst(11)) + [sent] + burst, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[id] != nil && $0.controller.rows.last?.id.message == burst.last?.id }
        #expect(shows(screen, id), "the burst pushed the send away: \(describe(screen))")
        #expect(screen.controller.followsNewest)
    }

    /// The typing bubble's room counts as history under the composer: near the end the history
    /// rides the composer as far under it as it is with the bubble; further, what is under the
    /// finger stays put.
    @Test func aKeyboardDragAfterTheTypingBubbleCameKeepsThePlace() async throws {
        let screen = try await open(history(60))
        screen.controller.animationsOffForTests = true
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidScroll(list)
        screen.model.setTypingForTests([sam], in: conversation)
        try await settle(screen) { $0.controller.layout.footer > 0 }
        let before = screen.distanceFromEnd
        #expect(before > 0.5, "the bubble's room is below: \(describe(screen))")
        let near = before < CGFloat(FixedChoices.messagesFollowDistance)
        let eye = try rowUnderTheEye(screen)
        screen.window.frame.size.height = Self.phoneHeight - Self.keyboard + 60
        screen.controller.view.frame = screen.window.bounds
        screen.controller.view.layoutIfNeeded()
        if near {
            #expect(abs(screen.distanceFromEnd - before) < 0.5, "the history did not ride the composer: \(describe(screen))")
        } else {
            let shift = try moved(screen, eye)
            #expect(abs(shift) < 0.5, "the rows moved \(shift) pt under the finger: \(describe(screen))")
        }
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    /// Still after a scroll comes to rest at the newest.
    @Test func theDeepScrollScenarioHoldsTheWholeHistory() async throws {
        let conversation = MessagesFixtureModel.Conversation.longGroup
        let model = MessagesFixtureModel(.scrollDeep, sendDelay: .seconds(600))
        #expect(model.messages(in: conversation).count == 3000)
        #expect(!model.hasEarlier(in: conversation))
        let controller = ConversationViewController(conversation: conversation, model: model, host: PinHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - Self.keyboard))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        defer { model.setVisible(false, conversation: conversation) }
        // Half a page in: each message that comes in (one every 1.5 s) slides the window by one, so
        // the very first leaves whatever the screen does.
        let oldest = MessagesFixtureModel.id(200_000 + MessagesFixtureModel.windowPage / 2)
        try await settle(screen) { $0.controller.indexByMessage[oldest] != nil }
        scroll(screen, toDistanceFromEnd: 0)
        try await settle(screen) { _ in true }
        #expect(screen.controller.indexByMessage[oldest] != nil, "the open or a rest at the newest let the pages go")
        #expect(screen.model.messages(in: conversation).count >= 3000)
    }

    /// By reactions or "Edited".
    @Test func theNewestGrowingInPlaceStaysWhole() async throws {
        let screen = try await open(history(60))
        var messages = screen.model.messages(in: conversation)
        let popped = messages.popLast()
        var last = try #require(popped)
        last.reactions = [ChatReaction(emoji: "👍", count: 3, isMine: true), ChatReaction(emoji: "😂", count: 1, isMine: false)]
        last.isEdited = true
        last.text += " Also: bring water, it's going to be hot on the second half."
        screen.model.replaceHistory(messages + [last], in: conversation)
        try await settle(screen) { $0.controller.rows.last.map { row in
            if case .bubble(_, let bubble) = row.row { bubble.message.isEdited } else { false }
        } ?? false }
        #expect(shows(screen, last.id), "\(describe(screen))")
    }

    /// The actual thread of the detached measure is read (`lastMeasureRanOnMainForTests`), not only
    /// dispatch counters.
    @Test(arguments: [FixedChoices.messagesMeasureOnMainLimit + 1, 60, FixedChoices.messagesMeasureWindow])
    func anArrivalInAChatJustOverTheOnMainLimitMeasuresOffTheMainThread(count: Int) async throws {
        let messages = history(count)
        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) {
            !$0.controller.measureInFlight && $0.controller.indexByMessage[messages[0].id] != nil
        }
        try #require(controller.lastMeasureRanOnMainForTests == true, "open did not run on the main thread before the arrival")
        let top = screen.list.contentOffset.y
        let firstIndex = try #require(controller.rows.indices.first {
            controller.rows[$0].id.part == .message && (controller.layout.frame(at: $0)?.maxY ?? 0) > top
        })
        let firstVisible = (
            id: controller.rows[firstIndex].id,
            onScreen: try #require(controller.layout.frame(at: firstIndex)).minY - top
        )
        let offsetBefore = screen.list.contentOffset.y
        let onBefore = controller.onMainMeasuresForTests
        let offBefore = controller.offMainMeasuresForTests

        let sender = messages.last?.sender == sam ? ivy : sam
        let theirs = ChatMessage(
            id: MessagesFixtureModel.id(70_095), sender: sender, isOwn: false, text: "Coffee after?",
            date: try #require(messages.last?.date).addingTimeInterval(90)
        )
        let slides = count >= MessagesFixtureModel.windowPage
        let next = slides ? Array(messages.dropFirst()) + [theirs] : messages + [theirs]
        screen.model.replaceHistory(next, in: conversation)
        try await settle(screen) {
            $0.controller.rows.last?.id.message == theirs.id && !$0.controller.measureInFlight
        }
        #expect(controller.offMainMeasuresForTests == offBefore + 1, "arrival past the on-main limit did not measure off the main thread")
        #expect(controller.onMainMeasuresForTests == onBefore, "arrival past the on-main limit measured on the main thread")
        #expect(controller.lastMeasureRanOnMainForTests == false, "arrival past the on-main limit did not actually execute off the main thread")
        #expect(controller.lastContinuation > .zero, "off-main measure continuation did not run")
        #expect(shows(screen, theirs.id), "the arrival did not show: \(describe(screen))")
        #expect(controller.followsNewest, "the place did not stay .newest")
        let expectedOffset = max(0, controller.layout.contentHeight - screen.list.bounds.height)
        #expect(abs(screen.list.contentOffset.y - expectedOffset) < 0.5, "not at the newest message: \(describe(screen))")
        let theirsIndex = try #require(controller.indexByMessage[theirs.id])
        let theirsHeight = try #require(controller.layout.frame(at: theirsIndex)?.height)
        let expectedShift: CGFloat = slides ? -theirsHeight : -(screen.list.contentOffset.y - offsetBefore)
        let shift = try moved(screen, firstVisible)
        #expect(abs(shift - expectedShift) < 0.5, "the first visible message row jumped by \(shift - expectedShift) pt: \(describe(screen))")
    }

    /// Up to `FixedChoices.messagesMeasureWindow`, so the first frame is never blank; longer
    /// histories measure the rest off it.
    @Test func theFirstRowsOnOpenMeasureOnTheMainThread() throws {
        for count in [60, FixedChoices.messagesMeasureWindow + 60] {
            let messages = history(count)
            let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
            model.replaceHistory(messages, in: conversation)
            let controller = ConversationViewController(conversation: conversation, model: model, host: PinHost())
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.phoneHeight - Self.keyboard))
            window.rootViewController = controller
            window.isHidden = false
            controller.view.frame = window.bounds
            controller.view.layoutIfNeeded()
            defer { withExtendedLifetime(window) {} }

            #expect(controller.onMainMeasuresForTests == 1, "n=\(count): opening did not measure the first rows on the main thread")
            #expect(controller.lastMeasureRanOnMainForTests == true, "n=\(count): opening did not actually run the first rows measure on the main thread")
            #expect(!controller.rows.isEmpty, "n=\(count): the first frame opened blank")
            let newest = try #require(messages.last?.id)
            #expect(controller.indexByMessage[newest] != nil, "n=\(count): the newest message did not show on the first frame")
            if count <= FixedChoices.messagesMeasureWindow {
                #expect(controller.offMainMeasuresForTests == 0, "n=\(count): opening within messagesMeasureWindow queued an off-main measure")
                #expect(controller.indexByMessage[messages[0].id] != nil, "n=\(count): every message within messagesMeasureWindow should show on open")
            } else {
                #expect(controller.offMainMeasuresForTests == 1, "n=\(count): opening past messagesMeasureWindow did not queue the whole history off the main thread")
                #expect(controller.indexByMessage.count == FixedChoices.messagesMeasureWindow, "n=\(count): the first rows did not measure messagesMeasureWindow messages")
            }
        }
    }

    @Test func aSendInASixtyMessageChatWhileReadingAboveShowsAndFollows() async throws {
        let screen = try await open(history(60))
        let controller = screen.controller
        scroll(screen, toDistanceFromEnd: 200)
        #expect(!controller.followsNewest, "reading above the end")
        let onBefore = controller.onMainMeasuresForTests
        let offBefore = controller.offMainMeasuresForTests

        let id = try #require(send(screen, "See you at the bridge"))
        try await settle(screen) {
            $0.controller.rows.last?.id.message == id && !$0.controller.measureInFlight
        }
        #expect(controller.offMainMeasuresForTests >= offBefore + 1, "send in a 60-message chat did not measure off the main thread")
        #expect(controller.onMainMeasuresForTests == onBefore, "send in a 60-message chat measured on the main thread")
        #expect(shows(screen, id), "the sent message did not show above the composer: \(describe(screen))")
        #expect(controller.followsNewest, "the view did not follow the newest message after send")
        #expect(abs(screen.distanceFromEnd) < 0.5, "not at the newest message: \(describe(screen))")
        #expect(!controller.sendSignpostOpen, "messages.send is still open")
    }

    /// The sent row must be in `indexByMessage`, be this message's, and lie in the visible viewport
    /// above the composer.
    @Test(.timeLimit(.minutes(1)), arguments: [60, 3000])
    func aSentMessageShowsBeforeTheWindowsMeasureEnds(count: Int) async throws {
        let messages = history(count)
        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) {
            !$0.controller.measureInFlight && $0.controller.indexByMessage[messages[0].id] != nil
        }
        try #require(controller.followsNewest, "n=\(count): did not open following the newest message: \(describe(screen))")
        let earlierRowIDs = controller.rows.map(\.id)

        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer {
            gate.release()
            controller.measureBarrierForTests = nil
        }

        let sentID = try #require(send(screen, "On my way now"))
        for _ in 0..<5 {
            await Task.yield()
            controller.view.layoutIfNeeded()
        }

        let sentBubbleRowsBeforeGate = controller.rows.filter { $0.row.messageID == sentID }
        #expect(
            sentBubbleRowsBeforeGate.count == 1,
            "n=\(count): sent message did not show a bubble row before the off-main window measure ended (found \(sentBubbleRowsBeforeGate.count), measureInFlight=\(controller.measureInFlight))"
        )
        let sentIndexBeforeGate = try #require(
            controller.indexByMessage[sentID],
            "n=\(count): indexByMessage[\(sentID)] missing before the off-main window measure ended (measureInFlight=\(controller.measureInFlight))"
        )
        try #require(
            controller.rows.indices.contains(sentIndexBeforeGate),
            "n=\(count): indexByMessage[\(sentID)] (\(sentIndexBeforeGate)) out of range of rows (\(controller.rows.count))"
        )
        #expect(
            controller.rows[sentIndexBeforeGate].row.messageID == sentID,
            "n=\(count): row at indexByMessage[\(sentID)] (\(sentIndexBeforeGate)) had messageID \(String(describing: controller.rows[sentIndexBeforeGate].row.messageID))"
        )
        let sentFrameBeforeGate = try #require(
            controller.layout.frame(at: sentIndexBeforeGate),
            "n=\(count): missing layout frame for sent row \(sentIndexBeforeGate) before the off-main window measure ended"
        )
        let visibleBoundsBeforeGate = screen.list.bounds
        #expect(
            visibleBoundsBeforeGate.height > 0
                && sentFrameBeforeGate.height > 0
                && sentFrameBeforeGate.minY >= visibleBoundsBeforeGate.minY - 0.5
                && sentFrameBeforeGate.maxY <= visibleBoundsBeforeGate.maxY + 0.5,
            "n=\(count): sent row frame \(sentFrameBeforeGate) fell outside visible bounds \(visibleBoundsBeforeGate) before the off-main measure ended: \(describe(screen))"
        )
        #expect(
            shows(screen, sentID),
            "n=\(count): sent message did not show above the composer before the off-main measure ended: \(describe(screen))"
        )
        let rowInView = screen.list.convert(sentFrameBeforeGate, to: controller.view)
        #expect(
            rowInView.minY >= screen.list.frame.minY - 0.5 && rowInView.maxY <= controller.composer.frame.minY + 0.5,
            "n=\(count): sent bubble frame \(rowInView) did not lie between list top \(screen.list.frame.minY) and composer top \(controller.composer.frame.minY): \(describe(screen))"
        )

        gate.release()
        controller.measureBarrierForTests = nil
        try await settle(screen) {
            !$0.controller.measureInFlight
                && !$0.controller.measureQueuedForTests
                && $0.controller.rows.last?.row.messageID == sentID
        }

        let sentMessageRows = controller.rows.filter { $0.id.message == sentID && $0.id.part == .message }
        #expect(
            sentMessageRows.count == 1,
            "n=\(count): expected 1 message row for the sent message after the window measure settled, found \(sentMessageRows.count)"
        )
        let sentBubbleRows = controller.rows.filter { $0.row.messageID == sentID }
        #expect(
            sentBubbleRows.count == 1,
            "n=\(count): expected 1 bubble row for the sent message after the window measure settled, found \(sentBubbleRows.count)"
        )
        #expect(
            Set(controller.rows.map(\.id)).count == controller.rows.count,
            "n=\(count): duplicate row ids after the window measure settled"
        )
        let lastBubbleID = controller.rows.last { $0.row.isBubble }?.row.messageID
        #expect(
            lastBubbleID == sentID,
            "n=\(count): sent message is not the last bubble after the window measure settled"
        )
        #expect(
            controller.followsNewest,
            "n=\(count): view stopped following the newest message after the window measure settled: \(describe(screen))"
        )
        #expect(
            shows(screen, sentID),
            "n=\(count): sent message is not above the composer after the window measure settled: \(describe(screen))"
        )
        #expect(
            abs(screen.distanceFromEnd) < 0.5,
            "n=\(count): view is not at the newest message after the window measure settled: \(describe(screen))"
        )
        let actualEarlierIDs = Array(controller.rows.prefix(earlierRowIDs.count).map(\.id))
        #expect(
            actualEarlierIDs == earlierRowIDs,
            "n=\(count): earlier rows changed or reordered after the window measure settled"
        )
        #expect(
            controller.rows.dropFirst(earlierRowIDs.count).allSatisfy { $0.id.message == sentID },
            "n=\(count): unexpected trailing rows after the window measure settled"
        )
    }

    /// The fast rows have the same ids, kinds and heights as the window's measure, or the bubble
    /// before would flicker as it lands. For a send that continues the last run, and one that
    /// starts a new time group (`FixedChoices.messagesTimeBreakSeconds`).
    @Test(.timeLimit(.minutes(1)))
    func theSentMessagesFastRowsMatchTheWindowsMeasure() async throws {
        struct BubbleSnapshot {
            let startsRun: Bool
            let endsRun: Bool
            let showsName: Bool
            let showsAvatar: Bool
            let status: ChatTimeline.Status?
        }
        struct TailRow {
            let id: ChatTimeline.RowID
            let kind: String
            let height: CGFloat
            let bubble: BubbleSnapshot?
            let footerText: String?
        }
        func kind(of row: ChatTimeline.Row) -> String {
            switch row {
            case .separator: "separator"
            case .notice: "notice"
            case .bubble: "bubble"
            case .keyChange: "keyChange"
            }
        }
        func tailSnapshot(in controller: ConversationViewController, from start: Int) throws -> [TailRow] {
            try (start..<controller.rows.count).map { index in
                let row = controller.rows[index]
                let frame = try #require(controller.layout.frame(at: index))
                #expect(abs(frame.height - row.height) < 0.01, "layout frame height \(frame.height) disagreed with row height \(row.height) at \(index)")
                let bubble: BubbleSnapshot? = switch row.row {
                case .bubble(_, let item):
                    BubbleSnapshot(
                        startsRun: item.startsRun,
                        endsRun: item.endsRun,
                        showsName: item.showsName,
                        showsAvatar: item.showsAvatar,
                        status: item.status
                    )
                case .separator, .notice, .keyChange:
                    nil
                }
                return TailRow(
                    id: row.id,
                    kind: kind(of: row.row),
                    height: row.height,
                    bubble: bubble,
                    footerText: row.footerText
                )
            }
        }

        for startsNewGroup in [false, true] {
            let label = startsNewGroup ? "newGroup" : "sameRun"
            var messages = history(60)
            // The user's own, with a `.delivered` footer that the send must clear the same way in
            // both paths.
            messages[59].delivery = .delivered
            if startsNewGroup {
                // Older than `FixedChoices.messagesTimeBreakSeconds` before the send, so
                // `ChatTimeline` inserts a time line.
                let base = min(Date(), MessagesFixtureModel.referenceNow)
                let lastDate = base.addingTimeInterval(-(FixedChoices.messagesTimeBreakSeconds + 600))
                for index in messages.indices {
                    messages[index].date = lastDate.addingTimeInterval(-90 * Double(messages.count - 1 - index))
                }
            } else {
                // Past `Date()` and the fixture clock, and away from midnight, so the send lands 1
                // s after `messages[59]` on the same day (`max(Date(), newest + 1)`).
                var anchor = max(Date(), MessagesFixtureModel.referenceNow).addingTimeInterval(300)
                if !Calendar.current.isDate(anchor, inSameDayAs: anchor.addingTimeInterval(60)) {
                    anchor = anchor.addingTimeInterval(120)
                }
                for index in messages.indices {
                    messages[index].date = anchor.addingTimeInterval(-30 * Double(messages.count - 1 - index))
                }
            }
            let lastBeforeID = messages[59].id

            let screen = try await open(messages)
            let controller = screen.controller
            try await settle(screen) {
                !$0.controller.measureInFlight && $0.controller.indexByMessage[messages[0].id] != nil
            }
            let tailMeasuresBefore = controller.sendTailMeasuresForTests

            let gate = MeasureGate()
            controller.measureBarrierForTests = { await gate.hold() }
            defer {
                gate.release()
                controller.measureBarrierForTests = nil
            }

            let sentID = try #require(send(screen, startsNewGroup ? "Catching up later" : "Right behind you"))
            await gate.untilReached()
            controller.view.layoutIfNeeded()

            #expect(
                controller.sendTailMeasuresForTests == tailMeasuresBefore + 1,
                "\(label): expected the send-tail fast path to run once before the window measure"
            )
            let tailStart = try #require(controller.indexByMessage[lastBeforeID])
            try #require(controller.indexByMessage[sentID] != nil, "\(label): sent message did not show before the gate opened")
            let fastTail = try tailSnapshot(in: controller, from: tailStart)
            let hasSentSeparator = fastTail.contains {
                $0.id == ChatTimeline.RowID(message: sentID, part: .separator) && $0.kind == "separator"
            }
            #expect(
                hasSentSeparator == startsNewGroup,
                "\(label): expected separator=\(startsNewGroup) for the sent message, got \(fastTail.map { "\($0.id.part):\($0.kind)" })"
            )

            let offsetBeforeGate = screen.list.contentOffset.y
            var windowApplies = 0
            var maxOffsetShift: CGFloat = 0
            controller.onRowsShownForTests = { controller in
                windowApplies += 1
                maxOffsetShift = max(maxOffsetShift, abs(controller.collectionView.contentOffset.y - offsetBeforeGate))
            }
            defer { controller.onRowsShownForTests = nil }

            gate.release()
            controller.measureBarrierForTests = nil
            try await settle(screen) {
                !$0.controller.measureInFlight
                    && !$0.controller.measureQueuedForTests
                    && $0.controller.rows.last?.id.message == sentID
            }

            #expect(windowApplies >= 1, "\(label): whole-window off-main measure never applied")
            #expect(
                maxOffsetShift < 0.01,
                "\(label): offset shifted by \(maxOffsetShift) pt when the window measure applied"
            )
            #expect(
                abs(screen.list.contentOffset.y - offsetBeforeGate) < 0.01,
                "\(label): final offset \(screen.list.contentOffset.y) differed from fast-path offset \(offsetBeforeGate)"
            )
            let settledTailStart = try #require(controller.indexByMessage[lastBeforeID])
            #expect(settledTailStart == tailStart, "\(label): tail start moved from \(tailStart) to \(settledTailStart)")
            let windowTail = try tailSnapshot(in: controller, from: settledTailStart)
            #expect(
                windowTail.count == fastTail.count,
                "\(label): fast-path tail count \(fastTail.count) disagreed with whole-window count \(windowTail.count)"
            )
            for (offset, (fast, full)) in zip(fastTail, windowTail).enumerated() {
                #expect(fast.id == full.id, "\(label)[\(offset)]: fast id \(fast.id) != window id \(full.id)")
                #expect(fast.kind == full.kind, "\(label)[\(offset)]: fast kind \(fast.kind) != window kind \(full.kind)")
                #expect(fast.height == full.height, "\(label)[\(offset)]: fast height \(fast.height) != window height \(full.height)")
                #expect(
                    fast.bubble?.status == full.bubble?.status,
                    "\(label)[\(offset)]: fast bubble status \(String(describing: fast.bubble?.status)) != window bubble status \(String(describing: full.bubble?.status))"
                )
                #expect(
                    fast.bubble?.startsRun == full.bubble?.startsRun,
                    "\(label)[\(offset)]: fast startsRun \(String(describing: fast.bubble?.startsRun)) != window startsRun \(String(describing: full.bubble?.startsRun))"
                )
                #expect(
                    fast.bubble?.endsRun == full.bubble?.endsRun,
                    "\(label)[\(offset)]: fast endsRun \(String(describing: fast.bubble?.endsRun)) != window endsRun \(String(describing: full.bubble?.endsRun))"
                )
                #expect(
                    fast.bubble?.showsName == full.bubble?.showsName,
                    "\(label)[\(offset)]: fast showsName \(String(describing: fast.bubble?.showsName)) != window showsName \(String(describing: full.bubble?.showsName))"
                )
                #expect(
                    fast.bubble?.showsAvatar == full.bubble?.showsAvatar,
                    "\(label)[\(offset)]: fast showsAvatar \(String(describing: fast.bubble?.showsAvatar)) != window showsAvatar \(String(describing: full.bubble?.showsAvatar))"
                )
                #expect(
                    fast.footerText == full.footerText,
                    "\(label)[\(offset)]: fast footerText \(String(describing: fast.footerText)) != window footerText \(String(describing: full.footerText))"
                )
            }
        }
    }

    /// The edited message's pre-edit text must not stay beside the new bubble.
    @Test(.timeLimit(.minutes(1)))
    func aSendDuringAnEarlierChangesMeasureNeverShowsTheOldRow() async throws {
        let messages = history(60)
        let editedID = messages[55].id
        let oldText = messages[55].text
        let newText = "Edited message 55 before the send"
        try #require(oldText != newText)

        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) {
            !$0.controller.measureInFlight && $0.controller.indexByMessage[messages[0].id] != nil
        }
        try #require(controller.followsNewest, "did not open following the newest message: \(describe(screen))")
        func bubbleTexts(for id: UUID) -> [String] {
            controller.rows.compactMap { row in
                guard case .bubble(_, let bubble) = row.row, bubble.message.id == id else { return nil }
                return bubble.message.text
            }
        }
        try #require(bubbleTexts(for: editedID) == [oldText], "message 55 did not open with its original text")

        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer {
            gate.release()
            controller.measureBarrierForTests = nil
        }

        let edited = await screen.model.edit(editedID, text: newText, in: conversation)
        try #require(edited, "fixture model did not apply the edit to message 55")
        await gate.untilReached()
        try #require(controller.measureInFlight, "the edit's off-main measure is not held at the gate")
        try #require(bubbleTexts(for: editedID) == [oldText], "message 55 changed before the edit's measure was released")

        let sentID = try #require(send(screen, "Heading over now"))
        for _ in 0..<50 {
            if controller.measuredMessages.last?.id == sentID { break }
            await Task.yield()
        }
        for _ in 0..<5 {
            await Task.yield()
            controller.view.layoutIfNeeded()
        }
        try #require(
            controller.measuredMessages.last?.id == sentID,
            "the send did not reach measure while the edit's gate was held"
        )
        try #require(controller.measureInFlight, "the edit's off-main measure should still be held at the gate")

        let sentPresentBeforeGate = controller.indexByMessage[sentID] != nil
            || controller.rows.contains { $0.id.message == sentID || $0.row.messageID == sentID }
        let editedTextsBeforeGate = bubbleTexts(for: editedID)
        try #require(
            editedTextsBeforeGate.count == 1,
            "expected 1 bubble row for message 55 while the gate is held, found \(editedTextsBeforeGate.count)"
        )
        if sentPresentBeforeGate {
            #expect(
                editedTextsBeforeGate == [newText],
                "the send fast path showed the new send beside message 55's stale text (\(editedTextsBeforeGate[0])) while the edit's measure was still held"
            )
        } else {
            #expect(
                editedTextsBeforeGate == [oldText],
                "without the fast path, message 55's row should stay unchanged until the edit's measure lands, got \(editedTextsBeforeGate[0])"
            )
        }

        gate.release()
        controller.measureBarrierForTests = nil
        try await settle(screen) {
            !$0.controller.measureInFlight
                && !$0.controller.measureQueuedForTests
                && $0.controller.rows.last?.row.messageID == sentID
        }

        #expect(
            bubbleTexts(for: editedID) == [newText],
            "message 55 did not show its new text after settling: \(bubbleTexts(for: editedID))"
        )
        let lastBubbleID = controller.rows.last { $0.row.isBubble }?.row.messageID
        #expect(lastBubbleID == sentID, "sent message is not the last bubble after settling")
        let expectedMessageIDs = screen.model.messages(in: conversation).map(\.id)
        #expect(
            expectedMessageIDs == messages.map(\.id) + [sentID],
            "model history did not hold the 60 original messages plus the sent message"
        )
        let messageRows = controller.rows.filter { $0.id.part == .message }
        #expect(
            messageRows.map(\.id.message) == expectedMessageIDs,
            "expected exactly one message row per message after settling (\(expectedMessageIDs.count)), found \(messageRows.count)"
        )
        #expect(
            Set(controller.rows.map(\.id)).count == controller.rows.count,
            "duplicate row ids after settling"
        )
        #expect(
            controller.indexByMessage.count == expectedMessageIDs.count,
            "indexByMessage count \(controller.indexByMessage.count) disagreed with message count \(expectedMessageIDs.count)"
        )
    }

    /// It stops at the first match, and runs `then` and `finally` once each.
    @Test(.timeLimit(.minutes(1)))
    func revealFromGalleryLoadsEarlierPageAndStopsAtMatch() async throws {
        let chat = MessagesFixtureModel.Conversation.longGroup
        let page = MessagesFixtureModel.windowPage
        let all = history(page * 4)
        let screen = try await open(Array(all.suffix(page)), in: chat, scenario: .scroll)
        defer { screen.model.setVisible(false, conversation: chat) }
        screen.model.replaceHistory(all, in: chat)
        try await settle(screen) { !$0.controller.measureInFlight }

        let target = all[all.count - page * 2 + page / 2].id
        try #require(!screen.model.messages(in: chat).contains { $0.id == target }, "target starts unloaded")
        try #require(screen.controller.indexByMessage[target] == nil, "target starts off screen")
        try #require(screen.model.hasEarlier(in: chat), "earlier pages exist")

        var thenCount = 0
        var finallyCount = 0
        screen.controller.reveal(fromGallery: target, flash: false, then: {
            thenCount += 1
        }, finally: {
            finallyCount += 1
        })

        try await settle(screen) { screen in
            finallyCount > 0
                && !screen.controller.isSearchingForTests
                && screen.controller.indexByMessage[target] != nil
                && !screen.controller.measureInFlight
                && !screen.controller.measureQueuedForTests
        }
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }

        #expect(thenCount == 1, "expected then to run once, ran \(thenCount) times")
        #expect(finallyCount == 1, "expected finally to run once, ran \(finallyCount) times")
        #expect(shows(screen, target), "revealed message from an earlier page is not on screen: \(describe(screen))")
        #expect(screen.model.hasEarlier(in: chat), "findEarlier kept loading pages past the first match")
    }

    /// Even while its rows are still being measured: the view ends on the gallery's message, the
    /// newest intent.
    @Test(.timeLimit(.minutes(1)))
    func revealFromGalleryForLoadedMessageSupersedesWaitingQuoteSearch() async throws {
        let chat = MessagesFixtureModel.Conversation.longGroup
        let page = MessagesFixtureModel.windowPage
        let all = history(page * 4)
        let screen = try await open(Array(all.suffix(page)), in: chat, scenario: .scroll)
        let controller = screen.controller
        let measureGate = MeasureGate()
        defer {
            measureGate.release()
            controller.measureBarrierForTests = nil
            screen.model.earlierReadHeldForTest = nil
            screen.model.holdsEarlierReadsForTest = false
            screen.model.setVisible(false, conversation: chat)
        }
        screen.model.replaceHistory(all, in: chat)
        try await settle(screen) { !$0.controller.measureInFlight }

        let quoteTarget = all[all.count - page * 2 + 5].id
        try #require(!screen.model.messages(in: chat).contains { $0.id == quoteTarget }, "quote target starts unloaded")
        var earlierReadHeld = false
        screen.model.earlierReadHeldForTest = { earlierReadHeld = true }
        screen.model.holdsEarlierReadsForTest = true
        controller.findEarlierForTests(quoteTarget)
        try await settle(screen) { _ in earlierReadHeld }
        try #require(controller.isSearchingForTests, "quote search is waiting on the held earlier-page read")

        let galleryTarget = MessagesFixtureModel.id(79_900)
        let galleryIndex = all.count - page + 5
        var updated = all
        updated[galleryIndex] = ChatMessage(
            id: galleryTarget, sender: sam, isOwn: false, text: "Gallery target in loaded window",
            date: all[galleryIndex].date
        )
        controller.measureBarrierForTests = { await measureGate.hold() }
        screen.model.replaceHistory(updated, in: chat)
        await measureGate.untilReached()
        try #require(screen.model.messages(in: chat).contains { $0.id == galleryTarget }, "gallery target is loaded in the model")
        try #require(controller.indexByMessage[galleryTarget] == nil, "gallery target is not laid out yet")

        var thenCount = 0
        var finallyCount = 0
        controller.reveal(fromGallery: galleryTarget, flash: false, then: {
            thenCount += 1
        }, finally: {
            finallyCount += 1
        })
        #expect(thenCount == 1, "expected then to run once, ran \(thenCount) times")
        #expect(finallyCount == 1, "expected finally to run once, ran \(finallyCount) times")

        screen.model.holdsEarlierReadsForTest = false
        try await settle(screen) { !$0.controller.isSearchingForTests }

        controller.measureBarrierForTests = nil
        measureGate.release()
        try await settle(screen) { screen in
            !screen.controller.measureInFlight
                && !screen.controller.measureQueuedForTests
                && screen.controller.indexByMessage[galleryTarget] != nil
                && screen.controller.indexByMessage[quoteTarget] != nil
        }
        landGlide(screen)
        try await settle(screen) { !$0.controller.scrollAnimates }

        #expect(finallyCount == 1, "expected finally to run once, ran \(finallyCount) times")
        #expect(shows(screen, galleryTarget), "the view did not end on the gallery's message: \(describe(screen))")
        #expect(!shows(screen, quoteTarget), "the superseded quote search took the view instead of the gallery's message: \(describe(screen))")
    }
}

@MainActor
private final class PinHost: ConversationHost {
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
