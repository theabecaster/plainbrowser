#if canImport(UIKit) && DEBUG
import BrowserCore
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
/// Inside `PaneGateTests`, so they run one at a time: both put a model of their own in
/// `MessagesEntry`, which the whole process shares.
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
            await settle()
        }

        /// Folded or not: the pane beside the page only where it is wide.
        func size(wide: Bool) {
            window.frame = wide ? CGRect(x: 0, y: 0, width: 951, height: 669) : CGRect(x: 0, y: 0, width: 402, height: 874)
            browser.view.frame = window.bounds
            browser.traitOverrides.horizontalSizeClass = wide ? .regular : .compact
            browser.traitOverrides.verticalSizeClass = .regular
            browser.updateTraitsIfNeeded()
            browser.updateDuoLayout()
            browser.view.layoutIfNeeded()
        }

        func showing(_ chat: UUID) -> Int { model.screensShowing[chat]?.count ?? 0 }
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

        func sheet() async {
            let sheet = UIViewController()
            sheet.modalPresentationStyle = .pageSheet
            browser.present(sheet, animated: false)
            await MessagesReadingTests.until("the sheet") { sheet.view.window != nil && !sheet.isBeingPresented }
            await settle(0.1)
        }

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
    @Test func aWindowAwayShowsNothing() async throws {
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

    enum Way: String, CaseIterable {
        case tap, tapTwice, tapOverSheet, tapHiddenSame, tapHiddenOther, tapWhileOtherPushes, tapWhileBack, tapWhileLeaving
        case holdClose, holdOpen, holdOpenHiddenSame, holdCloseOverSheet, holdOpenOverSheet, holdCloseAtOnce, holdOpenAtOnce
        case leaveWhileBack, listAndBack, foldOpen, unfoldOpen, switcher
        var isWide: Bool { self == .foldOpen }
        /// A tap on the sticker or on the system's notification: one way in.
        static let taps = allCases.filter { $0.rawValue.hasPrefix("tap") }
        static let others = allCases.filter { !$0.rawValue.hasPrefix("tap") }
    }

    @Test(arguments: Way.taps) func noTapLeavesAScreenCounted(_ way: Way) async throws { try await walk(way) }
    @Test(arguments: Way.others) func noScreenStaysCounted(_ way: Way) async throws { try await walk(way) }

    private func walk(_ way: Way) async throws {
        let s = try await Screen(wide: way.isWide)
        defer { s.end() }
        let a = s.model.conversations[0].id, b = s.model.conversations[1].id
        func surface() throws -> MessagesViewController { try #require(s.browser.messagesUI.surface) }
        func note(_ what: String) { print("READING \(way) \(what): a \(s.showing(a)) b \(s.showing(b))") }
        switch way {
        case .tap: s.tap(a)
        case .tapTwice: s.tap(a); s.tap(a)
        case .tapOverSheet: await s.sheet(); s.tap(a)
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
        case .holdCloseOverSheet: await s.sheet(); let held = try s.hold(a); await s.settle(); note("held"); held.close()
        case .holdOpenOverSheet: await s.sheet(); let held = try s.hold(a); await s.settle(); note("held"); held.close { s.tap(a) }
        case .leaveWhileBack: s.tap(a); await s.settle(); try surface().showList(animated: true); s.leave()
        case .listAndBack:
            s.tap(a); await s.settle(); try surface().showList(animated: true); await s.settle(); note("list")
            try surface().open(a, animated: true)
        case .foldOpen: s.tap(a); await s.settle(); note("pane"); s.size(wide: false)
        case .unfoldOpen: s.tap(a); await s.settle(); note("surface"); s.size(wide: true)
        case .switcher: s.tap(a); await s.settle(); s.browser.perform(.showTabs, cause: .user)
        }
        await s.settle(1.2)
        note("after")
        if ![.holdClose, .holdCloseAtOnce, .holdCloseOverSheet, .leaveWhileBack, .switcher].contains(way) {
            await Self.until("\(way): the chat on screen") { s.showing(a) == 1 }
            await s.settle(0.3)
            #expect(s.showing(a) == 1, "\(way): the chat on screen")
        }
        print("READING \(way) said: \(await s.said(a))")
        s.leave()
        await s.settle(1.2)
        // A slow Mac may still be closing it; one that stays counted never goes.
        await Self.until("\(way): the chats gone") { s.showing(a) + s.showing(b) == 0 }
        note("left")
        #expect(s.showing(a) == 0, "\(way): the chat left the screen")
        #expect(s.showing(b) == 0, "\(way): the other chat")
    }
}
}
#endif
