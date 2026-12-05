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

/// The Passport's one way in for the shell: install it once with the engine, then present it
/// from the Messages chip, the avatar, or a link. One Passport at a time; a link that arrives
/// while it is up goes to the one on screen.
@MainActor
public final class PassportHost {
    public static let shared = PassportHost()

    /// A conversation to open (Add, Message, Accept, the invited friend's first composer). The
    /// Passport has closed by the time this runs.
    public var onOpenConversation: ((String) -> Void)?
    /// A new account finished its print: the inviter's handle, when one is known. When set, the
    /// Passport closes first (the host lands in Messages); otherwise it stays on the card.
    public var onSignedUp: ((String?) -> Void)?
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
    @discardableResult
    public func present(link: PassportLink? = nil) -> PassportCoordinator? {
        if let coordinator, presented?.presentingViewController != nil {
            if let link { coordinator.receive(link) }
            return coordinator
        }
        guard let service, let authorizer, var top = presenter?() else { return nil }
        let interval = Signposts.signposter.beginInterval(Signposts.passportOpen)
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        (authorizer as? PassportAuthorizer)?.anchor = top.view.window
        // Music only for a sign-up, and never in an isolated test run.
        let music: (any PassportMusic)? = service.account == .signedOut && !TestIsolation.isActive ? PassportSoundtrack() : nil
        let coordinator = PassportCoordinator(service: service, authorizer: authorizer, music: music, entries: entries())
        self.coordinator = coordinator
        coordinator.onOpenConversation = { [weak self] id in
            self?.dismiss { self?.onOpenConversation?(id) }
        }
        coordinator.onSignedUp = { [weak self] inviter in
            guard let self, let onSignedUp = self.onSignedUp else { return }
            self.dismiss { onSignedUp(inviter) }
        }
        coordinator.onSignedIn = { [weak self] in
            self?.dismiss { self?.onSignedIn?() }
        }
        let host = UIHostingController(rootView: PassportView(coordinator: coordinator) { [weak self] in self?.dismiss() })
        host.modalPresentationStyle = .formSheet
        host.view.accessibilityIdentifier = "passportSheet"
        presented = host
        if let link { coordinator.receive(link) }
        top.present(host, animated: true) {
            Signposts.signposter.endInterval(Signposts.passportOpen, interval)
        }
        return coordinator
    }

    public func dismiss(completion: (() -> Void)? = nil) {
        guard let presented, presented.presentingViewController != nil else {
            completion?()
            return
        }
        coordinator?.flow.closing()
        coordinator = nil
        // The sheets over the Passport (a found card, the scanner) go with it.
        (presented.presentingViewController ?? presented).dismiss(animated: true, completion: completion)
    }

    // MARK: Debug

    #if DEBUG
    /// `-PlainPassport <scenario>` (Debug builds): the Passport on a scripted account, with no
    /// server and no system sheets, for captures and UI work.
    ///
    /// `offer`, `offer-invited`, `invite`, `handle`, `handle-taken`, `print`, `home`, `code`,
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
        let signedOut = ["offer", "offer-invited", "invite", "handle", "handle-taken", "print"].contains(name)
        let service = signedOut ? PassportFixtureService() : PassportFixtureService.signedIn()
        install(service: service, authorizer: PassportFixtureAuthorizer(), presenter: presenter)
        guard let coordinator = present() else { return }
        let flow = coordinator.flow
        Task {
            switch name {
            case "offer-invited":
                flow.receiveInvite("PASSPART2026")
            case "invite":
                await flow.continueWithApple()
                flow.setInviteText("PASS-PA")
            case "handle", "handle-taken", "print":
                service.script.inviteCode = nil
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
