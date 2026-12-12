#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import ShellUI
@testable import Storage
import Testing
import UIKit
import WebEngine

/// `SidePaneUIState`'s side-pane gate, width / Full Width choices (F6), and card-vs-arrival
/// ordering (F4): `.late` changes apply only while their ticket is current, any real `.user`
/// change (including width / Full Width / drag start) invalidates earlier tickets, a refused
/// `.late` change touches neither pane state nor gate generation, and content always opens.
@MainActor
@Suite(.serialized) struct PaneGateTests {
    // MARK: SidePaneUIState cause & gate rules

    @Test func lateSetAppliesWithCurrentTicketAndBumpsGate() {
        let state = SidePaneUIState()
        var changes = 0
        state.onChange = { changes += 1 }
        let ticket = state.ticket()

        let applied = state.set(requested: true, section: .messages, cause: .late(ticket, door: "test"))
        #expect(applied)
        #expect(state.isRequested)
        #expect(state.section == .messages)
        #expect(changes == 1)
        #expect(!state.intents.isCurrent(ticket))
    }

    @Test func lateSetRefusesAfterUserChangeWithoutChangingState() {
        let state = SidePaneUIState()
        let beforeOpen = state.ticket()
        state.set(requested: true, section: .messages, cause: .user)

        var changes = 0
        state.onChange = { changes += 1 }
        let refusedAfterOpen = state.set(requested: false, cause: .late(beforeOpen, door: "test"))
        #expect(!refusedAfterOpen)
        #expect(state.isRequested)
        #expect(state.section == .messages)
        #expect(changes == 0)

        let beforeSection = state.ticket()
        state.set(section: .history, cause: .user)
        changes = 0
        let refusedAfterSection = state.set(requested: false, section: .reader, cause: .late(beforeSection, door: "test"))
        #expect(!refusedAfterSection)
        #expect(state.isRequested)
        #expect(state.section == .history)
        #expect(changes == 0)
    }

    @Test func refusedLateSetDoesNotBumpGate() {
        let state = SidePaneUIState()
        let stale = state.ticket()
        state.set(requested: true, section: .messages, cause: .user)
        let current = state.ticket()
        let generationBefore = state.intents.generation

        let refused = state.set(requested: false, cause: .late(stale, door: "test"))
        #expect(!refused)
        #expect(state.intents.generation == generationBefore)
        #expect(state.intents.isCurrent(current))

        let applied = state.set(requested: false, cause: .late(current, door: "test"))
        #expect(applied)
        #expect(!state.isRequested)
    }

