#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A message just sent shows above the composer, however the conversation's rows change and
/// whatever the keyboard or the composer does meanwhile (owner, 2026-12-10, a group chat on the
/// TestFlight build: "the message I just sent would go under the text field", several sends in a
/// row, until a scroll down to the newest message). The rule: the view follows the newest message
/// while it is at the end, or after a send; it keeps the rows under the eye while the person reads
/// further up. These tests host the real screen in a window and change its rows the ways the
/// service does: one message at a time, or the store's answer in one change (the 60-message window
/// slides as a message comes in, a send and an arrival land together). The keyboard is played by
/// the window's height: the composer rides the keyboard's guide, so the history's room changes the
/// same way.
@MainActor
@Suite(.serialized) struct ConversationPinTests {
    private let conversation = MessagesFixtureModel.Conversation.runClub
    private let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")
    private let ivy = ChatPerson(id: MessagesFixtureModel.id(6), name: "Ivy Tran", handle: "ivy")
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private static let phoneHeight: CGFloat = 844
    /// The room a phone's keyboard takes, with its suggestions bar.
    private static let keyboard: CGFloat = 336

    private struct Screen {
        let controller: ConversationViewController
        let model: MessagesFixtureModel
        let window: UIWindow
        var list: UICollectionView { controller.collectionView }
        var distanceFromEnd: CGFloat { controller.layout.contentHeight - list.contentOffset.y - list.bounds.height }
    }

    /// A group's history: three voices, short lines and long ones, a minute and a half apart.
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

    /// A tap on a video that loads by itself asks for it: it is the person's own from then on, and
    /// goes on when they leave the chat (`MessagesEngine.loadAttachment`).
    @Test func aTapOnALoadingVideoAsksForIt() async throws {
        var video = incoming(1, text: "")
        video.media = [ChatMedia(id: "v/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 60, state: .loading)]
        let screen = try await open(history(6) + [video])
        screen.controller.tappedMedia(.item(0), of: video, cell: ChatMessageCell(frame: .zero))
        #expect(screen.model.loadsForTests == [video.id])
    }

    /// The group open on a phone, its newest message at the bottom, the keyboard up.
    /// `chat`: another conversation of the fixture's `scenario` (the group by default).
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

    /// Waits for the model's change to reach the rows (the next turn; a long history is measured
    /// off the main thread), then for the layout that follows.
    private func settle(_ screen: Screen, until done: (Screen) -> Bool) async throws {
        // A poll inside a bounded wait: it returns as soon as the rows are there; the deadline
        // only guards against a hang (docs/testing.md, 30 s for Plain's own pipelines).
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

    /// The finger moves the history so the newest message is `distance` below the view's bottom.
    private func scroll(_ screen: Screen, toDistanceFromEnd distance: CGFloat) {
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - distance)
        screen.controller.scrollViewDidScroll(list)
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    /// The keyboard goes up or down: the history's room changes with it.
    private func setKeyboard(_ screen: Screen, up: Bool) {
        screen.window.frame.size.height = Self.phoneHeight - (up ? Self.keyboard : 0)
        screen.controller.view.frame = screen.window.bounds
        screen.controller.view.layoutIfNeeded()
    }

    /// Whether the row of `message` is whole between the header and the composer.
    private func shows(_ screen: Screen, _ message: UUID) -> Bool {
        guard let index = screen.controller.indexByMessage[message], let frame = screen.controller.layout.frame(at: index) else { return false }
        let top = screen.list.contentOffset.y, bottom = top + screen.list.bounds.height
        return frame.maxY <= bottom + 0.5 && frame.minY >= top - 0.5
    }

    /// Lands this screen's own animated move where it was sent: a package test has no display, so
    /// UIKit's animation never ends by itself.
    private func landGlide(_ screen: Screen) {
        screen.controller.landGlideForTests()
    }

    /// The first row on screen, and how far its top is under the view's top.
    private func rowUnderTheEye(_ screen: Screen) throws -> (id: ChatTimeline.RowID, onScreen: CGFloat) {
        let top = screen.list.contentOffset.y
        let index = try #require(screen.controller.rows.indices.first { (screen.controller.layout.frame(at: $0)?.maxY ?? 0) > top })
        return (screen.controller.rows[index].id, try #require(screen.controller.layout.frame(at: index)).minY - top)
    }

    /// How far `row` moved on screen since `before`.
    private func moved(_ screen: Screen, _ before: (id: ChatTimeline.RowID, onScreen: CGFloat)) throws -> CGFloat {
        let index = try #require(screen.controller.rows.firstIndex { $0.id == before.id })
        return try #require(screen.controller.layout.frame(at: index)).minY - screen.list.contentOffset.y - before.onScreen
    }

    private func describe(_ screen: Screen) -> String {
        "\(screen.distanceFromEnd) pt of history under the composer, offset \(screen.list.contentOffset.y), view \(screen.list.bounds.height), content \(screen.controller.layout.contentHeight)"
    }

    /// Types and taps Send, as a person does.
    private func send(_ screen: Screen, _ text: String) -> UUID? {
        screen.controller.composer.text = text
        screen.controller.composer.send()
        return screen.model.messages(in: conversation).last { $0.isOwn && $0.text == text }?.id
    }

    // MARK: Sends

    /// A send while an earlier one still waits to be stored: the store's answer puts the new
    /// message before the waiting one (stored first, then the unstored, as the service merges
    /// them), not at the end. The view still goes to it (Codex review, round 1).
    @Test func aSendBeforeAMessageStillWaitingShowsTheMessage() async throws {
        var messages = history(60)
        let waiting = ChatMessage(id: MessagesFixtureModel.id(71_000), sender: me, isOwn: true, text: "Earlier, not stored yet", date: Date(), delivery: .failed)
        messages.append(waiting)
        let screen = try await open(messages)
        scroll(screen, toDistanceFromEnd: 200)
        let id = try #require(send(screen, "And this one"))
        // In the same turn, the store's answer: the window slid, the new message stored before the
        // one still waiting.
        let sent = try #require(screen.model.messages(in: conversation).first { $0.id == id })
        screen.model.replaceHistory(messages.dropFirst(2).filter { $0.id != waiting.id } + [sent, waiting], in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[id] != nil }
        #expect(shows(screen, id), "\(describe(screen))")
    }

    /// The owner's report: reading a little above the newest message with the keyboard up, Send.
    /// The store's answer comes as one change: the window of 60 slid (its oldest message left as the
    /// sent one came in). The sent message stays under the composer unless the view follows it.
    @Test func aSendWhileReadingAboveShowsTheMessageWhenTheStoreAnswersInOneChange() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 200)
        for text in ["On my way", "Start without me", "Actually, wait for me"] {
            let window = screen.model.messages(in: conversation)
            screen.controller.composer.text = text
            screen.controller.composer.send()
            // The send and the store's window, in the same moment: the oldest leaves.
            let sent = try #require(screen.model.messages(in: conversation).last)
            screen.model.replaceHistory(Array(window.dropFirst()) + [sent], in: conversation)
            try await settle(screen, until: lastRowIs(sent.id))
            #expect(shows(screen, sent.id), "\(text): the sent message is under the composer: \(describe(screen))")
            #expect(abs(screen.distanceFromEnd) < 0.5, "\(text): the view follows the newest message: \(describe(screen))")
        }
    }

    /// Earlier pages loaded (more than one measuring window): the rows are measured off the main
    /// thread, and the store's answer can come before the send's own rows are ready. Only the
    /// answer's rows then show: a window that slid, never a plain append.
    @Test func aSendInALongLoadedHistoryShowsTheMessageWhenTheStoreAnswersFirst() async throws {
        let screen = try await open(history(260))
        scroll(screen, toDistanceFromEnd: 160)
        let window = screen.model.messages(in: conversation)
        let id = try #require(send(screen, "Running late"))
        // The store's answer in the same turn: the screen only ever sees the slid window.
        let sent = try #require(screen.model.messages(in: conversation).last)
        let gone = try #require(window.first?.id)
        screen.model.replaceHistory(Array(window.dropFirst()) + [sent], in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[gone] == nil && $0.controller.rows.last?.id.message == id }
        #expect(shows(screen, id), "the sent message is under the composer: \(describe(screen))")
        // `messages.send` ends when the row shows, though it came as a window that slid (Codex
        // review, round 7: it ended only for a plain append).
        #expect(!screen.controller.sendSignpostOpen, "messages.send is still open")
    }

    /// The other order in a long history: the send's own rows show first (the view goes to them),
    /// then the store's answer slides the window. The view stays on the newest message.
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

    /// A send and someone's message land together (a busy group): the view follows to the newest.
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

    /// The usual order at the end: the bubble at once, then the store's window. Both steps keep the
    /// newest message over the composer.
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

    /// A video just sent is taller than what is left on screen: the rows it pushes away leave with
    /// the move, never in one frame with the chat blank until the video arrives (owner, 2026-12-22).
    @Test func whatATallSendPushesAwayLeavesWithTheMove() async throws {
        let screen = try await open(history(60))
        let controller = screen.controller
        let before = screen.list.contentOffset.y
        let last = try #require(controller.rows.last?.id)
        var video = ChatMessage(id: MessagesFixtureModel.id(71_120), sender: me, isOwn: true, text: "", date: Date(), delivery: .sending)
        video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22)]
        // Read as the rows show: the move lasts a moment only.
        var leaving: [ChatTimeline.RowID: CGFloat] = [:]
        var attached = true
        controller.onRowsShownForTests = { shown in
            guard leaving.isEmpty else { return }
            leaving = shown.leavingRowsForTests.mapValues(\.center.y)
            // In the history, and on their way: they start where the eye saw them.
            attached = shown.leavingRowsForTests.values.allSatisfy { $0.superview === screen.list && ConversationViewController.transformMoves($0) }
        }
        defer { controller.onRowsShownForTests = nil }
        screen.model.replaceHistory(screen.model.messages(in: conversation) + [video], in: conversation)
        try await settle(screen, until: lastRowIs(video.id))
        let shift = screen.list.contentOffset.y - before
        let top = screen.list.contentOffset.y
        // Each row seen before and out of sight now has its picture, in its own place.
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
        // They go by themselves once the move is over.
        try await settle(screen) { $0.controller.leavingRowsForTests.isEmpty }
    }

