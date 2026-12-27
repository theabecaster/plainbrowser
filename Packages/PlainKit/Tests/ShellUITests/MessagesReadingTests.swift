#if canImport(UIKit) && DEBUG
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
@testable import Messages
@testable import ShellUI
@testable import Storage
import Testing
import UIKit
import WebEngine

/// A chat that comes on screen is read, whichever way it came there, and one that left counts
/// nowhere: a screen that stayed counted left every later message of that chat unread until Plain
/// was opened again (owner, 2026-12-23).
///
/// Inside `PaneGateTests`, so they run one at a time (`.serialized`, `.ownMessages`): both put a
/// model of their own in `MessagesEntry`, which the whole process shares.
extension PaneGateTests {
@MainActor
@Suite(.serialized) struct MessagesReadingTests {
    /// One window on the made-up Messages, with the real count of the screens showing each chat.
    @MainActor private final class Screen {
        let backend = PreviewBackend(signedIn: true)
        let service: MessagesService
        let model: MessagesServiceModel
        let browser: BrowserViewController
        let window: BrowserWindow
        private let before = (model: MessagesEntry.debugModelOverride, service: MessagesEntry.service)

        init(wide: Bool = false) async throws {
            service = MessagesService(backend: backend)
            model = MessagesServiceModel(service: service, defaults: UserDefaults(suiteName: "plain.test.reading.\(UUID())")!)
            MessagesEntry.debugModelOverride = model
            MessagesEntry.service = nil
            let database = try AppDatabase.inMemory()
            let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
            let data = LiveAddressBarData()
            browser = BrowserViewController(
                session: BrowserSession(database: { database }, stores: stores, tabStates: nil), data: data,
                sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
            )
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            window = scene.map { BrowserWindow(windowScene: $0) } ?? BrowserWindow(frame: .zero)
            window.rootViewController = browser
            size(wide: wide)
            window.makeKeyAndVisible()
            size(wide: wide)
            let model = model
            await MessagesReadingTests.until("the chats") { model.conversations.count >= 2 }
            // The launch puts its own tab on screen, which closes a post: the app opens no chat before it.
            let browser = browser
            await MessagesReadingTests.until("the launch") { browser.canOpenMessages }
            await settle()
        }

        /// Folded or not: the pane beside the page only where it is wide.
        func size(wide: Bool) {
            size(wide ? CGSize(width: 951, height: 669) : CGSize(width: 402, height: 874), wide ? .regular : .compact)
        }

        func size(_ size: CGSize, _ width: UIUserInterfaceSizeClass) {
            window.frame = CGRect(origin: .zero, size: size)
            browser.view.frame = window.bounds
            browser.traitOverrides.horizontalSizeClass = width
            browser.traitOverrides.verticalSizeClass = .regular
            browser.updateTraitsIfNeeded()
            browser.updateDuoLayout()
            browser.view.layoutIfNeeded()
        }

        func showing(_ chat: UUID) -> Int { model.screensShowing[chat]?.count ?? 0 }
        /// A message comes for `chat`: whether its notice may show, by the app's own rule and word.
        func noticeShows(for chat: UUID) -> Bool {
            let id = chat.uuidString.lowercased()
            let push = InAppPush(
                identifier: "reading", category: NotificationChoices.category, title: "Ana", body: "Here?", sounds: true, thread: id,
                userInfo: [NotificationChoices.conversationKey: id], deliveredAt: Date()
            )
            return InAppNoticeRules.notice(for: push, app: .init(account: "test", conversation: id, isOnScreen: service.isVisible(id))) != nil
        }
        func say(_ visible: Bool, _ chat: UUID, _ screen: UUID) { model.setVisible(visible, conversation: chat, screen: screen) }
        /// How often the engine heard that `chat` is on screen: each time it reads it.
        func opened(_ chat: UUID) async -> Int {
            // What the service said is on its way in tasks: they run first.
            for _ in 0..<3 { await Task { @MainActor in _ = await backend.draft(conversationID: "") }.value }
            return await backend.visibilityCallsForTests.filter { $0.visible && $0.conversationID == chat.uuidString.lowercased() }.count
        }

        /// Every word the engine heard about `chat`.
        func said(_ chat: UUID) async -> [Bool] {
            _ = await opened(chat)
            return await backend.visibilityCallsForTests.filter { $0.conversationID == chat.uuidString.lowercased() }.map(\.visible)
        }

        /// UIKit's moves have ended: a pause, for what must not be there after it.
        func settle(_ seconds: Double = 0.8) async {
            try? await Task.sleep(for: .seconds(seconds))
            window.layoutIfNeeded()
        }