    @Test func userNoOpDoesNotBumpGate() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .history, cause: .user)
        let ticket = state.ticket()
        let generationBefore = state.intents.generation

        state.set(requested: true, section: .history, cause: .user)
        #expect(state.intents.generation == generationBefore)
        #expect(state.intents.isCurrent(ticket))
    }

    // MARK: F6 — Width / Full Width / drag start bump the gate

    @Test func lateSetRefusedAfterFullWidthUserChoice() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .messages, cause: .user)
        let cardTicket = state.ticket()

        // User picks Full Width synchronously before the spring finishes committing `takesOver`.
        let chose = state.chooseWidth(takesOver: true, cause: .user)
        let generationAfterChoice = state.intents.generation
        #expect(chose)
        #expect(state.widthChoice.takesOver)
        #expect(!state.intents.isCurrent(cardTicket))

        let refusedSet = state.set(takesOver: false, cause: .late(cardTicket, door: "cardOffer"))
        let refusedChoose = state.chooseWidth(restWidth: .narrow, takesOver: false, cause: .late(cardTicket, door: "cardOffer"))
        #expect(!refusedSet)
        #expect(!refusedChoose)
        #expect(state.widthChoice.takesOver)
        #expect(state.intents.generation == generationAfterChoice)
    }

    @Test func lateSetRefusedAfterWidthPresetUserChoice() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .messages, cause: .user)
        let ticket = state.ticket()

        let chose = state.chooseWidth(restWidth: .half, takesOver: false, cause: .user)
        #expect(chose)
        #expect(state.widthChoice.restWidth == .half)
        #expect(!state.intents.isCurrent(ticket))

        let refused = state.chooseWidth(restWidth: .narrow, takesOver: false, cause: .late(ticket, door: "test"))
        #expect(!refused)
        #expect(state.widthChoice.restWidth == .half)
    }

    @Test func lateSetRefusedAfterUserWidthDragBegins() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .messages, cause: .user)
        let ticket = state.ticket()

        let began = state.beginUserWidthDrag(cause: .user)
        #expect(began)
        #expect(!state.intents.isCurrent(ticket))

        let refused = state.set(requested: false, cause: .late(ticket, door: "arrival"))
        #expect(!refused)
        #expect(state.isRequested)
    }

    // MARK: F4 — Overlapping older arrival must not suppress a newer card post

    @Test func olderArrivalCompletingWhileCardIsPendingStillOpensCardPost() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)
        #expect(browser.currentTab === initialTab)

        // 1. An older external arrival is received and begins waiting on iOS (records page ask at receipt).
        let arrivalURL = URL(string: "https://example.com/older-arrival")!
        let arrivalTicket = browser.sidePaneUI.ticket()
        browser.notePageAsked()

        // 2. While the older arrival is still pending, the user taps a card in Messages.
        let postURL = URL(string: "https://example.com/card-post")!
        let card = PostCard(
            url: postURL, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: "Card Post", imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        let post = MessagesPost(conversation: UUID(), message: UUID(), card: card)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)
        let askedAtCardTap = browser.messagesUI.pageAskedGeneration

        browser.messagesOpenPost(post, from: controller)
        await opener.waitForRequestCount(1)
        #expect(browser.messagesUI.isOfferingCardToApp)

        // 3. The older arrival answers before the card and opens its tab (changing `currentTab` and
        //    calling `tab.load`, which must NOT bump `pageAskedGeneration` or `tappedNavigations`).
        let arrivalTab = browser.showArrival(arrivalURL, offersRedirects: false, cause: .late(arrivalTicket, door: "arrival"))
        #expect(browser.currentTab === arrivalTab)
        #expect(browser.currentTab !== initialTab)
        #expect(browser.messagesUI.pageAskedGeneration == askedAtCardTap)

        // 4. The card check now answers false: the card's post must open instead of being dropped.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == postURL)
    }

    @Test func newerPageAskWhileCardIsPendingSuppressesCardPost() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)

        let postURL = URL(string: "https://example.com/suppressed-post")!
        let card = PostCard(
            url: postURL, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: "Suppressed Post", imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        let post = MessagesPost(conversation: UUID(), message: UUID(), card: card)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)

        browser.messagesOpenPost(post, from: controller)
        await opener.waitForRequestCount(1)

        // User explicitly picks another tab while the card check is in flight (bumps `pageAskedGeneration`).
        let newerURL = URL(string: "https://example.com/newer-user-tab")!
        let newerTab = browser.session.tabs.newTab(url: newerURL)
        browser.show(newerTab)

        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab === newerTab)
        #expect(browser.currentTab?.url == newerURL)
        #expect(!browser.isShowingPostViewer)
    }

    // MARK: F6 — Delayed card answer after user chose Full Width preserves Full Width

    @Test func delayedCardPlusFullWidthKeepsFullWidthAndOpensPost() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        browser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: true, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)

        let postURL = URL(string: "https://example.com/delayed-card-post")!
        let card = PostCard(
            url: postURL, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: "Delayed Post", imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        let post = MessagesPost(conversation: UUID(), message: UUID(), card: card)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)

        // 1. User taps a card while the pane is at Narrow beside the page.
        let ticketBeforeFullWidth = browser.sidePaneUI.ticket()
        browser.messagesOpenPost(post, from: controller)
        await opener.waitForRequestCount(1)

        // 2. While iOS answers, the user chooses Full Width.
        let choseFull = browser.sidePaneUI.chooseWidth(takesOver: true, cause: .user)
        browser.sidePaneUI.commitSettledWidth(takesOver: true)
        #expect(choseFull)
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)

        // 3. The delayed card answer arrives: Full Width stays, and the post still opens.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)
        #expect(browser.currentTab?.url == postURL)

        // 4. Same guarantee for the post viewer's `.pageArea` path with a stale card ticket.
        let viewerPost = MessagesPost(conversation: UUID(), message: UUID(), card: MessagesFixtureModel.cards[1])
        let openedViewer = browser.openPostViewer(
            viewerPost, from: controller, cause: .late(ticketBeforeFullWidth, door: "cardOffer")
        )
        defer { browser.dismissPostViewer() }
        #expect(openedViewer)
        #expect(browser.isShowingPostViewer)
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)
    }

    // MARK: Helpers

    private static func makeBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        browser.loadViewIfNeeded()
        return browser
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool, maxYields: Int = 500) async {
        for _ in 0..<maxYields where !condition() {
            await Task.yield()
        }
    }

    @MainActor
    private final class ControlledAppLinkOpener: AppLinkOpening {
        private var pending: [(url: URL, continuation: CheckedContinuation<Bool, Never>)] = []
        private(set) var receivedCount = 0
        private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func openInApp(_ url: URL) async -> Bool {
            await withCheckedContinuation { continuation in
                pending.append((url, continuation))
                receivedCount += 1
                var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
                for waiter in waiters {
                    if receivedCount >= waiter.target {
                        waiter.continuation.resume()
                    } else {
                        remaining.append(waiter)
                    }
                }
                waiters = remaining
            }
        }

        func waitForRequestCount(_ target: Int) async {
            guard receivedCount < target else { return }
            await withCheckedContinuation { waiters.append((target, $0)) }
        }

        func answerNext(_ opened: Bool) {
            guard !pending.isEmpty else { return }
            let item = pending.removeFirst()
            item.continuation.resume(returning: opened)
        }

        func answerAll(_ opened: Bool) {
            let all = pending
            pending.removeAll()
            for item in all { item.continuation.resume(returning: opened) }
        }
    }
}
#endif
