import BackgroundTasks
import BrowserCore
import FeatureUI
import Messages
import Observation
import PlainShared
import ShellUI
import UIKit
import WebEngine

// Messages in the app (docs/architecture.md, "Messages engine").
extension AppServices {
    /// A background task's expiration handler, made outside the main actor: iOS does not say which
    /// thread calls it, and a handler written in main-actor code traps off the main thread.
    nonisolated static func expiration<Success, Failure: Error>(cancelling work: Task<Success, Failure>) -> @Sendable () -> Void {
        { work.cancel() }
    }

    /// The app's `MessagesService`, made the first time it is asked for, after the first frame.
    /// Making it reads no disk, Keychain or network, and the engine starts off the main thread.
    ///
    /// Plain Dev and Debug builds talk to the dev server, the TestFlight and App Store app to
    /// production (`FixedChoices.MessagesServer`, by bundle id).
    @discardableResult
    func startMessages() -> MessagesService {
        if let messages { return messages }
        let service = MessagesService.wantsFixtures
            ? MessagesService.preview() : MessagesService.live(countdownLabelShortener: CountdownShortLabels.onDevice())
        messages = service
        MessagesEntry.service = service
        PlainTeamPicture.shared.start(with: service)
        var effectsRunner: CountdownEffectsRunner?
        var activityKit: SystemActivityKit?
        if !TestIsolation.isActive, !MessagesService.wantsFixtures {
            let clock = SystemCountdownClock()
            let countdownsDirectory = CountdownIntakeJournal.directoryURL(
                fromRecordsFileURL: CountdownActivityRecords.fileURL
            )
            let intakeJournal = CountdownIntakeJournal(directory: countdownsDirectory)
            let nseFiles = CountdownNSEFiles(directory: countdownsDirectory)
            if let facts = EngineCountdownFacts(
                service: service,
                intakeJournal: intakeJournal,
                nseFiles: nseFiles,
                clock: clock,
                isForeground: { await MainActor.run { UIApplication.shared.applicationState == .active } },
                openConversationID: { await MainActor.run { service.visibleConversationID } }
            ) {
                let recordStore = SystemCountdownRecordStore()
                let notifications = SystemNotificationCenter(clock: clock)
                let kit = SystemActivityKit(clock: clock, recordStore: recordStore)
                let lock = CountdownEffectLock(
                    lockDirectory: countdownsDirectory?.appending(path: "locks", directoryHint: .isDirectory)
                )
                let runner = CountdownEffectsRunner(
                    notifications: notifications,
                    activityKit: kit,
                    recordStore: recordStore,
                    clock: clock,
                    lock: lock,
                    facts: facts,
                    nseFiles: nseFiles
                )
                service.attachCountdownIntakeJournal(intakeJournal)
                service.attachCountdownEffects(runner)
                // Registered on the runner's executor, so the main thread takes no lock.
                Task { await runner.observeServerTime(.shared) }
                effectsRunner = runner
                activityKit = kit
            }
        }
        // A sign-in in this process counts for the update intro at once.
        MessagesUpdateEligibility.probe = .live(service: { service })
        // A mention row's tap: a new tab on the page with Site Comments at the comment, after a
        // fresh catch-up and the check; else the chat.
        let route = CommentMentionRoute(.live(
            service: service,
            window: { [weak self] sceneID in self?.commentMentionBrowser(sceneID: sceneID) },
            windows: { [weak self] in self?.commentMentionBrowsers() ?? [] }
        ))
        // A UI test's made-up route (`-PlainTestCommentMentionTap`) keeps its place.
        if commentMentionRoute == nil { commentMentionRoute = route }
        MessagesPushWiring.install(
            service: service,
            open: { [weak self] conversation in
                guard let self else { return }
                let target = self.notificationTargets.begin(frontBrowser: self.frontBrowser)
                self.openFromNotification(conversation, service: service, target: target)
            },
            openRequests: { [weak self] in
                guard let self else { return }
                let target = self.notificationTargets.begin(frontBrowser: self.frontBrowser)
                self.openRequestsFromNotification(service: service, target: target)
            },
            openCommentMention: { [weak self] tap, sceneID in
                self?.notificationOpen?.cancel()
                route.take(tap, sceneID: sceneID)
            },
            openNotices: { [weak self] in self?.openNoticesFromNotification(service: service) },
            // The account update while Plain is in front: no banner. Notices are read again, and a
            // banned account asks its standing, so a lifted ban opens Messages at once.
            accountUpdated: { [weak self] in
                if service.account == .banned { Task { _ = try? await service.banRule() } }
                guard let notices = self?.notices else { return }
                Task { await notices.refresh(force: true) }
            },
            openSite: { [weak self] host in self?.openSiteFromNotification(host, service: service) },
            siteUpdated: { Task { await SiteClaims.shared(for: service).refresh() } },
            prepareOpen: { [weak self] in
                // Registered synchronously at receipt, before any wait.
                let target = self?.notificationTargets.begin(frontBrowser: self?.frontBrowser)
                return { [weak self] conversation in
                    guard let self, let target else { return }
                    self.openFromNotification(conversation, service: service, target: target)
                }
            },
            prepareOpenRequests: { [weak self] in
                let target = self?.notificationTargets.begin(frontBrowser: self?.frontBrowser)
                return { [weak self] in
                    guard let self, let target else { return }
                    self.openRequestsFromNotification(service: service, target: target)
                }
            },
            effectsRunner: effectsRunner,
            activityKit: activityKit
        )
        MessagesNotifications.current?.showInApp = { [weak self] notice in
            self?.frontBrowser?.showInAppNotice(notice, hooks: InAppNoticeHooks(
                open: { MessagesNotifications.current?.open($0, sceneID: $1) },
                standing: { MessagesNotifications.current?.inAppStanding($0) ?? .gone },
                isOnScreen: { service.isVisible($0) }
            ))
        }
        let notices = NoticesCenter.live(messages: service)
        self.notices = notices
        PassportHost.shared.notices = notices
        watchNoticesAccount(service: service, notices: notices)
        PassportNotifications.onAuthorized = { MessagesPush.registerIfAuthorized() }
        PassportNotificationsAsk.shared.start()
        // The originating browser and its side-pane ticket are captured when the action starts:
        // with another window in front by the end, the pane step is dropped.
        let prepareMessagesAfterSign: () -> (@MainActor () -> Void) = { [weak self] in
            BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { [weak self] in self?.frontBrowser },
                beforeOpen: { UpdateIntroGate.markSeen(.messages) }
            )
        }
        PassportHost.shared.prepareSignedIn = prepareMessagesAfterSign
        PassportHost.shared.prepareSignedUp = prepareMessagesAfterSign
        // Captured at the person's action, as above.
        PassportHost.shared.prepareOpenConversation = { [weak self] presenter in
            let origin = self?.browser(for: presenter)
            let ticket = origin?.sidePaneTicket()
            return { [weak self, weak origin] id in
                guard let browser = self?.frontBrowser else { return }
                guard browser === origin, let ticket else {
                    browser.openMessagesDroppingPane(conversationID: id, door: "passport.otherWindow")
                    return
                }
                _ = browser.openMessages(conversationID: id, cause: .late(ticket, door: "passport"))
            }
        }
        PassportHost.shared.prepareOpenURL = { [weak self] presenter in
            let origin = self?.browser(for: presenter)
            let ticket = origin?.sidePaneTicket()
            return { [weak self, weak origin] url in
                guard let browser = self?.frontBrowser else { return }
                guard browser === origin, let ticket else {
                    browser.openDroppingPane(externalURL: url, door: "passport.url.otherWindow")
                    return
                }
                browser.open(externalURL: url, cause: .late(ticket, door: "passport.url"))
            }
        }
        // The event stream is held only while Plain is in front (docs/messages-api.md).
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                service.setActive(true)
                self?.checkNotices(service: service, activation: true)
            }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                service.setActive(false)
                // What the person sent goes on for the short time iOS gives; the rest goes when
                // Plain is back.
                let sends = Task { await service.sendsEnd() }
                let time = BackgroundWork.begin("Plain.send", onExpire: Self.expiration(cancelling: sends))
                Task {
                    await sends.value
                    time?.end()
                }
                // Only a signed-in phone has something to keep fresh (prekeys, a pending sign-out).
                if service.account.account != nil { MessagesBackgroundRefresh.schedule() }
            }
        }
        Task {
            for await free in Observations({ NetworkPath.shared.isFree }) { service.setNetworkIsFree(free) }
        }
        for browser in browsers.allObjects { connectMessages(to: browser) }
        if UIApplication.shared.applicationState != .background {
            service.setActive(true)
            checkNotices(service: service)
        }
        return service
    }

    /// Connects a window to Messages, once the service exists.
    func connectMessages(to browser: BrowserViewController) {
        guard let service = messages, !messagesWindows.contains(browser) else { return }
        messagesWindows.add(browser)
        // The Passport shows over the window the person is in, whichever window installed it.
        if !PassportHost.shared.isInstalled {
            browser.installPassport(messages: service) { [weak self] in
                self?.frontBrowser.map { $0.navigationController ?? $0 }
            }
        }
        browser.siteCommentsHooks = SiteCommentsHooks(
            messages: service,
            // Beside the database; an in-memory run keeps the liked hearts in memory.
            dataDirectory: options.inMemory ? nil : options.directory,
            showPassport: { _, closed in
                let done: @MainActor () -> Void = {
                    if service.account.account != nil { UpdateIntroGate.markSeen(.messages) }
                    closed()
                }
                // No Passport came up: the sheet goes on as it was.
                if PassportHost.shared.present(onClosed: done) == nil { closed() }
            },
            sendInMessages: { [weak browser] card, over in browser?.sendInMessages(card: card, from: over) }
        )
        if let notices {
            browser.attachNotices(notices) { [weak self, weak browser] in
                self?.offerOpenToast(in: browser, isRetry: true)
            }
        }
        browser.startMessagesIfNeeded()
    }

    /// A Plain link into Messages (`plainbrowser://chat` or `plainbrowser://messages`): takes the
    /// notification tap's path, so a cold launch waits for the window and the account.
    func openMessagesFromLink(
        conversationID: String?, messageID: String?, accountTag: String? = nil, browser: BrowserViewController, ticket: IntentGate.Ticket
    ) {
        let service = startMessages()
        let target = notificationTargets.begin(browser: browser, ticket: ticket)
        // A countdown card's tap names its account: the chat opens only under that account (two
        // accounts can share a chat), checked right before it opens, after every wait.
        var sameAccount: (@MainActor () async -> Bool)?
        if let accountTag {
            sameAccount = {
                let signedIn = await service.countdownAccountTag()
                return CountdownActivityRecord.matchesAccountTag(signedIn, cardAccountTag: accountTag)
            }
        }
        openFromNotification(conversationID, messageID: messageID, service: service, target: target, sameAccount: sameAccount)
    }

    /// A notification's tap, or a Messages link from a Live Activity. On a cold launch it waits for
    /// the window, the account and the conversation, then closes any sheet and shows the chat, or
    /// the list when `conversation` is nil. A wait that runs out opens Messages where it can, never
    /// nothing.
    ///
    /// The receiving browser and its side-pane ticket are captured when the notification is
    /// handled; only a cold launch with no browser takes the first window that appears.
    private func openFromNotification(
        _ conversation: String?, messageID: String? = nil, service: MessagesService, target: NotificationTargetBinder.PendingTarget,
        sameAccount: (@MainActor () async -> Bool)? = nil
    ) {
        notificationOpen?.cancel()
        commentMentionRoute?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            let designMode = MessagesEntry.isDesignMode
            @MainActor func matchedConversationID() -> String? {
                guard let conversation else { return nil }
                if designMode {
                    return MessagesEntry.designHasConversation(conversation) ? conversation : nil
                }
                guard service.account.isReady else { return nil }
                return service.conversations.first { $0.id.caseInsensitiveCompare(conversation) == .orderedSame }?.id
            }
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, target.wasBound else { return true }
                guard browser.canOpenMessages else { return true }
                if designMode { return false }
                switch service.account {
                case .loading, .settingUp: return true
                case .ready:
                    guard let conversation else { return false }
                    let hasConversation = service.conversations.contains { $0.id.caseInsensitiveCompare(conversation) == .orderedSame }
                    let hasRequest = service.requests.contains { $0.id.caseInsensitiveCompare(conversation) == .orderedSame }
                    return !hasConversation && !hasRequest
                default: return false
                }
            }
            while waiting(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            // A card's account no longer signed in: the list, never the chat under another one.
            let accountHolds = await sameAccount?() ?? true
            if Task.isCancelled { return }
            guard let browser = self?.frontBrowser else { return }
            // Not signed in: Messages' chip takes the person to the Passport.
            let knownID = accountHolds ? matchedConversationID() : nil
            let revealMessageID = knownID != nil ? messageID : nil
            // Never a fresh ticket after the lookup: only the one from receipt, or from the first
            // browser's registration.
            switch target.delivery(
                for: browser, unboundDoor: "notification.unbound", otherWindowDoor: "notification.otherWindow"
            ) {
            case .dropPane(let door, let contentBrowser):
                (contentBrowser ?? browser).openMessagesFromNotificationDroppingPane(
                    conversationID: knownID, messageID: revealMessageID, door: door
                )
            case .open(let ticket):
                browser.openMessagesFromNotification(
                    conversationID: knownID, messageID: revealMessageID, cause: .late(ticket, door: "notification")
                )
            }
        }
    }

    /// A friend request's tap: Messages, then Add Friends over it, once the window and the account
    /// are ready.
    private func openRequestsFromNotification(
        service: MessagesService, target: NotificationTargetBinder.PendingTarget
    ) {
        notificationOpen?.cancel()
        commentMentionRoute?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, target.wasBound else { return true }
                guard browser.canOpenMessages else { return true }
                switch service.account {
                case .loading, .settingUp: return true
                default: return false
                }
            }
            while waiting(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            guard let browser = self?.frontBrowser else { return }
            switch target.delivery(
                for: browser, unboundDoor: "notification.requests.unbound", otherWindowDoor: "notification.requests.otherWindow"
            ) {
            case .dropPane(let door, let contentBrowser):
                let targetBrowser = contentBrowser ?? browser
                if service.account.isReady {
                    targetBrowser.showMessagesRequestsDroppingPane(door: door)
                } else {
                    targetBrowser.openMessagesFromNotificationDroppingPane(conversationID: nil, door: door)
                }
            case .open(let ticket):
                if service.account.isReady {
                    browser.showMessagesRequests(cause: .late(ticket, door: "notification.requests"))
                } else {
                    browser.openMessagesFromNotification(conversationID: nil, cause: .late(ticket, door: "notification.requests"))
                }
            }
        }
    }

    #if DEBUG
    /// `-PlainTestCommentMentionTap` (UI tests): a made-up mention row's tap at launch or, with
    /// `-PlainTestCommentMentionTapLater`, each time the test posts
    /// `CommentMentionRoute.testTapNotification`.
    func startTestCommentMentionTapIfRequested() {
        guard let test = CommentMentionRoute.testTap else { return }
        let route = CommentMentionRoute(CommentMentionRoute.testEnvironment(
            target: test.target,
            window: { [weak self] sceneID in self?.commentMentionBrowser(sceneID: sceneID) },
            windows: { [weak self] in self?.commentMentionBrowsers() ?? [] }
        ))
        commentMentionRoute = route
        guard CommentMentionRoute.testTapComesLater else { return route.take(test.tap) }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                Task { @MainActor in
                    guard let test = CommentMentionRoute.testTap else { return }
                    AppServices.shared.commentMentionRoute?.take(test.tap)
                }
            },
            CommentMentionRoute.testTapNotification as CFString, nil, .deliverImmediately
        )
    }
    #endif

    /// A retained browser whose scene disconnected is never a candidate.
    private func commentMentionCandidates() -> (
        candidates: [CommentMentionRoute.WindowCandidate<BrowserViewController>],
        connectedSceneIDs: Set<String>
    ) {
        let all = browsers.allObjects
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let connectedSceneIDs = Set(scenes.map(\.session.persistentIdentifier))
        var candidates: [CommentMentionRoute.WindowCandidate<BrowserViewController>] = []
        var seen: Set<ObjectIdentifier> = []

        for scene in scenes {
            guard let browser = all.first(where: { $0.viewIfLoaded?.window?.windowScene === scene })
                ?? (scene.delegate as? SceneDelegate)?.browser
            else { continue }
            guard seen.insert(ObjectIdentifier(browser)).inserted else { continue }
            let window = browser.viewIfLoaded?.window ?? (scene.delegate as? SceneDelegate)?.window
            candidates.append(.init(
                window: browser,
                sceneID: scene.session.persistentIdentifier,
                isConnected: true,
                isKeyWindow: window?.isKeyWindow == true,
                isForegroundActive: scene.activationState == .foregroundActive
            ))
        }
        return (candidates, connectedSceneIDs)
    }

    /// `CommentMentionRoute` records at `take` which windows already existed.
    private func commentMentionBrowsers() -> [any CommentMentionWindow] {
        commentMentionCandidates().candidates.map { $0.window as any CommentMentionWindow }
    }

    /// The tapped scene's browser, else the most recently activated scene's, else the front-window
    /// order.
    /// Nil when a connected target scene's browser is not built yet, so the route waits for it.
    private func commentMentionBrowser(sceneID: String?) -> BrowserViewController? {
        let (candidates, connectedSceneIDs) = commentMentionCandidates()
        return CommentMentionRoute.pickWindow(
            candidates: candidates,
            connectedSceneIDs: connectedSceneIDs,
            sceneID: sceneID,
            recentSceneIDs: commentMentionScenes.activeSceneIDs()
        )
    }

    // MARK: Notices

    /// Reads Notices with any session of the account, banned too, and offers the one toast of this
    /// open.
    private func checkNotices(service: MessagesService, activation: Bool = false) {
        guard let notices else { return }
        // A new open allows one toast again; an account change inside an open does not.
        if activation { notices.beginOpen() }
        if !Self.noticesFixtures, service.account == .signedOut || service.account == .signInAgain {
            notices.reset()
            return
        }
        offerOpenToast(force: true)
    }

    /// The one toast-offer path for this open: reads the list fresh, then asks the window to claim
    /// and show the toast. A page-free retry (`isRetry`) claims only after a successful read; if
    /// the read fails, `retryOwed` stays set for a later free moment in this open.
    private func offerOpenToast(in browser: BrowserViewController? = nil, force: Bool = false, isRetry: Bool = false) {
        guard let service = messages, let notices, Self.canOfferNotices(for: service) else { return }
        if !force, noticeOffer != nil { return }
        noticeOfferID &+= 1
        let mine = noticeOfferID
        noticeOffer = Task { @MainActor [weak self, weak browser] in
            defer {
                if let self, self.noticeOfferID == mine { self.noticeOffer = nil }
            }
            await notices.refresh(force: true)
            guard let self, self.noticeOfferID == mine else { return }
            if isRetry, !notices.hasFreshList { return }
            await (browser ?? self.frontBrowser)?.offerNoticeToast(notices, requireFresh: isRetry)
        }
    }

    /// Never in the background (a refresh wake, an inline reply): the next open does it.
    private static func canOfferNotices(for service: MessagesService) -> Bool {
        if noticesFixtures { return true }
        switch service.account {
        case .needsHandle, .settingUp, .ready, .banned:
            return UIApplication.shared.applicationState == .active
        case .signedOut, .signInAgain, .loading, .updateRequired:
            return false
        }
    }

    /// Notices follow the account's state: another account never sees this one's entries.
    private func watchNoticesAccount(service: MessagesService, notices: NoticesCenter) {
        noticesWatch = NoticesAccountWatch(service: service) { [weak self] before, now in
            // A banned state has no id, so only two different ids are another account.
            let ids = (before?.account?.id, now.account?.id)
            let other = ids.0 != nil && ids.1 != nil && ids.0 != ids.1
            let arrived = ids.0 == nil && ids.1 != nil
            let ended = now == .signedOut || now == .signInAgain
            guard other || arrived || ended || (now == .banned) != (before == .banned) else { return }
            if other, !Self.noticesFixtures { notices.reset() }
            self?.checkNotices(service: service)
        }
    }

    /// A fixtures run's Notices (`-PlainNotices`) never follow Messages' own account.
    private static var noticesFixtures: Bool {
        #if DEBUG
        NoticesFixtures.requested != nil
        #else
        false
        #endif
    }

    /// The account update's tap: Notices on the Passport, or the Passport alone without Notices on
    /// this server.
    private func openNoticesFromNotification(service: MessagesService) {
        // From the tap on, no toast in this open, even one its later activation claims.
        notices?.notificationTapped(active: UIApplication.shared.applicationState == .active)
        notificationOpen?.cancel()
        // A pending mention route would dismiss the Passport later.
        commentMentionRoute?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, browser.canOpenMessages, PassportHost.shared.isInstalled else { return true }
                return service.account == .loading
            }
            while waiting(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            guard self?.frontBrowser != nil, let notices = self?.notices else { return }
            switch notices.openFromNotification() {
            case .notices: PassportHost.shared.present(route: .notices)
            case .passport: PassportHost.shared.present()
            }
        }
    }

    private func openSiteFromNotification(_ host: String, service: MessagesService) {
        notificationOpen?.cancel()
        commentMentionRoute?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, browser.canOpenMessages, browser.siteCommentsHooks.messages != nil else { return true }
                return service.account == .loading
            }
            while waiting(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            Task { await SiteClaims.shared(for: service).refresh() }
            self?.frontBrowser?.openSiteComments(host: host, comment: nil)
        }
    }

    /// The browser whose window hosts `presenter`: a Passport link needs that window's ticket, not
    /// the front window's.
    private func browser(for presenter: UIViewController?) -> BrowserViewController? {
        PresenterBrowserLookup.browser(for: presenter, among: browsers.allObjects) { scene in
            (scene.delegate as? SceneDelegate)?.browser
        }
    }

    /// Prefers an active scene: on multi-scene iPads a background scene's window can still report
    /// `isKeyWindow`.
    private var frontBrowser: BrowserViewController? {
        let all = browsers.allObjects
        let active = all.filter { $0.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive }
        return active.first { $0.viewIfLoaded?.window?.isKeyWindow == true && !SceneCover.shared.isCovered($0.viewIfLoaded?.window?.windowScene) }
            ?? active.first { $0.viewIfLoaded?.window?.isKeyWindow == true }
            ?? active.first { !SceneCover.shared.isCovered($0.viewIfLoaded?.window?.windowScene) }
            ?? active.first
            ?? all.first { $0.viewIfLoaded?.window?.isKeyWindow == true }
            ?? all.first
    }
}