    /// A row unsent or edited while its picture slides away under a finger: the picture goes with
    /// the old words, at once (review of the leaving rows, 4).
    @Test func aChangedMessagesPictureNeverStays() async throws {
        let screen = try await open(history(60))
        let controller = screen.controller
        var video = ChatMessage(id: MessagesFixtureModel.id(71_121), sender: me, isOwn: true, text: "", date: Date(), delivery: .sending)
        video.media = [ChatMedia(id: "\(video.id.uuidString)/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22)]
        var held: Set<ChatTimeline.RowID> = []
        controller.onRowsShownForTests = { shown in
            guard held.isEmpty, !shown.leavingRowsForTests.isEmpty else { return }
            // The finger comes down in the same frame: nothing moves on, nothing goes by itself.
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

    /// A second Send while the first one's pictures still slide, the keyboard down in between: rows
    /// that came back leave a second time, and no picture stays once the motion ends. A new width
    /// takes them away at once (review of the leaving rows, 2 and 3).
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
        // Every picture there ever was. The slide is slowed a hundredfold, so it still runs at the next step.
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
    /// screen stays where it is for them and rises once, with the message (the films of 2026-12-23:
    /// it dropped by the tray's height, then came back up).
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
        /// Where the eye sees the foot of the row that was the newest: its cell, or its picture once it left.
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

    /// The closed Duo with its keyboard up: a sent video is taller than what is left of the chat, and
    /// its × stays in sight and one tap away, never on the play sign. Whole on screen it is in the
    /// picture's corner, and it goes with the upload (owner's lead, 2026-12-23).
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
        /// The ×, from the top of what shows of the chat.
        func fromTop() throws -> CGFloat {
            let view = try media()
            return view.convert(view.cancelForTest, to: list).minY - list.bounds.minY
        }
        let picture = try media()
        try #require(picture.convert(picture.bounds, to: list).minY < list.bounds.minY - 8, "its top is out of sight: \(describe(screen))")
        #expect(abs(try fromTop() - 8) < 0.5)
        #expect(picture.part(at: CGPoint(x: picture.cancelForTest.midX, y: picture.cancelForTest.midY)) == .cancel)
        // Every place on the way down to the picture's top.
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

    /// Send tapped while a video is still read, then the chat is left: nothing goes later by itself,
    /// and the video and the words are there on the way back (owner's lead, 2026-12-23).
    @Test(arguments: ["another surface", "back"]) func leavingTheChatEndsASendThatWaits(_ way: String) async throws {
        let screen = try await open(history(10))
        let composer = screen.controller.composer
        let count = screen.model.messages(in: conversation).count
        let place = ChatAttachmentDraft(kind: .video, file: URL(filePath: "/nowhere/item/reading"), name: "", isReading: true)
        composer.text = "Look at this"
        composer.addAttachments([place])
        composer.send()
        #expect(composer.sendsWhenRead)
        // Back: as it begins to slide away, not once it is gone.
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

    /// The field grows line by line, then empties on Send: the newest message stays over it.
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

    /// The keyboard goes down and comes back up: at the end, the newest message stays over the
    /// composer both ways.
    @Test func theKeyboardMovingAtTheEndKeepsTheNewestInView() async throws {
        let screen = try await open(history(60), keyboardUp: false)
        let newest = try #require(screen.model.messages(in: conversation).last?.id)
        for up in [true, false, true] {
            setKeyboard(screen, up: up)
            #expect(shows(screen, newest), "keyboard \(up ? "up" : "down"): \(describe(screen))")
            #expect(abs(screen.distanceFromEnd) < 0.5, "\(describe(screen))")
        }
    }

    /// Reading further up, the keyboard coming up does not throw the view to the end, and the
    /// messages under the eye stay where they were.
    @Test func theKeyboardMovingWhileReadingAboveKeepsThePlace() async throws {
        let screen = try await open(history(60), keyboardUp: false)
        scroll(screen, toDistanceFromEnd: 400)
        let before = screen.distanceFromEnd
        setKeyboard(screen, up: true)
        #expect(abs(screen.distanceFromEnd - before) < 0.5, "the newest message stays as far below: \(describe(screen))")
        setKeyboard(screen, up: false)
        #expect(screen.distanceFromEnd > 60, "still reading above: \(describe(screen))")
    }

    /// The finger drags the keyboard down and lets go: it springs back up. At the end the whole
    /// time, the next message that arrives still shows.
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
            // The newest message rides the composer down (UIKit may have pulled the offset in
            // already as the room grew: never moved twice).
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

    /// Someone's message arrives while the person reads further up: nothing under the eye moves,
    /// and Jump to Latest counts it (the store's answer slid the window, as in a long group).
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

    /// Messages still waiting to be stored, taller together than the view, stay after a new send
    /// (stored first, then the unstored): the send itself shows, not only the end (Codex review,
    /// round 2).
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

    /// The other order: the send's own bubble first, last of all (after the tall waiting ones),
    /// then the store's answer puts it before them. The send stays in view, the view still follows,
    /// and someone's message after it shows (Codex review, round 3).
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

    /// The keyboard dragged down by a finger that holds the history a little above the newest
    /// message: the history rides the composer as far under it as it was, no jump to the end
    /// (Codex review, round 3).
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

    /// Following a message that came in, the finger goes down near the end and holds while a
    /// burst taller than the view comes in: its rows come in below and nothing under the finger
    /// moves; let go there, the view goes to the newest of them, not to the one it kept in sight
    /// before (Codex review, round 4).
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

    /// Under the finger a tall message comes in and is taken back (Undo Send) while the finger
    /// carries the history well up: let go there, the view stays where the person put it
    /// (Codex review, round 3: what came and went still counted).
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

    /// Sent while the finger holds the history far up: the bubble comes in below and nothing under
    /// the finger moves; let go, the view goes to the send (Codex review, round 3: the send was
    /// never shown after).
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
        // `messages.send` runs until the message is in sight (Codex review, round 8).
        #expect(screen.controller.sendSignpostOpen, "messages.send ended with the message out of sight")
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(screen.controller.followsNewest, "\(describe(screen))")
        landGlide(screen)
        try await settle(screen) { abs($0.distanceFromEnd) < 0.5 }
        #expect(shows(screen, id), "\(describe(screen))")
        #expect(!screen.controller.sendSignpostOpen, "messages.send is still open")
        #expect(screen.controller.followsNewest)
    }

    /// A message comes in while the finger drags near the end, and the window slides (its oldest
    /// message leaves above): the rows under the finger stay put; let go 30 pt up, the view stays
    /// where it was let go, and Jump to Latest shows the message that came in below.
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

    /// Reading further up with the finger down, the keyboard comes back up (an interactive
    /// dismiss let go): what is under the finger stays where it was, and the newest message stays
    /// as far below (Codex review, round 3: a resize under the finger snapped the view).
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

    /// At the bottom of a chat, a slow drag up by 26 pt (less than
    /// `FixedChoices.messagesFollowDistance`) stays where it is let go and stops following,
    /// rather than gliding back to the newest message.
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

    /// Repeated slow 26 pt drags up from the bottom add up instead of each one gliding back to the
    /// end: five such drags leave the history 130 pt above where it started, not following.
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

    /// Reading well above the end (300 pt up), a drag down toward the newest message that stops a
    /// hair short (10 pt) still follows and settles at `followOffset`.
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

    /// At the bottom, beginning and ending a drag with no offset change keeps following at the
    /// bottom.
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

    /// A resting thumb's small upward jitter (4 pt, under the touch slop) counts as a still press.
    /// The view keeps following, so new messages still show over the composer.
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

    /// Reading far up a long chat reads earlier pages; back at the newest message they are let
    /// go (`dropEarlier`), so each change costs one page again, and the view stays on the newest.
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
        // The fixture's long group: message n of 3,000 is id 200,000 + n; the first page holds the
        // last 60. Up to the top twice: two earlier pages come in, and show. The oldest page is
        // checked half a page in: each message that comes in (one every 1.5 s) slides the window
        // by one, so its very first message leaves whatever the screen does.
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
        // Back down to the newest message by hand: the earlier pages go, at once.
        scroll(screen, toDistanceFromEnd: 0)
        try await settle(screen) { $0.controller.indexByMessage[oldest] == nil }
        #expect(screen.model.messages(in: conversation).count <= page + 1)
        #expect(abs(screen.distanceFromEnd) < 0.5, "still on the newest message: \(describe(screen))")
        model.setVisible(false, conversation: conversation)
    }

    /// The long group open, three pages read on the way up, the view `distance` above the newest
    /// message. `oldest`: a message half a page into the oldest page. Its very first message is no
    /// sign of the pages: the store's answer to a send (30 ms on) and each message that comes in
    /// (one every 1.5 s) slide the window by one, so it leaves at the top whatever the screen does
    /// (a package run on a loaded Mac: a send's rows came after the answer).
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

    /// A finger resting on the history at the newest message, not yet a drag (UIKit's drag begins
    /// some way into the move): a message coming in leaves what is under the finger where it is;
    /// lifting it, the view settles on the newest message (Codex review on 32adceb57).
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

    /// A chat left by a tap with the keyboard up (a link opens its tab): the keyboard goes while the
    /// finger is still on the history, or its release still glides. Opened again, the chat stands at
    /// the newest message, with no empty room under it.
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

    /// A finger resting on the history at the newest message while the content below it shrinks
    /// (a message there taken away): what is under the finger stays where it is; lifting it, the
    /// view settles on the newest message (Codex review on 565049aa6: the hold clamped to the
    /// shorter content, moving the history under the finger).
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

    /// A video that ends its way up above a message still waiting: its bar's row stays while a finger
    /// is on the history, and closes once it lifts. What the person looks at never moves
    /// (owner, 2026-12-22).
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
        // At the end the newest message stays; above it, the row under the eye.
        if distance > 0 { #expect(abs(try moved(screen, eye)) < 0.5) } else { #expect(abs(try bottom() - end) < 0.5) }

        screen.model.change(text.id, in: conversation) { $0.delivery = .sent }
        try await settle(screen) { _ in (try? row(text.id).footerText) == MessagesWording.sent }
    }

    /// The new message knows of an upload further up than the few rows measured for its first frame.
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

    /// Holding a still finger while reading above the end, content above shrinks so the kept
    /// offset lies outside the content bounds, and the finger lifts: the corrective bounce back
    /// into bounds must claim scroll ownership (`glide` non-nil, `mayMove` false) and record the
    /// clamped target in `lastScrollTarget` (Codex r1 on 41623e1c7: `release` called
    /// `setContentOffset(..., animated: true)` directly without setting `glide`).
    @Test func aCorrectiveReleaseAnimationClaimsScrollOwnership() async throws {
        try #require(!UIAccessibility.isReduceMotionEnabled, "the corrective release animates")
        let screen = try await open(history(60))
        let controller = screen.controller
        let list = screen.list
        // Reading near the top (well above the follow distance from the end).
        let topDistance = max(0, controller.layout.contentHeight - list.bounds.height - 20)
        scroll(screen, toDistanceFromEnd: topDistance)
        #expect(!controller.followsNewest, "reading above the end")
        #expect(abs(list.contentOffset.y - 20) < 0.5)

        // Still finger down, then shrink content above so the anchored offset sits past the top bound.
        controller.fingerDown()
        let window = screen.model.messages(in: conversation)
        let shorter = Array(window.dropFirst(2))
        screen.model.replaceHistory(shorter, in: conversation)
        try await settle(screen) { $0.controller.indexByMessage[window[0].id] == nil }
        try #require(list.contentOffset.y < -0.5, "offset stayed past the top bound under the still finger: \(list.contentOffset.y)")
        #expect(!controller.followsNewest, "still reading far from the end")

        // Lift the finger: the corrective animation back to 0 must run through scroll ownership.
        controller.fingerUp()
        #expect(controller.scrollAnimates, "the corrective release animation left glide nil")
        #expect(!controller.mayMoveForTests, "mayMove stayed true during the corrective release animation")
        let target = controller.lastScrollTarget
        #expect(target.map { abs($0) < 0.5 } == true, "the clamped release target (0) was not recorded: \(String(describing: target))")
        landGlide(screen)
        #expect(!controller.scrollAnimates && controller.mayMoveForTests, "the corrective glide did not finish cleanly")
        #expect(abs(list.contentOffset.y) < 0.5, "the corrective glide did not land at the clamped bound: \(list.contentOffset.y)")
    }

    /// Jump to Latest, and a finger comes down on the history while the glide is on its way: the
    /// glide stops where it is, as a throw the finger catches (the screen never moves the history
    /// under a finger); a message coming in leaves what is under the finger where it is, and the
    /// lift leaves the view where it rests (Codex reviews on 6f6f4909e, a73b766ea: a glide that
    /// ended or was cut short under a still finger left the history free).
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

    /// The same, the glide caught near its end: the lift settles on the newest message.
    @Test func aFingerCatchingAJumpNearTheEndFollowsOnTheLift() async throws {
        let screen = try await open(history(60))
        scroll(screen, toDistanceFromEnd: 900)
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        // Most of the way (a package test has no display to run the animation).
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

    /// How the person holds the history.
    enum PersonHold: String, CaseIterable, CustomTestStringConvertible {
        /// A finger resting, before UIKit calls it a drag.
        case stillFinger
        /// UIKit's drag, the finger moving.
        case drag
        /// The throw after the finger left.
        case coastingThrow
        /// A finger that came down during Jump to Latest's glide.
        case fingerOnAGlide
        /// A finger that stopped the status bar's glide to the top (Codex review on 120de01ff:
        /// held as a drag, its lift never ended the hold).
        case fingerOnAStatusBarScroll
        var testDescription: String { rawValue }
    }

    /// What used to move the history by itself.
    enum ScreenMove: String, CaseIterable, CustomTestStringConvertible {
        /// Someone's message comes in (the window slides).
        case arrival
        /// The user's own message comes in from their other device.
        case ownArrival
        /// A jump to a message further up (a quote's original found, the gallery's Show in Chat).
        case jump
        /// The composer grows (a second line typed with another finger), at the newest message.
        case composerGrows
        /// Someone's typing bubble leaves, at the newest message.
        case typingEnds
        /// A pile of photos opens as a grid whose top is above the view.
        case gridReveal
        var testDescription: String { rawValue }
    }

    /// The class rule for who moves the history (lead, 2026-12-11, after six Codex rounds on
    /// finger and glide cases): while the person holds it (a still finger, a drag, a throw, a finger
    /// on a glide), nothing of this screen's own moves what is under the eye; a move asked for
    /// meanwhile under a finger waits and runs on the release; one asked for during a throw (no
    /// finger) takes the history over at once, as the person's newest wish.
    @Test(arguments: PersonHold.allCases, ScreenMove.allCases)
    func whileThePersonHoldsTheHistoryNothingMovesIt(_ held: PersonHold, _ move: ScreenMove) async throws {
        // A drag at the newest message as the room changes is the keyboard dragged with the
        // finger: the newest message rides the composer, on purpose (UIKit's drag, which a package
        // test cannot make; `ChatSendScrollTests` covers it on a real finger).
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
            // The pile's top just above the view, its bottom in it.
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
            // An animation of the offset outside the glide (a model value already at its end, the
            // view still on its way) moves the history all the same.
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
            // The jump waited for the release (or took the throw over): it runs.
            landGlide(screen)
            #expect(shows(screen, target), "the jump asked for under the hold never ran: \(describe(screen))")
        }
        if move == .ownArrival {
            // The user's own message, from another device: the release follows it, as it would
            // with nothing held (Codex review on 120de01ff).
            landGlide(screen)
            #expect(shows(screen, mineID), "the user's own message stayed out of sight after the release: \(describe(screen))")
        }
    }

    /// A message comes in at the newest message and rises into its place; a finger comes down on
    /// the history before it is there: the rows stop where the eye sees them, and glide on after
    /// the lift (Codex review on 120de01ff: they went on under the still finger).
    @Test func aStillFingerStopsTheRowsRise() async throws {
        // Short of a window's page: the arrival only adds a row (`.appended`, which rises).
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
        /// Where each row shows on screen, the glide it stopped in included.
        func seen() -> [ChatTimeline.RowID: CGFloat] {
            var places: [ChatTimeline.RowID: CGFloat] = [:]
            for cell in list.visibleCells {
                guard let index = list.indexPath(for: cell)?.item, controller.rows.indices.contains(index) else { continue }
                places[controller.rows[index].id] = cell.center.y + cell.transform.ty - list.contentOffset.y
            }
            return places
        }
        let before = seen()
        // Another message under the still finger: the rows reload into other cells, and stay
        // where the eye sees them (Codex review on 72a3e659d).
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

    /// "Sent" comes under the user's message and the chat glides up by its line, or a request is
    /// accepted and the rows whose clocks leave close up; a finger comes down before they are
    /// there: every row stops where the eye sees it, and the chat goes on to its end after the lift.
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
        /// Where each row on screen is drawn, and where it is going.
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

    /// An arrival's rows are rising into place, a finger comes down to freeze them, and then
    /// starts dragging: the frozen cells must stay frozen with no new transform animation while
    /// the finger is down, and only settle once the finger lifts (Codex r1 on 41623e1c7:
    /// `scrollViewWillBeginDragging` called `thawRowMotion()`, springing frozen cells to
    /// `.identity` under the finger).
    @Test func aDragDoesNotRestartFrozenRowMotionUnderTheFinger() async throws {
        try #require(UIView.areAnimationsEnabled && !UIAccessibility.isReduceMotionEnabled, "the arrival rise runs")
        // Short of a window's page: the arrival only adds a row (`.appended`, which rises).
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

        // The finger begins dragging while still down: no new animation may start on frozen cells.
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

        // Once the drag ends and the finger lifts, the frozen rows thaw and settle to `.identity`.
        screen.window.layer.speed = 1
        controller.scrollViewDidEndDragging(list, willDecelerate: false)
        controller.fingerUp()
        #expect(controller.frozenRowsForTests.isEmpty, "frozenRows did not clear when the finger lifted")
        #expect(list.visibleCells.allSatisfy { $0.transform.isIdentity }, "the rows did not settle after the finger lifted")
    }

    /// A screen holds the conversation's window by its first row, whatever that row is: a run of
    /// notices at the top of the history is shown too, so the window keeps it (Codex review on
    /// 72a3e659d: the lease was the first bubble in eight rows, so a run of notices left the
    /// screen with no hold at all).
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

    /// Reading a little above, a reconnect brings a whole window's worth of newer messages at once,
    /// none of the old rows staying, the user's own (from their other phone) last: the view comes
    /// back to it, as for any own message that comes in (Codex review on 7e097947e: a window with
    /// no row in common counted nothing).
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

    /// Off screen (under a tab, behind another window), a screen at the newest message never
    /// lets the earlier pages go: another screen on the same chat may be reading them (Codex
    /// review on 7e097947e).
    @Test func offScreenTheEarlierPagesStay() async throws {
        let (screen, _) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        screen.controller.viewDidDisappear(false)
        scroll(screen, toDistanceFromEnd: 0)
        // A message comes in at the newest. The test brings it: off screen, the fixture's own
        // arrivals stop (`setVisible(false)` cancels them), so waiting for one never ended (a test
        // fault, found at a73b766ea).
        let theirs = incoming(51)
        screen.model.replaceHistory(screen.model.messages(in: conversation) + [theirs], in: conversation)
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(
            screen.model.messages(in: conversation).count > 2 * MessagesFixtureModel.windowPage,
            "the earlier pages went while off screen: \(screen.model.messages(in: conversation).count)"
        )
    }

    /// Back at the newest message by a send: the earlier pages go, as for a scroll back down
    /// (Codex review, round 2: a send never let them go, and every change after cost the whole
    /// way up).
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

    /// Far up a long chat, a send, and the finger takes the history before the send's rows show:
    /// the earlier pages stay while the finger holds them, and what is under it stays put (Codex
    /// review, round 12: the pages went at the send, from under the finger).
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

    /// Far up a long chat, a send, and the store's answer brings it with more messages after it
    /// than a page: the view keeps the send in sight above them, and the earlier pages are not let
    /// go while it does (Codex review on 2255f3521: the cut back to one page took the send).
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

    /// Sent during a drag let go into a throw, and the finger catches the throw and drags far up:
    /// let go there, the view stays where the person put it (Codex review on 2255f3521: the
    /// second drag kept the first one's send and followed it).
    @Test func aDragThatCatchesAThrowStartsAfresh() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        screen.controller.scrollViewWillBeginDragging(list)
        screen.controller.scrollViewDidScroll(list)
        _ = try #require(send(screen, "With the other thumb"))
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: true)
        // The throw is caught (the first drag's send follows: the view goes to it when it rests),
        // then dragged far up.
        screen.controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, screen.controller.layout.contentHeight - list.bounds.height - 1500)
        screen.controller.scrollViewDidScroll(list)
        let resting = list.contentOffset.y
        screen.controller.scrollViewDidEndDragging(list, willDecelerate: false)
        #expect(!screen.controller.followsNewest && !screen.controller.scrollAnimates, "\(describe(screen))")
        #expect(abs(list.contentOffset.y - resting) < 0.5)
    }

    /// A long history whose messages come faster than a measure (a busy chat on a slow phone):
    /// the rows still move on while they come, not only once they stop (a package run on a loaded
    /// Mac: each change threw away the measure under way, and a page never showed in 30 s).
    @Test func messagesFasterThanAMeasureStillShow() async throws {
        let all = history(900)
        var shown = Array(all.prefix(600))
        let screen = try await open(shown)
        let first = screen.controller.rows.last?.id
        var movedWhileComing = false
        for step in 0..<300 {
            shown = Array(shown.dropFirst()) + [all[600 + step]]
            screen.model.replaceHistory(shown, in: conversation)
            // The next comes as soon as the screen took this one (no wait for its rows).
            let newest = all[600 + step].id
            while screen.controller.measuredMessages.last?.id != newest { await Task.yield() }
            if screen.controller.rows.last?.id != first { movedWhileComing = true }
        }
        #expect(movedWhileComing, "no row showed while the messages came")
        try await settle(screen, until: lastRowIs(all[899].id))
    }

    /// A long history (measured off the main thread) with a hidden message shown, a message comes
    /// in, and Hide Again before its measure is back: that measure, made with the message shown,
    /// never shows; the message stays covered at every set of rows from Hide Again on (Codex
    /// review on 659954e1b: the older measure showed it again until the next one came). Also with
    /// the gallery (the viewer) open on the hidden photo: it closes, and the rows stay covered
    /// (lead, 2026-12-11).
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func hideAgainDuringAMeasureNeverShowsTheMessageAgain(withTheGalleryOpen gallery: Bool) async throws {
        var messages = history(260)
        messages[250].isHidden = true
        // A line with a bubble: emoji-only rows' covers are HideCoverInPlaceTests'.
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
        // The arrival's measure is held under way (a barrier: the overlap is certain on every
        // run), then Hide Again.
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
            // It closes at once: nothing of the photo shows, and nothing hidden is open any more.
            // Whether UIKit then lets the presenter go is not this test's: in a package test UIKit
            // never finishes a presentation (it stays "being presented", even a bare view
            // controller's, and a dismissal meanwhile is refused; probe 8b33532b3), so the viewer
            // stays the presented one here.
            let viewer = try #require(controller.presentedViewController as? MediaViewerController)
            #expect(viewer.view.alpha == 0, "the gallery still shows the photo after Hide Again")
            #expect(!controller.openedHidden.contains(hiddenID), "the gallery is still counted open on the hidden photo")
        }
        gate.release()
        try await settle(screen, until: lastRowIs(theirs.id))
        #expect(covered() && !exposedAfterHide, "the hidden message showed again after Hide Again")
        controller.onRowsShownForTests = nil
    }

