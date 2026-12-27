import BackgroundTasks
import BrowserCore
import FeatureUI
import Messages
import Observation
import PlainShared
import ShellUI
import UIKit
import WebEngine

// Messages in the app (docs/architecture.md, "Messages engine"): the one `MessagesService`, and
// everything that hangs off it: the page sheet's chip and the side pane's section
// (`MessagesEntry`), the Passport, push, Site Comments and the update intro's check.
extension AppServices {
    /// A background task's expiration handler, made outside the main actor: iOS does not say which
    /// thread calls it, and a handler written in main-actor code traps off the main thread (the
    /// shape of b91's tilt crash).
    nonisolated static func expiration<Success, Failure: Error>(cancelling work: Task<Success, Failure>) -> @Sendable () -> Void {
        { work.cancel() }
    }

    /// The app's `MessagesService`, made the first time it is asked for: after the first frame
    /// of the first browser window, or by the intro's Messages step, which comes before any
    /// browser. Never on launch's path: making it reads no disk, Keychain or network, and the
    /// engine starts off the main thread.
    ///
    /// Plain Dev and Debug builds talk to the dev server, the TestFlight and App Store app to
    /// production (`FixedChoices.MessagesServer`, by bundle id). An isolated test run keeps its
    /// account in memory and its files in the run's own folder.
    @discardableResult
    func startMessages() -> MessagesService {
        if let messages { return messages }
        // A long countdown message gets its short Live Activity text from the on-device model.
        let service = MessagesService.wantsFixtures
            ? MessagesService.preview() : MessagesService.live(countdownLabelShortener: CountdownShortLabels.onDevice())
        messages = service
        MessagesEntry.service = service
        // Plain Team wears the app icon in use (owner, 2026-12-16), in a notification too.
        PlainTeamPicture.shared.start(with: service)
        // One process-wide countdown effects runner (build/l2-design-plan.md §5.1, §5.2).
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
                // Trigger 12 (§5.2): register off the main actor on the runner's executor so the
                // main thread acquires no lock.
                Task { await runner.observeServerTime(.shared) }
                effectsRunner = runner
                activityKit = kit
            }
        }
        // A sign-in in this process counts for the update intro at once.
        MessagesUpdateEligibility.probe = .live(service: { service })
        // A mention row's tap (docs/research/comment-mentions-design.md §3): a new tab on the
        // page with Site Comments at the comment, after a fresh catch-up and the check; else the
        // chat, as any row, through the route's own chat path, so its checks hold until the chat
        // opens (Codex code round 6, item 3).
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
                // A newer tap wins over one still waiting.
                self?.notificationOpen?.cancel()
                route.take(tap, sceneID: sceneID)
            },
            openNotices: { [weak self] in self?.openNoticesFromNotification(service: service) },
            // The account update while Plain is in front: no banner. Notices read again, and a
            // banned account asks its standing, so a lifted ban opens Messages again at once.
            accountUpdated: { [weak self] in
                if service.account == .banned { Task { _ = try? await service.banRule() } }
                guard let notices = self?.notices else { return }
                Task { await notices.refresh(force: true) }
            },
            openSite: { [weak self] host in self?.openSiteFromNotification(host, service: service) },
            siteUpdated: { Task { await SiteClaims.shared(for: service).refresh() } },
            prepareOpen: { [weak self] in
                // Register the pending notification target synchronously at receipt (before any
                // async push-thread resolution or cold-launch window creation; F1, B2).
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
        // A push while Plain is in front: the app's own card, in the window in front
        // (docs/research/in-app-notices.md). A tap goes the way its notification's does.
        MessagesNotifications.current?.showInApp = { [weak self] notice in
            self?.frontBrowser?.showInAppNotice(notice, hooks: InAppNoticeHooks(
                open: { MessagesNotifications.current?.open($0, sceneID: $1) },
                standing: { MessagesNotifications.current?.inAppStanding($0) ?? .gone },
                isOnScreen: { service.isVisible($0) }
            ))
        }
        // Moderation notices (docs/research/mod-notices-design.md §4): read when Plain becomes
        // active with a session, never at launch; the Passport shows them.
        let notices = NoticesCenter.live(messages: service)
        self.notices = notices
        PassportHost.shared.notices = notices
        watchNoticesAccount(service: service, notices: notices)
        PassportNotifications.onAuthorized = { MessagesPush.registerIfAuthorized() }
        // iOS's notification answer, read now and on each return to Plain: the Turn On card after
        // a sign-up and the conversation's line decide from it.
        PassportNotificationsAsk.shared.start()
        // Signed in or up from the chip's Passport: capture the originating browser and its
        // side-pane ticket synchronously when the action starts (before authentication, readiness,
        // notification permission, and dismissal); delivery targets `frontBrowser` as on dev,
        // using `.late` when the originating window is still in front or dropping only the pane
        // step (`passport.otherWindow`) on the front browser otherwise.
        let prepareMessagesAfterSign: () -> (@MainActor () -> Void) = { [weak self] in
            BrowserViewController.preparePassportSignDelivery(
                frontBrowser: { [weak self] in self?.frontBrowser },
                beforeOpen: { UpdateIntroGate.markSeen(.messages) }
            )
        }
        PassportHost.shared.prepareSignedIn = prepareMessagesAfterSign
        PassportHost.shared.prepareSignedUp = prepareMessagesAfterSign
        // A conversation the Passport opens: capture originating browser (the window that shows
        // the Passport) and ticket synchronously at the person's action BEFORE any async acceptance
        // or dismissal; delivery targets `frontBrowser` as on dev, dropping only the pane effect
        // (signpost) if another window is in front or the originating window closed (F5, B3, C4, C5).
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
        // Notices' support line and Rules: a tab in the window in front, the Passport closed.
        // Capture originating browser and ticket synchronously at the tap, BEFORE Passport
        // dismissal; delivery targets `frontBrowser` as on dev, dropping only the pane step if
        // another window is in front or the originating window closed.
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
        // The event stream is held only while Plain is in front (docs/messages-api.md §6).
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
                // What is being sent goes on for the short time iOS gives, and no longer than it
                // needs. The rest starts again when Plain is back.
                let sends = Task { await service.mediaSendsEnd() }
                let time = BackgroundWork.begin("Plain.sendMedia", onExpire: Self.expiration(cancelling: sends))
                Task {
                    await sends.value
                    time?.end()
                }
                // A signed-in phone asks iOS for a wake-up now and then (prekeys, a pending
                // sign-out); a signed-out one has nothing to keep fresh.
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

    /// A window meets Messages, once the service exists: the Passport behind the chip, Site
    /// Comments' hooks, and the shell's own connections (`startMessagesIfNeeded`).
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
                // No Passport came up (none is installed): the sheet goes on as it was.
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

    /// A Plain link targeting Messages (`plainbrowser://chat` or `plainbrowser://messages`, e.g.
    /// from a countdown Live Activity tap): reuses the notification-tap open path so a cold launch
    /// waits for the window and the account before opening the chat (scrolled to `messageID` when
    /// given) or the Messages list.
    func openMessagesFromLink(
        conversationID: String?, messageID: String?, accountTag: String? = nil, browser: BrowserViewController, ticket: IntentGate.Ticket
    ) {
        let service = startMessages()
        let target = notificationTargets.begin(browser: browser, ticket: ticket)
        // A countdown card's tap names its account: the chat only under that account (two
        // accounts can share a chat), checked right before the chat opens, after every wait;
        // otherwise the list. As the card's answers check it.
        var sameAccount: (@MainActor () async -> Bool)?
        if let accountTag {
            sameAccount = {
                let signedIn = await service.countdownAccountTag()
                return CountdownActivityRecord.matchesAccountTag(signedIn, cardAccountTag: accountTag)
            }
        }
        openFromNotification(conversationID, messageID: messageID, service: service, target: target, sameAccount: sameAccount)
    }

    /// A notification's tap (or a Messages link from a Live Activity). On a cold launch the tap
    /// comes before the window and the account are ready: the open waits for both (and for the
    /// conversation, when the push brought one this device has not stored yet), then closes any
    /// sheet and shows the chat (scrolled to `messageID` when given) or the list when
    /// `conversation` is nil. A wait that runs out opens Messages where it can, never nothing. The
    /// receiving browser and its side-pane ticket are captured synchronously when the notification
    /// is handled, regardless of readiness (readiness only decides WHEN to deliver; F1). Only a
    /// cold launch with no browser yet takes the first window that appears. The conversation still
    /// loads in Messages' model even when the pane effect is dropped.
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
            // Not signed in (or the session ended): Messages' chip takes the person to the Passport.
            let knownID = accountHolds ? matchedConversationID() : nil
            let revealMessageID = knownID != nil ? messageID : nil
            // Never capture a fresh ticket after lookup (B2): require the ticket captured at
            // receipt or on the first browser's registration before user input.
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

    /// A friend request's tap: Messages, then Add Friends over it, where the requests are
    /// answered. On a cold launch it waits for the window and the account, as a chat's tap does;
    /// signed out, Messages' chip takes the person to the Passport.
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
    /// `-PlainTestCommentMentionTap` (UI tests): a made-up mention row's tap through the route,
    /// at launch (a cold start, before any window) or, with `-PlainTestCommentMentionTapLater`,
    /// each time the test posts `CommentMentionRoute.testTapNotification`.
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

    /// Every browser currently attached to a connected scene, in candidate form. Retained browsers
    /// whose scene disconnected are excluded (Codex round 60, item 1).
    private func commentMentionCandidates() -> (
        candidates: [CommentMentionRoute.WindowCandidate<BrowserViewController>],
        connectedSceneIDs: Set<String>
    ) {
        let all = browsers.allObjects
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let connectedSceneIDs = Set(scenes.map(\.session.persistentIdentifier))
        var candidates: [CommentMentionRoute.WindowCandidate<BrowserViewController>] = []
        var seen: Set<ObjectIdentifier> = []

        // Match each connected scene to its browser by its window's scene, then the scene delegate.
        // Retained browsers whose scene disconnected are never candidates (Codex round 60, item 1).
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

    /// All browsers currently attached to connected scenes, so `CommentMentionRoute` records at
    /// `take` which windows already existed (Codex round 61, item 1).
    private func commentMentionBrowsers() -> [any CommentMentionWindow] {
        commentMentionCandidates().candidates.map { $0.window as any CommentMentionWindow }
    }

    /// The window a comment-mention tap opens in: the tapped scene's browser, else the most
    /// recently activated scene's, else the front-window order (key, foregroundActive, first).
    /// Only connected scenes are candidates, and a connected target scene whose browser is not
    /// built yet returns nil so the route waits for it (Codex round 60, items 1 and 2).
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

    /// Plain became active (or the account settled): read Notices with any session of the
    /// account, banned too, and offer the one toast of this open. Signed out, they go.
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

    /// The one toast-offer path for this open, shared by activation, account changes and a
    /// blocked offer's retry: reads the list fresh, then asks the window to claim and show the
    /// open's toast (owner, 127-2). On a page-free retry (`isRetry`), claims only after a
    /// successful fresh read; if the read fails, nothing is claimed and `retryOwed` stays set for
    /// a later free moment in this open (review 134-5).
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

    /// Whether Notices may be read and offered for `service` right now. In the background (a
    /// refresh wake, an inline reply) nothing is read or told: the next open does it.
    private static func canOfferNotices(for service: MessagesService) -> Bool {
        if noticesFixtures { return true }
        switch service.account {
        case .needsHandle, .settingUp, .ready, .banned:
            return UIApplication.shared.applicationState == .active
        case .signedOut, .signInAgain, .loading, .updateRequired:
            return false
        }
    }

    /// The account's state as it changes: a sign-in, a ban met on a call, a sign-out. Notices
    /// follow it (another account never sees this one's entries).
    private func watchNoticesAccount(service: MessagesService, notices: NoticesCenter) {
        noticesWatch = NoticesAccountWatch(service: service) { [weak self] before, now in
            // Only a change of whose account it is, or of banned, reads again. A ban keeps the
            // account (its state has no id), so only two different ids are another account.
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

    /// The account update's tap (docs/messages-api.md §12b): Notices on the Passport, once the
    /// window and the account are ready. Without Notices on this server, the Passport alone.
    private func openNoticesFromNotification(service: MessagesService) {
        // No toast in this open from the tap on, even one its activation, still to come, claims.
        notices?.notificationTapped(active: UIApplication.shared.applicationState == .active)
        notificationOpen?.cancel()
        // Cancel any pending mention route so it cannot dismiss Passport later (Codex round 64, item 1).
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
            // Notices are what this open shows, at once: no toast over them, and the list read
            // again behind them.
            switch notices.openFromNotification() {
            case .notices: PassportHost.shared.present(route: .notices)
            case .passport: PassportHost.shared.present()
            }
        }
    }

    /// A site claim's tap: the site's comments, once the window and the account are ready, with
    /// the claim as the server has it now.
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

    /// The browser whose window hosts `presenter`: used when a Passport link needs the ticket of
    /// the window that presented the Passport rather than whichever window is currently in front.
    private func browser(for presenter: UIViewController?) -> BrowserViewController? {
        PresenterBrowserLookup.browser(for: presenter, among: browsers.allObjects) { scene in
            (scene.delegate as? SceneDelegate)?.browser
        }
    }

    /// The window the user is in: where a notification's conversation, Notices, and a finished
    /// sign-in show. Prefers an active scene first (on multi-scene iPads a background scene's
    /// window can still report `isKeyWindow`).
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

/// Ordered record of recently activated window scenes, newest first, used only by
/// `CommentMentionRoute` when a tap carries no scene id or its scene has closed.
@MainActor
final class CommentMentionSceneHistory {
    private struct Entry {
        weak var scene: UIWindowScene?
        let id: String
    }

    private var entries: [Entry] = []

    /// Records `scene` as the most recently activated and drops any scenes already gone.
    func recordActive(_ scene: UIWindowScene) {
        let id = scene.session.persistentIdentifier
        entries.removeAll { $0.scene == nil || $0.scene === scene || $0.id == id }
        entries.insert(Entry(scene: scene, id: id), at: 0)
    }

    /// Drops `scene` when it disconnects, along with any scenes already gone.
    func remove(_ scene: UIScene) {
        let id = scene.session.persistentIdentifier
        entries.removeAll { $0.scene == nil || $0.scene === scene || $0.id == id }
    }

    /// Persistent identifiers of still-live scenes, most recently activated first.
    func activeSceneIDs() -> [String] {
        entries.removeAll { $0.scene == nil }
        return entries.map(\.id)
    }
}

/// iOS wakes Plain in the background now and then, so Messages stays reachable when Plain is not
/// opened for weeks (review, account minors: prekeys were refreshed only while Plain was open,
/// and after 35 days friends could no longer write). The wake keeps prekeys ahead and finishes
/// an offline sign-out; no stream, no queue, no UI.
enum MessagesBackgroundRefresh {
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser") + ".messages-refresh" }

    /// Before launch finishes (`BGTaskScheduler`'s rule).
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                schedule()
                let service = AppServices.shared.startMessages()
                // A countdown pass at every wake: what is over goes (a fresh start runs its
                // launch pass already; this one is for a Plain that was running).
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

    /// The next wake: a day from now, or sooner when a countdown card's record is over before
    /// that (it is deleted at the wake's pass; privacy policy). iOS decides when it really runs:
    /// a help, never a promise. One request for the identifier: each call replaces the last, so
    /// every call reads the records (off the main thread: a file).
    /// `forCards`: only when a record is over before the daily wake (a pass's call; signed out,
    /// there are no records and nothing is asked).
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
    /// The Messages engine for the intro's Messages step, onboarding's and the update intro's,
    /// which signs in and up in place on the step. Started when the step first comes.
    var messagesEngine: IntroMessagesEngine {
        { AppServices.shared.startMessages() }
    }
}

/// Calls back when Messages' account state changes (Observation), with the state before.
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
