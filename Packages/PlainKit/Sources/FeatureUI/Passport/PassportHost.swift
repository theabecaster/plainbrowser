#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import Nearby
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
/// The sheet ends at the keyboard's top (`KeyboardFittingSheet`): the sign-in's scroll view sees
/// the room it really has over the keyboard.
private final class PassportSheetController<Content: View>: KeyboardFittingSheet<Content> {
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
    /// The intro's run, read at each cue: an update intro starts its music after its first step.
    private let run: () -> IntroMusicRun?

    init(_ run: @escaping () -> IntroMusicRun?) { self.run = run }

    func offer() {}
    func handle() { run()?.move(to: .passportHandle) }
    func print() { run()?.move(to: .passportPrint) }
    func stamp() { run()?.accent(.stamp) }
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
    /// Synchronous capture hook run at the person's action, BEFORE any async work (such as
    /// accepting a request or creating a conversation) and BEFORE Passport dismissal, returning
    /// the delivery closure invoked after dismissal with the conversation ID (captures originating
    /// browser and its side-pane ticket; F5, B3). Takes precedence over `onOpenConversation` when set.
    public var prepareOpenConversation: (() -> (@MainActor (_ conversationID: String) -> Void))?
    /// A new account finished its print. When set, the Passport closes first (the host lands
    /// in Messages); otherwise it stays on the card.
    public var onSignedUp: (() -> Void)?
    /// Synchronous capture hook run when sign-up starts (BEFORE async handle save, print hold,
    /// notification permission, and Passport dismissal). Takes precedence over `onSignedUp` when
    /// set; return nil to leave the Passport on the card.
    public var prepareSignedUp: (() -> (@MainActor () -> Void)?)?
    /// An existing account signed in: the Passport has closed, and the host shows its
    /// conversations.
    public var onSignedIn: (() -> Void)?
    /// Synchronous capture hook run when sign-in starts (BEFORE async authentication, readiness
    /// wait, notification permission, and Passport dismissal). Takes precedence over `onSignedIn`
    /// when set.
    public var prepareSignedIn: (() -> (@MainActor () -> Void)?)?
    /// Messages' privacy rows (blocked people, who can add me, read receipts), read each time
    /// the Passport opens.
    public var entries: () -> [PassportEntry] = { [] }

    private var service: (any PassportService)?
    /// Makes People Nearby's drop-down for a presented Passport; nil leaves the row out.
    private var nearby: ((any PassportService) -> PassportNearby?)?
    /// Report and Block for requests, and the ban notice's way back in (the engine's own only).
    private var safety: MessagesSafety?
    private var authorizer: (any PassportAuthorizing)?
    private var presenter: (() -> UIViewController?)?
    private weak var presented: UIViewController?
    private var coordinator: PassportCoordinator?
    /// A code that was out when the Passport closed: the next one opens on it.
    private var emailDraft: PassportFlow.EmailDraft?

    public var isInstalled: Bool { service != nil }
    /// The account the Passport shows, for Settings' first row: the same one, so the row and the
    /// Passport never disagree. Nil until installed.
    public var installedService: (any PassportService)? { service }

