import BackgroundTasks
import BrowserCore
import FeatureUI
import Messages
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
            }
        )
        PassportNotifications.onAuthorized = { MessagesPush.registerIfAuthorized() }
        // iOS's notification answer, read now and on each return to Plain: the Turn On card after
        // a sign-up and the conversation's line decide from it.
        PassportNotificationsAsk.shared.start()
        // Signed in or up from the chip's Passport: capture the originating browser and its
        // side-pane ticket synchronously before async dismissal (F5); delivery targets `frontBrowser`
        // as on dev, dropping only the pane change if the window changed or closed.
        PassportHost.shared.prepareSignedIn = { [weak self] in
            let origin = self?.frontBrowser
            let ticket = origin?.sidePaneTicket()
            return { [weak self, weak origin] in
                UpdateIntroGate.markSeen(.messages)
                guard let browser = self?.frontBrowser else { return }
                guard browser === origin, let ticket else {
                    return browser.dropStalePaneIntent(door: "passport.otherWindow")
                }
                _ = browser.openMessages(cause: .late(ticket, door: "passport"))
            }
        }
        PassportHost.shared.prepareSignedUp = { [weak self] in
            let origin = self?.frontBrowser
            let ticket = origin?.sidePaneTicket()
            return { [weak self, weak origin] in
                UpdateIntroGate.markSeen(.messages)
                guard let browser = self?.frontBrowser else { return }
                guard browser === origin, let ticket else {
                    return browser.dropStalePaneIntent(door: "passport.otherWindow")
                }
                _ = browser.openMessages(cause: .late(ticket, door: "passport"))
            }
        }
        // A conversation the Passport opens: capture originating browser and ticket synchronously
        // at the person's action BEFORE any async acceptance or dismissal; delivery targets
        // `frontBrowser` as on dev, dropping only the pane effect (signpost) if another window is
        // in front or the originating window closed (F5, B3, C4, C5).
        PassportHost.shared.prepareOpenConversation = { [weak self] in
            let origin = self?.frontBrowser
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
        // The event stream is held only while Plain is in front (docs/messages-api.md §6).
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { service.setActive(true) }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                service.setActive(false)
                // A signed-in phone asks iOS for a wake-up now and then (prekeys, a pending
                // sign-out); a signed-out one has nothing to keep fresh.
                if service.account.account != nil { MessagesBackgroundRefresh.schedule() }
            }
        }
        if UIApplication.shared.applicationState != .background { service.setActive(true) }
        for browser in browsers.allObjects { connectMessages(to: browser) }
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
        browser.startMessagesIfNeeded()
    }

    /// A notification's tap. On a cold launch the tap comes before the window and the account
    /// are ready: the open waits for both (and for the conversation, when the push brought one
    /// this device has not stored yet), then closes any sheet and shows the chat. A wait that
    /// runs out opens Messages where it can, never nothing. The receiving browser and its
    /// side-pane ticket are captured synchronously when the notification is handled, regardless of
    /// readiness (readiness only decides WHEN to deliver; F1). Only a cold launch with no browser
    /// yet takes the first window that appears. The conversation still loads in Messages' model
    /// even when the pane effect is dropped.
    private func openFromNotification(
        _ conversation: String, service: MessagesService, target: NotificationTargetBinder.PendingTarget
    ) {
        notificationOpen?.cancel()
        notificationOpen = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(NotificationChoices.openWait)
            @MainActor func waiting() -> Bool {
                guard let browser = self?.frontBrowser, target.wasBound else { return true }
                guard browser.canOpenMessages else { return true }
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
            // Never capture a fresh ticket after lookup (B2): require the ticket captured at
            // receipt or on the first browser's registration before user input.
            switch target.delivery(
                for: browser, unboundDoor: "notification.unbound", otherWindowDoor: "notification.otherWindow"
            ) {
            case .dropPane(let door, let contentBrowser):
                (contentBrowser ?? browser).openMessagesFromNotificationDroppingPane(
                    conversationID: known ? conversation : nil, door: door
                )
            case .open(let ticket):
                browser.openMessagesFromNotification(
                    conversationID: known ? conversation : nil, cause: .late(ticket, door: "notification")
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

    /// The window the user is in: where a notification's conversation and a finished sign-in show.
    private var frontBrowser: BrowserViewController? {
        let all = browsers.allObjects
        return all.first { $0.view.window?.isKeyWindow == true }
            ?? all.first { $0.view.window?.windowScene?.activationState == .foregroundActive }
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