/// Recently activated window scenes, newest first.
@MainActor
final class CommentMentionSceneHistory {
    private struct Entry {
        weak var scene: UIWindowScene?
        let id: String
    }

    private var entries: [Entry] = []

    func recordActive(_ scene: UIWindowScene) {
        let id = scene.session.persistentIdentifier
        entries.removeAll { $0.scene == nil || $0.scene === scene || $0.id == id }
        entries.insert(Entry(scene: scene, id: id), at: 0)
    }

    func remove(_ scene: UIScene) {
        let id = scene.session.persistentIdentifier
        entries.removeAll { $0.scene == nil || $0.scene === scene || $0.id == id }
    }

    func activeSceneIDs() -> [String] {
        entries.removeAll { $0.scene == nil }
        return entries.map(\.id)
    }
}

/// Background wakes that refresh prekeys (without them friends can't write once Plain stays closed
/// for weeks), collect what waits in the queue and finish an offline sign-out. No stream, no UI.
enum MessagesBackgroundRefresh {
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser") + ".messages-refresh" }

    /// Before launch finishes (`BGTaskScheduler`'s rule).
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                schedule()
                let service = AppServices.shared.startMessages()
                // A fresh start runs its launch pass already; this one is for a Plain that was
                // running.
                CountdownActivities.boundedPass(launch: false)
                let work = Task { await service.backgroundRefresh() }
                task.expirationHandler = AppServices.expiration(cancelling: work)
                Task {
                    await work.value
                    task.setTaskCompleted(success: !work.isCancelled)
                }
            }
        }
    }

    /// The next wake: a day from now, or sooner when a countdown card's record is over before that
    /// (the wake's pass deletes it, as the privacy policy says). Each request replaces the last, so
    /// every call reads the records, off the main thread. `forCards`: asks only when a record is
    /// over before the daily wake.
    static func schedule(forCards: Bool = false) {
        let identifier = identifier
        Task.detached(priority: .utility) {
            let day = Date(timeIntervalSinceNow: FixedChoices.messagesBackgroundRefresh)
            let over = CountdownActivityRecords.nextOver(in: CountdownActivityRecords.read())
            if forCards, (over ?? day) >= day { return }
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = min(day, over ?? day)
            try? BGTaskScheduler.shared.submit(request)
        }
    }
}

extension SceneDelegate {
    /// The Messages engine for the intros' Messages step, started when the step first comes.
    var messagesEngine: IntroMessagesEngine {
        { AppServices.shared.startMessages() }
    }
}

@MainActor
final class NoticesAccountWatch {
    private let service: MessagesService
    private let changed: @MainActor (_ before: MessagesAccountState?, _ now: MessagesAccountState) -> Void
    private var last: MessagesAccountState?

    init(service: MessagesService, changed: @escaping @MainActor (MessagesAccountState?, MessagesAccountState) -> Void) {
        self.service = service
        self.changed = changed
        last = service.account
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = service.account
        } onChange: { [weak self] in
            Task { @MainActor in self?.fire() }
        }
    }

    private func fire() {
        let now = service.account
        if now != last { changed(last, now) }
        last = now
        observe()
    }
}