    /// Reveals an older hidden message, starts a reply to it (or edits it), jumps to the latest
    /// message so the earlier pages are cut (`dropEarlier`), then ends the visit: the composer
    /// must no longer hold that hidden message's reply preview or edit text (Codex r1 on
    /// 41623e1c7: `endHiddenVisit` built `hidden` from loaded messages only, so an unloaded
    /// revealed message reached `revoke` only in `quoting`, which did not call `cancelContext`).
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func endingAHiddenVisitClearsComposerContextForAnUnloadedHiddenMessage(editing: Bool) async throws {
        let chat = MessagesFixtureModel.Conversation.longGroup
        let model = MessagesFixtureModel(.scroll, sendDelay: .seconds(600))
        let page = MessagesFixtureModel.windowPage
        var all = model.allMessagesForTests(in: chat)
        // Well inside the second page from the end: loaded after scrolling up, cut on Jump to Latest.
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

        // Scroll up to load two earlier pages so the hidden message is in the window.
        for pages in 2...3 {
            let probe = MessagesFixtureModel.id(200_000 + 3000 - page * pages + page / 2)
            scroll(screen, toDistanceFromEnd: screen.controller.layout.contentHeight)
            try await settle(screen) { $0.controller.indexByMessage[probe] != nil }
        }
        try await settle(screen) { !$0.controller.measureInFlight }
        #expect(controller.indexByMessage[targetID].map { controller.rows[$0].cover != nil } == true, "hidden message opens covered")

        // Scroll to the hidden message, reveal it, and start replying or editing.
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

        // Jump to Latest so the earlier pages (and the hidden message) are cut (`dropEarlier`).
        controller.jumpButton.sendActions(for: .touchUpInside)
        landGlide(screen)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[targetID] == nil
                && !screen.model.messages(in: chat).contains { $0.id == targetID }
                && !screen.controller.measureInFlight
        }

