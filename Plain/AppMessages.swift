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
            open: { [weak self] conversation in self?.openFromNotification(conversation, service: service) },
            openRequests: { [weak self] in self?.openRequestsFromNotification(service: service) },
            openCommentMention: { [weak self] tap, sceneID in
                // A newer tap wins over one still waiting.
                self?.notificationOpen?.cancel()
                route.take(tap, sceneID: sceneID)
            }
        )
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
    /// runs out opens Messages where it can, never nothing.
    private func openFromNotification(_ conversation: String, service: MessagesService) {
        notificationOpen?.cancel()
        commentMentionRoute?.cancel()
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
        commentMentionRoute?.cancel()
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

    /// The window the user is in: where a notification's conversation and a finished sign-in show.
    private var frontBrowser: BrowserViewController? {
        let all = browsers.allObjects
        return all.first { $0.view.window?.isKeyWindow == true }
            ?? all.first { $0.view.window?.windowScene?.activationState == .foregroundActive }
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
