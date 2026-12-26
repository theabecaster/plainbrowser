#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import Messages
import Observation
@testable import ShellUI
@testable import Storage
import Testing
import UIKit
import UserNotifications
import WebEngine

/// `SidePaneUIState`'s side-pane gate, width / Full Width choices (F6), and late completion
/// parity: `.late` changes apply only while their ticket is current, any real `.user` change
/// (including width / Full Width / drag start) invalidates earlier tickets, a refused `.late`
/// change touches neither pane state nor gate generation, and content always opens.
@MainActor
@Suite(.serialized, .ownMessages) struct PaneGateTests {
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
        defer { browser.dismissPostViewer() }
        browser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: true, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)

        let postURL = URL(string: "https://www.instagram.com/p/delayed-card-post/")!
        let card = PostCard(
            url: postURL, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: "Delayed Post", imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        let model = MessagesFixtureModel(.standard)
        let post = Self.sendPost(card: card, in: model)
        let controller = MessagesViewController(model: model, style: .pane)

        // 1. User taps a card while the pane is at Narrow beside the page.
        let ticketBeforeFullWidth = browser.sidePaneUI.ticket()
        browser.messagesOpenPost(post, from: controller, cause: .user)
        await opener.waitForRequestCount(1)

        // 2. While iOS answers, the user chooses Full Width.
        let choseFull = browser.sidePaneUI.chooseWidth(takesOver: true, cause: .user)
        browser.sidePaneUI.commitSettledWidth(takesOver: true)
        #expect(choseFull)
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)

        // 3. The delayed card answer arrives: Full Width stays, and dev's post viewer opens.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)
        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.content?.url == postURL)

        // 4. Same guarantee for the post viewer's `.pageArea` path with a stale card ticket.
        browser.dismissPostViewer()
        let viewerPost = MessagesPost(conversation: UUID(), message: UUID(), card: MessagesFixtureModel.cards[1])
        let openedViewer = browser.openPostViewer(
            viewerPost, from: controller, cause: .late(ticketBeforeFullWidth, door: "cardOffer")
        )
        #expect(openedViewer)
        #expect(browser.isShowingPostViewer)
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)
    }

    // MARK: Card late answer parity — History stays selected, dev's viewer opens, tab count unchanged

    @Test func lateCardAnsweredWhileHistoryStaysSelectedOpensViewerWithoutChangingTabCount() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        defer { browser.dismissPostViewer() }
        browser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: true, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))

        let initialURL = URL(string: "https://example.com/initial")!
        let initialTab = browser.session.tabs.newTab(url: initialURL)
        browser.show(initialTab)
        let tabCountBefore = browser.session.tabs.entries(private: false).count

        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        let postURL = URL(string: "https://www.instagram.com/p/late-card-while-history/")!
        let model = MessagesFixtureModel(.standard)
        let controller = MessagesViewController(model: model, style: .pane)
        browser.messagesOpenPost(Self.sendPost(url: postURL, in: model), from: controller, cause: .user)
        await opener.waitForRequestCount(1)

        // User switches the side pane to History while the card's app check awaits iOS.
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        #expect(browser.sidePaneUI.section == .history)

        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }

        // History stays selected, dev's detached post viewer opens, and no regular tab is added.
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.content?.url == postURL)
        #expect(browser.messagesUI.viewer.placement == .pageArea)
        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.currentTab === initialTab)

        // A subsequent layout pass keeps the detached viewer open instead of closing it with Messages.
        browser.layoutPostViewer()
        #expect(browser.isShowingPostViewer)
        #expect(browser.sidePaneUI.section == .history)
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

    #if DEBUG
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
            #expect(browserB.sidePaneUI.controller?.messages == nil)
            let surface = try #require(browserB.messagesUI.surface)
            #expect(surface.openConversation == targetConversation)
            #expect(!surface.isShown)
            #expect(surface.view.isHidden)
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

        // 1. Scan arrives; user accepts. Prepared delivery must be captured BEFORE `accept` awaits,
        //    and home-scanner completion leaves coordinator navigation state untouched (S5).
        coordinator.showsMyCode = true
        coordinator.showsScanner = true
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
        #expect(coordinator.showsMyCode)
        #expect(coordinator.showsScanner)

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

    // MARK: Passport sign-in and sign-up — delivery prepared synchronously before await

    @Test func passportSignInAndSignUpPrepareDeliveryBeforeAwait() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        // 1. Suspended returning-account sign-in: delivery is prepared synchronously before auth
        //    awaits and carried across readiness and notification permission.
        let browserA = try Self.makeBrowser()
        browserA.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browserA.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        let browserB = try Self.makeBrowser()
        browserB.sidePaneUI.set(requested: true, section: .history, cause: .user)
        var frontBrowser: BrowserViewController? = browserA

        let signInService = PassportFixtureService()
        signInService.script.existingHandle = "abe"
        var signInContinuation: CheckedContinuation<Void, Never>?
        signInService.onStep = { step in
            guard step == "signInForDevelopment" else { return }
            await withCheckedContinuation { signInContinuation = $0 }
        }

        var notifContinuation: CheckedContinuation<Void, Never>?
        let suiteName = "PaneGateTests.passport.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notifications = PassportNotificationsAsk(
            defaults: defaults,
            read: { .notAsked },
            ask: { await withCheckedContinuation { notifContinuation = $0 } }
        )

        let signInFlow = PassportFlow(
            service: signInService, authorizer: StubPassportAuthorizer(), notifications: notifications
        )
        var signInPrepareCount = 0
        var signInDelivered = false
        signInFlow.prepareSignedIn = {
            signInPrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { frontBrowser },
                beforeOpen: { signInDelivered = true }
            )
        }

        let signInTask = Task { await signInFlow.signInForDevelopment() }
        await Self.waitUntil { signInContinuation != nil }
        #expect(signInPrepareCount == 1)

        // User opens History in the originating browser while sign-in awaits authentication.
        browserA.sidePaneUI.set(requested: true, section: .history, cause: .user)

        signInContinuation?.resume()
        signInContinuation = nil
        await signInTask.value
        await Self.waitUntil { signInFlow.stage == .notifications }
        #expect(signInFlow.stage == .notifications)
        #expect(signInPrepareCount == 1)
        #expect(!signInDelivered)

        // Notification permission runs next; pre-await delivery is carried through Turn On.
        let notifTask = Task { await signInFlow.turnOnNotifications() }
        await Self.waitUntil { notifContinuation != nil }
        notifContinuation?.resume()
        notifContinuation = nil
        await notifTask.value

        #expect(signInPrepareCount == 1)
        #expect(signInDelivered)
        #expect(browserA.sidePaneUI.isRequested)
        #expect(browserA.sidePaneUI.section == .history)

        // 2. Suspended sign-up: delivery is prepared synchronously when handle submission starts
        //    (before handle check / save / print); if the originating browser is released before
        //    completion, delivery falls back to `frontBrowser` dropping only the pane step.
        let signUpService = PassportFixtureService()
        var setHandleContinuation: CheckedContinuation<Void, Never>?
        var setHandleEnteredContinuation: CheckedContinuation<Void, Never>?
        signUpService.onStep = { step in
            guard step == "setHandle:abe" else { return }
            await withCheckedContinuation { continuation in
                setHandleContinuation = continuation
                setHandleEnteredContinuation?.resume()
                setHandleEnteredContinuation = nil
            }
        }
        let signUpFlow = PassportFlow(
            service: signUpService, authorizer: StubPassportAuthorizer(),
            notifications: PassportNotificationsAsk(defaults: defaults, read: { .on }, ask: {})
        )
        await signUpFlow.signInForDevelopment()
        #expect(signUpFlow.stage == .handle)

        var signUpPrepareCount = 0
        var signUpDelivered = false
        signUpFlow.prepareSignedUp = {
            signUpPrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { frontBrowser },
                beforeOpen: { signUpDelivered = true }
            )
        }

        // Capture originating browser in a scope, then release it mid-sign-up.
        do {
            let originBrowser = try Self.makeUnloadedBrowser()
            frontBrowser = originBrowser
            signUpFlow.setHandleText("abe")
            await signUpFlow.submitHandle()
            #expect(signUpPrepareCount == 1)
            frontBrowser = browserB
        }

        if setHandleContinuation == nil {
            await withCheckedContinuation { setHandleEnteredContinuation = $0 }
        }
        #expect(setHandleContinuation != nil)
        #expect(signUpPrepareCount == 1)

        setHandleContinuation?.resume()
        setHandleContinuation = nil
        await Self.waitUntil { signUpFlow.stage == .print }
        #expect(signUpFlow.stage == .print)

        signUpFlow.finishPrint()
        await Self.waitUntil { signUpDelivered }
        #expect(signUpPrepareCount == 1)
        #expect(signUpDelivered)
        #expect(browserB.messagesUI.debugDroppedPaneDoors == ["passport.otherWindow"])
        #expect(browserB.sidePaneUI.isRequested)
        #expect(browserB.sidePaneUI.section == .history)
    }

    // MARK: P1 — Passport sign-in and sign-up resolve frontBrowser at delivery even while origin stays alive

    @Test func passportSignInAndSignUpDeliverToFrontWindowWhenOriginStaysAlive() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let wideLayout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        let browserA = try Self.makeBrowser()
        browserA.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browserA.duo.layout = wideLayout

        let browserB = try Self.makeBrowser()
        browserB.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browserB.duo.layout = wideLayout
        browserB.sidePaneUI.set(requested: true, section: .history, cause: .user)

        var frontBrowser: BrowserViewController? = browserA

        let suiteName = "PaneGateTests.passport.p1.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Returning-account sign-in: A stays alive with its original ticket still current while
        //    B becomes front. Delivery goes to B (matching dev) with only the pane step dropped.
        let signInService = PassportFixtureService()
        signInService.script.existingHandle = "abe"
        var signInContinuation: CheckedContinuation<Void, Never>?
        signInService.onStep = { step in
            guard step == "signInForDevelopment" else { return }
            await withCheckedContinuation { signInContinuation = $0 }
        }
        let signInFlow = PassportFlow(
            service: signInService, authorizer: StubPassportAuthorizer(),
            notifications: PassportNotificationsAsk(defaults: defaults, read: { .on }, ask: {})
        )
        var signInPrepareCount = 0
        var signInDelivered = 0
        var signInDeliveredContinuation: CheckedContinuation<Void, Never>?
        signInFlow.prepareSignedIn = {
            signInPrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { frontBrowser },
                beforeOpen: {
                    signInDelivered += 1
                    signInDeliveredContinuation?.resume()
                    signInDeliveredContinuation = nil
                }
            )
        }

        let signInTask = Task { await signInFlow.signInForDevelopment() }
        await Self.waitUntil { signInContinuation != nil }
        #expect(signInPrepareCount == 1)

        // Browser A stays alive with its ticket untouched; B becomes the front window.
        frontBrowser = browserB
        signInContinuation?.resume()
        signInContinuation = nil
        await signInTask.value
        if signInDelivered == 0 {
            await withCheckedContinuation { signInDeliveredContinuation = $0 }
        }

        #expect(signInPrepareCount == 1)
        #expect(signInDelivered == 1)
        #expect(!browserA.sidePaneUI.isRequested)
        #expect(browserA.messagesUI.debugDroppedPaneDoors.isEmpty)
        #expect(browserB.messagesUI.debugDroppedPaneDoors == ["passport.otherWindow"])
        #expect(browserB.sidePaneUI.isRequested)
        #expect(browserB.sidePaneUI.section == .history)

        // 2. Sign-up: A stays alive with its original ticket still current while B becomes front.
        frontBrowser = browserA
        browserB.messagesUI.debugDroppedPaneDoors.removeAll()

        let signUpService = PassportFixtureService()
        var setHandleContinuation: CheckedContinuation<Void, Never>?
        var setHandleEnteredContinuation: CheckedContinuation<Void, Never>?
        signUpService.onStep = { step in
            guard step == "setHandle:abe" else { return }
            await withCheckedContinuation { continuation in
                setHandleContinuation = continuation
                setHandleEnteredContinuation?.resume()
                setHandleEnteredContinuation = nil
            }
        }
        let signUpFlow = PassportFlow(
            service: signUpService, authorizer: StubPassportAuthorizer(),
            notifications: PassportNotificationsAsk(defaults: defaults, read: { .on }, ask: {})
        )
        await signUpFlow.signInForDevelopment()
        #expect(signUpFlow.stage == .handle)

        var signUpPrepareCount = 0
        var signUpDelivered = 0
        var signUpDeliveredContinuation: CheckedContinuation<Void, Never>?
        signUpFlow.prepareSignedUp = {
            signUpPrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { frontBrowser },
                beforeOpen: {
                    signUpDelivered += 1
                    signUpDeliveredContinuation?.resume()
                    signUpDeliveredContinuation = nil
                }
            )
        }

        signUpFlow.setHandleText("abe")
        await signUpFlow.submitHandle()
        #expect(signUpPrepareCount == 1)

        // Browser A stays alive with its ticket untouched; B becomes the front window.
        frontBrowser = browserB
        if setHandleContinuation == nil {
            await withCheckedContinuation { setHandleEnteredContinuation = $0 }
        }
        setHandleContinuation?.resume()
        setHandleContinuation = nil
        await Self.waitForStage(signUpFlow, toBe: .print)
        signUpFlow.finishPrint()
        if signUpDelivered == 0 {
            await withCheckedContinuation { signUpDeliveredContinuation = $0 }
        }

        #expect(signUpPrepareCount == 1)
        #expect(signUpDelivered == 1)
        #expect(!browserA.sidePaneUI.isRequested)
        #expect(browserA.messagesUI.debugDroppedPaneDoors.isEmpty)
        #expect(browserB.messagesUI.debugDroppedPaneDoors == ["passport.otherWindow"])
        #expect(browserB.sidePaneUI.isRequested)
        #expect(browserB.sidePaneUI.section == .history)
    }

    #if os(iOS)
    // MARK: P3 — PassportSignInForm actions prepare delivery synchronously before Task scheduling

    @Test func passportSignInFormPreparesDeliverySynchronouslyBeforeTaskScheduling() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let wideLayout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        let suiteName = "PaneGateTests.passport.p3.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Continue with Apple button: prepares synchronously before its Task executes.
        let browser1 = try Self.makeBrowser()
        browser1.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser1.duo.layout = wideLayout

        let appleService = PassportFixtureService()
        appleService.script.existingHandle = "abe"
        let appleFlow = PassportFlow(
            service: appleService, authorizer: ScriptedPassportAuthorizer(),
            notifications: PassportNotificationsAsk(defaults: defaults, read: { .on }, ask: {})
        )
        var applePrepareCount = 0
        var appleDelivered = false
        var appleDeliveredContinuation: CheckedContinuation<Void, Never>?
        appleFlow.prepareSignedIn = {
            applePrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { browser1 },
                beforeOpen: {
                    appleDelivered = true
                    appleDeliveredContinuation?.resume()
                    appleDeliveredContinuation = nil
                }
            )
        }
        let appleForm = PassportSignInForm(flow: appleFlow, place: .sheet, scroll: nil, pinned: nil)
        appleForm.triggerAppleContinue()
        // Synchronously before the scheduled Task runs: delivery is already prepared.
        #expect(applePrepareCount == 1)
        // Mutating the pane before the Task runs invalidates the pre-Task ticket.
        browser1.sidePaneUI.set(requested: true, section: .history, cause: .user)
        if !appleDelivered {
            await withCheckedContinuation { appleDeliveredContinuation = $0 }
        }
        #expect(applePrepareCount == 1)
        #expect(appleDelivered)
        #expect(browser1.sidePaneUI.isRequested)
        #expect(browser1.sidePaneUI.section == .history)

        // 2. Username Return (`submitHandle`): prepares synchronously before its Task executes.
        let browser2 = try Self.makeBrowser()
        browser2.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser2.duo.layout = wideLayout

        let submitService = PassportFixtureService()
        var submitContinuation: CheckedContinuation<Void, Never>?
        var submitEnteredContinuation: CheckedContinuation<Void, Never>?
        submitService.onStep = { step in
            guard step == "setHandle:abe" else { return }
            await withCheckedContinuation { continuation in
                submitContinuation = continuation
                submitEnteredContinuation?.resume()
                submitEnteredContinuation = nil
            }
        }
        let submitFlow = PassportFlow(
            service: submitService, authorizer: StubPassportAuthorizer(),
            notifications: PassportNotificationsAsk(defaults: defaults, read: { .on }, ask: {})
        )
        await submitFlow.signInForDevelopment()
        #expect(submitFlow.stage == .handle)
        submitFlow.setHandleText("abe")
        #expect(submitFlow.handleStatus == .checking)

        var submitPrepareCount = 0
        var submitDelivered = false
        var submitDeliveredContinuation: CheckedContinuation<Void, Never>?
        submitFlow.prepareSignedUp = {
            submitPrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { browser2 },
                beforeOpen: {
                    submitDelivered = true
                    submitDeliveredContinuation?.resume()
                    submitDeliveredContinuation = nil
                }
            )
        }
        let submitForm = PassportSignInForm(flow: submitFlow, place: .sheet, scroll: nil, pinned: nil)
        submitForm.triggerHandleSubmit()
        #expect(submitPrepareCount == 1)
        browser2.sidePaneUI.set(requested: true, section: .history, cause: .user)

        if submitContinuation == nil {
            await withCheckedContinuation { submitEnteredContinuation = $0 }
        }
        submitContinuation?.resume()
        submitContinuation = nil
        await Self.waitForStage(submitFlow, toBe: .print)
        submitFlow.finishPrint()
        if !submitDelivered {
            await withCheckedContinuation { submitDeliveredContinuation = $0 }
        }
        #expect(submitPrepareCount == 1)
        #expect(submitDelivered)
        #expect(browser2.sidePaneUI.isRequested)
        #expect(browser2.sidePaneUI.section == .history)

        // 3. Username Continue (`setHandle`): prepares synchronously before its Task executes.
        let browser3 = try Self.makeBrowser()
        browser3.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser3.duo.layout = wideLayout

        let continueService = PassportFixtureService()
        let continueFlow = PassportFlow(
            service: continueService, authorizer: StubPassportAuthorizer(),
            notifications: PassportNotificationsAsk(defaults: defaults, read: { .on }, ask: {})
        )
        await continueFlow.signInForDevelopment()
        #expect(continueFlow.stage == .handle)
        continueFlow.setHandleText("zoe")
        await Self.waitForHandleAvailable(continueFlow)
        #expect(continueFlow.canSetHandle)

        var continuePrepareCount = 0
        var continueDelivered = false
        var continueDeliveredContinuation: CheckedContinuation<Void, Never>?
        continueFlow.prepareSignedUp = {
            continuePrepareCount += 1
            return BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { browser3 },
                beforeOpen: {
                    continueDelivered = true
                    continueDeliveredContinuation?.resume()
                    continueDeliveredContinuation = nil
                }
            )
        }
        let continueForm = PassportSignInForm(flow: continueFlow, place: .sheet, scroll: nil, pinned: nil)
        continueForm.triggerHandleContinue()
        #expect(continuePrepareCount == 1)
        browser3.sidePaneUI.set(requested: true, section: .history, cause: .user)

        await Self.waitForStage(continueFlow, toBe: .print)
        continueFlow.finishPrint()
        if !continueDelivered {
            await withCheckedContinuation { continueDeliveredContinuation = $0 }
        }
        #expect(continuePrepareCount == 1)
        #expect(continueDelivered)
        #expect(browser3.sidePaneUI.isRequested)
        #expect(browser3.sidePaneUI.section == .history)
    }
    #endif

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
        //    History open and creates the hidden wide pane controller with the conversation open.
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
        // The pane is on screen, as the layout has it once History is asked for.
        wideBrowser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: true, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        let openedWidePane = wideBrowser.openMessages(
            conversationID: targetID.uuidString, cause: .late(wideStaleTicket, door: "notification")
        )
        #expect(!openedWidePane)
        #expect(wideBrowser.sidePaneUI.section == .history)
        #expect(wideBrowser.messagesUI.surface == nil)
        let preparedPaneMessages = try #require(wideBrowser.sidePaneUI.controller?.messages)
        #expect(preparedPaneMessages.openConversation == targetID)
        #expect(!preparedPaneMessages.isShown)

        #expect(wideBrowser.showMessages(cause: .user))
        #expect(wideBrowser.sidePaneUI.controller?.messages?.openConversation == targetID)
        #expect(wideBrowser.sidePaneUI.controller?.messages?.isShown == true)

        // 2. Narrow layout (full-screen surface): neither controller exists yet; stale conversation
        //    open creates the hidden narrow surface with the conversation open and keeps History.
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
        #expect(narrowBrowser.sidePaneUI.controller?.messages == nil)
        let preparedSurface = try #require(narrowBrowser.messagesUI.surface)
        #expect(preparedSurface.openConversation == targetID)
        #expect(!preparedSurface.isShown)
        #expect(preparedSurface.view.isHidden)

        #expect(narrowBrowser.showMessages(cause: .user))
        #expect(narrowBrowser.messagesUI.surface?.openConversation == targetID)
        #expect(narrowBrowser.messagesUI.surface?.isShown == true)
    }

    // MARK: P5 — Stale conversation open after resize targets the current layout's controller

    @Test func staleConversationOpenAfterResizeTargetsCurrentLayoutController() throws {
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

        // 1. Narrow -> Wide with only the narrow surface already created: stale open must open in
        //    the wide side-pane controller (creating it hidden), never in the hidden surface.
        do {
            let browser1 = try Self.makeBrowser()
            let window1 = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            browser1.traitOverrides.horizontalSizeClass = .compact
            browser1.traitOverrides.verticalSizeClass = .regular
            window1.rootViewController = browser1
            window1.isHidden = false
            defer {
                browser1.sheetUI.driver.jump(to: 0)
                browser1.messagesUI.surfaceDriver.jump(to: 0)
                browser1.sidePaneUI.divider?.cancel(relayout: false)
                window1.isHidden = true
                window1.rootViewController = nil
            }
            browser1.updateTraitsIfNeeded()
            browser1.updateDuoLayout()
            browser1.view.layoutIfNeeded()
            #expect(browser1.duo.layout?.sidePaneAvailable == false)
            #expect(browser1.showMessages(cause: .user))
            #expect(browser1.setMessagesOpen(false, motion: .instant, cause: .user))
            #expect(browser1.messagesUI.surface != nil)
            #expect(browser1.sidePaneUI.controller?.messages == nil)

            window1.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
            browser1.view.frame = window1.bounds
            browser1.traitOverrides.horizontalSizeClass = .regular
            browser1.traitOverrides.verticalSizeClass = .regular
            browser1.updateTraitsIfNeeded()
            browser1.updateDuoLayout()
            browser1.view.layoutIfNeeded()
            browser1.messagesFollowLayout()
            #expect(browser1.duo.layout?.sidePaneAvailable == true)
            #expect(browser1.messagesUI.surface != nil)
            #expect(browser1.sidePaneUI.controller?.messages == nil)

            let staleWideTicket = browser1.sidePaneUI.ticket()
            #expect(browser1.openSidePane(.history, cause: .user))
            let openedWide = browser1.openMessages(
                conversationID: targetID.uuidString, cause: .late(staleWideTicket, door: "notification")
            )
            #expect(!openedWide)
            #expect(browser1.sidePaneUI.isRequested)
            #expect(browser1.sidePaneUI.section == .history)
            #expect(browser1.sidePaneUI.controller?.section == .history)
            #expect(browser1.messagesUI.surface?.openConversation == nil)
            let widePaneMessages = try #require(browser1.sidePaneUI.controller?.messages)
            #expect(widePaneMessages.openConversation == targetID)
            #expect(!widePaneMessages.isShown)

            #expect(browser1.showMessages(cause: .user))
            #expect(browser1.sidePaneUI.controller?.messages?.openConversation == targetID)
            #expect(browser1.sidePaneUI.controller?.messages?.isShown == true)
        }

        // 2. Wide -> Narrow with only the wide side-pane controller already created: stale open
        //    must open in the narrow surface (creating it hidden), never in the hidden pane.
        do {
            let browser2 = try Self.makeBrowser()
            let window2 = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
            browser2.traitOverrides.horizontalSizeClass = .regular
            browser2.traitOverrides.verticalSizeClass = .regular
            window2.rootViewController = browser2
            window2.isHidden = false
            defer {
                browser2.sheetUI.driver.jump(to: 0)
                browser2.messagesUI.surfaceDriver.jump(to: 0)
                browser2.sidePaneUI.divider?.cancel(relayout: false)
                window2.isHidden = true
                window2.rootViewController = nil
            }
            browser2.updateTraitsIfNeeded()
            browser2.updateDuoLayout()
            browser2.view.layoutIfNeeded()
            #expect(browser2.duo.layout?.sidePaneAvailable == true)
            #expect(browser2.showMessages(cause: .user))
            #expect(browser2.closeSidePane(animated: false, cause: .user))
            #expect(browser2.sidePaneUI.controller?.messages != nil)
            #expect(browser2.messagesUI.surface == nil)

            window2.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            browser2.view.frame = window2.bounds
            browser2.traitOverrides.horizontalSizeClass = .compact
            browser2.traitOverrides.verticalSizeClass = .regular
            browser2.updateTraitsIfNeeded()
            browser2.updateDuoLayout()
            browser2.view.layoutIfNeeded()
            browser2.messagesFollowLayout()
            #expect(browser2.duo.layout?.sidePaneAvailable == false)
            #expect(browser2.sidePaneUI.controller?.messages != nil)
            #expect(browser2.messagesUI.surface == nil)

            let staleNarrowTicket = browser2.sidePaneUI.ticket()
            browser2.sidePaneUI.set(requested: true, section: .history, cause: .user)
            let openedNarrow = browser2.openMessages(
                conversationID: targetID.uuidString, cause: .late(staleNarrowTicket, door: "passport")
            )
            #expect(!openedNarrow)
            #expect(!browser2.isMessagesSurfaceOpen)
            #expect(browser2.sidePaneUI.isRequested)
            #expect(browser2.sidePaneUI.section == .history)
            #expect(browser2.sidePaneUI.controller?.messages?.openConversation == nil)
            let narrowSurface = try #require(browser2.messagesUI.surface)
            #expect(narrowSurface.openConversation == targetID)
            #expect(!narrowSurface.isShown)
            #expect(narrowSurface.view.isHidden)

            #expect(browser2.showMessages(cause: .user))
            #expect(browser2.messagesUI.surface?.openConversation == targetID)
            #expect(browser2.messagesUI.surface?.isShown == true)
        }
    }

    // MARK: P4 — Show Tabs matches dev's fallback for both current and stale tickets

    @Test func currentShowTabsMatchesDevFallbackAndClosesMessages() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let narrowLayout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))

        // 1. Current ticket after restore with a page tab and Messages open: pane step closes
        //    Messages, gallery presents, and dev's exact `presentGallery(...) == nil` fallback
        //    invokes `beginAddressEditing()` whenever `presentGallery` returns nil.
        let browser1 = try Self.makeBrowser()
        browser1.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser1.duo.layout = narrowLayout
        _ = await browser1.session.tabs.restoreSession()
        let tab1 = browser1.session.tabs.newTab(url: URL(string: "https://example.com/page")!)
        browser1.show(tab1)
        browser1.setMessagesOpen(true, motion: .instant, cause: .user)
        #expect(browser1.isMessagesSurfaceOpen)

        let currentTicket1 = browser1.sidePaneUI.ticket()
        browser1.perform(.showTabs, cause: .late(currentTicket1, door: "system.showTabs"))
        #expect(!browser1.isMessagesSurfaceOpen)
        #expect(browser1.isShowingGallery)
        #expect(browser1.focusUI.debugBeginAddressEditingCount == 1)

        // 2. Current ticket with no cards (lone fallback only): gallery stays shut and
        //    `beginAddressEditing()` runs.
        let browser2 = try Self.makeBrowser()
        browser2.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser2.duo.layout = narrowLayout
        _ = await browser2.session.tabs.restoreSession()

        let currentTicket2 = browser2.sidePaneUI.ticket()
        browser2.perform(.showTabs, cause: .late(currentTicket2, door: "system.showTabs"))
        #expect(!browser2.isShowingGallery)
        #expect(browser2.focusUI.debugBeginAddressEditingCount == 1)

        // 3. Cold-launch deferred Show Tabs (`sessionDidLoadForCommands`) with a current ticket:
        //    closes Messages, opens gallery, and runs dev's `presentGallery(...) == nil` fallback.
        let browser3 = try Self.makeBrowser()
        browser3.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser3.duo.layout = narrowLayout
        let tab3 = browser3.session.tabs.newTab(url: URL(string: "https://example.com/page-three")!)
        browser3.show(tab3)
        browser3.setMessagesOpen(true, motion: .instant, cause: .user)
        #expect(!browser3.session.tabs.isRestoreDone)
        #expect(browser3.isMessagesSurfaceOpen)

        let currentTicket3 = browser3.sidePaneUI.ticket()
        browser3.perform(.showTabs, cause: .late(currentTicket3, door: "system.showTabs"))
        #expect(browser3.showTabsAwaitingSession)
        #expect(browser3.isMessagesSurfaceOpen)

        browser3.sessionDidLoadForCommands()
        #expect(!browser3.isMessagesSurfaceOpen)
        #expect(browser3.isShowingGallery)
        #expect(browser3.focusUI.debugBeginAddressEditingCount == 1)
    }

    @Test func staleShowTabsStillPresentsGalleryWhileMessagesSurfaceIsOpen() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        // 1. Post-restore stale `perform(.showTabs, cause: .late)` on a window-backed browser
        //    whose page can snapshot: gallery zooms open, Messages stays, and address editing is
        //    NOT invoked (dev eligibility, S1).
        let browser1 = try Self.makeBrowser()
        let window1 = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        browser1.traitOverrides.horizontalSizeClass = .compact
        browser1.traitOverrides.verticalSizeClass = .regular
        window1.rootViewController = browser1
        window1.isHidden = false
        defer {
            browser1.tabsUI.galleryTransition?.cancel()
            window1.isHidden = true
            window1.rootViewController = nil
        }
        _ = await browser1.session.tabs.restoreSession()
        let tab1 = browser1.session.tabs.newTab(url: URL(string: "https://example.com/page")!)
        browser1.show(tab1)
        browser1.endAddressEditing()
        browser1.view.layoutIfNeeded()
        CATransaction.flush()
        await Self.waitUntil { browser1.webContainer.snapshotView(afterScreenUpdates: false) != nil }
        try #require(browser1.webContainer.snapshotView(afterScreenUpdates: false) != nil)

        let staleTicket = browser1.sidePaneUI.ticket()
        browser1.setMessagesOpen(true, motion: .instant, cause: .user)
        #expect(browser1.isMessagesSurfaceOpen)

        browser1.perform(.showTabs, cause: .late(staleTicket, door: "system.showTabs"))
        #expect(browser1.isShowingGallery)
        #expect(browser1.isMessagesSurfaceOpen)
        #expect(browser1.focusUI.debugBeginAddressEditingCount == 0)

        // 2. Cold-launch deferred Show Tabs (`sessionDidLoadForCommands`) on a window-backed
        //    browser whose page can snapshot after Messages opened: gallery zooms open, Messages
        //    stays, and address editing is NOT invoked (S1).
        let browser2 = try Self.makeBrowser()
        let tab2 = browser2.session.tabs.newTab(url: URL(string: "https://example.com/page-two")!)
        browser2.show(tab2)
        browser2.endAddressEditing()
        #expect(!browser2.session.tabs.isRestoreDone)

        browser2.perform(.showTabs, cause: .user)
        #expect(browser2.showTabsAwaitingSession)

        let window2 = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        browser2.traitOverrides.horizontalSizeClass = .compact
        browser2.traitOverrides.verticalSizeClass = .regular
        window2.rootViewController = browser2
        window2.isHidden = false
        defer {
            browser2.tabsUI.galleryTransition?.cancel()
            window2.isHidden = true
            window2.rootViewController = nil
        }
        browser2.view.layoutIfNeeded()
        CATransaction.flush()
        browser2.setMessagesOpen(true, motion: .instant, cause: .user)
        #expect(browser2.isMessagesSurfaceOpen)

        await Self.waitUntil { browser2.webContainer.snapshotView(afterScreenUpdates: false) != nil }
        try #require(browser2.webContainer.snapshotView(afterScreenUpdates: false) != nil)
        if browser2.showTabsAwaitingSession {
            browser2.sessionDidLoadForCommands()
        }
        #expect(!browser2.showTabsAwaitingSession)
        #expect(browser2.isShowingGallery)
        #expect(browser2.isMessagesSurfaceOpen)
        #expect(browser2.focusUI.debugBeginAddressEditingCount == 0)
    }

    @Test func staleShowTabsWithUnavailableSnapshotRunsDevFallback() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        browser.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        _ = await browser.session.tabs.restoreSession()
        let tab = browser.session.tabs.newTab(url: URL(string: "https://example.com/no-snapshot")!)
        browser.show(tab)
        #expect(browser.webContainer.snapshotView(afterScreenUpdates: false) == nil)

        let staleTicket = browser.sidePaneUI.ticket()
        browser.setMessagesOpen(true, motion: .instant, cause: .user)
        #expect(browser.isMessagesSurfaceOpen)

        browser.perform(.showTabs, cause: .late(staleTicket, door: "system.showTabs"))
        #expect(browser.isShowingGallery)
        #expect(browser.isMessagesSurfaceOpen)
        #expect(browser.focusUI.debugBeginAddressEditingCount == 1)
    }

    @Test func showTabsKeepsPostViewerOverMessages() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        defer { browser.dismissPostViewer() }
        browser.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        _ = await browser.session.tabs.restoreSession()
        let tab = browser.session.tabs.newTab(url: URL(string: "https://example.com/viewer-page")!)
        browser.show(tab)
        browser.setMessagesOpen(true, motion: .instant, cause: .user)
        let surface = try #require(browser.messagesUI.surface)
        let post = Self.makePost(url: URL(string: "https://www.instagram.com/p/over-messages-post/")!)
        #expect(browser.openPostViewer(post, from: surface, cause: .user))
        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.placement == .overMessages)

        let currentTicket = browser.sidePaneUI.ticket()
        browser.perform(.showTabs, cause: .late(currentTicket, door: "system.showTabs"))
        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.placement == .overMessages)
        #expect(!browser.isShowingGallery)
        #expect(browser.isMessagesSurfaceOpen)
    }

    // MARK: S3 — Stale narrow conversation open ends address editing and reads conversation once

    @Test func staleNarrowConversationOpenEndsAddressEditingAndReadsOnce() throws {
        let countingModel = CountingMessagesModel()
        let targetID = try #require(countingModel.conversations.first?.id)
        let baselineModel = CountingMessagesModel()
        let baselineSurface = MessagesViewController(model: baselineModel, style: .fullScreen)
        baselineSurface.open(targetID, animated: false)
        let expectedReads = baselineModel.messagesReadCounts[targetID, default: 0]

        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = countingModel
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        browser.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        #expect(browser.isEditingAddress)

        let staleTicket = browser.sidePaneUI.ticket()
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)

        let opened = browser.openMessages(
            conversationID: targetID.uuidString, cause: .late(staleTicket, door: "notification")
        )
        #expect(!opened)
        #expect(!browser.isEditingAddress)
        #expect(!browser.isMessagesSurfaceOpen)
        #expect(browser.sidePaneUI.section == .history)
        let surface = try #require(browser.messagesUI.surface)
        #expect(surface.openConversation == targetID)
        #expect(!surface.isShown)
        #expect(surface.view.isHidden)
        #expect(countingModel.messagesReadCounts[targetID, default: 0] == expectedReads)

        // Unknown conversation ID preserves dev's `summary(id) != nil` eligibility with zero reads.
        let unknownID = UUID()
        let openedUnknown = browser.openMessages(
            conversationID: unknownID.uuidString, cause: .late(staleTicket, door: "notification")
        )
        #expect(!openedUnknown)
        #expect(countingModel.messagesReadCounts[unknownID, default: 0] == 0)
    }

    // MARK: R1 — Queued Search keeps a newer post viewer while user address submit dismisses it

    @Test func queuedSearchWithStaleTicketKeepsOpenPostViewerOnFallbackTab() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
        }
        browser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: true, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        _ = await browser.session.tabs.restoreSession()
        let fallback = browser.showFallbackTab(private: false, profile: browser.session.tabs.activeProfile)
        #expect(browser.currentTab === fallback)
        #expect(browser.session.tabs.isFallback(fallback.id))

        let staleTicket = browser.sidePaneUI.ticket()
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        let controller = MessagesViewController(model: model, style: .pane)
        let postURL = URL(string: "https://www.instagram.com/p/viewer-stays/")!
        #expect(browser.openPostViewer(Self.makePost(url: postURL), from: controller, cause: .user))
        #expect(browser.isShowingPostViewer)

        let expectedSearchURL = try #require(browser.data.searchEngine.resultsURL(for: "plain"))
        browser.perform(.search("plain"), cause: .late(staleTicket, door: "system.search"))

        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.content?.url == postURL)
        #expect(browser.currentTab === fallback)
        #expect(fallback.url == expectedSearchURL)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .messages)

        // Synchronous user address submit still dismisses the viewer beside the pane.
        browser.pill.textField.text = "https://example.com/user-typed"
        _ = browser.textFieldShouldReturn(browser.pill.textField)
        #expect(!browser.isShowingPostViewer)
        #expect(browser.currentTab?.url == URL(string: "https://example.com/user-typed")!)
    }

    // MARK: R3 — Late card answer opens during previous viewer's automatic close fade

    @Test func lateCardAnswerDuringAutomaticViewerCloseOpensNewViewerAndKeepsHistory() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }
        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)

        let controller = MessagesViewController(model: model, style: .pane)
        let urlA = URL(string: "https://www.instagram.com/p/post-a/")!
        let urlB = URL(string: "https://www.instagram.com/p/post-b/")!
        let urlC = URL(string: "https://www.instagram.com/p/post-c/")!

        // 1. Viewer A opens beside Messages and settles to `.shown`.
        #expect(browser.openPostViewer(Self.makePost(url: urlA), from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        #expect(browser.messagesUI.viewer.rules.phase == .shown)
        #expect(browser.messagesUI.viewer.leavesWithMessages)

        // 2. Card B is tapped while Messages is open, then the user switches the pane to History.
        browser.messagesOpenPost(Self.sendPost(url: urlB, in: model), from: controller, cause: .user)
        await opener.waitForRequestCount(1)

        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
        #expect(browser.messagesUI.viewer.rules.phase == .closing)
        #expect(browser.messagesUI.viewer.isClosingAutomatically)

        // 3. B answers negatively during A's automatic fade: A finishes closing synchronously,
        //    its fade completion is invalidated, B opens, and History stays selected.
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(!browser.messagesUI.isOfferingCardToApp)

        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.content?.url == urlB)
        #expect(!browser.messagesUI.viewer.isClosingAutomatically)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)

        await Self.waitForPostViewerPhase(browser, .shown)
        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.rules.phase == .shown)
        #expect(browser.messagesUI.viewer.content?.url == urlB)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)

        // 4. An explicit user close stays refused and `openPostViewer` returns true (dev parity:
        //    never falls through to opening a regular tab) while keeping the closing viewer untouched.
        let tabCountBeforeExplicit = browser.session.tabs.entries(private: false).count
        browser.closePostViewer()
        #expect(browser.messagesUI.viewer.rules.phase == .closing)
        #expect(!browser.messagesUI.viewer.isClosingAutomatically)
        #expect(browser.openPostViewer(Self.makePost(url: urlC), from: controller, cause: .user))
        #expect(browser.messagesUI.viewer.rules.phase == .closing)
        #expect(browser.messagesUI.viewer.content?.url == urlB)
        #expect(browser.session.tabs.entries(private: false).count == tabCountBeforeExplicit)
        await Self.waitForPostViewerPhase(browser, .closed)
        #expect(browser.messagesUI.viewer.rules.phase == .closed)
    }

    // MARK: R4 — Queued popup child from viewer tab survives automatic close during and after fade

    @Test func popupChildFromAutomaticallyClosedViewerOpensDuringAndAfterFadeWithoutChangingPane() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)

        let controller = MessagesViewController(model: model, style: .pane)

        // 1. Popup replay child arrives DURING the automatic close fade.
        #expect(browser.openPostViewer(Self.makePost(url: URL(string: "https://www.instagram.com/p/viewer-fade/")!), from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        let opener1 = try #require(browser.messagesUI.viewer.tab)
        let replayTicket1 = browser.sidePaneUI.ticket()

        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        #expect(browser.messagesUI.viewer.rules.phase == .closing)
        #expect(browser.messagesUI.viewer.isClosingAutomatically)

        let child1 = browser.session.pool.makeTab()
        browser.pool(browser.session.pool, didOpen: child1, from: opener1, ticket: replayTicket1)
        #expect(!browser.isShowingPostViewer)
        #expect(browser.session.tabs.entry(opener1.id) != nil)
        #expect(browser.session.tabs.entry(child1.id) != nil)
        #expect(browser.session.tabs.entry(child1.id)?.openerID == opener1.id)
        #expect(browser.currentTab === child1)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)

        // 2. Popup replay child arrives AFTER the automatic close fade completes (opener is warm).
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        #expect(browser.isMessagesInPane)
        #expect(browser.openPostViewer(Self.makePost(url: URL(string: "https://www.instagram.com/p/viewer-warm/")!), from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        let opener2 = try #require(browser.messagesUI.viewer.tab)
        let replayTicket2 = browser.sidePaneUI.ticket()

        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        await Self.waitForPostViewerPhase(browser, .closed)
        #expect(browser.messagesUI.viewer.rules.phase == .closed)
        #expect(browser.messagesUI.viewer.warmTab === opener2)
        #expect(browser.messagesUI.viewer.warmClosedAutomatically)

        let child2 = browser.session.pool.makeTab()
        browser.pool(browser.session.pool, didOpen: child2, from: opener2, ticket: replayTicket2)
        #expect(browser.session.tabs.entry(opener2.id) != nil)
        #expect(browser.session.tabs.entry(child2.id) != nil)
        #expect(browser.session.tabs.entry(child2.id)?.openerID == opener2.id)
        #expect(browser.currentTab === child2)
        #expect(browser.messagesUI.viewer.warmTab == nil)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)

        // 3. Explicit user close still refuses a child tab (dev parity).
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        #expect(browser.openPostViewer(Self.makePost(url: URL(string: "https://www.instagram.com/p/viewer-explicit/")!), from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        let opener3 = try #require(browser.messagesUI.viewer.tab)
        browser.closePostViewer()
        #expect(browser.messagesUI.viewer.rules.phase == .closing)
        #expect(!browser.messagesUI.viewer.isClosingAutomatically)

        let child3 = browser.session.pool.makeTab()
        browser.pool(browser.session.pool, didOpen: child3, from: opener3, ticket: browser.sidePaneUI.ticket())
        #expect(browser.session.tabs.entry(child3.id) == nil)
        #expect(browser.currentTab === child2)
    }

    // MARK: Ordinary links (owner, 2026-12-26)

    /// A post closed after its viewer went on to a page: the card shows the post again, not that
    /// page. One closed on the post is kept as it was.
    @Test func aCardTappedAgainShowsItsPostNotThePageFollowedFromIt() async throws {
        let model = MessagesFixtureModel(.standard)
        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.show(browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!))
        let controller = MessagesViewController(model: model, style: .pane)
        let post = Self.makePost(url: URL(string: "https://www.instagram.com/p/followed-away/")!)

        #expect(browser.openPostViewer(post, from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        let first = try #require(browser.messagesUI.viewer.tab)
        browser.closePostViewer()
        await Self.waitForPostViewerPhase(browser, .closed)
        #expect(browser.openPostViewer(post, from: controller, cause: .user))
        #expect(browser.messagesUI.viewer.tab === first, "closed on the post: kept")

        await Self.waitForPostViewerPhase(browser, .shown)
        first.load(URL(string: "https://example.com/followed")!)
        #expect(!first.showsPostFrame)
        browser.closePostViewer()
        await Self.waitForPostViewerPhase(browser, .closed)
        #expect(browser.openPostViewer(post, from: controller, cause: .user))
        let again = try #require(browser.messagesUI.viewer.tab)
        #expect(again !== first, "the page followed from it is not back")
        #expect(again.showsPostFrame)
        #expect(browser.messagesUI.viewer.warmTab == nil)
    }

    /// An ordinary link's card beside the page: two quick taps ask iOS once. An app that takes it
    /// leaves the tabs and the chat alone; with none, one new tab and the pane closes.
    @Test func anOrdinaryLinkCardOpensOneTabOrItsApp() async throws {
        let model = MessagesFixtureModel(.standard)
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }
        let browser = try Self.makeBrowser()
        browser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        let initial = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initial)
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        let before = browser.session.tabs.entries(private: false).count
        let controller = MessagesViewController(model: model, style: .pane)
        controller.open(MessagesFixtureModel.Conversation.ana, animated: false)
        let url = URL(string: "https://example.com/ordinary")!
        let post = Self.sendPost(url: url, in: model)

        browser.messagesOpenPost(post, from: controller, cause: .user)
        browser.messagesOpenPost(post, from: controller, cause: .user)
        await opener.waitForRequestCount(1)
        opener.answerNext(true)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(opener.receivedCount == 1)
        #expect(browser.currentTab === initial)
        #expect(browser.session.tabs.entries(private: false).count == before)
        #expect(browser.sidePaneUI.isRequested)

        for count in 1...2 {
            browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
            browser.messagesOpenPost(post, from: controller, cause: .user)
            await opener.waitForRequestCount(1 + count)
            opener.answerNext(false)
            await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
            #expect(!browser.isShowingPostViewer)
            #expect(browser.currentTab?.url == url)
            #expect(browser.session.tabs.entries(private: false).count == before + count)
            #expect(!browser.sidePaneUI.isRequested)
        }
    }

    // MARK: Slip 1 — Refused repeat card tap keeps shown viewer without opening a duplicate tab

    @Test func tappingSameCardWhileShownKeepsViewerWithoutAddingTab() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        let tabCountBefore = browser.session.tabs.entries(private: false).count

        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)

        let controller = MessagesViewController(model: model, style: .pane)
        let post = Self.sendPost(url: URL(string: "https://www.instagram.com/p/same-card/")!, in: model)

        // 1. First tap opens the post viewer beside Messages and settles to `.shown`.
        browser.messagesOpenPost(post, from: controller, cause: .user)
        await opener.waitForRequestCount(1)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        await Self.waitForPostViewerPhase(browser, .shown)

        let originalTab = try #require(browser.messagesUI.viewer.tab)
        let originalView = try #require(browser.messagesUI.viewer.view)
        let originalGeneration = browser.messagesUI.viewer.generation
        #expect(browser.isShowingPostViewer)
        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)

        // 2. Tap the same card again while its post is shown: refused open returns true as on dev,
        //    so no fallback tab is created and the existing viewer stays untouched.
        browser.messagesOpenPost(post, from: controller, cause: .user)
        await opener.waitForRequestCount(2)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }

        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.currentTab === initialTab)
        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.rules.phase == .shown)
        #expect(browser.messagesUI.viewer.tab === originalTab)
        #expect(browser.messagesUI.viewer.view === originalView)
        #expect(browser.messagesUI.viewer.generation == originalGeneration)
        #expect(browser.messagesUI.viewer.content?.url == post.card.url)
    }

    // MARK: Slip 2 — Only pre-close popup replays may adopt an automatically closed warm viewer

    @Test func preClosePopupReplayFromAutomaticallyClosedViewerIsAdopted() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        let tabCountBefore = browser.session.tabs.entries(private: false).count
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)

        let controller = MessagesViewController(model: model, style: .pane)
        #expect(browser.openPostViewer(Self.makePost(url: URL(string: "https://www.instagram.com/p/pre-close-popup/")!), from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        let opener = try #require(browser.messagesUI.viewer.tab)

        // Capture the replay's pane ticket before Messages leaves the side pane (as `WebViewPool`
        // does via `host?.popupPaneTicket(for: tab)` when queueing a pop-up replay).
        let preCloseTicket = try #require(browser.popupPaneTicket(for: opener))

        // Leaving Messages triggers the automatic close; the viewer settles into `warmTab`.
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        await Self.waitForPostViewerPhase(browser, .closed)
        #expect(browser.messagesUI.viewer.warmTab === opener)
        #expect(browser.messagesUI.viewer.warmClosedAutomatically)

        // The pre-close replay completes after the close: opener is adopted, child opens, and
        // History stays selected.
        let child = browser.session.pool.makeTab()
        browser.pool(browser.session.pool, didOpen: child, from: opener, ticket: preCloseTicket)

        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore + 2)
        #expect(browser.session.tabs.entry(opener.id) != nil)
        #expect(browser.session.tabs.entry(child.id) != nil)
        #expect(browser.session.tabs.entry(child.id)?.openerID == opener.id)
        #expect(browser.currentTab === child)
        #expect(browser.messagesUI.viewer.warmTab == nil)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
    }

    @Test func freshPopupRequestAfterViewerBecameWarmIsRefused() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        let tabCountBefore = browser.session.tabs.entries(private: false).count
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)

        let controller = MessagesViewController(model: model, style: .pane)
        #expect(browser.openPostViewer(Self.makePost(url: URL(string: "https://www.instagram.com/p/warm-fresh-popup/")!), from: controller, cause: .user))
        await Self.waitForPostViewerPhase(browser, .shown)
        let opener = try #require(browser.messagesUI.viewer.tab)

        // Messages leaves the side pane; the viewer closes automatically and becomes warm.
        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        await Self.waitForPostViewerPhase(browser, .closed)
        #expect(browser.messagesUI.viewer.rules.phase == .closed)
        #expect(browser.messagesUI.viewer.warmTab === opener)
        #expect(browser.messagesUI.viewer.warmClosedAutomatically)

        // 1. A fresh pop-up requested AFTER the viewer became warm (ticket captured now via
        //    `popupPaneTicket`, as `WebViewPool+Popups` does) is refused: no new tab, opener stays
        //    warm and hidden, and the pane stays on History.
        let postCloseTicket = try #require(browser.popupPaneTicket(for: opener))
        let freshChild = browser.session.pool.makeTab()
        browser.pool(browser.session.pool, didOpen: freshChild, from: opener, ticket: postCloseTicket)

        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.session.tabs.entry(opener.id) == nil)
        #expect(browser.session.tabs.entry(freshChild.id) == nil)
        #expect(browser.currentTab === initialTab)
        #expect(browser.messagesUI.viewer.warmTab === opener)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)

        // 2. A fresh pop-up with no ticket (3-arg `didOpen`) is also refused.
        let unticketedChild = browser.session.pool.makeTab()
        browser.pool(browser.session.pool, didOpen: unticketedChild, from: opener)

        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.session.tabs.entry(opener.id) == nil)
        #expect(browser.session.tabs.entry(unticketedChild.id) == nil)
        #expect(browser.currentTab === initialTab)
        #expect(browser.messagesUI.viewer.warmTab === opener)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
    }

    // MARK: Chat gallery late opener — ticket captured at tap gates both link and post opens

    @Test func galleryLateOpenerDropsPaneEffectAfterNewerUserPaneRequest() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        let appOpener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = appOpener
        defer {
            appOpener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        // Wide pane: Messages open at Full Width.
        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        browser.sidePaneUI.set(requested: true, section: .messages, takesOver: true, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)
        #expect(browser.sidePaneUI.takesOver)

        let controller = try #require(browser.makeMessagesController(style: .pane))
        let takeLateOpener = try #require(controller.takeLateOpener)

        // 1. Link opener taken at tap, then user switches to History at Full Width:
        //    link opens its tab, while the pane stays on History at Full Width.
        let linkOpener = takeLateOpener()
        browser.sidePaneUI.set(requested: true, section: .history, takesOver: true, cause: .user)
        #expect(browser.sidePaneUI.section == .history && browser.sidePaneUI.takesOver)

        let linkURL = URL(string: "https://example.com/gallery-stale-link")!
        linkOpener.openLink(linkURL)
        await appOpener.waitForRequestCount(1)
        appOpener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == linkURL)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)

        // 2. Post opener taken at tap, then user switches to History at Full Width before openPost runs:
        //    post viewer opens, while the pane stays on History at Full Width (uses the earlier ticket,
        //    never mints a fresh one inside `messagesOpenPost`).
        browser.sidePaneUI.set(requested: true, section: .messages, takesOver: true, cause: .user)
        let postOpener = takeLateOpener()
        browser.sidePaneUI.set(requested: true, section: .history, takesOver: true, cause: .user)
        #expect(browser.sidePaneUI.section == .history && browser.sidePaneUI.takesOver)

        let postURL = URL(string: "https://www.instagram.com/p/gallery-stale-post/")!
        postOpener.openPost(Self.sendPost(url: postURL, in: model))
        await appOpener.waitForRequestCount(2)
        appOpener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }

        #expect(browser.isShowingPostViewer)
        #expect(browser.messagesUI.viewer.content?.url == postURL)
        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
        #expect(browser.sidePaneUI.takesOver)
        #expect(browser.sidePaneUI.widthChoice.takesOver)

        // 3. Narrow full-screen Messages surface: opener taken, then user toggles Messages (bumping
        //    the gate) and leaves it open; late openLink opens the tab without dismissing Messages.
        let phone = try Self.makeBrowser()
        let phoneWindow = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        phone.traitOverrides.horizontalSizeClass = .compact
        phone.traitOverrides.verticalSizeClass = .regular
        phoneWindow.rootViewController = phone
        phoneWindow.isHidden = false
        defer {
            phoneWindow.isHidden = true
            phoneWindow.rootViewController = nil
        }
        phone.updateDuoLayout()
        phone.view.layoutIfNeeded()
        #expect(phone.setMessagesOpen(true, motion: .instant, cause: .user))
        #expect(phone.isMessagesSurfaceOpen)
        let surface = try #require(phone.messagesUI.surface)
        let takeStaleOpener = try #require(surface.takeLateOpener)
        let staleSurfaceOpener = takeStaleOpener()

        #expect(phone.setMessagesOpen(false, motion: .instant, cause: .user))
        #expect(phone.setMessagesOpen(true, motion: .instant, cause: .user))
        #expect(phone.isMessagesSurfaceOpen)

        let phoneStaleURL = URL(string: "https://example.com/gallery-phone-stale-link")!
        staleSurfaceOpener.openLink(phoneStaleURL)
        await appOpener.waitForRequestCount(3)
        appOpener.answerNext(false)
        await Self.waitUntil { !phone.messagesUI.isOfferingCardToApp }
        #expect(phone.currentTab?.url == phoneStaleURL)
        #expect(phone.isMessagesSurfaceOpen)
    }

    @Test func galleryLateOpenerWithCurrentTicketOpensContentAndGivesPageRoom() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        let appOpener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = appOpener
        defer {
            appOpener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        // Wide pane: no newer request, so both link and post opens give the page its room (leave Full Width).
        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.dismissPostViewer()
            browser.dropWarmPostViewerPage("test")
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        browser.sidePaneUI.set(requested: true, section: .messages, takesOver: true, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isMessagesInPane)
        #expect(browser.sidePaneUI.takesOver)

        let controller = try #require(browser.makeMessagesController(style: .pane))
        let takeLateOpener = try #require(controller.takeLateOpener)

        let linkOpener = takeLateOpener()
        let linkURL = URL(string: "https://example.com/gallery-current-link")!
        linkOpener.openLink(linkURL)
        await appOpener.waitForRequestCount(1)
        appOpener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(browser.currentTab?.url == linkURL)
        #expect(!browser.sidePaneUI.isRequested, "Messages goes away for the link's tab (owner, 2026-12-26)")

        // Wide pane POST open: late opener with a current ticket must leave the pane and post
        // viewer in the same state as a person's own `.user` card tap (`controller.onOpenPost`)
        // from the same Full Width state.
        struct PostPaneResult: Equatable {
            let isRequested: Bool
            let section: SidePaneSection
            let takesOver: Bool
            let widthChoiceTakesOver: Bool
            let isShowingPostViewer: Bool
            let viewerURL: URL?
        }
        func openWidePost(url: URL, expectedRequestCount: Int, viaLateOpener: Bool) async throws -> PostPaneResult {
            let wide = try Self.makeBrowser()
            let wideWindow = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
            wide.traitOverrides.horizontalSizeClass = .regular
            wide.traitOverrides.verticalSizeClass = .regular
            wideWindow.rootViewController = wide
            wideWindow.isHidden = false
            defer {
                wide.sidePaneUI.divider?.cancel(relayout: false)
                wide.dismissPostViewer()
                wide.dropWarmPostViewerPage("test")
                wideWindow.isHidden = true
                wideWindow.rootViewController = nil
            }

            let tab = wide.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
            wide.show(tab)
            wide.updateDuoLayout()
            wide.sidePaneUI.set(requested: true, section: .messages, restWidth: .narrow, takesOver: true, cause: .user)
            wide.updateDuoLayout()
            wide.view.layoutIfNeeded()
            wide.messagesFollowLayout()
            #expect(wide.isMessagesInPane)
            #expect(wide.sidePaneUI.takesOver)
            #expect(wide.sidePaneUI.widthChoice.takesOver)

            let paneController = try #require(wide.makeMessagesController(style: .pane))
            let post = Self.sendPost(url: url, in: model)
            if viaLateOpener {
                let take = try #require(paneController.takeLateOpener)
                let postOpener = take()
                postOpener.openPost(post)
            } else {
                let onOpenPost = try #require(paneController.onOpenPost)
                onOpenPost(post)
            }
            await appOpener.waitForRequestCount(expectedRequestCount)
            appOpener.answerNext(false)
            await Self.waitUntil { !wide.messagesUI.isOfferingCardToApp }

            return PostPaneResult(
                isRequested: wide.sidePaneUI.isRequested,
                section: wide.sidePaneUI.section,
                takesOver: wide.sidePaneUI.takesOver,
                widthChoiceTakesOver: wide.sidePaneUI.widthChoice.takesOver,
                isShowingPostViewer: wide.isShowingPostViewer,
                viewerURL: wide.messagesUI.viewer.content?.url
            )
        }

        let postURL = URL(string: "https://www.instagram.com/p/gallery-current-post/")!
        let userPostState = try await openWidePost(url: postURL, expectedRequestCount: 2, viaLateOpener: false)
        let latePostState = try await openWidePost(url: postURL, expectedRequestCount: 3, viaLateOpener: true)

        #expect(userPostState.isShowingPostViewer)
        #expect(userPostState.viewerURL == postURL)
        #expect(userPostState.isRequested)
        #expect(userPostState.section == .messages)
        #expect(!userPostState.widthChoiceTakesOver)

        #expect(latePostState.isRequested == userPostState.isRequested)
        #expect(latePostState.section == userPostState.section)
        #expect(latePostState.takesOver == userPostState.takesOver)
        #expect(latePostState.widthChoiceTakesOver == userPostState.widthChoiceTakesOver)
        #expect(latePostState.isShowingPostViewer == userPostState.isShowingPostViewer)
        #expect(latePostState.viewerURL == userPostState.viewerURL)

        // Narrow phone surface: no newer request, so openLink opens the tab and closes Messages as today.
        let phone = try Self.makeBrowser()
        let phoneWindow = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        phone.traitOverrides.horizontalSizeClass = .compact
        phone.traitOverrides.verticalSizeClass = .regular
        phoneWindow.rootViewController = phone
        phoneWindow.isHidden = false
        defer {
            phoneWindow.isHidden = true
            phoneWindow.rootViewController = nil
        }
        phone.updateDuoLayout()
        phone.view.layoutIfNeeded()
        #expect(phone.setMessagesOpen(true, motion: .instant, cause: .user))
        #expect(phone.isMessagesSurfaceOpen)
        let surface = try #require(phone.messagesUI.surface)
        let takeCurrentOpener = try #require(surface.takeLateOpener)
        let currentSurfaceOpener = takeCurrentOpener()

        let phoneLinkURL = URL(string: "https://example.com/gallery-phone-current-link")!
        currentSurfaceOpener.openLink(phoneLinkURL)
        await appOpener.waitForRequestCount(4)
        appOpener.answerNext(false)
        await Self.waitUntil { !phone.messagesUI.isOfferingCardToApp }
        #expect(phone.currentTab?.url == phoneLinkURL)
        #expect(!phone.isMessagesSurfaceOpen)
    }
    #endif

    /// Covering or unsending a card while iOS checks its universal link opens nothing when the
    /// negative answer arrives (review round 1, 3.1).
    @MainActor @Test func aCardCoveredDuringItsAppCheckOpensNothing() async throws {
        let opener = ControlledAppLinkOpener()
        let previousOpener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = opener
        defer {
            opener.answerAll(false)
            AppLinkCenter.shared.opener = previousOpener
        }

        let browser = try Self.makeBrowser()
        defer { browser.dismissPostViewer() }
        browser.view.bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 951, height: 645),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, requestedSidebar: .rail,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: true, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
        let initialTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/initial")!)
        browser.show(initialTab)
        let tabCountBefore = browser.session.tabs.entries(private: false).count

        let model = MessagesFixtureModel(.standard)
        let chat = MessagesFixtureModel.Conversation.ana
        let controller = MessagesViewController(model: model, style: .pane)
        controller.open(chat, animated: false)
        browser.sidePaneUI.set(requested: true, section: .messages, cause: .user)

        // 1. Hide the card's message while iOS checks its universal link.
        let hiddenPost = Self.sendPost(url: URL(string: "https://example.com/covered-card")!, in: model, conversation: chat)
        browser.messagesOpenPost(hiddenPost, from: controller, cause: .user)
        await opener.waitForRequestCount(1)
        model.setHidden(true, message: hiddenPost.message, in: chat)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(!browser.isShowingPostViewer)
        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.currentTab === initialTab)

        // 2. Unsend a card's message while iOS checks its universal link.
        let unsentPost = Self.sendPost(url: URL(string: "https://example.com/unsent-card")!, in: model, conversation: chat)
        browser.messagesOpenPost(unsentPost, from: controller, cause: .user)
        await opener.waitForRequestCount(2)
        model.unsend(unsentPost.message, in: chat)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(!browser.isShowingPostViewer)
        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.currentTab === initialTab)

        // 3. Turn Hide Media on while iOS checks its universal link.
        let hidesMediaPost = Self.sendPost(url: URL(string: "https://www.instagram.com/p/hides-media-card/")!, in: model, conversation: chat)
        browser.messagesOpenPost(hidesMediaPost, from: controller, cause: .user)
        await opener.waitForRequestCount(3)
        model.setHidesMedia(true, for: chat)
        opener.answerNext(false)
        await Self.waitUntil { !browser.messagesUI.isOfferingCardToApp }
        #expect(!browser.isShowingPostViewer)
        #expect(browser.session.tabs.entries(private: false).count == tabCountBefore)
        #expect(browser.currentTab === initialTab)
    }

    // MARK: Back zoom — newer pane request still runs dev's opener and tab cleanup

    @Test func backZoomWithNewerPaneRequestStillRunsDevCleanup() throws {
        let browser = try Self.makeBrowser()
        browser.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        browser.duo.layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))

        let otherTab = browser.session.tabs.newTab(url: URL(string: "https://example.com/other")!)
        browser.show(otherTab)

        let surface = MessagesViewController(model: MessagesFixtureModel(.standard), style: .fullScreen)
        browser.addChild(surface)
        browser.view.addSubview(surface.view)
        surface.didMove(toParent: browser)
        browser.messagesUI.surface = surface

        // 1. Newer pane request invalidates the Back zoom's ticket: pane stays at the newer
        //    request while dev's opener removal and `messagesMayCloseForBack` tab close still run.
        let postTab1 = browser.session.tabs.newTab(url: URL(string: "https://example.com/post-one")!)
        browser.show(postTab1)
        MessagesEntry.openers[postTab1.id] = MessagesOpener(conversation: UUID(), message: UUID())
        defer { MessagesEntry.openers[postTab1.id] = nil }

        browser.messagesUI.zoomGeneration += 1
        let gen1 = browser.messagesUI.zoomGeneration
        browser.messagesUI.backZoomGeneration = gen1
        browser.messagesUI.zoomTicket = browser.sidePaneUI.ticket()

        browser.sidePaneUI.set(requested: true, section: .history, cause: .user)
        browser.messagesBackEnded(at: .gallery, tab: postTab1, generation: gen1)

        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .history)
        #expect(MessagesEntry.openers[postTab1.id] == nil)
        #expect(browser.session.tabs.existingTab(postTab1.id) == nil)
        #expect(browser.currentTab === otherTab)

        // 2. Page asked during Back (`asked != nil`) with a newer pane request: no early return
        //    before dev's opener removal and tab close.
        let postTab2 = browser.session.tabs.newTab(url: URL(string: "https://example.com/post-two")!)
        browser.show(postTab2)
        MessagesEntry.openers[postTab2.id] = MessagesOpener(conversation: UUID(), message: UUID())
        defer { MessagesEntry.openers[postTab2.id] = nil }

        browser.messagesUI.zoomGeneration += 1
        let gen2 = browser.messagesUI.zoomGeneration
        browser.messagesUI.backZoomGeneration = gen2
        browser.messagesUI.zoomTicket = browser.sidePaneUI.ticket()

        browser.sidePaneUI.set(requested: true, section: .reader, cause: .user)
        browser.messagesUI.pageAskedDuringBack = (.outside, false, browser.sidePaneUI.ticket())
        browser.messagesBackEnded(at: .gallery, tab: postTab2, generation: gen2)

        #expect(browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.section == .reader)
        #expect(MessagesEntry.openers[postTab2.id] == nil)
        #expect(browser.session.tabs.existingTab(postTab2.id) == nil)
        #expect(browser.currentTab === otherTab)
    }

    // MARK: Background settle — in-flight side-pane open and close settle before returning

    /// The background guard and per-scene notification are covered by
    /// `MessagesButtonTapsTests.testLeavingTheAppMidWay` (`away`). Under a loaded parallel run a
    /// slide can end before the settle, so each direction is retried up to 5 times until caught in
    /// flight.
    @Test func settleSidePaneEndsAnInFlightOpenAndClose() async throws {
        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.sheetUI.driver.jump(to: 0)
            browser.messagesUI.surfaceDriver.jump(to: 0)
            browser.sidePaneUI.divider?.cancel(relayout: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.duo.layout?.sidePaneAvailable == true)

        // 1. Opening animated leaves the slide in flight; settling puts it open.
        var openSeen = false
        for _ in 0..<5 {
            #expect(browser.openSidePane(.history, cause: .user))
            #expect(browser.sidePaneUI.isRequested)
            if browser.sidePaneUI.isAnimating {
                browser.settleSidePane()
                let paneView = try #require(browser.sidePaneUI.controller?.view)
                #expect(!browser.sidePaneUI.isAnimating)
                #expect(!paneView.isHidden)
                #expect(paneView.transform == .identity)
                openSeen = true
                break
            }
            browser.closeSidePane(animated: false, cause: .user)
            // Yield the main actor so parallel work ending the slide early can run between tries.
            await Task.yield()
        }
        try #require(openSeen, "an animated open was caught in flight and settled within 5 tries")

        // 2. Closing animated leaves the slide in flight; settling puts it hidden.
        let paneView = try #require(browser.sidePaneUI.controller?.view)
        var closeSeen = false
        for _ in 0..<5 {
            #expect(browser.closeSidePane(animated: true, cause: .user))
            #expect(!browser.sidePaneUI.isRequested)
            if browser.sidePaneUI.isAnimating {
                browser.settleSidePane()
                #expect(!browser.sidePaneUI.isAnimating)
                #expect(paneView.isHidden)
                #expect(paneView.transform == .identity)
                closeSeen = true
                break
            }
            browser.openSidePane(.history, cause: .user)
            browser.settleSidePane()
            await Task.yield()
        }
        #expect(closeSeen, "an animated close was caught in flight and settled within 5 tries")
    }

    // MARK: Helpers

    private static func makePost(url: URL, title: String = "Card Post") -> MessagesPost {
        let card = PostCard(
            url: url, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: title, imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        return MessagesPost(conversation: UUID(), message: UUID(), card: card)
    }

    private static func sendPost(
        card: PostCard,
        in model: MessagesFixtureModel,
        conversation: UUID = MessagesFixtureModel.Conversation.ana
    ) -> MessagesPost {
        let message = model.send(text: "", mentions: [], card: card, replyingTo: nil, in: conversation)
        return MessagesPost(conversation: conversation, message: message, card: card)
    }

    private static func sendPost(
        url: URL,
        title: String = "Card Post",
        in model: MessagesFixtureModel,
        conversation: UUID = MessagesFixtureModel.Conversation.ana
    ) -> MessagesPost {
        let card = PostCard(
            url: url, platform: nil, authorName: nil, handle: nil,
            caption: nil, title: title, imageAspect: nil, isVideo: false, durationSeconds: nil
        )
        return sendPost(card: card, in: model, conversation: conversation)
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

    private static func makeWindow(frame: CGRect) -> BrowserWindow {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = BrowserWindow(windowScene: scene)
            window.frame = frame
            return window
        }
        return BrowserWindow(frame: frame)
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool, maxYields: Int = 500) async {
        for _ in 0..<maxYields where !condition() {
            await Task.yield()
        }
    }

    @MainActor
    private final class ExpiringWait {
        private var continuation: CheckedContinuation<Bool, Never>?
        private var onFinish: (@MainActor () -> Void)?
        private var timer: Timer?

        init(
            timeout: TimeInterval,
            continuation: CheckedContinuation<Bool, Never>,
            onFinish: @escaping @MainActor () -> Void
        ) {
            self.continuation = continuation
            self.onFinish = onFinish
            let timer = Timer(timeInterval: timeout, repeats: false) { _ in
                MainActor.assumeIsolated {
                    self.finish(false)
                }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        func finish(_ succeeded: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.invalidate()
            timer = nil
            let cleanup = onFinish
            onFinish = nil
            cleanup?()
            continuation.resume(returning: succeeded)
        }
    }

    #if DEBUG
    private static func waitForPostViewerPhase(
        _ browser: BrowserViewController,
        _ target: PostViewerPhase,
        timeout: TimeInterval = 5,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        guard browser.messagesUI.viewer.rules.phase != target else { return }
        let reached = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let previous = browser.messagesUI.viewer.debugOnPhaseChange
            let wait = ExpiringWait(timeout: timeout, continuation: continuation) {
                browser.messagesUI.viewer.debugOnPhaseChange = previous
            }
            browser.messagesUI.viewer.debugOnPhaseChange = { phase in
                previous?(phase)
                guard phase == target else { return }
                wait.finish(true)
            }
        }
        if !reached {
            Issue.record(
                "Timed out waiting for post viewer phase \(target) (current: \(browser.messagesUI.viewer.rules.phase))",
                sourceLocation: sourceLocation
            )
        }
    }
    #endif

    private static func waitForHandleAvailable(_ flow: PassportFlow) async {
        while flow.handleStatus != .available {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = flow.handleStatus
                } onChange: {
                    continuation.resume()
                }
            }
        }
    }

    private static func waitForStage(_ flow: PassportFlow, toBe stage: PassportFlow.Stage) async {
        while flow.stage != stage {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = flow.stage
                } onChange: {
                    continuation.resume()
                }
            }
        }
    }

    @MainActor
    private final class ControlledAppLinkOpener: AppLinkOpening {
        private var pending: [(url: URL, continuation: CheckedContinuation<Bool, Never>)] = []
        private(set) var receivedCount = 0
        private var waiters: [(id: UUID, target: Int, wait: ExpiringWait)] = []

        func openInApp(_ url: URL) async -> Bool {
            await withCheckedContinuation { continuation in
                pending.append((url, continuation))
                receivedCount += 1
                var remaining: [(id: UUID, target: Int, wait: ExpiringWait)] = []
                var ready: [ExpiringWait] = []
                for waiter in waiters {
                    if receivedCount >= waiter.target {
                        ready.append(waiter.wait)
                    } else {
                        remaining.append(waiter)
                    }
                }
                waiters = remaining
                for wait in ready {
                    wait.finish(true)
                }
            }
        }

        func waitForRequestCount(
            _ target: Int,
            timeout: TimeInterval = 5,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            guard receivedCount < target else { return }
            let id = UUID()
            let reached = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let wait = ExpiringWait(timeout: timeout, continuation: continuation) { [weak self] in
                    self?.waiters.removeAll { $0.id == id }
                }
                waiters.append((id, target, wait))
            }
            if !reached {
                Issue.record(
                    "Timed out waiting for AppLinkOpener request count \(target) (received: \(receivedCount))",
                    sourceLocation: sourceLocation
                )
            }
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

    #if DEBUG
    @MainActor
    private final class StubPassportAuthorizer: PassportAuthorizing {
        func apple(nonce: String) async throws -> AppleCredential {
            throw PassportFailure.cancelled
        }
    }

    @MainActor
    private final class ScriptedPassportAuthorizer: PassportAuthorizing {
        func apple(nonce: String) async throws -> AppleCredential {
            AppleCredential(
                identityToken: "token", authorizationCode: "code", nonce: nonce,
                givenName: "Abraham", familyName: "Gonzalez"
            )
        }
    }

    @MainActor
    private final class CountingMessagesModel: MessagesUIModel {
        private let base = MessagesFixtureModel(.standard)
        private(set) var messagesReadCounts: [UUID: Int] = [:]

        var me: ChatPerson { base.me }
        var conversations: [ChatSummary] { base.conversations }
        var friends: [ChatPerson] { base.friends }
        var requested: [ChatPerson] { base.requested }
        var requestCount: Int { base.requestCount }
        var connection: ChatConnection { base.connection }
        var setup: ChatSetup? { base.setup }
        var joinAvailable: Bool { base.joinAvailable }
        var pendingJoinIsPad: Bool? { base.pendingJoinIsPad }
        var setupProblemIsOffline: Bool? { base.setupProblemIsOffline }
        func refreshJoins() { base.refreshJoins() }
        var capabilities: ChatCapabilities { base.capabilities }
        var failure: ChatFailure? { base.failure }
        func clearFailure() { base.clearFailure() }
        func setVisible(_ visible: Bool, conversation: UUID, screen: UUID) { base.setVisible(visible, conversation: conversation, screen: screen) }
        func hasEarlier(in conversation: UUID) -> Bool { base.hasEarlier(in: conversation) }
        func loadEarlier(in conversation: UUID) async { await base.loadEarlier(in: conversation) }
        func dropEarlier(in conversation: UUID, screen: UUID) { base.dropEarlier(in: conversation, screen: screen) }
        func setLease(in conversation: UUID, screen: UUID, anchors: [UUID]) { base.setLease(in: conversation, screen: screen, anchors: anchors) }
        func endLease(in conversation: UUID, screen: UUID) { base.endLease(in: conversation, screen: screen) }
        func holdsHidden(in conversation: UUID) -> Bool? { base.holdsHidden(in: conversation) }

        func messages(in conversation: UUID) -> [ChatMessage] {
            messagesReadCounts[conversation, default: 0] += 1
            return base.messages(in: conversation)
        }

        func members(of conversation: UUID) -> [ChatMember] { base.members(of: conversation) }
        func draft(in conversation: UUID) -> String { base.draft(in: conversation) }
        func draftMentions(in conversation: UUID) -> [ChatComposerMention] { base.draftMentions(in: conversation) }
        func setDraft(_ text: String, mentions: [ChatComposerMention], in conversation: UUID) {
            base.setDraft(text, mentions: mentions, in: conversation)
        }
        func setTyping(_ typing: Bool, in conversation: UUID) { base.setTyping(typing, in: conversation) }
        @discardableResult
        func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID {
            base.send(text: text, mentions: mentions, card: card, replyingTo: replyingTo, in: conversation)
        }
        @discardableResult
        func send(text: String, mentions: [ChatComposerMention], attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID] {
            base.send(text: text, mentions: mentions, attachments: attachments, replyingTo: replyingTo, in: conversation)
        }
        func transfer(of message: UUID) -> Double? { base.transfer(of: message) }
        func load(_ message: UUID, item index: Int, in conversation: UUID) { base.load(message, item: index, in: conversation) }
        func retry(_ message: UUID, in conversation: UUID) { base.retry(message, in: conversation) }
        func discard(_ message: UUID, in conversation: UUID) { base.discard(message, in: conversation) }
        func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID) {
            base.toggleReaction(emoji, on: message, in: conversation)
        }
        func edit(_ message: UUID, text: String, mentions: [ChatComposerMention], in conversation: UUID) async -> Bool {
            await base.edit(message, text: text, mentions: mentions, in: conversation)
        }
        func unsend(_ message: UUID, in conversation: UUID) { base.unsend(message, in: conversation) }
        func deleteForMe(_ message: UUID, in conversation: UUID, as account: UUID) async -> Bool { await base.deleteForMe(message, in: conversation, as: account) }
        func markRead(_ conversation: UUID) { base.markRead(conversation) }
        func markUnread(_ conversation: UUID) { base.markUnread(conversation) }
        func setMute(_ mute: ChatMute?, for conversation: UUID) { base.setMute(mute, for: conversation) }
        func setPinned(_ pinned: Bool, for conversation: UUID) { base.setPinned(pinned, for: conversation) }
        func setHidesMedia(_ on: Bool, for conversation: UUID) { base.setHidesMedia(on, for: conversation) }
        func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID) {
            base.setHidden(hidden, message: message, in: conversation)
        }
        func delete(_ conversation: UUID) { base.delete(conversation) }
        func startConversation(with people: [UUID], name: String?) async -> UUID? {
            await base.startConversation(with: people, name: name)
        }
        func rename(_ conversation: UUID, to name: String) { base.rename(conversation, to: name) }
        func setPhoto(_ jpeg: Data?, for conversation: UUID) async -> GroupPhotoResult {
            await base.setPhoto(jpeg, for: conversation)
        }
        func add(_ people: [UUID], to conversation: UUID) { base.add(people, to: conversation) }
        func remove(_ person: UUID, from conversation: UUID) { base.remove(person, from: conversation) }
        func leave(_ conversation: UUID) { base.leave(conversation) }
        func acceptKeyChange(of person: UUID, change: ChatKeyChange, in conversation: UUID) {
            base.acceptKeyChange(of: person, change: change, in: conversation)
        }
        func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard? {
            await base.card(for: url, textReady: textReady)
        }
    }
    #endif
}
#endif
