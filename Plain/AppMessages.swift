import BackgroundTasks
import BrowserCore
import FeatureUI
import Messages
import Observation
import ShellUI
import UIKit

// Messages in the app (docs/architecture.md, "Messages engine"): the one `MessagesService`, and
// everything that hangs off it: the page sheet's chip and the side pane's section
// (`MessagesEntry`), the Passport, push, Site Comments and the update intro's check.
extension AppServices {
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
        let service = MessagesService.wantsFixtures ? MessagesService.preview() : MessagesService.live()
        messages = service
        MessagesEntry.service = service
        // A sign-in in this process counts for the update intro at once.
        MessagesUpdateEligibility.probe = .live(service: { service })
        MessagesPushWiring.install(
            service: service,
            open: { [weak self] conversation in self?.openFromNotification(conversation, service: service) },
            openRequests: { [weak self] in self?.openRequestsFromNotification(service: service) },
            openNotices: { [weak self] in self?.openNoticesFromNotification(service: service) },
            // The account update while Plain is in front: no banner. Notices read again, and a
            // banned account asks its standing, so a lifted ban opens Messages again at once.
            accountUpdated: { [weak self] in
                if service.account == .banned { Task { _ = try? await service.banRule() } }
                guard let notices = self?.notices else { return }
                Task { await notices.refresh(force: true) }
            }
        )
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
        // Signed in or up from the chip's Passport: the update intro never comes, and Messages
        // is where the person lands.
        PassportHost.shared.onSignedIn = { [weak self] in
            UpdateIntroGate.markSeen(.messages)
            self?.frontBrowser?.openMessages()
        }
        PassportHost.shared.onSignedUp = { [weak self] in
            UpdateIntroGate.markSeen(.messages)
            self?.frontBrowser?.openMessages()
        }
        // A conversation the Passport opens shows in the window the person is in.
        PassportHost.shared.onOpenConversation = { [weak self] id in self?.frontBrowser?.openMessages(conversationID: id) }
        // Notices' support line and Rules: a tab in the window in front, the Passport closed.
        PassportHost.shared.onOpenURL = { [weak self] url in self?.frontBrowser?.open(externalURL: url) }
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
                // A signed-in phone asks iOS for a wake-up now and then (prekeys, a pending
                // sign-out); a signed-out one has nothing to keep fresh.
                if service.account.account != nil { MessagesBackgroundRefresh.schedule() }
            }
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

    /// A notification's tap. On a cold launch the tap comes before the window and the account
    /// are ready: the open waits for both (and for the conversation, when the push brought one
    /// this device has not stored yet), then closes any sheet and shows the chat. A wait that
    /// runs out opens Messages where it can, never nothing.
    private func openFromNotification(_ conversation: String, service: MessagesService) {
        notificationOpen?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, browser.canOpenMessages else { return true }
                switch service.account {
                case .loading, .settingUp: return true
                case .ready: return !service.conversations.contains { $0.id == conversation } && !service.requests.contains { $0.id == conversation }
                default: return false
                }
            }
            while waiting(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            guard let browser = self?.frontBrowser else { return }
            // Not signed in (or the session ended): Messages' chip takes the person to the Passport.
            let known = service.account.isReady && service.conversations.contains { $0.id == conversation }
            browser.openMessagesFromNotification(conversationID: known ? conversation : nil)
        }
    }

    /// A friend request's tap: Messages, then Add Friends over it, where the requests are
    /// answered. On a cold launch it waits for the window and the account, as a chat's tap does;
    /// signed out, Messages' chip takes the person to the Passport.
    private func openRequestsFromNotification(service: MessagesService) {
        notificationOpen?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, browser.canOpenMessages else { return true }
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
            if service.account.isReady { browser.showMessagesRequests() } else { browser.openMessagesFromNotification(conversationID: nil) }
        }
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
                let work = Task { await service.backgroundRefresh() }
                task.expirationHandler = { work.cancel() }
                Task {
                    await work.value
                    task.setTaskCompleted(success: !work.isCancelled)
                }
            }
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: FixedChoices.messagesBackgroundRefresh)
        try? BGTaskScheduler.shared.submit(request)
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