        /// The post just asked for has landed: its zoom, or its fade beside the pane, is over.
        func postLands() async {
            await MessagesReadingTests.until("the post on screen") {
                self.browser.messagesUI.zoom == nil && self.browser.messagesUI.viewer.rules.phase == .shown
            }
        }

        /// The post is gone, its zoom with it.
        func postLeaves() async {
            await MessagesReadingTests.until("the post gone") {
                self.browser.messagesUI.zoom == nil && !self.browser.isShowingPostViewer
            }
        }

        func tap(_ chat: UUID) {
            browser.openMessagesFromNotification(conversationID: chat.uuidString.lowercased(), cause: .late(browser.sidePaneTicket(), door: "notification"))
        }

        func hold(_ chat: UUID) throws -> InAppNoticeHeld {
            let messages = try #require(browser.makeMessagesController(style: .held))
            let held = InAppNoticeHeld(
                messages: messages, model: model, conversation: chat, from: CGRect(x: 8, y: 66, width: 386, height: 72), isPrivate: false
            )
            #expect(held.show(over: browser))
            return held
        }

        var pane: MessagesViewController? { browser.sidePaneUI.controller?.messages }
        func leave() { _ = browser.setMessagesOpen(false, motion: .animated, cause: .user) }

        func end() {
            browser.presentedViewController?.dismiss(animated: false)
            browser.messagesUI.surfaceDriver.jump(to: 0)
            browser.sidePaneUI.divider?.cancel(relayout: false)
            window.isHidden = true
            window.rootViewController = nil
            MessagesEntry.debugModelOverride = before.model
            MessagesEntry.service = before.service
        }
    }

    private static func until(_ what: String, _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        if !condition() { Issue.record("waited 30 s for \(what)") }
    }

    /// A screen that never said it left: the next opening reads the chat all the same.
    @Test func aScreenLeftBehindStopsNoReading() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id, lost = UUID()
        s.say(true, chat, lost)
        let before = await s.opened(chat)
        #expect(before == 1)
        for n in 1...2 {
            let screen = UUID()
            s.say(true, chat, screen)
            #expect(await s.opened(chat) == before + n, "opening \(n) read nothing")
            s.say(false, chat, screen)
        }
    }

