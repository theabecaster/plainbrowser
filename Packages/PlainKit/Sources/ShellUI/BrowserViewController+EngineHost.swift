#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import UIKit
import WebEngine

/// The shell's answers to the engine (`EngineHost`): child tabs, JavaScript dialogs, sign-in,
/// certificate warnings, form resubmission, other apps, permissions and crashes. Downloads and
/// the link menu are in `+PageFeatures` and `+Tabs`.
///
/// Every question is a system alert with one sentence (docs/ui-reference.md, "Wording"), shown
/// one at a time over whatever is on screen. Answers to permission prompts are remembered per
/// site by the engine (`SitePermissionStore`), so each site asks once.
extension BrowserViewController: EngineHost {
    // MARK: TabPresenter

    public func pool(_ pool: WebViewPool, didOpen child: Tab, from opener: Tab) {
        self.pool(pool, didOpen: child, from: opener, ticket: nil)
    }

    public func pool(_ pool: WebViewPool, didOpen child: Tab, from opener: Tab, ticket: IntentGate.Ticket?) {
        let cause: PaneCause = .late(ticket ?? sidePaneUI.ticket(), door: "popup.child")
        // A page in the post viewer opened a window: the viewer's page becomes a tab first, so
        // the new one has an opener in the list to sit beside and go back to.
        // While the viewer is still opening or explicitly closing it cannot: the window is refused.
        // An automatic close triggered when Messages left the side pane finishes synchronously only
        // for a pop-up replay requested before that close; fresh requests after the close are refused.
        if isPostViewerTab(opener),
           !(opener === messagesUI.viewer.tab && promotePostViewer(cause: cause)),
           !adoptAutomaticallyClosedPostViewerTab(opener, ticket: ticket, cause: cause) {
            pool.close(child)
            return
        }
        session.tabs.add(child, after: opener)
        // A popup of a page of another profile (one the window left) waits in that profile's list:
        // only an explicit pick moves the window to another profile (F14 of the tab model).
        guard !session.tabs.isOfOtherProfile(child) else { return }
        // A page out of sight (a site allowed to open pop-ups by itself, in a background tab)
        // never takes the screen: its pop-up waits beside it in the list.
        guard opener === currentTab || session.pool.isOnScreen(opener) else { return }
        // The popup takes the screen; Back (or the page's window.close()) returns to the opener.
        if isShowingGallery { dismissGalleryFading() }
        show(child)
        // A link the person tapped opened it (`target=_blank`): their act, the taught swipe up's
        // moment. A page's own `window.open` is not.
        if pool.openedByLinkTap(child) { switcherHint.personOpenedTab(.inFront) }
    }

    public func pool(_ pool: WebViewPool, tabRequestsClose tab: Tab) {
        // The post viewer's page is in no list: its `window.close()` closes the viewer.
        if isPostViewerTab(tab) { return dismissPostViewer() }
        closeTab(tab, offer: .undoOnly)
    }

    public func pool(_ pool: WebViewPool, tabKeepsCrashing tab: Tab) {
        engineUI.crashedTabs.insert(tab.id)
        if tab === self.currentTab {
            updatePageState()
            updateButtons()
        }
    }

    public func pool(_ pool: WebViewPool, shouldResubmitFormIn tab: Tab) async -> Bool {
        await ask(
            String(localized: "Send the form again?"),
            message: String(localized: "This page came from a form, and loading it sends what you entered again."),
            cancel: String(localized: "Don't Send"), confirm: String(localized: "Send"), needing: .address
        )
    }

    // MARK: JavaScriptDialogPresenter

