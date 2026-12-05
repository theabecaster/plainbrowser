#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

/// Passport links that arrive from outside (docs/research/messages-share-profile.md §5.3,
/// docs/research/share-plain.md §5): a page Plain is asked to open as the default browser
/// (`https://plainbrowser.com/@handle`, `/join#code`), or Plain's own scheme from the pages'
/// Open in Plain button. The shell offers every arriving link here first; one that is Passport's
/// is kept until the Passport can show it, so a cold launch from a tapped link works.
@MainActor
public final class PassportLinkCenter {
    public static let shared = PassportLinkCenter()

    private var pending: PassportLink?
    /// Shows a link. Set once the browser is up; a link that waited is delivered at once.
    public var handler: ((PassportLink) -> Void)? {
        didSet { deliver() }
    }

    /// True when `url` is a Passport link: the caller then loads nothing.
    @discardableResult
    public func take(_ url: URL, environment: PassportEnvironment = .current()) -> Bool {
        guard let link = PassportLink.parse(url, environment: environment) else { return false }
        pending = link
        deliver()
        return true
    }

    private func deliver() {
        guard let handler, let link = pending else { return }
        pending = nil
        handler(link)
    }
}

/// The Passport's sheet: it tells when it has gone, however it went (Done, a swipe, a sign-in).
private final class PassportSheetController<Content: View>: UIHostingController<Content> {
    var onGone: (@MainActor () -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Covered by the scanner is not gone.
        guard isBeingDismissed || presentingViewController == nil, let gone = onGone else { return }
        onGone = nil
        gone()
    }
}

/// The intro's music on Passport's cues (docs/research/intro-sound.md §7): the handle, the print
/// and its stamp. The run is the intro's: it moves back to the step's own cue and ends by itself.
@MainActor
private final class IntroPassportMusic: PassportMusic {
    private let run: IntroMusicRun

    init(_ run: IntroMusicRun) { self.run = run }

    func offer() {}
    func handle() { run.move(to: .passportHandle) }
    func print() { run.move(to: .passportPrint) }
    func stamp() { run.accent(.stamp) }
    func resolve() {}
    func fade() {}
}

/// The Passport's one way in for the shell: install it once with the engine, then present it
/// from the Messages chip, the avatar, or a link. One Passport at a time; a link that arrives
/// while it is up goes to the one on screen.
@MainActor
public final class PassportHost {
    public static let shared = PassportHost()

    /// A conversation to open (Add, Message, Accept). The
    /// Passport has closed by the time this runs.
    public var onOpenConversation: ((String) -> Void)?
    /// A new account finished its print. When set, the Passport closes first (the host lands
    /// in Messages); otherwise it stays on the card.
    public var onSignedUp: (() -> Void)?
    /// An existing account signed in: the Passport has closed, and the host shows its
    /// conversations.
    public var onSignedIn: (() -> Void)?
    /// Messages' privacy rows (blocked people, who can add me, read receipts), read each time
    /// the Passport opens.
    public var entries: () -> [PassportEntry] = { [] }

    private var service: (any PassportService)?
    private var authorizer: (any PassportAuthorizing)?
    private var presenter: (() -> UIViewController?)?
    private weak var presented: UIViewController?
    private var coordinator: PassportCoordinator?
    /// A code that was out when the Passport closed: the next one opens on it.
    private var emailDraft: PassportFlow.EmailDraft?

    public var isInstalled: Bool { service != nil }

    /// - Parameter presenter: the view controller the Passport's sheet goes over (the window's
    ///   root); asked each time, so it follows the active window.
    public func install(messages: MessagesService, presenter: @escaping () -> UIViewController?) {
        install(service: MessagesPassportService(messages), authorizer: PassportAuthorizer(), presenter: presenter)
    }

    func install(service: any PassportService, authorizer: any PassportAuthorizing, presenter: @escaping () -> UIViewController?) {
        self.service = service
        self.authorizer = authorizer
        self.presenter = presenter
        PassportLinkCenter.shared.handler = { [weak self] link in self?.present(link: link) }
    }