        // End the hidden visit (as backgrounding or leaving the screen does).
        controller.endHiddenVisit("background")
        controller.view.layoutIfNeeded()
        #expect(controller.replyingTo == nil, "the composer still holds a reply to a hidden message after the visit ended")
        #expect(controller.editingMessage == nil, "the composer still holds an edit of a hidden message after the visit ended")
        #expect(!controller.composer.isEditingMessage, "the composer is still in edit mode after the visit ended")
        #expect(contextRow.isHidden, "the composer still displays the hidden message's preview after the visit ended")
        #expect(!controller.composer.text.contains(secret), "the hidden message's words stayed in the composer after the visit ended")
    }

    /// Reveals a hidden photo, opens it in the media viewer, slides its message out of the loaded
    /// window, then ends the hidden visit: the media viewer must close and stop showing the photo
    /// (Codex r1 on 41623e1c7: `endHiddenVisit` passed only loaded hidden messages as `ids`, and
    /// `revoke` intersected `openedHidden` with `ids` only, leaving the viewer open).
    @Test(.timeLimit(.minutes(1)))
    func endingAHiddenVisitClosesTheMediaViewerForAnUnloadedHiddenPhoto() async throws {
        var messages = history(60)
        // The hidden photo at the oldest edge of the window, plus another hidden text that stays
        // loaded (no media, so not in `viewerItems` / `openedHidden`) so the chat keeps its visit
        // after the photo slides out, as a longer store history does.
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

        // Reveal only the hidden photo and open it in the media viewer.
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

        // A new message slides the window so the hidden photo leaves the loaded messages.
        let theirs = incoming(91)
        screen.model.replaceHistory(Array(messages.dropFirst()) + [theirs], in: conversation)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[photoID] == nil
                && screen.controller.rows.last?.id.message == theirs.id
                && !screen.controller.measureInFlight
        }

        // End the hidden visit: the viewer must cover/close at once and clear `openedHidden`.
        controller.endHiddenVisit("background")
        #expect(viewer.view.alpha == 0, "the media viewer still shows an unloaded hidden photo after the visit ended")
        #expect(!controller.openedHidden.contains(photoID), "the unloaded hidden photo is still counted open after the visit ended")
    }

    /// In a chat with hidden messages, the person confirms a hidden visit, sends an ordinary text
    /// message during that visit, starts editing their sent message and types unsaved changes, then
    /// backgrounds the app (ending the visit): the edit must stay open with its unsaved text
    /// intact instead of wiping their draft and kicking them out of edit mode (Codex r2 on
    /// 510b4bb73: `endHiddenVisit` passes `hiddenVisit.shown` as `quoting` to `revoke`,
    /// `HiddenVisit.sent` adds ordinary sends to `shown`, and `revoke` cancels composer reply/edit
    /// context for `ids.union(quoting)`).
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

        // Confirm the hidden visit and reveal the hidden message.
        controller.hiddenVisit.confirm()
        controller.showHidden(hiddenID)
        try await settle(screen) { screen in
            screen.controller.indexByMessage[hiddenID].map { screen.controller.rows[$0].cover == nil } == true
                && !screen.controller.measureInFlight
                && screen.controller.coverMovesRunning == 0
        }

        // Send an ordinary (non-hidden) text message during the visit.
        let original = "Meet at the bridge at six"
        let sentID = try #require(send(screen, original))
        try await settle(screen) { screen in
            screen.controller.rows.last?.id.message == sentID && !screen.controller.measureInFlight
        }
        try #require(shows(screen, sentID), "sent message is visible above the composer: \(describe(screen))")

        // Start editing the ordinary sent message and type unsaved text.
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

        // End the visit (e.g. backgrounding the app): the hidden message covers, while the edit of
        // the ordinary message sent during the visit must stay open with its unsaved text.
        controller.endHiddenVisit("background")
        controller.view.layoutIfNeeded()
        #expect(controller.indexByMessage[hiddenID].map { controller.rows[$0].cover != nil } == true, "the hidden message should cover when the visit ends")
        #expect(controller.editingMessage?.id == sentID, "ending the hidden visit cancelled the edit of an ordinary message sent during it")
        #expect(controller.composer.isEditingMessage, "ending the hidden visit left edit mode for an ordinary message sent during it")
        #expect(controller.composer.text == unsaved, "ending the hidden visit lost the unsaved edit text of an ordinary message")
        #expect(!contextRow.isHidden, "ending the hidden visit hid the edit preview for an ordinary message")
    }

    /// Sending a text in a chat with nothing hidden and no hidden visit open leaves `hiddenVisit`
    /// untouched (`HiddenVisit()`), so `hiddenModelChanged()` keeps taking its fast exit instead of
    /// walking the whole history on every model change.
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

    /// In a windowed long chat, a revealed hidden message near the oldest edge slides out of the
    /// loaded window as arrivals come in while its rows are still displayed on screen (or held in
    /// `rowsAfterMenu` under an open message menu) waiting for the off-main replacement measure.
    /// When the visit ends, every displayed row, visible cell, and held row of that message must
    /// cover right away instead of staying readable until the replacement rows arrive (Codex r2 on
    /// 510b4bb73: `revoke` covered `rows` and `rowsAfterMenu` only for `ids`, the loaded hidden
    /// messages, leaving a slid-out revealed message in `quoting` alone uncovered).
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aRevealedMessageThatSlidOutCoversAtOnceWhenTheVisitEnds(menuOpen: Bool) async throws {
        var messages = history(260)
        // Near the oldest edge of the window (index 1 so an arrival under a menu can hold it in
        // `rowsAfterMenu` before later arrivals slide it out of the loaded window).
        messages[1].isHidden = true
        messages[1].text = "Hidden note near the oldest edge"
        let targetID = messages[1].id
        // Another hidden message well inside the window so the visit stays active after `targetID`
        // slides out, matching a longer store history.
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

        // Scroll to the revealed hidden message near the oldest edge so its cell is visible.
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
            // Open a message menu so an arrival populates `rowsAfterMenu` with `targetID` still
            // uncovered in the held rows.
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

        // Hold the replacement off-main measure so the slid-out message's rows stay displayed (and
        // held in `rowsAfterMenu` when a menu is open) until the visit ends.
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

        // End the hidden visit while the replacement rows have not arrived: every displayed row,
        // visible cell, and held row of the slid-out message must cover at once.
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

    /// Reading far above the end of a long chat, the person reveals a hidden message and sends
    /// before that measure finishes; the replacement measure brings both the send and a window
    /// slide: the screen must follow the newest message and show the sent bubble above the
    /// composer, not snap back to the hidden message and return to reading (Codex r1 on
    /// 41623e1c7: `followSend` did not clear `hiddenAnchor`, so `settle` restored it and set
    /// `place = .reading`).
    @Test(.timeLimit(.minutes(1)))
    func aSendWhileAHiddenRevealMeasureIsInFlightFollowsTheSend() async throws {
        var messages = history(260)
        messages[100].isHidden = true
        messages[100].text = "Hidden note far up"
        let hiddenID = messages[100].id
        let screen = try await open(messages)
        let controller = screen.controller
        try await settle(screen) { !$0.controller.measureInFlight }

        // Scroll far above the end so the hidden message is on screen.
        let hiddenIndex = try #require(controller.indexByMessage[hiddenID])
        let hiddenFrame = try #require(controller.layout.frame(at: hiddenIndex))
        let distance = controller.layout.contentHeight - hiddenFrame.midY - screen.list.bounds.height / 2
        scroll(screen, toDistanceFromEnd: distance)
        screen.list.layoutIfNeeded()
        #expect(shows(screen, hiddenID), "the hidden message is on screen")
        #expect(!controller.followsNewest, "reading far above the end")

        // Hold the reveal's measure before it applies (`hiddenAnchor` stays set on `hiddenID`).
        let gate = MeasureGate()
        controller.measureBarrierForTests = { await gate.hold() }
        defer { controller.measureBarrierForTests = nil }
        controller.hiddenVisit.confirm()
        controller.showHidden(hiddenID)
        await gate.untilReached()
        try #require(controller.hiddenAnchor == hiddenID, "the reveal anchored on the hidden message")

        // Send before that measure finishes, and slide the window as the store's answer does:
        // the reveal's measure is voided (`inputsVersion` bumped by `hiddenVisit.sent`), and the
        // replacement measure applies the slid window with the send.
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

    /// Each change to what a measure was told may show, or how: the hidden visit, a cover, a
    /// Retry's state (`ConversationViewController.inputsVersion`).
    enum MeasureInputChange: String, CaseIterable, CustomTestStringConvertible {
        /// Hide Again: the visit ends, every hidden message covers.
        case hideAgain
        /// The only hidden message slides out of the loaded window as a message comes in: nothing
        /// is left hidden here, so the visit ends (Codex review on a73b766ea).
        case visitEndsAsItsMessageLeaves
        /// Hide here on a message on screen.
        case hideHere
        /// A Hide from another device on a message on screen.
        case hideElsewhere
        /// Hide Media turned on: a photo on screen covers.
        case hideMediaOn
        /// A quote's message, not loaded, hidden on another device: only the quote covers.
        case quoteHiddenElsewhere
        /// A Retry's send failed again: "Couldn't send" stays.
        case retryFailsAgain
        /// "Hide Edits" tapped: a message's earlier versions close (Codex review on 9819fc7a6).
        case editsClosed
        /// A DM's other person renamed: a held message's "Sends when ... accepts" names them by
        /// their new name only (Codex review on 120de01ff: the name was not an input).
        case dmRenamed
        var testDescription: String { rawValue }
    }

    /// Holds one measure's answer until the test lets it go (`measureBarrierForTests`).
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
        /// Returns once a measure is held (the suite's time limit bounds the wait).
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

    /// The class rule for every input of a measure (the privacy class, lead 2026-12-11): a measure
    /// under way when what may show changes never shows its rows, whatever the change and wherever
    /// it is made; from the change on, no set of rows shows what it covers, and the rows that
    /// follow are those of the history as it shows now. The measure is held at a barrier while the
    /// change lands, so the overlap is certain on every run.
    @Test(.timeLimit(.minutes(1)), arguments: MeasureInputChange.allCases)
    func aChangeToWhatMayShowVoidsEveryMeasureUnderWay(_ change: MeasureInputChange) async throws {
        var messages = history(260)
        // A rename is a DM's (a group's held message names no one): Gabriela's, asked and not
        // accepted yet.
        let chat = change == .dmRenamed ? MessagesFixtureModel.Conversation.gabriela : conversation
        // The message the change is about: hidden and shown in this visit, or plain on screen.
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
            // Message 101 is the user's own: held until Gabriela accepts.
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
        /// What the change takes away shows in the rows now.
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
                // Read aloud too (VoiceOver's words for a footer that shows no line).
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
            // The measure under way is a message's that comes in.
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
        // shows are those it had. From the change on, no rows it shows may show what was taken.
        var exposedAfter = false
        controller.onRowsShownForTests = { _ in if exposed() { exposedAfter = true } }
        gate.release()
        try await settle(screen) { $0.controller.rows.last?.id.message == MessagesFixtureModel.id(70_050) && !$0.controller.measureInFlight }
        #expect(!exposedAfter, "rows measured before the change showed what it took away (\(change.rawValue))")
        #expect(!exposed(), "the rows shown now show what the change took away (\(change.rawValue))")
        controller.onRowsShownForTests = nil
        controller.measureBarrierForTests = nil
    }

    /// Under Hide Media, a photo that comes in covers as it arrives (`revoke`). A measure under
    /// way never showed it, uncovered or at all: its rows still show (Codex review on 9819fc7a6:
    /// voiding every measure for each covered arrival kept a busy chat's rows from showing).
    @Test(.timeLimit(.minutes(1))) func aPhotoComingInCoveredLetsTheMeasureUnderWayShow() async throws {
        let screen = try await open(history(260))
        let controller = screen.controller
        // Hide Media's own measure shows first (a measure the barrier below must not take for the
        // arrival's: the suites at 17d85fdce held it and saw neither message). A history with no
        // media shows the same with Hide Media on, and is not measured again (`HiddenPatch`): then
        // there is none to wait for, once the screen has taken the change.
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

    /// The footers of `id`'s rows.
    private func footers(_ screen: Screen, _ id: UUID) -> [String] {
        screen.controller.rows.filter { $0.id.message == id }.compactMap(\.footerText)
    }

    private func delivery(_ screen: Screen, _ id: UUID) -> ChatDelivery? {
        guard let index = screen.controller.indexByMessage[id], case .bubble(_, let bubble) = screen.controller.rows[index].row else { return nil }
        return bubble.message.delivery
    }

    /// A send taken back out of the history (cancelled, deleted after it failed): the screen stops
    /// watching it, in a short history (measured here) and in a long one (off the main thread), so
    /// no message that comes in later looks for it through the history (Codex review on
    /// 3ed2fb811: it was looked for at every arrival, all the way up).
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

    /// Retry on a failed message far up a long history (measured off the main thread), while
    /// messages come in: "Sending…" at once, "Couldn't send · Try Again" when it failed again,
    /// and its delivery once it went. The screen finds the message with each measure (Codex review
    /// on 3ed2fb811: it walked the history for it at every arrival while it stayed failed).
    @Test func aRetryFarUpALongHistorySettlesAsMessagesComeIn() async throws {
        var messages = history(260)
        // Message 101 is the user's own.
        messages[101].delivery = .failed
        let failed = messages[101]
        let screen = try await open(messages)
        screen.controller.retry(failed)
        // "Sending…" with the next rows (a long history's are measured off the main thread).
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

    /// A Retry's settle wait says "Couldn't send" while a measure begun when it was still
    /// "Sending" is under way: that older measure never takes "Couldn't send" away (Codex review
    /// on aa347c39c). The wait's end is called in the rows' own moment, before the older
    /// measure's settle, so the order is the same on every run.
    @Test func aMeasureFromBeforeAFailedRetryKeepsCouldNotSend() async throws {
        var messages = history(260)
        messages[101].delivery = .failed
        let failed = messages[101]
        let screen = try await open(messages)
        screen.controller.retry(failed)
        try await settle(screen) { self.delivery($0, failed.id) == .sending }
        try await settle(screen) { self.footers($0, failed.id).contains { $0.hasPrefix(MessagesWording.sending) } }
        var window = screen.model.messages(in: conversation)
        // A message comes in while it is still "Sending": its measure sees it so.
        window = Array(window.dropFirst()) + [incoming(47)]
        let before = window
        var ended = false
        screen.controller.onRowsShownForTests = { controller in
            guard !ended, controller.rows.last?.id.message == MessagesFixtureModel.id(70_047) else { return }
            ended = true
            // Before that measure settles its Retries: the send failed again, and the wait is over.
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
        // Every measure under way back, and the rows of the last shown.
        try await settle(screen) { !$0.controller.measureInFlight }
        #expect(
            footers(screen, failed.id).contains { $0.contains(MessagesWording.couldNotSend) },
            "an older measure took \"Couldn't send\" away: \(footers(screen, failed.id))"
        )
    }

    /// A tap on the status bar takes the history to its top: a message that comes in on the way,
    /// or after, never takes the view back to the end (Codex review on aa347c39c).
    @Test func theStatusBarsScrollToTheTopStaysThere() async throws {
        let screen = try await open(history(60))
        let list = screen.list
        let delegate: any UIScrollViewDelegate = screen.controller
        #expect(delegate.scrollViewShouldScrollToTop?(list) ?? true, "the status bar's tap scrolls")
        // UIKit's move, part of the way: a package test has no display to run its animation.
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

    /// A message comes in under a message's menu in a long history, and the menu closes: the rows
    /// held meanwhile show from a measure off the main thread, never from a plan for the whole
    /// history made on it (Codex review on d01f5bc30: the close made one, and the measure under way
    /// then made its own again there).
    @Test func rowsHeldUnderAMenuShowWithoutAPlanMadeOnTheMainThread() async throws {
        let screen = try await open(history(260))
        let list = screen.list
        // A press on a message's bubble lifts it (UIKit calls this on the long press).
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

    /// In a long group, someone reads on so their face glides to the newest message, and a new
    /// message arrives while that move is still running: the main thread must not walk the whole
    /// history to rebuild a plan for that arrival, and the arrival's row still shows once the move
    /// ends (Codex r1 on 41623e1c7: `plan.seenMoved` incremented `coverMovesRunning` even though
    /// no hidden cover moved, sending the arrival through the synchronous whole-history `apply`).
    @Test(.timeLimit(.minutes(1)))
    func anArrivalDuringAReadReceiptMoveBuildsNoWholeHistoryPlanOnTheMainThread() async throws {
        try #require(UIView.areAnimationsEnabled && !UIAccessibility.isReduceMotionEnabled, "the read-receipt spring runs")
        var messages = history(3000)
        // Message 2998 is Ivy's and 2999 is the user's: Sam's face stands on 2998, then moves to 2999.
        messages[2998].seenBy = [sam]
        let lastID = messages[2999].id
        let screen = try await open(messages)
        try await settle(screen) { !$0.controller.measureInFlight }
        // Slow the window's animations so the read-receipt spring stays running while the
        // 3,000-message arrival measures off the main thread.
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
        // Let the read-receipt move finish so any rows held by it can show.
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

    /// Photos still coming down far up a long history are not watched; one on screen is: a
    /// message that comes in costs the rows in view, not every photo on its way (Codex review on
    /// 4e1ca7328).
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
        // A message comes in: still only the one on screen.
        var window = screen.model.messages(in: conversation)
        window.append(incoming(51))
        screen.model.replaceHistory(window, in: conversation)
        try await settle(screen, until: lastRowIs(MessagesFixtureModel.id(70_051)))
        #expect(screen.controller.transferWatch.ids.isSubset(of: [onScreen]), "watched off screen: \(screen.controller.transferWatch.ids.count)")
    }

    /// Jump to Latest from far up, and someone's message comes in before the glide ends: the
    /// message places the view at the newest, and the earlier pages still go (Codex review,
    /// round 2: the cut-short glide never reported its end).
    @Test func aJumpCutShortByAnArrivalLetsTheEarlierPagesGo() async throws {
        let (screen, oldest) = try await openLongGroupReadFarUp(atDistance: 2000)
        let conversation = MessagesFixtureModel.Conversation.longGroup
        defer { screen.model.setVisible(false, conversation: conversation) }
        let last = screen.controller.rows.last?.id
        screen.controller.jumpButton.sendActions(for: .touchUpInside)
        #expect(screen.controller.followsNewest, "Jump to Latest follows")
        // The scenario's next arrival (one every 1.5 s) lands while the glide is still under way: a
        // package test has no display, so UIKit's animation never ends by itself.
        try await settle(screen) { $0.controller.rows.last?.id != last && $0.controller.indexByMessage[oldest] == nil }
        #expect(screen.model.messages(in: conversation).count <= MessagesFixtureModel.windowPage + 2, "one page again")
        #expect(abs(screen.distanceFromEnd) < 0.5, "on the newest message: \(describe(screen))")
    }

    /// Jump to Latest from far up, and the keyboard goes down before the glide ends: the view is at
    /// the newest message, and the earlier pages go (Codex review, round 3).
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

    /// Up to the top of what is loaded with the finger still down: the earlier page shows while
    /// the finger moves (only later changes wait for the release), also when the time line at the
    /// top moves to the new first message (Codex review, round 5).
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

    /// A throw still coasting, then Jump to Latest: the throw is over, and what comes in next
    /// shows (Codex review, round 5: the rows stayed held, the conversation looked frozen).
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

    /// A jump to a quoted message under way, and an earlier page comes in above: the jump goes on
    /// to where that message is now (Codex review, round 5: it kept its old offset and landed on
    /// another message).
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

    /// Following at the end, a pile of photos opens as a grid taller than the view: the view goes
    /// to the grid's top and stays there when someone writes (Codex review, round 5: it still
    /// followed, and the next message pulled the grid away).
    @Test func aGridOpenedAtTheEndStaysWhenAMessageComes() async throws {
        var messages = history(60)
        var pile = ChatMessage(id: MessagesFixtureModel.id(71_300), sender: sam, isOwn: false, text: "", date: Date())
        pile.media = (0..<10).map { ChatMedia(id: "pile/\($0)", index: $0, kind: .photo, aspect: 1) }
        messages.append(pile)
        let screen = try await open(messages)
        let pileHeight = try #require(screen.controller.rows.last?.height)
        // The grid's rows are measured off the main thread, then the reveal glides to its top.
        screen.controller.openStackForTests(pile.id)
        try await settle(screen) { $0.controller.lastScrollTarget != nil && !$0.controller.measureInFlight }
        let opened = "glide \(screen.controller.scrollAnimates) target \(screen.controller.lastScrollTarget ?? .nan) follows \(screen.controller.followsNewest) \(describe(screen))"
        // The glide to the grid's top lands; where the view stands is decided there.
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

    /// In a long chat (measured off the main thread) a pile of photos opens, and the finger takes
    /// the history before the grid's rows show: the grid's reveal does not pull the history from
    /// under the finger (Codex review, round 7).
    @Test func aGridRevealWaitingGivesWayToTheFinger() async throws {
        var messages = history(260)
        var pile = ChatMessage(id: MessagesFixtureModel.id(71_400), sender: sam, isOwn: false, text: "", date: Date())
        pile.media = (0..<10).map { ChatMedia(id: "pile/\($0)", index: $0, kind: .photo, aspect: 1) }
        messages.insert(pile, at: 240)
        let screen = try await open(messages)
        let pileIndex = try #require(screen.controller.indexByMessage[pile.id])
        let pileHeight = screen.controller.rows[pileIndex].height
        // The pile's top under the header: a reveal would move the history to it.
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

    /// In a long chat a pile of photos near the end opens, and the user sends before the grid's
    /// rows show: the send is the newer wish, so the grid's reveal does not take the view from it
    /// (Codex review, round 9).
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

    /// Jump to Latest from far up, caught by the finger on its way and let go a little further:
    /// the view stays where the person stopped it, reading (Codex review, round 9: the release
    /// counted the jump as following and glided to the end again).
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

    /// The finger holds the history a little above the newest message while someone types, and
    /// their bubble leaves with no message: the rows under the finger stay put (Codex review,
    /// round 9: the bubble's room closing moved them). Held right at the end, a real drag keeps the
    /// offset past the shorter end until the release; a package test's drag is not UIKit's, which
    /// pulls the offset back itself, so the test holds it where nothing must move.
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

    /// A still finger holds the history at its very end (the bottom limit) while someone types, and
    /// their bubble leaves with no message: UIKit's animated clamp for the shorter content is
    /// cancelled, so neither the offset nor the row at the eye drifts over the following 0.6 s.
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
        // Watch the history for 0.6 s after the hide for any drift.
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

    /// The finger pulls the history past its top (a rubber band) and a message comes in: the
    /// offset stays where the finger holds it (Codex review, round 9: it was clamped to the top).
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

    /// A jump to a quoted message on its way, then a pile of photos opens in view: the grid is the
    /// newer wish, the jump is over, and a later change does not start it again (Codex review,
    /// round 10).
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

    /// Sent while reading above, and the store's answer brings the send with a burst of messages
    /// taller than the view: the send is what shows, at the top, not pushed away by what came
    /// with it (Codex review, round 11).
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

    /// The finger holds the history at the newest message, someone starts typing (the bubble's
    /// room comes below), then the finger drags the keyboard down. The bubble's room counts as
    /// history under the composer: near the end the history rides the composer as far under it as
    /// it is with the bubble; further, what is under the finger stays put (Codex review, round
    /// 11: the distance from before the bubble was used).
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

    /// The perf test's worst case holds what it claims: the screen opened on `scrollDeep` shows
    /// all 3,000 messages, and still does after a scroll comes to rest at the newest (Codex
    /// review, round 9 and the round on 2f6b19b98: the open let the pages go before the first
    /// swipe).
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
        // Half a page in: each message that comes in (one every 1.5 s) slides the window of 3,000
        // by one, so the very first leaves whatever the screen does.
        let oldest = MessagesFixtureModel.id(200_000 + MessagesFixtureModel.windowPage / 2)
        try await settle(screen) { $0.controller.indexByMessage[oldest] != nil }
        scroll(screen, toDistanceFromEnd: 0)
        try await settle(screen) { _ in true }
        #expect(screen.controller.indexByMessage[oldest] != nil, "the open or a rest at the newest let the pages go")
        #expect(screen.model.messages(in: conversation).count >= 3000)
    }

    /// The newest message grows after it showed (reactions, "Edited"): it stays whole.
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

    /// Past `FixedChoices.messagesMeasureOnMainLimit` (just over the limit, a typical 60-message
    /// chat, and `FixedChoices.messagesMeasureWindow`), an arrival at the newest measures off the
    /// main thread, shows above the composer, keeps the place on `.newest`, and does not jump the
    /// first visible message row (lead ruling, 2026-12-13). Proves the actual thread inside the
    /// detached measure work (`lastMeasureRanOnMainForTests`), not only dispatch counters, so a
    /// regression that ran arrival measuring on the main thread and hitched scrolling cannot pass
    /// falsely (Codex r2 on 510b4bb73).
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

    /// Opening a chat measures its first rows (up to `FixedChoices.messagesMeasureWindow`) on the
    /// main thread so the first frame is never blank; longer histories measure the rest off it.
    /// Confirms the actual thread via `lastMeasureRanOnMainForTests` (Codex r2 on 510b4bb73).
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

    /// Sending in a 60-message chat while reading a little above the end measures off the main
    /// thread (`FixedChoices.messagesMeasureOnMainLimit`), brings the sent bubble above the
    /// composer, and follows the newest message.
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

    /// Tapping Send in a chat (short or 3,000 messages long) leaves the person's own bubble
    /// missing until the whole loaded window finishes measuring off the main thread instead of
    /// showing at once above the composer (lead, 2026-12-13). If the sent row is missing from
    /// `indexByMessage`, maps to another message, or lays out outside the visible viewport under
    /// the composer, the person still cannot see their bubble right after tapping Send (Codex r3
    /// on 95c03ee67).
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

        // Hold every off-main measure until the end of the test.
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

    /// The send-tail fast path produces the exact same row ids, kinds and heights as the
    /// whole-window off-main measure that follows it, with zero offset shift when the window's
    /// measure lands — both for a send continuing the last run and for a send starting a new
    /// day/time group past `FixedChoices.messagesTimeBreakSeconds`. If the fast tail disagrees
    /// with the full window on bubble status, run boundaries, or footer text, the previous
    /// bubble's "Delivered" footer or run tail flickers and flips when the off-main measure lands
    /// (Codex r3 on 95c03ee67).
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
            // Message 59 is the user's own: give it a `.delivered` footer so the send must clear
            // its footer and update its run-end state identically in both paths.
            messages[59].delivery = .delivered
            if startsNewGroup {
                // Strictly older than `FixedChoices.messagesTimeBreakSeconds` before any `Date()`
                // a send creates, so `ChatTimeline` inserts a time/day separator for the send.
                let base = min(Date(), MessagesFixtureModel.referenceNow)
                let lastDate = base.addingTimeInterval(-(FixedChoices.messagesTimeBreakSeconds + 600))
                for index in messages.indices {
                    messages[index].date = lastDate.addingTimeInterval(-90 * Double(messages.count - 1 - index))
                }
            } else {
                // Past `Date()` and the fixture clock, and away from midnight, so
                // `MessagesFixtureModel.send`'s `max(Date(), newest + 1)` lands 1 s after
                // `messages[59]` on the same day.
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

            // Hold the off-main whole-window measure until after the fast rows are recorded.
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

    /// Sending a message while an earlier edit's off-main measure is still in flight shows the
    /// new bubble beside the edited message's stale pre-edit text until the replacement measure
    /// lands (Codex r3 on 95c03ee67).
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

        // Hold every off-main measure until after the send is checked under the gate.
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

    /// `reveal(fromGallery:)` for a message only in an earlier page loads pages until it arrives,
    /// stops at the first match (never spinning `0..<.max` after `found != nil`), runs `then` and
    /// `finally` once each, and lands with the message on screen.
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

    /// A quote search waiting on an earlier page gives way when `reveal(fromGallery:)` is called
    /// for a loaded message (even while its rows are still being measured): the view ends on the
    /// gallery's message (the newest intent), and `finally` runs once.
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