    public func tab(_ tab: Tab, alert message: String, from site: String) async {
        await presentPrompt(needing: Self.needs(of: site)) { finish in
            let alert = UIAlertController(title: Self.displaySite(site), message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in finish(()) })
            return (alert, ())
        }
    }

    public func tab(_ tab: Tab, confirm message: String, from site: String) async -> Bool {
        await ask(
            Self.displaySite(site), message: message, cancel: String(localized: "Cancel"), confirm: String(localized: "OK"),
            needing: Self.needs(of: site)
        )
    }

    public func tab(_ tab: Tab, prompt message: String, defaultText: String?, from site: String) async -> String? {
        await presentPrompt(needing: FramelessRules.namesItsSite(site) ? .typing : .address) { finish in
            let alert = UIAlertController(title: Self.displaySite(site), message: message, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in finish(nil) })
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak alert] _ in
                finish(alert?.textFields?.first?.text ?? "")
            })
            return (alert, nil)
        }
    }

    // MARK: AuthenticationPresenter

    public func tab(_ tab: Tab, credentialFor request: AuthenticationRequest) async -> URLCredential? {
        var message = request.isPasswordSentInClear
            ? String(localized: "\(request.host) asks you to sign in, and your password would be sent unencrypted.")
            : String(localized: "\(request.host) asks you to sign in.")
        if request.previousFailureCount > 0 {
            message = String(localized: "That user name or password didn't work.") + "\n" + message
        }
        return await presentPrompt(needing: .typing) { finish in
            let alert = UIAlertController(title: String(localized: "Sign In"), message: message, preferredStyle: .alert)
            alert.addTextField {
                $0.placeholder = String(localized: "User Name")
                $0.text = request.proposedUser
                $0.textContentType = .username
                $0.autocapitalizationType = .none
                $0.autocorrectionType = .no
            }
            alert.addTextField {
                $0.placeholder = String(localized: "Password")
                $0.isSecureTextEntry = true
                $0.textContentType = .password
            }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in finish(nil) })
            let signIn = UIAlertAction(title: String(localized: "Sign In"), style: .default) { [weak alert] _ in
                let user = alert?.textFields?.first?.text ?? ""
                let password = alert?.textFields?.last?.text ?? ""
                finish(URLCredential(user: user, password: password, persistence: .forSession))
            }
            alert.addAction(signIn)
            alert.preferredAction = signIn
            return (alert, nil)
        }
    }

    public func tab(_ tab: Tab, shouldProceedPast error: CertificateError) async -> Bool {
        await presentPrompt(needing: .barsForGood) { finish in
            let alert = UIAlertController(
                title: String(localized: "This connection isn't private"),
                message: String(localized: "\(error.host) can't prove who it is, so someone could read or change what you send."),
                preferredStyle: .alert
            )
            let back = UIAlertAction(title: String(localized: "Go Back"), style: .cancel) { _ in finish(false) }
            alert.addAction(back)
            alert.addAction(UIAlertAction(title: String(localized: "Visit Anyway"), style: .destructive) { _ in finish(true) })
            alert.preferredAction = back
            return (alert, false)
        }
    }

    // MARK: ExternalAppPresenter

    /// A custom-scheme link (docs/research/app-links.md, 4.3). The question names no app: any
    /// app may register a scheme, and Plain cannot learn which one would open.
    public func tab(_ tab: Tab, openExternally url: URL, asking: Bool) async -> ExternalOpenResult {
        await openExternally(url, asking: asking, needing: .address)
    }

    /// A link in Plain's own screens is not about the page: it needs no address.
    func openExternally(_ url: URL, asking: Bool, needing needs: PromptNeeds = .nothing) async -> ExternalOpenResult {
        if asking {
            let open = await ask(
                Self.openInAnotherAppQuestion, message: nil, cancel: String(localized: "Cancel"), confirm: String(localized: "Open"),
                needing: needs
            )
            guard open else { return .declined }
        }
        return await UIApplication.shared.open(url) ? .opened : .failed
    }

    static let openInAnotherAppQuestion = String(localized: "Open this link in another app?")

    // MARK: PermissionPresenter

    public func tab(_ tab: Tab, allow permissions: [SitePermission], forSite site: String) async -> Bool {
        await ask(
            Self.permissionQuestion(permissions, site: Self.displaySite(site)),
            message: nil, cancel: String(localized: "Don't Allow"), confirm: String(localized: "Allow"), needing: Self.needs(of: site)
        )
    }

    #if DEBUG
    /// `-PlainPreviewPermissionPrompt`: shows the camera and microphone prompt once, for
    /// screenshots. The simulator has no camera, and WebKit asks for location or motion only on a
    /// secure page, which the local test server is not. Debug builds only.
    func previewPermissionPromptIfAsked(for tab: Tab) {
        guard ProcessInfo.processInfo.arguments.contains("-PlainPreviewPermissionPrompt"),
              !engineUI.didPreviewPermissionPrompt
        else { return }
        engineUI.didPreviewPermissionPrompt = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            _ = await self?.tab(tab, allow: [.camera, .microphone], forSite: "https://meet.example.com")
        }
    }
    #endif

    // MARK: Presenting

    /// What a question needs of the bars, where frameless has them away.
    enum PromptNeeds {
        /// It names its site and wants no typing: the page stays alone under it.
        case nothing
        /// Something is typed: the address is there to compare with.
        case typing
        /// It names no site: the address does.
        case address
        /// The page after it may be one whose Not Secure mark must be seen.
        case barsForGood
    }

    private static func needs(of site: String) -> PromptNeeds { FramelessRules.namesItsSite(site) ? .nothing : .address }

    /// A yes-or-no question: `confirm` answers true, `cancel` false.
    private func ask(_ title: String, message: String?, cancel: String, confirm: String, needing needs: PromptNeeds) async -> Bool {
        await presentPrompt(needing: needs) { finish in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: cancel, style: .cancel) { _ in finish(false) })
            let yes = UIAlertAction(title: confirm, style: .default) { _ in finish(true) }
            alert.addAction(yes)
            alert.preferredAction = yes
            return (alert, false)
        }
    }

    /// Shows the alert `make` builds once the questions before it are answered, and returns the
    /// answer its actions pass to `finish`. When it can't be shown (the screen is busy leaving) or
    /// goes away unanswered (the scene closed), the fallback `make` returned is the answer, so the
    /// engine never waits forever and the next question is not stuck behind it.
    ///
    /// One that names no site is about the address on screen: it is not asked, which is the fallback too,
    /// once another page took that place while it waited, or over a sheet with no address behind it.
    private func presentPrompt<Answer: Sendable>(
        needing needs: PromptNeeds, _ make: (_ finish: @escaping (Answer) -> Void) -> (UIAlertController, fallback: Answer)
    ) async -> Answer {
        let tab = currentTab?.id, origin = FramelessOrigin(currentTab?.url)
        await engineUI.prompts.acquire()
        defer {
            engineUI.prompts.release()
            framelessUI.hasOpenQuestion = false
            // What waited under it: a toast, the hint's time, frameless itself.
            showPendingToast()
            checkFrameless()
        }
        return await withCheckedContinuation { continuation in
            let answer = PromptAnswer(continuation)
            // The actions keep `answer` alive; when the alert is released unanswered, so is it.
            let (alert, fallback) = make { answer.resume($0) }
            answer.fallback = fallback
            let isMoot = tab != currentTab?.id || origin != FramelessOrigin(currentTab?.url)
                || (framelessUI.isOn || framelessUI.isPaused) && topPresenter !== navigationController ?? self
            if needs == .address, isMoot { return answer.resume(fallback) }
            alert.view.tintColor = Palette.accent
            // The page asked something: the whole bar is back under the answer, before it shows.
            switch needs {
            case .nothing: break
            case .typing, .address:
                pauseFrameless(.question, animated: false)
                framelessUI.hasOpenQuestion = true
            case .barsForGood:
                endFrameless(.page, animated: false)
            }
            revealChrome(.alert)
            // Scrolled away during a pause: whole at once too.
            if needs != .nothing, framelessUI.isPaused { expandChrome(animated: false) }
            topPresenter.present(alert, animated: true)
            if alert.presentingViewController == nil { answer.resume(fallback) }
        }
    }

    /// The controller at the top of the presentation chain, so a question shows over a sheet.
    var topPresenter: UIViewController {
        var top: UIViewController = navigationController ?? self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    /// `https://example.com` as people read it: `example.com`.
    static func displaySite(_ site: String) -> String {
        guard let url = URL(string: site), let host = url.host(), !host.isEmpty else { return site }
        let name = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return url.port.map { "\(name):\($0)" } ?? name
    }

    /// "Allow example.com to use your camera?": one whole sentence for each thing WebKit asks for
    /// (the camera, the microphone, or both at once; location; motion), so a language words each
    /// its own way.
    static func permissionQuestion(_ permissions: [SitePermission], site: String) -> String {
        if permissions.contains(.camera) && permissions.contains(.microphone) {
            // In the order WebKit asked, as the English always read.
            return permissions.first == .microphone
                ? String(localized: "Allow \(site) to use your microphone and camera?")
                : String(localized: "Allow \(site) to use your camera and microphone?")
        }
        if permissions.count > 1 {
            // Any other mix (none today): one list, as the English always read.
            return String(localized: "Allow \(site) to use your \(Self.describe(permissions))?", comment: "A list of what the site asks for, like camera and location")
        }
        switch permissions.first {
        case .camera?: return String(localized: "Allow \(site) to use your camera?")
        case .microphone?: return String(localized: "Allow \(site) to use your microphone?")
        case .location?: return String(localized: "Allow \(site) to use your location?")
        case .motion?, nil: return String(localized: "Allow \(site) to use your motion sensors?")
        }
    }

    /// "camera and location": the list for a mix of permissions.
    static func describe(_ permissions: [SitePermission]) -> String {
        let names = permissions.map { permission in
            switch permission {
            case .camera: String(localized: "camera", comment: "In a list of what a site asks for: Allow x.com to use your camera and location?")
            case .microphone: String(localized: "microphone", comment: "In a list of what a site asks for: Allow x.com to use your camera and location?")
            case .location: String(localized: "location", comment: "In a list of what a site asks for: Allow x.com to use your camera and location?")
            case .motion: String(localized: "motion sensors", comment: "In a list of what a site asks for: Allow x.com to use your camera and location?")
            }
        }
        return ListFormatter.localizedString(byJoining: names)
    }
}

/// Resumes a prompt's continuation once: with the user's answer, or with the fallback when the
/// alert is released without one.
private final class PromptAnswer<Answer: Sendable> {
    private var continuation: CheckedContinuation<Answer, Never>?
    var fallback: Answer?

    init(_ continuation: CheckedContinuation<Answer, Never>) {
        self.continuation = continuation
    }

    func resume(_ answer: Answer) {
        continuation?.resume(returning: answer)
        continuation = nil
    }

    isolated deinit {
        if let continuation, let fallback { continuation.resume(returning: fallback) }
    }
}
#endif