    /// Shows the Passport: signed out, the offer; signed in, the card. With a link, its found
    /// card (or, signed out, the sign-up first).
    ///
    /// - Parameter onClosed: the caller's own way on (Site Comments' sheet under it): called once
    ///   the Passport has gone, signed in or not. A finished sign-in then closes the Passport and
    ///   goes back to the caller; `onSignedUp` and `onSignedIn` are not called.
    @discardableResult
    public func present(link: PassportLink? = nil, onClosed: (@MainActor () -> Void)? = nil) -> PassportCoordinator? {
        if let coordinator, presented?.presentingViewController != nil {
            if let link { coordinator.receive(link) }
            return coordinator
        }
        guard let service, let authorizer, var top = presenter?() else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        (authorizer as? PassportAuthorizer)?.anchor = top.view.window
        // Music only for a sign-up, and never in an isolated test run.
        let music: (any PassportMusic)? = service.account == .signedOut && !TestIsolation.isActive ? PassportSoundtrack() : nil
        let coordinator = PassportCoordinator(service: service, authorizer: authorizer, music: music, entries: entries())
        if let emailDraft { coordinator.flow.restore(emailDraft) }
        emailDraft = nil
        if let link { coordinator.receive(link) }
        show(coordinator, over: top, onClosed: onClosed)
        return coordinator
    }

    private func show(_ coordinator: PassportCoordinator, over top: UIViewController, onClosed: (@MainActor () -> Void)?) {
        let interval = Signposts.signposter.beginInterval(Signposts.passportOpen)
        self.coordinator = coordinator
        coordinator.onOpenConversation = { [weak self] id in
            self?.dismiss { self?.onOpenConversation?(id) }
        }
        coordinator.onSignedUp = { [weak self] in
            guard let self else { return }
            if onClosed != nil { return self.dismiss() }
            guard let onSignedUp = self.onSignedUp else { return }
            self.dismiss { onSignedUp() }
        }
        coordinator.onSignedIn = { [weak self] in
            guard let self else { return }
            if onClosed != nil { return self.dismiss() }
            self.dismiss { self.onSignedIn?() }
        }
        let host = PassportSheetController(rootView: PassportView(coordinator: coordinator) { [weak self] in self?.dismiss() })
        // Gone by Done, a swipe, or a finished sign-in: the caller goes on, once.
        host.onGone = { [weak self, weak coordinator] in
            coordinator?.home.closing()
            if let self, let coordinator {
                self.emailDraft = coordinator.flow.emailDraft
                if self.coordinator === coordinator { self.coordinator = nil }
            }
            onClosed?()
        }
        host.modalPresentationStyle = .formSheet
        host.view.accessibilityIdentifier = "passportSheet"
        presented = host
        top.present(host, animated: true) {
            Signposts.signposter.endInterval(Signposts.passportOpen, interval)
        }
    }

    // MARK: The intro's Messages step

    /// One trip into Passport from the intro's Messages step, onboarding's and the update
    /// intro's (docs/research/messages-update-intro.md §2.1): the system's sheet comes up over
    /// the intro itself, and the Passport's sheet only for what follows it (the handle and the
    /// print). The intro's own music plays Passport's cues.
    ///
    /// Works before `install`: onboarding runs before any browser window exists.
    public func signIn(_ request: PassportSignInRequest, messages: MessagesService) {
        let service: any PassportService = self.service ?? MessagesPassportService(messages)
        let authorizer = PassportAuthorizer(anchor: request.presenter.view.window)
        let music = request.music.map(IntroPassportMusic.init)
        Task {
            // The engine reads its session the first time it is asked: a moment, off the main thread.
            let deadline = ContinuousClock.now + .seconds(FixedChoices.passportSessionWait)
            while service.account == .loading, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard request.isCurrent() else { return }
            switch service.account {
            case .loading: return request.complete(.offer(line: messagesUnreachableLine))
            case .banned: return request.complete(.banned)
            case .ready, .settingUp: return request.complete(.finished)
            case .signedOut, .signInAgain, .needsHandle, .updateRequired: break
            }
            let coordinator = PassportCoordinator(service: service, authorizer: authorizer, music: music)
            let flow = coordinator.flow
            if flow.stage == .offer {
                switch request.method {
                case .apple: await flow.continueWithApple()
                case .email:
                    if let draft = emailDraft { flow.restore(draft) }
                    emailDraft = nil
                    flow.startEmail()
                }
            }
            // The step was left meanwhile: a session a late answer made is kept, and the chip's
            // Passport resumes it. Nothing is drawn.
            guard request.isCurrent() else { return flow.closing() }
            switch flow.stage {
            case .offer:
                // Apple's sheet closed, or a failure: back to the step, with the failure's line.
                flow.closing()
                request.complete(.offer(line: flow.failure?.line))
            case .home:
                // An existing account came back whole.
                request.complete(.finished)
            case .stopped(let line):
                flow.closing()
                request.complete(service.account == .banned ? .banned : .offer(line: line))
            case .loading:
                flow.closing()
                request.complete(.offer(line: messagesUnreachableLine))
            case .email, .handle, .print:
                var top = request.presenter
                while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
                request.music?.setSheetUp(true)
                show(coordinator, over: top) {
                    request.music?.setSheetUp(false)
                    switch service.account {
                    case .ready, .settingUp: request.complete(.finished)
                    case .needsHandle: request.complete(.notNow)
                    case .banned: request.complete(.banned)
                    case .loading, .signedOut, .signInAgain, .updateRequired: request.complete(.offer(line: nil))
                    }
                }
            }
        }
    }

