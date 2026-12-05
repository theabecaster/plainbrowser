import BrowserCore
import FeatureUI
import Messages
import ShellUI
import UIKit

// Messages in the app (docs/research/messages-phase1-build.md): the one `MessagesService`, and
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
        MessagesPushWiring.install(service: service) { [weak self] conversation in
            self?.frontBrowser?.openMessages(conversationID: conversation)
        }
        PassportNotifications.onAuthorized = { MessagesPush.registerIfAuthorized() }
        // Signed in or up from the chip's Passport: the update intro never comes, and Messages
        // is where the person lands.
        PassportHost.shared.onSignedIn = { [weak self] in
            UpdateIntroGate.markSeen(.messages)
            self?.frontBrowser?.openMessages()
        }
        PassportHost.shared.onSignedUp = { [weak self] _ in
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
            MainActor.assumeIsolated { service.setActive(false) }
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

    /// The window the user is in: where a notification's conversation and a finished sign-in show.
    private var frontBrowser: BrowserViewController? {
        let all = browsers.allObjects
        return all.first { $0.view.window?.isKeyWindow == true }
            ?? all.first { $0.view.window?.windowScene?.activationState == .foregroundActive }
            ?? all.first
    }
}

extension SceneDelegate {
    /// Passport's entry for the intro's Messages step, onboarding's and the update intro's: the
    /// system's sign-in sheet over the intro, then Passport's handle and print.
    var passportSignIn: PassportSignIn? {
        { request in
            PassportHost.shared.signIn(request, messages: AppServices.shared.startMessages())
        }
    }
}