    /// - Parameter presenter: the view controller the Passport's sheet goes over (the window's
    ///   root); asked each time, so it follows the active window.
    public func install(messages: MessagesService, presenter: @escaping () -> UIViewController?) {
        install(service: MessagesPassportService(messages), authorizer: PassportAuthorizer(), presenter: presenter)
        // People Nearby over Wi-Fi (Bonjour) and Messages' session (docs/research/nearby.md),
        // only when Info.plist lets the app advertise and browse its service. Never Bluetooth:
        // WebKit turns off a browser's page scripts when its Info.plist has a Bluetooth usage
        // string (In-App Browser Privacy, docs/decisions.md).
        nearby = BonjourNearbyTransport.isAvailable() ? { service in
            PassportNearby(session: NearbySession(
                transport: BonjourNearbyTransport(), directory: NearbyServerDirectory(api: messages), me: PassportNearby.me(service)
            ), service: service)
        } : nil
        let safety = MessagesSafety(engine: messages)
        // A ban met while reporting or blocking: the Passport shows the notice (the account's
        // state is already `.banned`).
        safety.onBanned = { [weak self] _ in _ = self?.present() }
        self.safety = safety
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
    /// - Parameter route: a screen to open on the signed-in Passport (Add a Friend, Requests).
    @discardableResult
    public func present(
        link: PassportLink? = nil, route: PassportRoute? = nil, onClosed: (@MainActor () -> Void)? = nil
    ) -> PassportCoordinator? {
        if let coordinator, presented?.presentingViewController != nil {
            if let link { coordinator.receive(link) }
            if let route { coordinator.open(route) }
            return coordinator
        }
        guard let service, let authorizer, var top = presenter?() else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        (authorizer as? PassportAuthorizer)?.anchor = top.view.window
        // No music: it plays only in the intros, and in a sign-up an intro leads to (owner,
        // 2026-12-05, "keep to intros, not any other screen"). The intros run this flow in place on
        // their own Messages step and never open this sheet, so every sheet here is reached from
        // the browser (the page sheet, Messages, a link).
        let coordinator = PassportCoordinator(service: service, authorizer: authorizer, music: nil, entries: entries())
        coordinator.nearby = nearby?(service)
        if let emailDraft { coordinator.flow.restore(emailDraft) }
        emailDraft = nil
        if let link { coordinator.receive(link) }
        if let route { coordinator.open(route) }
        // A field left focused under it (the address field, up at a cold launch into search)
        // would keep its keyboard over the sheet on a wide screen: it lets go first (design
        // review, 2026-12-07: the keyboard covered Name and Photo on the Duo's inner screen).
        top.view.window?.endEditing(true)
        show(coordinator, over: top, onClosed: onClosed)
        return coordinator
    }

    /// A commenter's person card (Site Comments, docs/decisions.md "Site Comments: a tap on a
    /// person"): the account id and username the comment carries, nothing else. Nil until the
    /// Passport is installed. Site Comments shows it over its own sheet.
    public func commenterCard(accountID: String, handle: String) -> PassportFoundModel? {
        guard let service else { return nil }
        return PassportFoundModel(commenter: Friend(id: accountID, handle: handle), service: service)
    }

    /// The Passport with its scanner up: a key change row's Check Code. A scanned code that
    /// matches the new key offers Accept on its found card, which accepts it as verified.
    public func presentScanner() {
        guard let coordinator = present() else { return }
        coordinator.scanTapped()
    }

    private func show(_ coordinator: PassportCoordinator, over top: UIViewController, onClosed: (@MainActor () -> Void)?) {
        let interval = Signposts.signposter.beginInterval(Signposts.passportOpen)
        self.coordinator = coordinator
        coordinator.prepareOpenConversation = { [weak self] in
            if let prepare = self?.prepareOpenConversation { return prepare() }
            return { [weak self] id in self?.onOpenConversation?(id) }
        }
        coordinator.onDeliverPreparedConversation = { [weak self] id, deliver in
            self?.dismiss { deliver(id) }
        }
        coordinator.onOpenConversation = { [weak self] id in
            guard let self else { return }
            let deliver = self.prepareOpenConversation?() ?? { [weak self] id in self?.onOpenConversation?(id) }
            self.dismiss { deliver(id) }
        }
        if onClosed == nil {
            coordinator.prepareSignedUp = { [weak self] in
                guard let self else { return nil }
                if let prepare = self.prepareSignedUp { return prepare() }
                guard self.onSignedUp != nil else { return nil }
                return { [weak self] in self?.onSignedUp?() }
            }
            coordinator.onDeliverPreparedSignedUp = { [weak self] deliver in
                self?.dismiss { deliver() }
            }
            coordinator.prepareSignedIn = { [weak self] in
                guard let self else { return nil }
                if let prepare = self.prepareSignedIn { return prepare() }
                guard self.onSignedIn != nil else { return nil }
                return { [weak self] in self?.onSignedIn?() }
            }
            coordinator.onDeliverPreparedSignedIn = { [weak self] deliver in
                self?.dismiss { deliver() }
            }
        }
        coordinator.onSignedUp = { [weak self] in
            guard let self else { return }
            if onClosed != nil { return self.dismiss() }
            guard let deliver = self.prepareSignedUp?() ?? self.onSignedUp else { return }
            self.dismiss { deliver() }
        }
        coordinator.onSignedIn = { [weak self] in
            guard let self else { return }
            if onClosed != nil { return self.dismiss() }
            let deliver = self.prepareSignedIn?() ?? self.onSignedIn
            self.dismiss { deliver?() }
        }
        if let safety {
            coordinator.onReportRequest = { [weak self] request in
                guard let top = self?.topOfPassport() else { return }
                top.present(safety.reportSheet(for: .person(Self.person(of: request))), animated: true)
            }
            coordinator.onBlockRequest = { [weak self] request in
                guard let top = self?.topOfPassport() else { return }
                safety.confirmBlock(Self.person(of: request), from: top)
            }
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
        top.present(host, animated: true) { [weak host] in
            Signposts.signposter.endInterval(Signposts.passportOpen, interval)
            #if DEBUG
            // UI tests tap a field only once the sheet is up: UIKit drops a touch that lands while
            // a presentation is still running (a first tap on Add Friends' field missed that way).
            host?.view.accessibilityValue = "presented"
            #endif
        }
    }

    // MARK: The intro's Messages step

    /// The sign-in for the intro's Messages step, onboarding's and the update intro's
    /// (docs/research/messages-signin-flow.md, "One page that reveals itself"): the same flow and
    /// form as the Passport's sheet, shown in place on the step. Apple's sheet comes up over the
    /// intro; the intro's own music plays Passport's cues. A code that was out when a Passport
    /// closed this launch is waiting here too.
    ///
    /// Works before `install`: onboarding runs before any browser window exists.
    func introFlow(messages: MessagesService, presenter: UIViewController, music: @escaping () -> IntroMusicRun?) -> PassportFlow {
        #if DEBUG
        if let scenario = Self.introDebugScenario { return debugIntroFlow(scenario, music: music) }
        #endif
        let service: any PassportService = self.service ?? MessagesPassportService(messages)
        let authorizer = PassportAuthorizer(anchor: presenter.view.window)
        let flow = PassportFlow(service: service, authorizer: authorizer, music: IntroPassportMusic(music))
        if let emailDraft { flow.restore(emailDraft) }
        emailDraft = nil
        return flow
    }

    /// The intro's step was left: a code that is out waits for the next Passport this launch.
    func introLeft(_ flow: PassportFlow) {
        emailDraft = flow.emailDraft ?? emailDraft
        flow.closing()
    }

    /// What is on top of the Passport's sheet now: where a request's report or block shows.
    private func topOfPassport() -> UIViewController? {
        guard var top = presented, top.presentingViewController != nil else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    /// The person a request is from, with the conversation the report reads.
    private static func person(of request: FriendRequest) -> Friend {
        Friend(id: request.from.id, handle: request.from.handle, name: request.from.name, conversationID: request.id)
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
    /// `offer`, `offer-closed`, `email`, `email-typo`, `email-code`, `email-wrong`, `email-late`,
    /// `email-retry`, `handle`,
    /// `handle-taken`, `print`, `home`, `code`,
    /// `scanned`, `add`, `mycode`, `profile`, `requests`, `requests-busy`, `requests-failed`,
    /// `banned`, `scanner`, `found:<handle>`, the account's motion for recordings (`motion-in`,
    /// `motion-return`, `motion-out`, `motion-ended`),
    /// `link:<handle>`, `search:<handle>`, `camera-off`, `live` (the engine's own service,
    /// installed by the shell), and People Nearby's states on a scripted radio: `nearby-ask`,
    /// `nearby-looking`, `nearby-found`, `nearby-denied`, `nearby-off`, `nearby-offline`, and
    /// Delete Account's fresh sign-in: `delete-email` (code 123456), `delete-review` (an App
    /// Review account: no email, its fixed code 731942), `delete-apple`, `delete-slow` (every call
    /// takes 5 s), `delete-offline` (the code can't be sent). `setup-list`: a phone without the
    /// account key, installed but not shown, for the Messages list's Start Fresh to open.
    public static let debugArgument = "-PlainPassport"
    public static let listDebugScenario = "setup-list"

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
        let signedOut = ["offer", "offer-closed", "email", "email-typo", "email-code", "email-wrong", "email-late", "email-retry",
                         "handle", "handle-taken", "print",
                         "again-replaced", "again-email", "deleted", "switch", "motion-in", "motion-return"].contains(name)
        let service = name == "banned" ? PassportFixtureService.banned()
            : signedOut ? PassportFixtureService() : name == "comments" ? Self.debugCommenters() : PassportFixtureService.signedIn()
        // `-PlainFixturePhotos`: friends' made-up photos, and the user's own.
        FixturePhotos.installIfRequested()
        // Setting up a phone without the account key, and why a session ended (review B3, M10,
        // M14): the engine's states, shown as they land.
        if let account = service.account.account, name.hasPrefix("setup-") {
            service.show(.settingUp(account), setup: Self.debugSetup(name))
        }
        Self.debugJoin(name, service: service)
        switch name {
        case "update": service.show(.updateRequired)
        case "again-replaced": service.show(.signInAgain, end: .replaced, method: .apple)
        case "again-email", "switch": service.show(.signInAgain, method: .email)
        case "deleted": service.show(.signedOut, end: .accountDeleted)
        default: break
        }
        // Delete Account's fresh sign-in, by the account's kind.
        if name.hasPrefix("delete-") {
            if name != "delete-apple" { service.show(service.account, method: .email) }
            switch name {
            case "delete-review": service.script.emailCode = "731942"
            case "delete-slow": service.script.delay = .seconds(5)
            case "delete-offline": service.script.failOn["emailReauthStart"] = .offline
            default: break
            }
        }
        // As a Release build shows it: no test sign-in.
        service.allowsDevelopmentSignIn = false
        install(service: service, authorizer: PassportFixtureAuthorizer(), presenter: presenter)
        // Add Friends' scenes show People Nearby as a first-time person meets it (Turn On), the
        // live scene with people around.
        if name.hasPrefix("nearby-") || name.hasPrefix("add") || name.hasPrefix("find") {
            nearby = Self.debugNearby(name == "add-live" ? "nearby-found" : name.hasPrefix("nearby-") ? name : "nearby-ask")
            TestIsolation.defaults.removeObject(forKey: AddFriendsModel.nearbyOffKey)
        }
        // Site Comments' scripted thread (`-PlainTestComments`) over this Passport: installed, not
        // shown; a tap on a commenter opens their card.
        if name == "comments" { return }
        // The Messages list opens it (its Start Fresh).
        if name == Self.listDebugScenario { return }
        guard let coordinator = present() else { return }
        // The request menu's items, as the engine's Passport has them (they open nothing here).
        coordinator.onReportRequest = { _ in }
        coordinator.onBlockRequest = { _ in }
        let flow = coordinator.flow
        Task {
            if await Self.scriptSignIn(name, flow: flow, service: service) { return }
            switch name {
            case "scanned", "mycode":
                coordinator.showsMyCode = true
                guard name == "scanned" else { return }
                try? await Task.sleep(for: .seconds(1.5))
                service.simulateScan(by: "leo")
            case "add": coordinator.open(.addFriends)
            case "add-pushed": coordinator.path = [.addFriends]
            case "add-live":
                // Requests, someone asked earlier, and three people nearby.
                Self.debugAsked(service)
                coordinator.open(.addFriends)
            case "add-many":
                for index in 0..<4 {
                    let friend = Friend(id: String(format: "00000000-0000-7000-8000-%012d", 300 + index), handle: "guest\(index)", name: "Guest \(index + 1)")
                    service.requests.append(FriendRequest(id: "request-guest\(index)", direction: .incoming, from: friend, preview: nil,
                                                          receivedAt: PassportFixtureService.created.addingTimeInterval(Double(index) * 60)))
                }
                coordinator.open(.addFriends)
            case "add-accepted":
                coordinator.open(.addFriends)
                try? await Task.sleep(for: .seconds(1))
                if let request = coordinator.addFriends.requests.first(where: { !$0.isGroup }) { await coordinator.addFriends.accept(request) }
            case "add-requested":
                coordinator.open(.find(argument))
                try? await Task.sleep(for: .seconds(1.2))
                if case .found(_, let check) = coordinator.addFriends.search { await coordinator.addFriends.add(check) }
            case "add-empty":
                service.requests = []
                coordinator.open(.addFriends)
            case "add-setup":
                if let account = service.account.account { service.show(.settingUp(account), setup: .waitingForKey) }
                coordinator.open(.addFriends)
            case "find": coordinator.open(.find(argument))
            case "find-typing":
                coordinator.open(.addFriends)
                coordinator.addFriends.setQuery(argument)
            case "find-invalid":
                coordinator.open(.addFriends)
                coordinator.addFriends.setQuery(argument)
                coordinator.addFriends.submit()
            case "find-offline":
                service.script.nextFailure = .offline
                coordinator.open(.find(argument))
            case "profile": coordinator.path = [.profile]
            case "profile-crop":
                // The crop circle on a made-up wide photo (the simulator's picker is out of process).
                ProfileEditView.debugCrop = FixturePhotos.landscape()
                coordinator.path = [.profile]
            case "requests": coordinator.open(.addFriends)
            case "requests-busy", "requests-failed":
                coordinator.open(.addFriends)
                guard let request = coordinator.home.incomingRequests.first else { return }
                if name == "requests-busy" { service.script.delay = .seconds(60) } else { service.script.nextFailure = .server(code: "capture") }
                try? await Task.sleep(for: .seconds(1))
                await coordinator.home.accept(request)
            case "scanner", "camera-off": coordinator.scanTapped()
            case "join-code", "join-lands", "join-code-update", "join-code-failed", "join-code-offline": coordinator.showsJoinCode = true
            case "join-allow": coordinator.joinAllow = JoinAllowSheet(phase: .ask(JoinRequest(joinID: "fixture", isPad: false, text: DeviceJoinSample.text)))
            case "join-refused": coordinator.joinAllow = JoinAllowSheet(phase: .refused(.expired))
            case "join-other": coordinator.joinAllow = JoinAllowSheet(phase: .refused(.otherAccount))
            case "join-unfinished": coordinator.joinAllow = JoinAllowSheet(phase: .notFinished(isPad: false))
            case "join-unconfirmed": coordinator.joinAllow = JoinAllowSheet(phase: .unconfirmed(isPad: false))
            case "join-stopped": coordinator.joinAllow = JoinAllowSheet(phase: .stopped(isPad: false))
            case "join-failed": coordinator.joinAllow = JoinAllowSheet(phase: .refused(.failed, retry: .check(DeviceJoinSample.text)))
            case "join-full": coordinator.joinAllow = JoinAllowSheet(phase: .refused(.tooManyDevices))
            case _ where name.hasPrefix("nearby-"):
                coordinator.open(.addFriends)
            case "found": coordinator.showFound(PassportCode(handle: argument, k: PassportFixtureService.fingerprint), source: .scan)
            case "link": coordinator.receive(.add(PassportCode(handle: argument, k: PassportFixtureService.fingerprint)))
            case "found-added":
                coordinator.showFound(PassportCode(handle: argument, k: PassportFixtureService.fingerprint), source: .scan)
                try? await Task.sleep(for: .seconds(1))
                _ = await coordinator.found?.act(n: nil)
            case "search": coordinator.open(.find(argument))
            default: break
            }
        }
    }

    /// The reader of Site Comments' scripted thread (Robin) and its commenters, one of each
    /// state (`SiteCommentsFixtures.authors`).
    private static func debugCommenters() -> PassportFixtureService {
        let service = PassportFixtureService.signedIn(handle: "robin", name: "Robin")
        let authors = SiteCommentsFixtures.authors
        func id(_ handle: String) -> String { authors[handle] ?? "" }
        service.friends = [Friend(id: id("ana"), handle: "ana", name: "Ana", conversationID: "conversation-ana")]
        service.requests = [
            FriendRequest(id: "conversation-leo", direction: .incoming, from: Friend(id: id("leo"), handle: "leo"), preview: "Hi, it's Leo.",
                          receivedAt: PassportFixtureService.created),
            FriendRequest(id: "conversation-mira", direction: .outgoing, from: Friend(id: id("mira"), handle: "mira"), preview: nil,
                          receivedAt: PassportFixtureService.created),
        ]
        service.blockedAccountIDs = [id("nadia")]
        for handle in ["jules", "omar", "ines", "kai", "noor", "leo", "mira"] {
            service.script.people[handle] = PassportCheck(friend: Friend(id: id(handle), handle: handle), verified: false, state: .new)
        }
        service.script.people["ana"] = PassportCheck(friend: service.friends[0], verified: false, state: .contact)
        service.script.people["nadia"] = PassportCheck(friend: Friend(id: id("nadia"), handle: "nadia", isBlocked: true), verified: false, state: .blocked)
        // Sam's account is gone: Add finds nobody.
        service.script.people["sam_k"] = nil
        return service
    }

    /// Someone the account asked earlier, for the Requested section.
    private static func debugAsked(_ service: PassportFixtureService) {
        let noor = Friend(id: "00000000-0000-7000-8000-000000000020", handle: "noor", name: "Noor Haddad")
        service.requests.append(FriendRequest(id: "conversation-noor", direction: .outgoing, from: noor, preview: nil,
                                              receivedAt: Date().addingTimeInterval(-2 * 86400)))
    }

    /// People Nearby on a scripted radio and server: captures need people around.
    /// `nearby-found` (three people), `nearby-quiet` (nobody, after the quiet wait), `nearby-network`
    /// (Local Network off, one person matched by Wi-Fi only), `nearby-sent` (Add tapped on Leo),
    /// `nearby-incoming` (Leo added you), `nearby-matched` (you accepted Leo).
    private static func debugNearby(_ name: String) -> (any PassportService) -> PassportNearby? {
        { service in
            let radio = ScriptedNearbyTransport(
                authorization: name == "nearby-ask" ? .notDetermined : name == "nearby-denied" ? .denied : .allowed,
                radioOnStart: name == "nearby-off" ? .off : name == "nearby-network" ? .unauthorized : .ready
            )
            radio.runsByItself = true
            radio.localNetwork = name == "nearby-network" ? "capture-lan" : nil
            let server = ScriptedNearbyDirectory()
            if name == "nearby-offline" { Task { await server.setPublishFailure(.offline) } }
            let session = NearbySession(transport: radio, directory: server, me: PassportNearby.me(service))
            let nearby = PassportNearby(session: session, service: service)
            let fixture = service as? PassportFixtureService
            let leoID = "00000000-0000-7000-8000-000000000044"
            Task { @MainActor in
                switch name {
                case "nearby-found", "nearby-sent", "nearby-incoming", "nearby-matched":
                    var around: [String] = []
                    around.append(await server.add(name: "Leo Martínez", handle: "leo.m", accountID: leoID))
                    around.append(await server.add(name: "", handle: "mara.k"))
                    around.append(await server.add(name: "Sam Okafor", handle: "sam.o"))
                    radio.around = around
                    let leo = Friend(id: leoID, handle: "leo.m", name: "Leo Martínez")
                    fixture?.script.people["leo.m"] = PassportCheck(friend: leo, verified: false, state: .new)
                    guard name != "nearby-found" else { return }
                    try? await Task.sleep(for: .seconds(2))
                    guard let person = session.people.first(where: { $0.handle == "leo.m" }), let coordinator = PassportHost.shared.coordinator else { return }
                    if name == "nearby-sent" {
                        await nearby.add(person, coordinator: coordinator)
                    } else {
                        fixture?.simulateNearbyAdd(by: leo)
                        try? await Task.sleep(for: .seconds(0.5))
                        if name == "nearby-matched" { await nearby.add(person, coordinator: coordinator) }
                    }
                case "nearby-network":
                    let ana = await server.add(name: "Ana Ruiz", handle: "ana.r")
                    _ = ana
                    if let id = await server.people.last?.accountID { await server.setSameNetwork(id, true) }
                default: break
                }
            }
            return nearby
        }
    }

    /// The sign-in scenes, the Passport's and the intro's: true when `name` is one.
    private static func scriptSignIn(_ name: String, flow: PassportFlow, service: PassportFixtureService) async -> Bool {
        switch name {
        case "email", "email-typo", "email-code", "email-wrong":
            flow.startEmail()
            guard name != "email" else { return true }
            flow.setEmailText(name == "email-typo" ? "ana@gmial.com" : "ana@example.com")
            guard name != "email-typo" else { return true }
            await flow.sendCode()
            if name == "email-wrong" { flow.setCodeText("123450") }
        case "email-late":
            // A code sent 40 seconds ago: Resend Code is on and the spam line shows (the code's
            // tallest state).
            flow.restore(PassportFlow.EmailDraft(email: "ana@example.com", sentAt: Date().addingTimeInterval(-40)))
        case "email-retry":
            // The code was not checked (offline): the failure line and Try Again under it.
            flow.startEmail()
            flow.setEmailText("ana@example.com")
            await flow.sendCode()
            service.script.nextFailure = .offline
            flow.setCodeText("123456")
        case "offer-closed":
            // The server's cap: the offer's failure line.
            service.script.signUpsClosed = true
            await flow.continueWithApple()
        case "handle", "handle-taken", "print":
            await flow.continueWithApple()
            flow.setHandleText(name == "handle-taken" ? "ana" : "abe")
            guard name == "print" else { return true }
            try? await Task.sleep(for: .seconds(1))
            await flow.setHandle()
        case "name":
            // A returning account whose profile did not come back: its name, asked once.
            service.script.existingHandle = "abe"
            service.script.restoredProfile = MessagesProfile(needsName: true)
            await flow.continueWithApple()
        case "offer", "again-replaced", "again-email", "deleted":
            return true
        case "motion-in":
            // The sign-in's motion, for recordings: the signed-out page, then a new account's
            // card arriving where the conversation stood, its username written, the print.
            try? await Task.sleep(for: .seconds(2.5))
            await flow.continueWithApple()
            try? await Task.sleep(for: .seconds(1.5))
            for count in 1...3 {
                flow.setHandleText(String("abe".prefix(count)))
                try? await Task.sleep(for: .seconds(0.25))
            }
            try? await Task.sleep(for: .seconds(1.5))
            await flow.setHandle()
        case "motion-return":
            // A returning account's sign-in from the signed-out page, for recordings.
            service.script.existingHandle = "abe"
            try? await Task.sleep(for: .seconds(2.5))
            await flow.continueWithApple()
        case "motion-out", "motion-ended":
            // Signed in, then out (Sign Out, or the session the server ended), for recordings:
            // the card goes and the signed-out page arrives.
            try? await Task.sleep(for: .seconds(2.5))
            if name == "motion-out" {
                await service.signOut()
            } else {
                service.show(.signInAgain, end: .removed, method: .apple)
            }
        case "switch":
            // "Sign in again" with a code that belongs to another account.
            flow.setEmailText("ana@example.com")
            await flow.sendCode()
            service.script.nextFailure = .differentAccount
            flow.setCodeText("123456")
        default:
            return false
        }
        return true
    }

    /// `-PlainIntroPassport <scene>` (Debug builds): the intro's Messages step on a scripted
    /// account, with no server and no system sheets: `offer`, `offer-closed`, `email`,
    /// `email-typo`, `email-code`, `email-wrong`, `email-late`, `email-retry`, `handle`,
    /// `handle-taken`, `print`, `name`.
    static let introDebugArgument = "-PlainIntroPassport"

    static var introDebugScenario: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: introDebugArgument), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// `setup-publishing`, `setup-waiting`, `setup-many`, else the choice (`setup-missing`).
    private static func debugSetup(_ name: String) -> MessagesSetupStep {
        switch name {
        case "setup-publishing": .publishing
        case "setup-waiting": .waitingForKey
        case "setup-many", "setup-many-offline": .tooManyDevices
        default: .keyMissing
        }
    }

    /// Use Another Device's scenes (key-recovery-design §4): `setup-join` (a scan can work),
    /// `setup-join-update` (the other device must update), `setup-offline`, `setup-unreachable`,
    /// `setup-many-offline`, the new device's code (`join-code`, `join-code-update`,
    /// `join-code-failed`, `join-code-offline`, `join-lands`: the scan lands, and then the key is set
    /// up, each when the test says so (`JoinLandingTrigger`)), the old
    /// device's row (`join-row`) and its question (`join-allow`, `join-refused`, `join-other`,
    /// `join-unfinished`, `join-stopped`, `join-unconfirmed`, `join-failed`, `join-full`).
    static func debugJoin(_ name: String, service: PassportFixtureService) {
        switch name {
        case "setup-join", "join-code", "join-code-failed", "join-code-offline", "join-lands": service.joinAvailability = .ready
        case "setup-join-update", "join-code-update": service.joinAvailability = .update
        case "setup-offline", "setup-many-offline": service.setupProblem = .offline
        case "setup-unreachable": service.setupProblem = .unreachable
        case "join-row": service.pendingJoins = [PendingJoin(id: "fixture", isPad: false, expiresAt: Date().addingTimeInterval(600))]
        default: break
        }
        if name.hasPrefix("join-code") || name == "join-lands", let account = service.account.account {
            service.show(.settingUp(account), setup: .keyMissing)
        }
        if name == "join-lands" { JoinLandingTrigger.install(service) }
        if name == "join-code-failed" { service.joinCodeScript = .code(text: DeviceJoinSample.text, generation: 2, didFail: true) }
        if name == "join-code-offline" { service.joinCodeScript = .offline }
    }

    private func debugIntroFlow(_ scenario: String, music: @escaping () -> IntroMusicRun?) -> PassportFlow {
        // A returning account on a new phone (review N4): signed in, still setting up.
        let service = scenario.hasPrefix("setup-") ? PassportFixtureService.signedIn() : PassportFixtureService()
        if let account = service.account.account, scenario.hasPrefix("setup-") {
            service.show(.settingUp(account), setup: Self.debugSetup(scenario))
        }
        Self.debugJoin(scenario, service: service)
        if scenario == "update" { service.show(.updateRequired) }
        // As a Release build shows it: no test sign-in.
        service.allowsDevelopmentSignIn = false
        let flow = PassportFlow(service: service, authorizer: PassportFixtureAuthorizer(), music: IntroPassportMusic(music))
        Task {
            // After the step's entrance, as a person's first tap would be.
            try? await Task.sleep(for: .seconds(1))
            _ = await Self.scriptSignIn(scenario, flow: flow, service: service)
        }
        return flow
    }
    #endif
}
#if DEBUG
/// UI tests and captures only (`join-lands`): the other phone's answer, then the key set up, land
/// when the test posts a Darwin notification for each, never on a timer, so a loaded simulator
/// can never pass a state before the test has seen it.
@MainActor
final class JoinLandingTrigger {
    static let lands = "dev.plain.join.lands"
    static let ready = "dev.plain.join.ready"
    private static var installed: JoinLandingTrigger?
    private let service: PassportFixtureService

    private init(_ service: PassportFixtureService) { self.service = service }

    static func install(_ service: PassportFixtureService) {
        let trigger = JoinLandingTrigger(service)
        installed = trigger
        let observer = Unmanaged.passUnretained(trigger).toOpaque()
        for name in [lands, ready] {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), observer, { _, observer, name, _, _ in
                    guard let observer, let name else { return }
                    nonisolated(unsafe) let pointer = observer
                    let landing = name.rawValue as String == JoinLandingTrigger.lands
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let trigger = Unmanaged<JoinLandingTrigger>.fromOpaque(pointer).takeUnretainedValue()
                            if landing { trigger.service.landJoin() } else { trigger.service.finishLandedJoin() }
                        }
                    }
                }, name as CFString, nil, .deliverImmediately
            )
        }
    }
}
#endif
#endif