    public func dismiss(completion: (() -> Void)? = nil) {
        guard let presented, presented.presentingViewController != nil else {
            completion?()
            return
        }
        coordinator?.flow.closing()
        coordinator?.home.closing()
        coordinator = nil
        // The sheets over the Passport (a found card, the scanner) go with it.
        (presented.presentingViewController ?? presented).dismiss(animated: true, completion: completion)
    }

    // MARK: Debug

    #if DEBUG
    /// `-PlainPassport <scenario>` (Debug builds): the Passport on a scripted account, with no
    /// server and no system sheets, for captures and UI work.
    ///
    /// `offer`, `offer-closed`, `email`, `email-typo`, `email-code`, `email-wrong`, `handle`,
    /// `handle-taken`, `print`, `home`, `code`,
    /// `scanned`, `add`, `mycode`, `profile`, `requests`, `scanner`, `found:<handle>`,
    /// `link:<handle>`, `search:<handle>`, `camera-off`, `live` (the engine's own service,
    /// installed by the shell).
    public static let debugArgument = "-PlainPassport"

    public static var debugScenario: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: debugArgument), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    public func startDebug(presenter: @escaping () -> UIViewController?) {
        guard let scenario = Self.debugScenario else { return }
        if scenario == "live" {
            present()
            return
        }
        let parts = scenario.split(separator: ":", maxSplits: 1).map(String.init)
        let name = parts[0]
        let argument = parts.count > 1 ? parts[1] : "ben"
        let signedOut = ["offer", "offer-closed", "email", "email-typo", "email-code", "email-wrong", "handle", "handle-taken", "print"].contains(name)
        let service = signedOut ? PassportFixtureService() : PassportFixtureService.signedIn()
        install(service: service, authorizer: PassportFixtureAuthorizer(), presenter: presenter)
        guard let coordinator = present() else { return }
        let flow = coordinator.flow
        Task {
            switch name {
            case "email", "email-typo", "email-code", "email-wrong":
                flow.startEmail()
                guard name != "email" else { return }
                flow.setEmailText(name == "email-typo" ? "ana@gmial.com" : "ana@example.com")
                guard name != "email-typo" else { return }
                await flow.sendCode()
                if name == "email-wrong" { flow.setCodeText("123450") }
            case "offer-closed":
                // The server's cap: the offer's failure line.
                service.script.signUpsClosed = true
                await flow.continueWithApple()
            case "handle", "handle-taken", "print":
                await flow.continueWithApple()
                flow.setHandleText(name == "handle-taken" ? "ana" : "abe")
                guard name == "print" else { return }
                try? await Task.sleep(for: .seconds(1))
                await flow.setHandle()
            case "scanned", "mycode":
                coordinator.showsMyCode = true
                guard name == "scanned" else { return }
                try? await Task.sleep(for: .seconds(1.5))
                service.simulateScan(by: "leo")
            case "add": coordinator.path = [.addFriend]
            case "profile": coordinator.path = [.profile]
            case "requests": coordinator.path = [.requests]
            case "scanner", "camera-off": coordinator.scanTapped()
            case "found": coordinator.showFound(PassportCode(handle: argument, k: PassportFixtureService.fingerprint), source: .scan)
            case "link": coordinator.receive(.add(PassportCode(handle: argument, k: PassportFixtureService.fingerprint)))
            case "search": coordinator.search(argument)
            default: break
            }
        }
    }
    #endif
}
#endif
