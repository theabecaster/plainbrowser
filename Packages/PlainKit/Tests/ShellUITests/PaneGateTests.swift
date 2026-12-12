#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import Messages
@testable import ShellUI
@testable import Storage
import Testing
import UIKit
import UserNotifications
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

    // MARK: B1 — Deferred popup fallback carries ticket and drops only the pane effect

    @Test func stalePopupFallbackOpensTabWithoutChangingPane() throws {
        let browser = try Self.makeBrowser()
        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)

        browser.sidePaneUI.set(requested: true, section: .messages, takesOver: true, cause: .user)
        let popupTicket = browser.sidePaneUI.ticket()

        // User changes pane section before the held-popup JS fallback fires.
        browser.sidePaneUI.set(requested: true, section: .history, takesOver: true, cause: .user)

        let popupURL = URL(string: "https://example.com/popup-fallback")!
        browser.tab(initialTab, openPopupFallback: popupURL, ticket: popupTicket)

        #expect(browser.currentTab?.url == popupURL)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
        #expect(browser.sidePaneUI.takesOver)
    }

    // MARK: B4 — Timed-out arrival taken by an app does not suppress a newer card

    @Test func olderArrivalTimedOutThenTakenByAppDoesNotSuppressNewerCardPost() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        let previousConnected = AppLinkCenter.shared.isBrowserConnected
        AppLinkCenter.shared.opener = opener
        AppLinkCenter.shared.isBrowserConnected = { _ in true }
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
            AppLinkCenter.shared.isBrowserConnected = previousConnected
        }

        let browser = try Self.makeBrowser()
        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)

        // 1. An older external arrival arrives and times out to a held tab.
        let arrivalURL = URL(string: "https://example.com/older-arrival")!
        AppLinkCenter.shared.arrive(arrivalURL, in: browser, cause: .user)
        await opener.waitForRequestCount(1)
        AppLinkCenter.shared.timeOutPendingArrivals()
        let heldTab = try #require(browser.currentTab)
        #expect(heldTab !== initialTab)
        #expect(heldTab.isHeldForApp)

        // 2. A newer card is tapped while the older arrival's check is still in flight.
        let postURL = URL(string: "https://example.com/card-post")!
        let post = Self.makePost(url: postURL)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)
        let askedAtCardTap = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(post, from: controller)
        await opener.waitForRequestCount(2)
        #expect(browser.messagesUI.isOfferingCardToApp)

        // 3. The older arrival answers true (an app took it), closing the held tab and restoring
        //    the neighbor without advancing `pageAskedGeneration`.
        opener.answerNext(true)
        await Self.waitUntil { browser.currentTab === initialTab }
        #expect(browser.currentTab === initialTab)
        #expect(browser.messagesUI.pageAskedGeneration == askedAtCardTap)

        // 4. The card answers false: its post must open.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == postURL)
    }

    @Test func olderArrivalLoneTabTakenByAppFallbackDoesNotSuppressNewerCardPost() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        let previousConnected = AppLinkCenter.shared.isBrowserConnected
        AppLinkCenter.shared.opener = opener
        AppLinkCenter.shared.isBrowserConnected = { _ in true }
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
            AppLinkCenter.shared.isBrowserConnected = previousConnected
        }

        let browser = try Self.makeBrowser()

        // 1. Arrival becomes the lone tab in the list after timing out.
        let arrivalURL = URL(string: "https://example.com/lone-arrival")!
        AppLinkCenter.shared.arrive(arrivalURL, in: browser, cause: .user)
        await opener.waitForRequestCount(1)
        AppLinkCenter.shared.timeOutPendingArrivals()
        let heldTab = try #require(browser.currentTab)
        #expect(heldTab.isHeldForApp)

        // 2. A newer card is tapped while the older arrival's check is still in flight.
        let postURL = URL(string: "https://example.com/lone-card-post")!
        let post = Self.makePost(url: postURL)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)
        let askedAtCardTap = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(post, from: controller)
        await opener.waitForRequestCount(2)

        // 3. Older arrival answers true: closing the lone tab shows a fallback tab with
        //    `countsAsPageAsk: false`, keeping `pageAskedGeneration` unchanged.
        opener.answerNext(true)
        await Self.waitUntil { browser.currentTab !== heldTab && browser.currentTab != nil }
        #expect(browser.currentTab.map { browser.session.tabs.isFallback($0.id) } == true)
        #expect(browser.messagesUI.pageAskedGeneration == askedAtCardTap)

        // 4. Card answers false: its post opens.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == postURL)
    }

    // MARK: B5 — Raw input does not cancel a pending card; address submit does

    @Test func pendingCardSurvivesPageScrollModifierKeyAndPaneOnlyInteraction() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        let window = BrowserWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = browser
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)

        // 1. Page scroll touch while a card is pending: post still opens.
        let scrollPostURL = URL(string: "https://example.com/post-after-scroll")!
        let askedBeforeScroll = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(Self.makePost(url: scrollPostURL), from: controller)
        await opener.waitForRequestCount(1)
        window.sendEvent(UIEvent())
        if let scrollView = browser.pageScrollView {
            browser.scrollViewWillBeginDragging(scrollView)
            scrollView.contentOffset.y = 120
            browser.scrollViewDidScroll(scrollView)
        }
        #expect(browser.messagesUI.pageAskedGeneration == askedBeforeScroll)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == scrollPostURL)

        // 2. Modifier key press while a card is pending: post still opens.
        let keyPostURL = URL(string: "https://example.com/post-after-modifier")!
        let askedBeforeKey = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(Self.makePost(url: keyPostURL), from: controller)
        await opener.waitForRequestCount(2)
        let modifierEvent = UIPressesEvent()
        window.sendEvent(modifierEvent)
        browser.pressesBegan([], with: modifierEvent)
        #expect(browser.messagesUI.pageAskedGeneration == askedBeforeKey)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == keyPostURL)

        // 3. Pane-only interaction while a card is pending: post still opens, pane choice stays.
        let panePostURL = URL(string: "https://example.com/post-after-pane-only")!
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        let askedBeforePane = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(Self.makePost(url: panePostURL), from: controller)
        await opener.waitForRequestCount(3)
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        browser.sidePaneUI.chooseWidth(restWidth: .half, takesOver: false, cause: .user)
        #expect(browser.messagesUI.pageAskedGeneration == askedBeforePane)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == panePostURL)
        #expect(browser.sidePaneUI.section == .history)
    }

    @Test func pendingCardSuppressedByAddressSubmit() async throws {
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

        let postURL = URL(string: "https://example.com/suppressed-by-address")!
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)
        let askedAtCardTap = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(Self.makePost(url: postURL), from: controller)
        await opener.waitForRequestCount(1)

        // Submit an address in the pill while the card offer awaits iOS.
        let submittedURL = URL(string: "https://example.com/submitted-address")!
        browser.pill.textField.text = submittedURL.absoluteString
        _ = browser.textFieldShouldReturn(browser.pill.textField)
        #expect(browser.messagesUI.pageAskedGeneration > askedAtCardTap)

        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == submittedURL)
        #expect(browser.currentTab?.url != postURL)
        #expect(!browser.isShowingPostViewer)
    }

    // MARK: B7 — Cancelled divider settle reconciles widthChoice

    @Test func cancelledFullWidthSettleReconcilesWidthChoiceSoRepeatBumpsGateAndRefusesLate() throws {
        let browser = try Self.makeBrowser()
        let window = BrowserWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.sidePaneUI.divider?.cancel(relayout: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        _ = browser.makeSidePaneIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        let divider = try #require(browser.sidePaneUI.divider)

        // 1. Start settling to Full Width, then cancel before it commits.
        #expect(divider.move(to: .takeOver, cause: .user))
        #expect(divider.isSettlingToTakeOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)
        #expect(!browser.sidePaneUI.takesOver)

        divider.cancel(relayout: false)
        #expect(!divider.isActive)
        #expect(!browser.sidePaneUI.takesOver)
        #expect(!browser.sidePaneUI.widthChoice.takesOver)

        // 2. Capture a ticket, then repeat Full Width: must bump the gate.
        let ticket = browser.sidePaneUI.ticket()
        let generationBeforeRepeat = browser.sidePaneUI.intents.generation
        #expect(divider.move(to: .takeOver, cause: .user))
        #expect(browser.sidePaneUI.widthChoice.takesOver)
        #expect(browser.sidePaneUI.intents.generation > generationBeforeRepeat)
        #expect(!browser.sidePaneUI.intents.isCurrent(ticket))

        // 3. A late completion carrying the pre-repeat ticket must be refused.
        #expect(!browser.sidePaneUI.set(takesOver: false, cause: .late(ticket, door: "test")))
        #expect(!divider.move(to: .rest(.narrow), cause: .late(ticket, door: "test")))
        #expect(browser.sidePaneUI.widthChoice.takesOver)
    }

    // MARK: B2 — Notification target binds at receipt / initial browser registration, never after lookup

    @Test func coldLaunchNotificationBindsToFirstBrowserInitialTicketBeforeLookupCompletes() async throws {
        let binder = NotificationTargetBinder()
        var frontBrowser: BrowserViewController?
        var capturedTarget: NotificationTargetBinder.PendingTarget?
        var resolveContinuation: CheckedContinuation<String?, Never>?
        var deliveredConversation: String?
        var appliedPane: Bool?

        let notifications = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { _ in },
            prepareOpen: {
                let target = binder.begin(frontBrowser: frontBrowser)
                capturedTarget = target
                return { conversationID in
                    deliveredConversation = conversationID
                    guard let browser = frontBrowser else { return }
                    switch target.delivery(
                        for: browser, unboundDoor: "notification.unbound", otherWindowDoor: "notification.otherWindow"
                    ) {
                    case .dropPane:
                        appliedPane = false
                    case .open(let ticket):
                        appliedPane = browser.sidePaneUI.set(
                            requested: true, section: .messages, cause: .late(ticket, door: "notification")
                        )
                    }
                }
            },
            resolveThread: { _ in
                await withCheckedContinuation { resolveContinuation = $0 }
            }
        )

        // 1. Generic notification arrives on cold launch with no browser yet; lookup suspends.
        let response = MessagesNotifications.ReceivedResponse(
            category: NotificationChoices.category, conversation: nil, thread: "push-ref",
            action: UNNotificationDefaultActionIdentifier
        )
        let task = Task { await notifications.respond(to: response) }
        await Self.waitUntil { resolveContinuation != nil }

        let target = try #require(capturedTarget)
        #expect(!target.hadBrowserAtReceipt)
        #expect(!target.wasBound)
        #expect(target.ticket == nil)

        // 2. First browser registers before user input: binds immediately to its initial ticket.
        let browser = try Self.makeBrowser()
        frontBrowser = browser
        binder.registerBrowser(browser)
        #expect(target.wasBound)
        #expect(target.browser === browser)
        let initialTicket = try #require(target.ticket)
        #expect(browser.sidePaneUI.intents.isCurrent(initialTicket))

        // 3. User opens History while push-thread lookup is still suspended.
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        #expect(!browser.sidePaneUI.intents.isCurrent(initialTicket))

        // 4. Push-thread lookup now resolves: History stays open (never takes a fresh ticket).
        resolveContinuation?.resume(returning: "conv-123")
        await task.value
        #expect(deliveredConversation == "conv-123")
        #expect(appliedPane == false)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
    }

    @Test func notificationTargetStoresHadBrowserAtReceiptByValueAndDropsUnboundOrReleasedBrowser() throws {
        let model = MessagesFixtureModel(.standard)
        let targetConversation = try #require(model.conversations.first?.id)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let binder = NotificationTargetBinder()
        let browserB = try Self.makeBrowser()
        browserB.sidePaneUI.set(requested: true, section: .history, cause: .user)

        // 1. Browser existed at receipt, then is released before delivery: `hadBrowserAtReceipt`
        //    stays true by value and a newer browser does not inherit its target. The pane effect
        //    is dropped (`notification.otherWindow`), while the conversation still routes to the
        //    surviving front browser (`browserB`) to match dev's window choice (C4).
        let target: NotificationTargetBinder.PendingTarget = try autoreleasepool {
            let browserA = try Self.makeUnloadedBrowser()
            let pending = binder.begin(frontBrowser: browserA)
            #expect(pending.hadBrowserAtReceipt)
            #expect(pending.wasBound)
            return pending
        }
        binder.registerBrowser(browserB)
        #expect(target.hadBrowserAtReceipt)
        #expect(target.browser == nil)
        if case .dropPane(let door, let contentBrowser) = target.delivery(
            for: browserB, unboundDoor: "notification.unbound", otherWindowDoor: "notification.otherWindow"
        ) {
            #expect("\(door)" == "notification.otherWindow")
            #expect(contentBrowser === browserB)
            contentBrowser?.openMessagesFromNotificationDroppingPane(
                conversationID: targetConversation.uuidString, door: door
            )
            #expect(browserB.sidePaneUI.isRequested)
            #expect(browserB.sidePaneUI.section == .history)
            #expect(browserB.messagesUI.pendingConversation == targetConversation)
            let created = try #require(browserB.makeMessagesController(style: .pane))
            #expect(created.openConversation == targetConversation)
            #expect(browserB.messagesUI.pendingConversation == nil)
        } else {
            Issue.record("Expected notification for released browser to drop pane effect and deliver content to surviving browser")
        }

        // 2. Unbound cold-launch target never mints a fresh ticket at delivery.
        let unbound = binder.begin(frontBrowser: nil)
        #expect(!unbound.hadBrowserAtReceipt)
        #expect(!unbound.wasBound)
        if case .dropPane(let door, let contentBrowser) = unbound.delivery(
            for: browserB, unboundDoor: "notification.unbound", otherWindowDoor: "notification.otherWindow"
        ) {
            #expect("\(door)" == "notification.unbound")
            #expect(contentBrowser === browserB)
        } else {
            Issue.record("Expected unbound notification target to drop pane effect rather than mint a fresh ticket")
        }

        // 3. Another browser exists and is still alive when a different window is in front:
        //    drops pane effect and routes content to the front browser (`browserB`), matching dev.
        let browserC = try Self.makeBrowser()
        let otherWindowTarget = binder.begin(frontBrowser: browserC)
        if case .dropPane(let door, let contentBrowser) = otherWindowTarget.delivery(
            for: browserB, unboundDoor: "notification.unbound", otherWindowDoor: "notification.otherWindow"
        ) {
            #expect("\(door)" == "notification.otherWindow")
            #expect(contentBrowser === browserB)
        } else {
            Issue.record("Expected notification for another window to drop pane effect")
        }
    }

    // MARK: B3 — Passport captures originating browser and ticket before async acceptance

    @Test func passportScanAcceptCapturesOriginatingBrowserAndTicketBeforeAwait() async throws {
        let browserA = try Self.makeBrowser()
        let browserB = try Self.makeBrowser()
        var frontBrowser: BrowserViewController = browserA

        let service = PassportFixtureService.signedIn()
        var acceptContinuation: CheckedContinuation<Void, Never>?
        service.onStep = { step in
            guard step.hasPrefix("accept:") else { return }
            await withCheckedContinuation { acceptContinuation = $0 }
        }

        let coordinator = PassportCoordinator(service: service, authorizer: StubPassportAuthorizer())
        var preparedCount = 0
        var dismissedBeforeDelivery = false
        var delivered: (origin: BrowserViewController?, id: String, appliedPane: Bool, otherWindow: Bool)?

        coordinator.prepareOpenConversation = {
            preparedCount += 1
            let origin = frontBrowser
            let ticket = origin.sidePaneTicket()
            return { [weak origin] id in
                guard let origin else { return }
                guard frontBrowser === origin else {
                    delivered = (origin, id, false, true)
                    return
                }
                let applied = origin.sidePaneUI.set(
                    requested: true, section: .messages, cause: .late(ticket, door: "passport")
                )
                delivered = (origin, id, applied, false)
            }
        }
        coordinator.onDeliverPreparedConversation = { id, deliver in
            dismissedBeforeDelivery = true
            deliver(id)
        }

        coordinator.home.codeAppeared()
        defer { coordinator.home.codeDisappeared() }
        await Self.waitUntil { coordinator.home.code != nil }

        // 1. Scan arrives; user accepts. Prepared delivery must be captured BEFORE `accept` awaits.
        service.simulateScan(by: "ana", accepted: false)
        await Self.waitUntil { coordinator.home.scan != nil }
        let acceptTask1 = Task { await coordinator.home.answerScan() }
        await Self.waitUntil { acceptContinuation != nil }
        #expect(preparedCount == 1)

        // While acceptance awaits, another window comes to front and browserA opens History.
        browserA.sidePaneUI.set(requested: true, section: .history, cause: .user)
        frontBrowser = browserB

        acceptContinuation?.resume()
        acceptContinuation = nil
        await acceptTask1.value

        let result1 = try #require(delivered)
        #expect(dismissedBeforeDelivery)
        #expect(result1.origin === browserA)
        #expect(result1.id == "request-ana")
        #expect(result1.otherWindow)
        #expect(!result1.appliedPane)
        #expect(browserA.sidePaneUI.section == .history)
        #expect(!browserB.sidePaneUI.isRequested)

        // 2. Same originating window stays in front, but user switches pane section mid-accept:
        //    the pre-await ticket is stale, so the newer section stays.
        delivered = nil
        dismissedBeforeDelivery = false
        frontBrowser = browserA
        service.simulateScan(by: "ben", accepted: false)
        await Self.waitUntil { coordinator.home.scan != nil }
        let acceptTask2 = Task { await coordinator.home.answerScan() }
        await Self.waitUntil { acceptContinuation != nil }
        #expect(preparedCount == 2)

        browserA.sidePaneUI.set(requested: true, section: .reader, cause: .user)
        acceptContinuation?.resume()
        acceptContinuation = nil
        await acceptTask2.value

        let result2 = try #require(delivered)
        #expect(dismissedBeforeDelivery)
        #expect(result2.origin === browserA)
        #expect(result2.id == "request-ben")
        #expect(!result2.otherWindow)
        #expect(!result2.appliedPane)
        #expect(browserA.sidePaneUI.section == .reader)
    }

    // MARK: C2 — Explicit popup replay accepted advances pageAskedGeneration and suppresses pending card

    @Test func explicitPopupReplayAcceptedWhileCardIsPendingSuppressesCardPost() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        defer {
            browser.session.pool.debugOpenHeldPopupOverride = nil
            browser.tabsUI.toast.hide(animated: false)
        }
        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)

        let postURL = URL(string: "https://example.com/suppressed-by-popup-open")!
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)
        let askedAtCardTap = browser.messagesUI.pageAskedGeneration
        browser.messagesOpenPost(Self.makePost(url: postURL), from: controller)
        await opener.waitForRequestCount(1)
        #expect(browser.messagesUI.isOfferingCardToApp)

        // 1. If openHeldPopup is not accepted (no waiting popup), pageAskedGeneration does not move.
        var acceptReplay = false
        var replayCalls = 0
        browser.session.pool.debugOpenHeldPopupOverride = { _, _ in
            replayCalls += 1
            return acceptReplay
        }
        #expect(browser.tab(initialTab, heldBackPopups: 1))
        let toastButton = try #require(Self.findButton("toastButton", in: browser.tabsUI.toast))
        toastButton.sendActions(for: .primaryActionTriggered)
        #expect(replayCalls == 1)
        #expect(browser.messagesUI.pageAskedGeneration == askedAtCardTap)

        // 2. When the user's explicit Open tap is accepted, pageAskedGeneration bumps synchronously.
        acceptReplay = true
        #expect(browser.tab(initialTab, heldBackPopups: 1))
        toastButton.sendActions(for: .primaryActionTriggered)
        #expect(replayCalls == 2)
        let askedAfterPopupOpen = browser.messagesUI.pageAskedGeneration
        #expect(askedAfterPopupOpen > askedAtCardTap)

        // 3. The older pending card answers false: it must be suppressed instead of opening over the popup.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab === initialTab)
        #expect(browser.currentTab?.url == initialURL)
        #expect(!browser.isShowingPostViewer)

        // 4. Replay completion itself remains uncounted (does not bump pageAskedGeneration again).
        let fallbackURL = URL(string: "https://example.com/popup-replay")!
        browser.tab(initialTab, openPopupFallback: fallbackURL, ticket: browser.sidePaneUI.ticket())
        #expect(browser.messagesUI.pageAskedGeneration == askedAfterPopupOpen)
    }

    // MARK: C3 — Stale friend-request notification still presents Add Friends once

    @Test func staleFriendRequestNotificationPresentsAddFriendsOnceWithoutChangingPane() throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        let previousShowRequests = MessagesEntry.showRequests
        var showRequestsCount = 0
        var presenters: [UIViewController] = []
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        MessagesEntry.showRequests = { presenter in
            showRequestsCount += 1
            presenters.append(presenter)
        }
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
            MessagesEntry.showRequests = previousShowRequests
        }

        let browser = try Self.makeBrowser()
        let staleTicket = browser.sidePaneUI.ticket()
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)

        // 1. Stale ticket on the same window: pane stays History, Add Friends presents exactly once.
        browser.showMessagesRequests(cause: .late(staleTicket, door: "notification.requests"))
        #expect(showRequestsCount == 1)
        #expect(presenters.first === browser)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)

        // 2. Window-changed / unbound delivery: pane stays History, Add Friends presents exactly once.
        showRequestsCount = 0
        presenters.removeAll()
        browser.showMessagesRequestsDroppingPane(door: "notification.requests.otherWindow")
        #expect(showRequestsCount == 1)
        #expect(presenters.first === browser)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
    }

    // MARK: C5 — Stale conversation open with no Messages controller created opens it later

    @Test func staleConversationOpenBeforeMessagesControllerCreatedOpensWhenMessagesIsCreated() throws {
        let model = MessagesFixtureModel(.standard)
        let targetID = try #require(model.conversations.first?.id)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        // 1. Wide layout (side pane): neither controller exists yet; stale conversation open keeps
        //    History open and records pending destination until Messages is later created.
        let wideBrowser = try Self.makeBrowser()
        wideBrowser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        wideBrowser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        #expect(wideBrowser.sidePaneUI.controller?.messages == nil)
        #expect(wideBrowser.messagesUI.surface == nil)

        let wideStaleTicket = wideBrowser.sidePaneUI.ticket()
        wideBrowser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        let openedWidePane = wideBrowser.openMessages(
            conversationID: targetID.uuidString, cause: .late(wideStaleTicket, door: "notification")
        )
        #expect(!openedWidePane)
        #expect(wideBrowser.sidePaneUI.section == .history)
        #expect(wideBrowser.sidePaneUI.controller?.messages == nil)
        #expect(wideBrowser.messagesUI.surface == nil)
        #expect(wideBrowser.messagesUI.pendingConversation == targetID)

        #expect(wideBrowser.showMessages(cause: .user))
        #expect(wideBrowser.sidePaneUI.controller?.messages?.openConversation == targetID)
        #expect(wideBrowser.messagesUI.pendingConversation == nil)

        // 2. Narrow layout (full-screen surface): neither controller exists yet; stale conversation
        //    open records destination and surface opens directly on it when Messages later opens.
        let narrowBrowser = try Self.makeBrowser()
        narrowBrowser.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        narrowBrowser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        #expect(narrowBrowser.sidePaneUI.controller?.messages == nil)
        #expect(narrowBrowser.messagesUI.surface == nil)

        let narrowStaleTicket = narrowBrowser.sidePaneUI.ticket()
        narrowBrowser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        let openedNarrowSurface = narrowBrowser.openMessages(
            conversationID: targetID.uuidString, cause: .late(narrowStaleTicket, door: "passport")
        )
        #expect(!openedNarrowSurface)
        #expect(narrowBrowser.sidePaneUI.section == .history)
        #expect(narrowBrowser.messagesUI.surface == nil)
        #expect(narrowBrowser.messagesUI.pendingConversation == targetID)

        #expect(narrowBrowser.showMessages(cause: .user))
        #expect(narrowBrowser.messagesUI.surface?.openConversation == targetID)
        #expect(narrowBrowser.messagesUI.pendingConversation == nil)
    }

    // MARK: C6 — Pending card answered while gallery shows opens on close unless a tab was picked

    @Test func pendingCardAnsweredDuringGalleryOpensWhenGalleryClosesWithoutPageAskAndSuppressesOnTabPick() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        let tab1URL = URL(string: "https://example.com/tab-one")!
        let tab2URL = URL(string: "https://example.com/tab-two")!
        let tab1 = browser.session.tabs.newTab(url: tab1URL)
        let tab2 = browser.session.tabs.newTab(url: tab2URL)
        browser.show(tab1)
        let controller = MessagesViewController(model: MessagesFixtureModel(.standard), style: .pane)

        // 1. Card answers false while gallery is open; closing gallery with no page ask opens the post.
        let postURL1 = URL(string: "https://example.com/gallery-deferred-post")!
        browser.messagesOpenPost(Self.makePost(url: postURL1), from: controller)
        await opener.waitForRequestCount(1)

        _ = browser.presentGallery(source: "test")
        #expect(browser.isShowingGallery)

        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.messagesUI.pendingCardPost != nil)
        #expect(browser.currentTab === tab1)

        browser.leaveGalleryWithoutChoice()
        #expect(!browser.isShowingGallery)
        #expect(browser.messagesUI.pendingCardPost == nil)
        #expect(browser.currentTab?.url == postURL1)

        // 2. Card answers false while gallery is open; picking another tab suppresses the post.
        browser.show(tab1)
        let postURL2 = URL(string: "https://example.com/gallery-suppressed-post")!
        browser.messagesOpenPost(Self.makePost(url: postURL2), from: controller)
        await opener.waitForRequestCount(2)

        _ = browser.presentGallery(source: "test")
        #expect(browser.isShowingGallery)

        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.messagesUI.pendingCardPost != nil)

        browser.galleryOpenTab(tab2.id)
        browser.removeGallery()
        #expect(!browser.isShowingGallery)
        #expect(browser.messagesUI.pendingCardPost == nil)
        #expect(browser.currentTab === tab2)
        #expect(browser.currentTab?.url == tab2URL)
        #expect(browser.currentTab?.url != postURL2)
        #expect(!browser.isShowingPostViewer)
    }

    // MARK: Helpers

    private static func findButton(_ identifier: String, in root: UIView) -> UIButton? {
        if let button = root as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in root.subviews {
            if let found = findButton(identifier, in: subview) { return found }
        }
        return nil
    }

    private static func makePost(url: URL, title: String = "Card Post") -> MessagesPost {
        let card = PostCard(
            url: url, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: title, imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        return MessagesPost(conversation: UUID(), message: UUID(), card: card)
    }

    private static func makeUnloadedBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        return BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
    }

    private static func makeBrowser() throws -> BrowserViewController {
        let browser = try makeUnloadedBrowser()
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

    @MainActor
    private final class StubPassportAuthorizer: PassportAuthorizing {
        func apple(nonce: String) async throws -> AppleCredential {
            throw PassportFailure.cancelled
        }
    }
}
#endif