    /// Its window goes to the background and comes back, the chat open: away it shows nothing (a
    /// second window may keep Plain active), and back it is read again.
    @Test(.ownMotion) func aWindowAwayShowsNothing() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle()
        let scene = try #require(s.window.windowScene), before = await s.opened(chat)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        #expect(s.showing(chat) == 0)
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        #expect(s.showing(chat) == 1)
        #expect(await s.opened(chat) == before + 1)
    }

    /// The return comes while a fold has the chat in no window: it is read once it is back in it.
    @Test(.ownMotion) func aReturnDuringAFoldIsHeard() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        let host = MessagesViewController(model: s.model, style: .held)
        let screen = ConversationViewController(conversation: chat, model: s.model, host: host, showsBack: false), quiet = Quiet()
        quiet.addChild(screen)
        quiet.view.addSubview(screen.view)
        screen.didMove(toParent: quiet)
        s.window.addSubview(quiet.view)
        screen.beginAppearanceTransition(true, animated: false)
        screen.endAppearanceTransition()
        await s.settle()
        #expect(s.showing(chat) == 1)
        let scene = try #require(s.window.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        #expect(s.showing(chat) == 0)
        quiet.view.removeFromSuperview()
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        s.window.addSubview(quiet.view)
        await s.settle()
        #expect(s.showing(chat) == 1)
        quiet.view.removeFromSuperview()
    }

    /// Back from a post on the closed Duo, let go or overtaken by Messages itself: the chat counts
    /// exactly while Messages is what shows.
    @Test func anInterruptedBackLeavesNoChatUnread() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id, tabs = s.browser.session.tabs
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        s.leave()
        await Self.until("the chat gone") { s.showing(chat) == 0 }
        await s.settle(1.2)
        let post = tabs.newTab(url: URL(string: "https://example.com/post")!)
        s.browser.show(post)
        MessagesEntry.openers[post.id] = MessagesOpener(conversation: chat, message: UUID())
        defer { MessagesEntry.openers[post.id] = nil }
        await s.settle()
        for overtaken in [false, true] {
            _ = try #require(s.browser.messagesBeginBack(post), "no Back ran: this proves nothing")
            let generation = s.browser.messagesUI.zoomGeneration
            #expect(s.showing(chat) == 0, "under the page it is read by nobody")
            if overtaken {
                s.tap(chat)
                await s.settle(1.2)
            }
            if s.browser.messagesUI.zoom != nil { s.browser.messagesBackEnded(at: .page, tab: post, generation: generation) }
            if !overtaken {
                await s.settle()
                #expect(s.showing(chat) == 0)
            }
            s.tap(chat)
            await Self.until("overtaken \(overtaken): the chat on screen") { s.showing(chat) == 1 }
            #expect(s.service.isVisible(chat.uuidString))
            #expect(!s.noticeShows(for: chat))
            s.leave()
            await Self.until("the chat gone") { s.showing(chat) == 0 }
            await s.settle(1.2)
        }
    }

    /// A screen kept by something and out of sight, though UIKit never said that it left: a message
    /// that comes now is nobody's to read.
    @Test(arguments: [false, true]) func aScreenOutOfSightReadsNothing(leavesItsNavigation: Bool) async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        let host = MessagesViewController(model: s.model, style: .held)
        let screen = ConversationViewController(conversation: chat, model: s.model, host: host, showsBack: false)
        let navigation = UINavigationController(rootViewController: screen), quiet = Quiet()
        quiet.addChild(navigation)
        navigation.view.frame = s.window.bounds
        quiet.view.addSubview(navigation.view)
        navigation.didMove(toParent: quiet)
        s.window.addSubview(quiet.view)
        screen.beginAppearanceTransition(true, animated: false)
        screen.endAppearanceTransition()
        await s.settle()
        #expect(s.showing(chat) == 1)
        if leavesItsNavigation { navigation.setViewControllers([UIViewController()], animated: false) } else { quiet.view.removeFromSuperview() }
        await s.settle()
        #expect(screen.isShowing, "UIKit's word that it left got through: this proves nothing")
        #expect(s.showing(chat) == 0)
        // The engine heard that nothing shows it: what arrives then stays unread (`OnScreenReadTests`).
        _ = await s.opened(chat)
        #expect(await s.backend.visibilityCallsForTests.last { $0.conversationID == chat.uuidString.lowercased() }?.visible == false)
        quiet.view.removeFromSuperview()
    }

    /// Taken out of its window and put back in one pass, as a fold or a turn may: nothing is said and
    /// nothing is read again.
    @Test func aScreenMovedInOnePassSaysNothing() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        let host = MessagesViewController(model: s.model, style: .held)
        let screen = ConversationViewController(conversation: chat, model: s.model, host: host, showsBack: false), quiet = Quiet()
        quiet.addChild(screen)
        quiet.view.addSubview(screen.view)
        screen.didMove(toParent: quiet)
        s.window.addSubview(quiet.view)
        screen.beginAppearanceTransition(true, animated: false)
        screen.endAppearanceTransition()
        await s.settle()
        let before = await s.said(chat)
        #expect(before == [true])
        quiet.view.removeFromSuperview()
        s.window.addSubview(quiet.view)
        await s.settle()
        #expect(s.showing(chat) == 1)
        #expect(await s.said(chat) == before)
        quiet.view.removeFromSuperview()
    }

    /// The edge swipe's states, with no finger.
    private final class StubEdgePan: UIScreenEdgePanGestureRecognizer {
        var stub = UIGestureRecognizer.State.possible
        override var state: UIGestureRecognizer.State {
            get { stub }
            set { stub = newValue }
        }
        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: -60, y: 0) }
        override func velocity(in view: UIView?) -> CGPoint { .zero }
    }

    /// Its children never hear from UIKit that they came or left.
    private final class Quiet: UIViewController {
        override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
    }

    /// A screen that says it twice counts once, and one word is enough to leave.
    @Test func aScreenCountsOnce() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id, screen = UUID()
        s.say(true, chat, screen)
        s.say(true, chat, screen)
        #expect(s.showing(chat) == 1)
        s.say(false, chat, screen)
        #expect(s.showing(chat) == 0)
    }

    /// A screen let go before UIKit said that it left takes its place with it.
    @Test func aScreenThatIsGoneShowsNothing() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        let host = MessagesViewController(model: s.model, style: .held)
        weak var gone: ConversationViewController?
        autoreleasepool {
            let screen = ConversationViewController(conversation: chat, model: s.model, host: host, showsBack: false)
            // Its view outlives it there.
            s.window.addSubview(screen.view)
            screen.beginAppearanceTransition(true, animated: false)
            screen.endAppearanceTransition()
            #expect(s.showing(chat) == 1)
            gone = screen
        }
        await Self.until("the screen to go") { gone == nil }
        await s.settle(0.1)
        #expect(s.showing(chat) == 0)
    }

    /// A post fills the window over its chat, opened there or brought there by a fold: what comes is
    /// not read, and gives its notice. Closed, the chat is read again (owner, 2026-12-23).
    @Test(arguments: [false, true]) func aChatUnderAPostReadsNothing(folded: Bool) async throws {
        let s = try await Screen(wide: folded)
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let from = try #require(folded ? s.pane : s.browser.messagesUI.surface)
        #expect(s.browser.openPostViewer(Self.post(in: chat), from: from, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        if folded {
            #expect(s.showing(chat) == 1, "beside the post the chat is on screen")
            s.size(wide: false)
            await s.settle(1.2)
        }
        #expect(s.browser.isShowingPostViewer, "no post is open: this proves nothing")
        #expect(s.showing(chat) == 0, "read under the post")
        #expect(!s.service.isVisible(chat.uuidString))
        #expect(s.noticeShows(for: chat), "its notice is kept back")
        #expect(await s.said(chat) == [true, false], "it was read on the way")
        s.browser.closePostViewer()
        await Self.until("the chat on screen again") { s.showing(chat) == 1 }
        #expect(!s.noticeShows(for: chat))
        #expect(await s.said(chat) == [true, false, true])
    }

    /// Covered is not left: hidden messages shown on this visit stay shown under a post, and
    /// leaving the chat still ends the visit.
    @Test func aPostKeepsTheHiddenVisit() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let surface = try #require(s.browser.messagesUI.surface)
        let screen = try #require(surface.openConversationControllerForTests)
        // A hidden message, shown: a visit with none closes by itself.
        let raw = s.model.messages(in: chat), secret = try #require(raw.first(where: HiddenMessages.canHide)).id
        screen.hiddenVisit.hide(secret)
        screen.hiddenVisit.confirm()
        screen.hiddenVisit.show([secret], in: raw)
        await s.settle(0.3)
        #expect(screen.hiddenVisit.mayShow && screen.hiddenVisit.shown == [secret], "nothing hidden shows: this proves nothing")
        #expect(s.browser.openPostViewer(Self.post(in: chat), from: surface, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        #expect(s.browser.isShowingPostViewer, "no post is open: this proves nothing")
        #expect(s.showing(chat) == 0, "read under the post")
        #expect(screen.hiddenVisit.mayShow && screen.hiddenVisit.shown == [secret], "the post ended the visit")
        s.browser.closePostViewer()
        await Self.until("the chat on screen again") { s.showing(chat) == 1 }
        #expect(screen.hiddenVisit.mayShow && screen.hiddenVisit.shown == [secret], "the way back ended the visit")
        s.leave()
        await Self.until("the chat gone") { s.showing(chat) == 0 }
        #expect(!screen.hiddenVisit.mayShow && screen.hiddenVisit.shown.isEmpty, "leaving kept the visit")
    }

    /// The post goes because its chat is left in the same moment (its page becomes a tab, or a
    /// notification asks for another chat): the chat left behind is not read on the way.
    @Test(arguments: ["tab", "other"]) func aChatLeftFromAPostIsNotRead(_ way: String) async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id, other = s.model.conversations[1].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let surface = try #require(s.browser.messagesUI.surface)
        #expect(s.browser.openPostViewer(Self.post(in: chat), from: surface, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        #expect(await s.said(chat) == [true, false], "no post covers the chat: this proves nothing")
        if way == "tab" { #expect(s.browser.promotePostViewer(cause: .user)) } else { s.tap(other) }
        await s.postLeaves()
        if way == "other" { await Self.until("the other chat on screen") { s.showing(other) == 1 } }
        await s.settle(1.2)
        #expect(!s.browser.isShowingPostViewer)
        #expect(await s.said(chat) == [true, false], "it was read on its way out")
        #expect(s.showing(chat) == 0)
        #expect(s.showing(other) == (way == "tab" ? 0 : 1))
        // Back in the chat, it is read again.
        s.tap(chat)
        await Self.until("the chat on screen again") { s.showing(chat) == 1 }
    }

    /// The covered chat's own notice, held, can write its draft: that text stays, whether the post
    /// closes or the chat is left from it.
    @Test(arguments: ["close", "tab", "lastWord"]) func aDraftWrittenUnderAPostStays(_ way: String) async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let surface = try #require(s.browser.messagesUI.surface)
        let screen = try #require(surface.openConversationControllerForTests)
        screen.composer.setText("before", mentions: [], people: [])
        #expect(s.browser.openPostViewer(Self.post(in: chat), from: surface, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        #expect(s.model.draft(in: chat) == "before", "the draft was not kept as the post came")
        if way == "lastWord" {
            // The keyboard's last word comes in this field, and the chat is left at once.
            screen.composer.textView.text = "newer"
            screen.composer.textChanged(byHand: true)
        } else {
            s.model.setDraft("newer", mentions: [], in: chat)
        }
        if way != "close" { #expect(s.browser.promotePostViewer(cause: .user)) } else { s.browser.closePostViewer() }
        await s.postLeaves()
        await s.settle(1.5)
        #expect(!s.browser.isShowingPostViewer)
        #expect(s.model.draft(in: chat) == "newer", "the older text came back over it")
        #expect(screen.composer.text == "newer")
    }

    /// A card asked for beside the chat and answered only after a fold opens its post behind the
    /// full window's Messages: the chat is what shows, and is read.
    @Test func aLatePostBehindTheChatCoversNothing() async throws {
        let s = try await Screen(wide: true)
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let pane = try #require(s.pane)
        s.size(wide: false)
        await s.settle(1.2)
        #expect(s.browser.openPostViewer(Self.post(in: chat), from: pane, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        #expect(s.browser.isShowingPostViewer && !s.browser.postViewerCoversTheBar, "the post is not behind the chat: this proves nothing")
        #expect(s.showing(chat) == 1, "the chat that shows is not read")
        #expect(!s.noticeShows(for: chat))
        s.browser.dismissPostViewer()
    }

    /// After an unfold the full window's chat is kept out of sight with its older text: a post
    /// opened beside the pane never saves it over the pane's.
    @Test func aPostBesideThePaneKeepsItsDraft() async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let old = try #require(s.browser.messagesUI.surface?.openConversationControllerForTests)
        old.composer.setText("older", mentions: [], people: [])
        s.size(wide: true)
        await s.settle(1.2)
        let pane = try #require(s.pane), screen = try #require(pane.openConversationControllerForTests)
        #expect(screen.composer.text == "older", "the draft did not follow the unfold")
        screen.composer.setText("newer", mentions: [], people: [])
        s.model.setDraft("newer", mentions: [], in: chat)
        #expect(s.browser.openPostViewer(Self.post(in: chat), from: pane, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        #expect(s.browser.isShowingPostViewer && s.browser.isMessagesInPane, "no post beside the pane: this proves nothing")
        #expect(s.model.draft(in: chat) == "newer", "the older text was saved over it")
        #expect(screen.composer.text == "newer")
        s.browser.dismissPostViewer()
    }

    /// The app goes to the background with a post over the chat and comes back: nothing under it is
    /// read, also when the post goes with its hidden message's visit; then the chat reads again.
    @Test(.ownMotion, arguments: [false, true]) func theBackgroundUnderAPostReadsNothing(hidden: Bool) async throws {
        let s = try await Screen()
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        let surface = try #require(s.browser.messagesUI.surface)
        let screen = try #require(surface.openConversationControllerForTests)
        let raw = s.model.messages(in: chat), message = try #require(raw.first(where: HiddenMessages.canHide)), card = message.id
        // As a tap on its card does.
        screen.noteOpened(message)
        if hidden {
            screen.hiddenVisit.hide(card)
            screen.hiddenVisit.confirm()
            screen.hiddenVisit.show([card], in: raw)
        }
        #expect(s.browser.openPostViewer(Self.post(in: chat, message: card), from: surface, cause: .user))
        await s.postLands()
        await s.settle(1.2)
        #expect(await s.said(chat) == [true, false], "no post covers the chat: this proves nothing")
        let scene = try #require(s.window.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        #expect(s.browser.isShowingPostViewer == !hidden, "a hidden message's post goes with its visit, another stays")
        await s.settle(0.3)
        #expect(await s.said(chat) == [true, false], "read on the way to the background")
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        await s.settle(0.3)
        if !hidden {
            #expect(await s.said(chat) == [true, false], "read under the post, back from the background")
            s.browser.closePostViewer()
        }
        await Self.until("the chat on screen again") { s.showing(chat) == 1 }
        #expect(await s.said(chat) == [true, false, true])
    }

    private static func post(in chat: UUID, message: UUID = UUID()) -> MessagesPost {
        MessagesPost(conversation: chat, message: message, card: PostCard(
            url: URL(string: "https://www.instagram.com/p/reading/")!, platform: .instagram, authorName: nil, handle: nil, caption: nil, title: "Post",
            imageAspect: nil, isVideo: false, durationSeconds: nil
        ))
    }

    /// A notification tapped after an unfold, before Messages has followed the layout into the
    /// pane: what the tap asked for shows, never the chat the folded screen held.
    @Test(arguments: ["chat", "message", "list", "zoom"], [false, true])
    func aTapJustAfterAnUnfoldWins(_ ask: String, paneHeldIt: Bool) async throws {
        let s = try await Screen(wide: paneHeldIt)
        defer { s.end() }
        let old = s.model.conversations[0].id, new = s.model.conversations[1].id
        s.tap(old)
        await Self.until("the chat on screen") { s.showing(old) == 1 }
        await s.settle(1.2)
        if paneHeldIt {
            s.size(wide: false)
            await s.settle(1.2)
            #expect(s.showing(old) == 1, "the fold lost the chat")
        }
        let before = await s.said(old)
        if ask == "zoom" {
            // A post's zoom holds Messages back longer: the tap comes while it runs.
            let surface = try #require(s.browser.messagesUI.surface)
            #expect(s.browser.openPostViewer(Self.post(in: old), from: surface, cause: .user))
        }
        s.size(wide: true)
        #expect(s.browser.messagesSurfaceHoldsMessages, "Messages has followed already: this proves nothing")
        s.browser.openMessagesFromNotification(
            conversationID: ask == "list" ? nil : new.uuidString.lowercased(),
            messageID: ask == "message" ? UUID().uuidString.lowercased() : nil,
            cause: .late(s.browser.sidePaneTicket(), door: "notification")
        )
        await s.settle(1.5)
        #expect(s.browser.isMessagesInPane, "the pane is not what shows: this proves nothing")
        #expect(!s.browser.messagesSurfaceHoldsMessages)
        #expect(s.pane?.openConversation == (ask == "list" ? nil : new), "the old chat came back over what was asked for")
        #expect(s.showing(old) == 0)
        #expect(await s.said(old) == before + [false], "the old chat was read again")
        #expect(s.showing(new) == (ask == "list" ? 0 : 1))
        if ask != "list" { #expect(!s.noticeShows(for: new)) }
    }

    /// The pane's chat, out of sight since the fold, goes as another is asked for: its older text
    /// is never saved over the draft written on the folded screen.
    @Test(arguments: ["justUnfolded", "settled"]) func aDraftOfTheFoldedScreenStays(_ when: String) async throws {
        let s = try await Screen(wide: true)
        defer { s.end() }
        let chat = s.model.conversations[0].id, other = s.model.conversations[1].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle(1.2)
        s.size(wide: false)
        await s.settle(1.2)
        let screen = try #require(s.browser.messagesUI.surface?.openConversationControllerForTests)
        #expect(screen.conversationID == chat)
        screen.composer.setText("newer", mentions: [], people: [])
        if when == "settled" { s.tap(other); await s.settle(1.2) }
        s.size(wide: true)
        if when == "justUnfolded" { s.tap(other) }
        await s.settle(1.5)
        #expect(s.browser.isMessagesInPane && s.pane?.openConversation == other, "the other chat is not in the pane: this proves nothing")
        #expect(s.model.draft(in: chat) == "newer", "the older text was saved over it")
    }

    /// Not here: over a sheet (UIKit puts none up in this test's window).
    enum Way: String, CaseIterable {
        case tap, tapTwice, tapHiddenSame, tapHiddenOther, tapWhileOtherPushes, tapWhileBack, tapWhileLeaving
        case holdClose, holdOpen, holdOpenHiddenSame, holdCloseAtOnce, holdOpenAtOnce
        case leaveWhileBack, listAndBack, foldOpen, unfoldOpen, switcher
        case paneAgain, paneAgainOther, paneAgainPad, paneFoldUnfold, paneSectionAndBack, paneOtherSectionFirst, paneSwitcher
        case paneAgainList, paneListFirst, paneFoldOtherUnfold, paneSwitcherFold, paneDivider, paneDividerTurned, paneEdgeSwipeCancelled
        case paneSwitcherOther, paneUnfoldUnderPost
        var isWide: Bool { self == .foldOpen || rawValue.hasPrefix("pane") }
        /// A tap on the sticker or on the system's notification: one way in.
        static let taps = allCases.filter { $0.rawValue.hasPrefix("tap") }
        static let others = allCases.filter { !$0.rawValue.hasPrefix("tap") }
    }

    @Test(arguments: Way.taps) func noTapLeavesAScreenCounted(_ way: Way) async throws { try await walk(way) }
    /// `.ownMotion`: one of them turns Reduce Motion on, for the whole process.
    @Test(.ownMotion, arguments: Way.others) func noScreenStaysCounted(_ way: Way) async throws { try await walk(way) }

    /// The pane asked again for what it shows, and laid out again: nothing new is said or read.
    @Test func aPaneAlreadyShownSaysNothingAgain() async throws {
        let s = try await Screen(wide: true)
        defer { s.end() }
        let chat = s.model.conversations[0].id
        s.tap(chat)
        await Self.until("the chat on screen") { s.showing(chat) == 1 }
        await s.settle()
        let before = await s.said(chat)
        s.browser.openSidePane(.messages, cause: .user)
        s.browser.updateDuoLayout()
        s.size(wide: true)
        await s.settle()
        #expect(await s.said(chat) == before)
    }

    private func walk(_ way: Way) async throws {
        let s = try await Screen(wide: way.isWide)
        defer { s.end() }
        if way == .paneAgainPad { s.size(CGSize(width: 1180, height: 820), .regular); await s.settle() }
        let a = s.model.conversations[0].id, b = s.model.conversations[1].id
        func surface() throws -> MessagesViewController { try #require(s.browser.messagesUI.surface) }
        func note(_ what: String) { print("READING \(way) \(what): a \(s.showing(a)) b \(s.showing(b))") }
        switch way {
        case .tap: s.tap(a)
        case .tapTwice: s.tap(a); s.tap(a)
        case .tapHiddenSame: s.tap(a); await s.settle(); s.leave(); await s.settle(); note("hidden"); s.tap(a)
        case .tapHiddenOther: s.tap(b); await s.settle(); s.leave(); await s.settle(); note("hidden"); s.tap(a)
        case .tapWhileOtherPushes:
            _ = s.browser.showMessages(cause: .user); await s.settle()
            try surface().open(b, animated: true); await s.settle(0.1); note("pushing"); s.tap(a)
        case .tapWhileBack:
            s.tap(b); await s.settle()
            try surface().showList(animated: true); await s.settle(0.1); note("popping"); s.tap(a)
        case .tapWhileLeaving: s.tap(b); await s.settle(); s.leave(); await s.settle(0.1); s.tap(a)
        case .holdClose: let held = try s.hold(a); await s.settle(); note("held"); held.close()
        case .holdCloseAtOnce: try s.hold(a).close()
        case .holdOpen: let held = try s.hold(a); await s.settle(); note("held"); held.close { s.tap(a) }
        case .holdOpenAtOnce: try s.hold(a).close { s.tap(a) }
        case .holdOpenHiddenSame:
            s.tap(a); await s.settle(); s.leave(); await s.settle()
            let held = try s.hold(a); await s.settle(); note("held"); held.close { s.tap(a) }
        case .leaveWhileBack: s.tap(a); await s.settle(); try surface().showList(animated: true); s.leave()
        case .listAndBack:
            s.tap(a); await s.settle(); try surface().showList(animated: true); await s.settle(); note("list")
            try surface().open(a, animated: true)
        case .foldOpen: s.tap(a); await s.settle(); note("pane"); s.size(wide: false)
        case .unfoldOpen: s.tap(a); await s.settle(); note("surface"); s.size(wide: true)
        case .switcher: s.tap(a); await s.settle(); s.browser.perform(.showTabs, cause: .user)
        case .paneAgain, .paneAgainPad: s.tap(a); await s.settle(); s.leave(); await s.settle(); note("closed"); s.tap(a)
        case .paneAgainOther: s.tap(b); await s.settle(); s.leave(); await s.settle(); note("closed"); s.tap(a)
        case .paneFoldUnfold:
            s.tap(a); await s.settle(); s.size(wide: false); await s.settle(); note("folded"); s.size(wide: true)
        case .paneSectionAndBack:
            s.tap(a); await s.settle(); s.browser.showSidePaneSection(.history, cause: .user); await s.settle(); note("history")
            s.browser.showSidePaneSection(.messages, cause: .user)
        case .paneOtherSectionFirst:
            s.tap(a); await s.settle(); s.browser.showSidePaneSection(.history, cause: .user); await s.settle()
            s.browser.closeSidePane(animated: true, cause: .user); await s.settle(); note("closed")
            s.browser.openSidePane(cause: .user); await s.settle(); note("history")
            s.browser.showSidePaneSection(.messages, cause: .user)
        case .paneAgainList:
            s.tap(a); await s.settle(); s.leave(); await s.settle(); s.tap(a); await s.settle()
            s.pane?.showList(animated: true); await s.settle(); note("list"); s.pane?.open(a, animated: true)
        case .paneListFirst:
            _ = s.browser.showMessages(cause: .user); await s.settle(); s.leave(); await s.settle()
            _ = s.browser.showMessages(cause: .user); await s.settle(); note("list"); s.pane?.open(a, animated: true)
        case .paneFoldOtherUnfold:
            s.tap(b); await s.settle(); s.size(wide: false); await s.settle(); s.tap(a); await s.settle(); note("folded"); s.size(wide: true)
        case .paneSwitcherFold:
            s.tap(a); await s.settle(); s.browser.perform(.showTabs, cause: .user); await s.settle(1.2)
            s.size(wide: false); await s.settle(); s.browser.dismissGalleryFading(); await s.settle(1.2)
            s.size(wide: true); await s.settle(); note("wide"); s.tap(a)
        case .paneDivider, .paneDividerTurned:
            s.tap(a); await s.settle(1.2)
            #expect(s.browser.sidePaneUI.divider?.move(to: .close, cause: .user) == true)
            await s.settle(way == .paneDivider ? 1.2 : 0.05); note("closing"); s.tap(a)
        case .paneEdgeSwipeCancelled:
            s.tap(a); await s.settle(); s.leave(); await s.settle()
            let pan = StubEdgePan(target: nil, action: nil)
            pan.stub = .began; s.browser.sidePaneEdgePanChanged(pan); note("swiping")
            pan.stub = .cancelled; s.browser.sidePaneEdgePanChanged(pan); await s.settle(1.2); note("let go")
            s.tap(a)
        case .paneSwitcherOther:
            // With Reduce Motion the switcher is gone at once, before the chat asked for is in.
            Motion.debugReducesMotion = true
            defer { Motion.debugReducesMotion = false }
            s.tap(b); await s.settle(); s.browser.perform(.showTabs, cause: .user); await s.settle(1.2); note("switcher")
            s.tap(a); await s.settle()
        case .paneUnfoldUnderPost:
            // An unfold while a post opens over the chat, and the post goes before its zoom ends.
            s.size(wide: false); await s.settle(); s.tap(a); await s.settle(1.2)
            #expect(s.browser.openPostViewer(Self.post(in: a), from: try surface(), cause: .user))
            s.size(wide: true)
            // The layout's own turn, which leaves Messages to the zoom.
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
            #expect(s.browser.messagesUI.zoom != nil, "the zoom is over: this proves nothing")
            s.browser.dismissPostViewer()
        case .paneSwitcher:
            s.tap(a); await s.settle(); s.browser.perform(.showTabs, cause: .user); await s.settle(1.2); note("switcher")
            s.browser.dismissGalleryFading()
        }
        await s.settle(1.2)
        note("after")
        #expect(s.showing(b) == 0, "\(way): the other chat counts")
        // Asked for by its notice, one chat never marks the other read on its way in.
        if way == .paneAgainOther || way == .paneSwitcherOther { #expect(await s.said(b) == [true, false], "\(way): the other chat was read again") }
        if way.rawValue.hasPrefix("pane") { #expect(s.browser.isMessagesInPane, "the pane is not what shows: this proves nothing") }
        if ![.holdClose, .holdCloseAtOnce, .leaveWhileBack, .switcher].contains(way) {
            await Self.until("\(way): the chat on screen") { s.showing(a) == 1 }
            await s.settle(0.3)
            #expect(s.showing(a) == 1, "\(way): the chat on screen")
            #expect(s.service.isVisible(a.uuidString), "\(way): what comes now is read")
            #expect(!s.noticeShows(for: a), "\(way): a notice for the chat on screen")
            #expect(await s.said(a).last == true, "\(way): the engine's last word")
        }
        print("READING \(way) said: \(await s.said(a))")
        s.leave()
        await s.settle(1.2)
        // A slow Mac may still be closing it; one that stays counted never goes.
        await Self.until("\(way): the chats gone") { s.showing(a) + s.showing(b) == 0 }
        note("left")
        #expect(s.showing(a) == 0, "\(way): the chat left the screen")
        #expect(s.showing(b) == 0, "\(way): the other chat")
        #expect(s.noticeShows(for: a), "\(way): out of sight, its notice shows")
    }
}
}
#endif
