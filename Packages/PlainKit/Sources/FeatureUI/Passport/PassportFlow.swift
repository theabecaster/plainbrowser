import BrowserCore
import DesignSystem
import Foundation
import Messages
import Network
import Observation
import os
import PerfSignposts

/// The system sheet Passport needs: Sign in with Apple. A sheet the user closes throws
/// `PassportFailure.cancelled`. The engine keeps its passkey calls, but no screen uses them.
@MainActor
public protocol PassportAuthorizing: AnyObject {
    func apple(nonce: String) async throws -> AppleCredential
}

/// The music of one Passport sign-up: the handle, the print and its stamp.
@MainActor
public protocol PassportMusic: AnyObject {
    func offer()
    func handle()
    func print()
    func stamp()
    /// Done after the print: the ending rings out.
    func resolve()
    /// The sheet closed, or the sign-in was an existing account's: a fade.
    func fade()
}

/// Tells "You're offline." from a server that did not answer. Read off the main thread by the
/// system; this only keeps the last answer.
nonisolated final class PassportReachability: Sendable {
    static let shared = PassportReachability()
    private let monitor = NWPathMonitor()
    private let online = OSAllocatedUnfairLockBox(true)

    private init() {
        monitor.pathUpdateHandler = { [online] path in online.set(path.status != .unsatisfied) }
        monitor.start(queue: DispatchQueue(label: "Plain.Passport.path", qos: .utility))
    }

    var isOnline: Bool { online.get() }
}

/// Words more than one screen of the account says, or a screen compares with.
nonisolated enum PassportWords {
    /// What the account is for: the intro's account page, the sign-in sheet and Settings' first row.
    static let accountLine = String(localized: "Message friends and comment on any site.")
    /// The same on the intro's page where it doesn't fit one line: two even ones.
    static let accountLineInTwo = String(localized: "Message friends and\ncomment on any site.")
}

nonisolated final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ new: Value) { lock.withLock { value = new } }
}

/// Signing in and signing up: the offer, the handle and the print. The screen is a function
/// of `stage`; the engine's account state decides it, except the print, which this flow shows
/// once after a new account's handle is set.
@MainActor
@Observable
public final class PassportFlow {
    public enum Stage: Equatable, Sendable {
        case loading
        /// Signed out: Continue with Apple, Continue with Email.
        case offer
        /// Continue with Email: the address, then the code (`emailStep`).
        case email
        /// A new account: its name and username.
        case handle
        /// A returning account whose profile could not be restored: its name, asked once.
        case name
        case print
        /// Once per device, after a sign-up's print or a sign-in, while iOS has never asked: Plain's
        /// Turn On card.
        case notifications
        case home
        /// The server refuses this build, or the account is banned: one line, no controls.
        case stopped(String)
    }

    public enum Busy: Equatable, Sendable { case apple, development, email, code, handle, name }

    public enum EmailStep: Equatable, Sendable { case address, code }

    public enum HandleStatus: Equatable, Sendable {
        case empty
        /// A local rule fails; nothing was asked.
        case problem(HandleProblem)
        case checking
        case available
        case failed(PassportFailure)

        var line: String? {
            switch self {
            case .problem(let problem): problem.line
            case .failed(let failure): failure.line
            case .empty, .checking, .available: nil
            }
        }

        var isUnavailable: Bool {
            if case .problem(let problem) = self { problem != .tooShort } else { false }
        }
    }

    public private(set) var stage: Stage = .loading
    public private(set) var busy: Busy?
    /// The line under the controls of the current stage.
    public private(set) var failure: PassportFailure?
    public private(set) var emailStep = EmailStep.address
    public private(set) var emailText = ""
    public private(set) var codeText = ""
    /// The address the last code went to.
    public private(set) var sentTo: String?
    /// When Resend Code turns on.
    public private(set) var resendAt: Date?
    /// When the live code was sent: its 10 minutes run from here.
    @ObservationIgnored private var sentAt: Date?
    /// "New code sent.", after a resend, until the code is typed.
    public private(set) var codeResent = false

    public private(set) var nameText = ""
    public private(set) var handleText = ""
    public private(set) var handleStatus = HandleStatus.empty

    public var account: MessagesAccount? { service.account.account }

    /// A new account finished its print. An existing account signing in calls `onSignedIn`.
    @ObservationIgnored public var onSignedUp: (() -> Void)?
    @ObservationIgnored public var onSignedIn: (() -> Void)?
    /// Synchronous capture hooks run when the person's sign-in or sign-up action starts, before
    /// any async wait or dismissal. The returned delivery closure is carried through and
    /// delivered via `onDeliverPreparedSignedIn` / `onDeliverPreparedSignedUp` (or called
    /// directly when unset).
    @ObservationIgnored public var prepareSignedUp: (() -> (@MainActor () -> Void)?)?
    @ObservationIgnored public var prepareSignedIn: (() -> (@MainActor () -> Void)?)?
    @ObservationIgnored public var onDeliverPreparedSignedUp: ((@escaping @MainActor () -> Void) -> Void)?
    @ObservationIgnored public var onDeliverPreparedSignedIn: ((@escaping @MainActor () -> Void) -> Void)?

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let authorizer: any PassportAuthorizing
    @ObservationIgnored let environment: PassportEnvironment
    @ObservationIgnored private let music: (any PassportMusic)?
    var hasMusic: Bool { music != nil }
    @ObservationIgnored private let isOnline: @Sendable () -> Bool
    /// The account whose print is showing; nil when none is.
    @ObservationIgnored private var printingAccount: String?
    /// The Turn On card's account, what its answer leads to, and any pre-captured delivery;
    /// nil when the card is not showing.
    @ObservationIgnored private var askingNotifications: (account: String, then: NotificationsNext, delivery: (@MainActor () -> Void)?)?
    /// Pre-captured sign-in / sign-up deliveries held from the person's starting action across
    /// authentication, readiness, name/print steps, and notification permission.
    @ObservationIgnored private var pendingSignInDelivery: (@MainActor () -> Void)?
    @ObservationIgnored private var pendingSignUpDelivery: (@MainActor () -> Void)?
    @ObservationIgnored private let notifications: any PassportNotificationsAsking
    /// Turn On was tapped and iOS's question is up: the card's buttons wait.
    public private(set) var isAskingNotifications = false
    /// The Passport closed: a sign-in still waiting on the network must not raise a system sheet.
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var handleCheck: Task<Void, Never>?
    @ObservationIgnored private var handleCheckInterval: OSSignpostIntervalState?
    /// Return was pressed on the username while it was being checked: Continue runs once it is free.
    @ObservationIgnored private(set) var continuesWhenChecked = false
    @ObservationIgnored private var suggestedHandle: String?
    @ObservationIgnored private var suggestedName: String?
    /// Whose remembered Apple name to forget once the engine has it.
    @ObservationIgnored private var appleUser: String?
    @ObservationIgnored private var handleEdited = false
    @ObservationIgnored private var emailOpen = false
    @ObservationIgnored private var musicStage: Stage?
    /// Where Apple's name waits (`AppleNameMemory`).
    @ObservationIgnored private let defaults: UserDefaults
    /// How long a sign-in waits for the engine's account event (`accountArrived`).
    @ObservationIgnored private let sessionWait: Duration
    @ObservationIgnored private var profileAccount: String?
    /// This flow's sign-in worked and its account has not shown up yet: when it does, as an
    /// existing account, `onSignedIn` is called (once), however late the event.
    @ObservationIgnored private var awaitingSignIn = false
    /// "Sign in again" for an email account opened the email step already.
    @ObservationIgnored private var openedForAgain = false

    public init(
        service: any PassportService, authorizer: any PassportAuthorizing, environment: PassportEnvironment = .current(),
        music: (any PassportMusic)? = nil, isOnline: (@Sendable () -> Bool)? = nil,
        notifications: (any PassportNotificationsAsking)? = nil
    ) {
        self.service = service
        self.authorizer = authorizer
        self.environment = environment
        self.music = music
        self.isOnline = isOnline ?? { PassportReachability.shared.isOnline }
        #if os(iOS)
        self.notifications = notifications ?? PassportNotificationsAsk.shared
        #else
        self.notifications = notifications ?? PassportNotificationsNever()
        #endif
        defaults = TestIsolation.defaults
        sessionWait = .seconds(FixedChoices.passportSessionWait)
        sync()
        follow()
        prepareNotifications()
    }

    /// Tests: the kept name in their own defaults, and a shorter wait for the account event.
    init(
        service: any PassportService, authorizer: any PassportAuthorizing, environment: PassportEnvironment,
        music: (any PassportMusic)? = nil, isOnline: @escaping @Sendable () -> Bool, defaults: UserDefaults,
        sessionWait: Duration = .seconds(FixedChoices.passportSessionWait),
        notifications: any PassportNotificationsAsking = PassportNotificationsNever()
    ) {
        self.service = service
        self.authorizer = authorizer
        self.environment = environment
        self.music = music
        self.isOnline = isOnline
        self.defaults = defaults
        self.sessionWait = sessionWait
        self.notifications = notifications
        sync()
        follow()
        prepareNotifications()
    }

    // MARK: Stage

    private func follow() {
        withObservationTracking {
            _ = service.account
            _ = service.profile.needsName
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.sync()
                self.follow()
            }
        }
    }

    private func sync() {
        // "Sign in again" offers the way the person signed in before first: an email account opens on
        // the email step, once.
        if service.account == .signInAgain {
            if service.signInMethod == .email, !openedForAgain {
                openedForAgain = true
                emailOpen = true
            }
        } else {
            openedForAgain = false
        }
        let next: Stage
        switch service.account {
        // Continue with Email tapped while the session is still read: the field opens at once.
        case .loading: next = emailOpen ? .email : .loading
        case .signedOut, .signInAgain: next = emailOpen ? .email : .offer
        case .needsHandle: next = .handle
        case .settingUp(let account), .ready(let account):
            if printingAccount == account.id {
                next = .print
            } else if askingNotifications?.account == account.id {
                next = .notifications
            } else if service.account.isReady, service.profile.needsName {
                next = .name
            } else if !service.account.isReady, account.handle != nil, awaitingSignIn, busy != nil,
                      stage == .offer || stage == .email || stage == .loading {
                // The form stays, busy, while a returning account's keys are made and its profile restored,
                // so the home never flashes before the name step.
                next = stage
            } else {
                next = .home
            }
        case .updateRequired: next = .stopped(PassportFailure.updateRequired.line ?? "")
        case .banned: next = .stopped(PassportFailure.banned.line ?? "")
        }
        // A print belongs to the account it was made for: a session that ends takes it along.
        if service.account.account == nil {
            printingAccount = nil
            askingNotifications = nil
            if stage == .home || stage == .name {
                // Signed out after an account had arrived: drop any prepared sign-in delivery.
                awaitingSignIn = false
            }
            if busy == nil {
                // While `awaitingSignIn`, an account event arriving past `sessionWait` still uses the
                // original ticket.
                if !awaitingSignIn { pendingSignInDelivery = nil }
                pendingSignUpDelivery = nil
            }
        }
        // Signed in, however late the event: signed out later, the start shows, not an old code.
        if service.account.account != nil, emailOpen { closeEmailState() }
        if busy == .handle, next != .handle { busy = nil }
        guard next != stage else { return signedInIfDone() }
        stage = next
        if next == .handle { seedHandle() }
        if next == .name { seedName() }
        cue(next)
        signedInIfDone()
    }

    /// An existing account that this flow signed in has arrived: straight to its conversations. A
    /// new account goes on to the profile instead.
    private func signedInIfDone() {
        guard awaitingSignIn, busy == nil else { return }
        switch stage {
        case .home where printingAccount == nil:
            // Ready first: until then the profile may still turn out to need the name.
            guard service.account.isReady else { return }
            awaitingSignIn = false
            let delivery = pendingSignInDelivery
            pendingSignInDelivery = nil
            guard !isClosed else { return }
            offerNotifications(then: .signedIn, delivery: delivery) { [weak self] in
                guard let self, !self.isClosed, self.service.account.account != nil else { return }
                self.deliverSignedIn(delivery)
            }
        case .handle, .print, .notifications, .stopped:
            awaitingSignIn = false
            pendingSignInDelivery = nil
        case .home, .name, .loading, .offer, .email:
            // An event past the wait: it finishes when it lands.
            return
        }
    }

    /// Which part of the one sign-in page shows (`PassportSignInForm`): the stage, with the email
    /// step's two parts told apart.
    public enum FormPhase: Equatable, Sendable {
        case start
        case email
        case code
        /// Name and username, for a new account; or the name alone (`Stage.name`).
        case profile
        /// The print, the Passport, or a stopped line: no fields.
        case other

        /// A field is open (the keyboard is up): the page makes room for it.
        public var isEngaged: Bool { self == .email || self == .code || self == .profile }
    }

    public var formPhase: FormPhase {
        switch stage {
        case .loading, .offer: .start
        case .email: emailStep == .address ? .email : .code
        case .handle, .name: .profile
        case .print, .notifications, .home, .stopped: .other
        }
    }

    public enum Art: Equatable, Sendable {
        /// No account: a short conversation, what Messages is.
        case conversation
        /// An account to print on the card.
        case card
    }

    /// The card shows only once the engine holds an account and the stage is one that writes on
    /// it; every state without one shows the conversation. A returning account's sign-in keeps
    /// the form busy at the offer until its keys are made: no card there.
    public var art: Art {
        guard service.account.account != nil else { return .conversation }
        switch stage {
        case .handle, .name, .print, .notifications, .home: return .card
        case .loading, .offer, .email, .stopped: return .conversation
        }
    }

    /// The intro's step ends instead of showing the line.
    public var isBanned: Bool { service.account == .banned }
    /// Where setting up this phone stands, publishing included; nil once ready or signed out.
    public var setup: ChatSetup? {
        guard case .settingUp = service.account else { return nil }
        return ChatSetup(service.setupStep)
    }

    public private(set) var isStartingFresh = false
    public private(set) var startFreshFailed = false
    /// The failure was a sign-in too old for an emailed-code account: the Passport's Start Fresh
    /// asks for the code, so the line sends the person on.
    public private(set) var startFreshNeedsPassport = false
    /// The intro's own code alert for an emailed-code account: the sign-in is proved again in place.
    public var introAsksCode = false
    public var introCodeText = ""
    @ObservationIgnored private var introCodeAnswer: CheckedContinuation<String?, Never>?

    /// The intro's code alert answered: the code, or nil for Cancel.
    public func answerIntroCode(_ code: String?) {
        introAsksCode = false
        let answer = introCodeAnswer
        introCodeAnswer = nil
        answer?.resume(returning: code.map { String($0.filter(\.isASCII).filter(\.isNumber)) })
    }

    /// Start Fresh, confirmed, from the intro's Messages step: a new account key. The sign-in
    /// that led here is its fresh proof; when it is too old, it is proved again here.
    public func startFresh() async {
        guard !isStartingFresh else { return }
        isStartingFresh = true
        startFreshFailed = false
        startFreshNeedsPassport = false
        let interval = Signposts.signposter.beginInterval(Signposts.passportSetUp, "startFresh")
        do {
            do { try await service.replaceAccountKey() } catch MessagesError.reauthRequired {
                // The choice was made for this account: one that changed meanwhile is never started fresh on
                // its behalf.
                let chosen = service.account.account?.id
                switch service.signInMethod {
                case .apple?, .passkey?:
                    let nonce = try await service.appleNonce(.reauth)
                    try await service.reauthenticateWithApple(try await authorizer.apple(nonce: nonce))
                case .email?:
                    try await service.emailReauthStart()
                    // Left while the code was asked for: no alert on a screen that is gone.
                    guard !isClosed else { throw PassportFailure.cancelled }
                    introCodeText = ""
                    introAsksCode = true
                    let code = await withCheckedContinuation { introCodeAnswer = $0 }
                    guard let code, !code.isEmpty else { throw PassportFailure.cancelled }
                    try await service.emailReauthFinish(code: code)
                default: throw MessagesError.reauthRequired
                }
                guard let chosen, service.account.account?.id == chosen, setup == .keyMissing else { throw MessagesError.notSignedIn }
                try await service.replaceAccountKey()
            }
        } catch PassportFailure.cancelled {
            // Cancel on the code: nothing failed, the choice is still there.
        } catch {
            startFreshFailed = true
            startFreshNeedsPassport = false
            Haptic.failed.play()
        }
        Signposts.signposter.endInterval(Signposts.passportSetUp, interval)
        isStartingFresh = false
    }

    /// Try Again (too many devices): setup runs once more.
    public func checkSetupAgain() {
        Signposts.signposter.emitEvent(Signposts.passportSetUp, "keepWaiting")
        service.retrySetup()
    }

    public var isUpdateRequired: Bool { service.account == .updateRequired }

    /// The offer's own line: the session ended, or what Messages is.
    public var offerLine: String {
        switch (service.account, service.sessionEnd) {
        case (.signInAgain, .replaced?): String(localized: "Messages were reset on another device.")
        case (.signInAgain, .removed?): String(localized: "This device was removed from your account. Sign in again to use Messages here.")
        case (.signInAgain, _): String(localized: "Sign in again to use Messages.")
        case (.signedOut, .accountDeleted?): String(localized: "Your account was deleted from another device.")
        default: PassportWords.accountLine
        }
    }

    /// Only the lines that say why a session ended. Chosen by the session's state, never by
    /// comparing the words (they are in the person's language).
    public var endLine: String? {
        switch (service.account, service.sessionEnd) {
        case (.signInAgain, .replaced?), (.signInAgain, .removed?), (.signedOut, .accountDeleted?): offerLine
        default: nil
        }
    }

    /// The offer's line when it says more than what Messages is: a session ended, or Messages
    /// asks to sign in again.
    public var offerNote: String? {
        switch (service.account, service.sessionEnd) {
        case (.signInAgain, _), (.signedOut, .accountDeleted?): offerLine
        default: nil
        }
    }

    /// "Sign in again" found no account for that sign-in, and the person wants a new one: this
    /// device's Messages data for the old account goes first (they confirmed), then the offer
    /// signs in or up as on a new phone.
    public func startNewAccount() async {
        guard failure == .noAccount, busy == nil else { return }
        failure = nil
        do { try await service.signOut() } catch { failure = PassportFailure(error) }
        sync()
    }

    /// "Sign in again" reached another account: the Passport asks before this device's messages
    /// for the old one are erased.
    public var asksAccountSwitch: Bool { failure == .differentAccount }

    public func confirmAccountSwitch(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        guard failure == .differentAccount else { return }
        failure = nil
        await signIn(.email, "switch", preparedDelivery: preparedDelivery) { try await service.confirmAccountSwitch() }
    }

    public func cancelAccountSwitch() async {
        guard failure == .differentAccount else { return }
        failure = nil
        await service.cancelAccountSwitch()
    }

    public var canUseDevelopmentSignIn: Bool { service.allowsDevelopmentSignIn }

    private func cue(_ stage: Stage) {
        guard let music, stage != musicStage else { return }
        switch stage {
        case .offer, .email:
            if musicStage == nil || musicStage == .handle { music.offer() }
        case .handle, .name: music.handle()
        case .print: music.print()
        // The print's ending already rang out; the card plays nothing of its own.
        case .notifications: return
        case .home:
            // An existing account, or the print's Done (which resolved it already).
            if musicStage != .print, musicStage != nil { music.fade() }
        case .loading, .stopped: return
        }
        musicStage = stage
    }

    public func closing() {
        isClosed = true
        // A code alert still waiting is answered with Cancel: nothing waits on a screen that left.
        if introAsksCode || introCodeAnswer != nil { answerIntroCode(nil) }
        // A name typed on the profile is the account's. Left empty on the name step: Not Now, not
        // asked again.
        if stage == .handle || stage == .name, busy == nil {
            let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
            let service = service
            if name != service.profile.name, !name.isEmpty || stage == .handle {
                let photo = service.profile.photoJPEG
                Task { try? await service.setProfile(MessagesProfile(name: name, photoJPEG: photo)) }
            } else if stage == .name {
                Task { await service.declineProfileName() }
            }
        }
        handleCheck?.cancel()
        awaitingSignIn = false
        pendingSignInDelivery = nil
        pendingSignUpDelivery = nil
        // Closed on the Turn On card: no answer is counted. The conversation's line is the second chance.
        if stage == .notifications {
            askingNotifications = nil
            sync()
        }
        // "Your account was deleted" was read: the next Passport is the plain offer.
        if service.sessionEnd == .accountDeleted { service.clearSessionEnd() }
        if let musicStage, musicStage != .home { music?.fade() }
        musicStage = nil
    }

    /// The Passport is on screen (again).
    public func opened() { isClosed = false }

    /// Before any system sheet: a Passport that closed while the server was asked shows none.
    private func stillOpen() throws {
        if isClosed { throw PassportFailure.cancelled }
    }

    private func fail(_ error: any Error) {
        let failure = PassportFailure(error, isOnline: isOnline())
        self.failure = failure == .cancelled ? nil : failure
        if self.failure != nil { Haptic.failed.play() }
    }

    // MARK: The fields

    /// As typed: lowercase, no `@`, no spaces, at most 20. Each change asks again, and the name
    /// stops filling it.
    public func setHandleText(_ typed: String) {
        // The username being saved stays as it was sent.
        guard busy != .handle else { return }
        handleEdited = true
        fillHandle(typed)
    }

    private func fillHandle(_ typed: String) {
        let normal = String(HandleRules.normalize(typed).prefix(FixedChoices.handleLength.upperBound))
        guard normal != handleText else { return }
        handleText = normal
        handleChanged()
    }

    /// The name field: at most `profileNameMax`. Until the username is typed in, it follows the
    /// name (never the email address, which it would show part of).
    public func setNameText(_ typed: String) {
        guard busy != .handle, busy != .name else { return }
        let name = String(typed.prefix(FixedChoices.profileNameMax))
        guard name != nameText else { return }
        nameText = name
        guard !handleEdited, stage != .name else { return }
        let parts = name.split(separator: " ", maxSplits: 1).map(String.init)
        fillHandle(HandleRules.suggestion(givenName: parts.first, familyName: parts.count > 1 ? parts[1] : nil) ?? "")
    }

    public func setEmailText(_ typed: String) {
        // The address being sent to stays as it was sent: the code goes to that one.
        guard busy != .email else { return }
        let text = String(typed.filter { !$0.isWhitespace }.prefix(254))
        guard text != emailText else { return }
        emailText = text
        if failure == .emailInvalid { failure = nil }
    }

    /// Digits only, at most 6. The sixth digit sends it.
    public func setCodeText(_ typed: String) {
        // The code being checked stays as it was sent: its answer is about those digits.
        guard busy != .code else { return }
        // A code pasted over a full field lands after the old digits: the newest six count.
        let digits = String(typed.filter(\.isASCII).filter(\.isNumber).suffix(6))
        guard digits != codeText else { return }
        codeText = digits
        codeResent = false
        if failure == .codeWrong || failure == .codeExpired { failure = nil }
        if digits.count == 6, busy == nil {
            let delivery = sentTo != nil ? prepareSignInDelivery() : nil
            Task { await submitCode(preparedDelivery: delivery) }
        }
    }

    // MARK: Sign in

    /// Synchronously prepares the sign-in delivery at the user's action before scheduling a `Task`,
    /// so the side-pane ticket is captured before any turn boundary. Returns `nil` while busy.
    func prepareSignInDelivery() -> (@MainActor () -> Void)? {
        guard busy == nil else { return nil }
        return prepareSignedIn?()
    }

    /// As `prepareSignInDelivery`, for Return on the username field. Nil when Return will not submit.
    func prepareSubmitHandleDelivery() -> (@MainActor () -> Void)? {
        guard busy == nil else { return nil }
        switch handleStatus {
        case .available, .checking, .failed:
            return pendingSignUpDelivery ?? prepareSignedUp?()
        case .empty, .problem:
            return nil
        }
    }

    /// As `prepareSignInDelivery`, for Continue on the username step. Nil when Continue cannot run.
    func prepareSetHandleDelivery() -> (@MainActor () -> Void)? {
        guard canSetHandle else { return nil }
        return pendingSignUpDelivery ?? prepareSignedUp?()
    }

    /// As `prepareSignInDelivery`, for Continue on the name step, when sign-in is waiting and no
    /// delivery is already held.
    func prepareSaveNameDelivery() -> (@MainActor () -> Void)? {
        guard stage == .name, canSaveName, awaitingSignIn, pendingSignInDelivery == nil else { return nil }
        return prepareSignedIn?()
    }

    private func signIn(
        _ kind: Busy, _ name: String, preparedDelivery: (@MainActor () -> Void)? = nil,
        _ work: () async throws -> Void
    ) async {
        guard busy == nil else { return }
        if let preparedDelivery {
            pendingSignInDelivery = preparedDelivery
        } else if pendingSignInDelivery == nil {
            pendingSignInDelivery = prepareSignedIn?()
        }
        busy = kind
        failure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportSignIn, "\(name, privacy: .public)")
        let wasNew = service.account.account == nil
        awaitingSignIn = false
        if kind != .apple {
            // A name from an earlier Apple sheet is not this sign-in's.
            suggestedName = nil
            suggestedHandle = nil
            appleUser = nil
        }
        do {
            try await work()
            awaitingSignIn = wasNew
            if !wasNew { pendingSignInDelivery = nil }
            // The engine has Apple's name now, with the session.
            if let appleUser { AppleNameMemory.forget(user: appleUser, defaults: defaults) }
            await accountArrived { $0.account != nil }
            // A returning account restores its profile before it is ready: the sign-in waits for that too.
            if service.account.account?.handle != nil { await accountArrived { $0.isReady || $0.account == nil } }
            Signposts.signposter.endInterval(Signposts.passportSignIn, interval, "ok")
        } catch {
            pendingSignInDelivery = nil
            Signposts.signposter.endInterval(Signposts.passportSignIn, interval, "failed")
            fail(error)
        }
        busy = nil
        if service.account.account != nil { closeEmailState() }
        sync()
        signedInIfDone()
    }

    /// The engine's new account reaches the service as an event, after the sign-in call has
    /// returned: read too soon, it still looks signed out. A username saved has the same lag.
    /// Past the wait, the flow follows the event whenever it lands (`follow`).
    private func accountArrived(_ arrived: (MessagesAccountState) -> Bool) async {
        let deadline = ContinuousClock.now + sessionWait
        while !arrived(service.account), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    public func continueWithApple(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        await signIn(.apple, "apple", preparedDelivery: preparedDelivery) {
            let nonce = try await service.appleNonce(.signIn)
            try stillOpen()
            // Apple sends the name only on this app's first sign-in with that Apple Account: a failed try
            // still fills the next.
            let credential = AppleNameMemory.fill(try await authorizer.apple(nonce: nonce), defaults: defaults)
            suggestedHandle = HandleRules.suggestion(givenName: credential.givenName, familyName: credential.familyName)
            suggestedName = credential.fullName
            appleUser = credential.user
            try await service.signInWithApple(credential)
        }
    }

    // MARK: Continue with Email

    /// What survives the sheet closing while a code is out (the person went to read their email),
    /// for the next Passport this launch.
    public struct EmailDraft: Sendable, Equatable {
        public let email: String
        public let sentAt: Date
    }

    public var emailDraft: EmailDraft? {
        guard emailOpen, emailStep == .code, let sentTo, let sentAt else { return nil }
        return EmailDraft(email: sentTo, sentAt: sentAt)
    }

    /// Back to Check Your Email, while the code can still work (10 minutes).
    public func restore(_ draft: EmailDraft, now: Date = Date()) {
        guard service.account.account == nil, now.timeIntervalSince(draft.sentAt) < FixedChoices.emailCodeLife else { return }
        emailText = draft.email
        sentTo = draft.email
        sentAt = draft.sentAt
        resendAt = draft.sentAt.addingTimeInterval(FixedChoices.emailResendDelay)
        emailStep = .code
        emailOpen = true
        sync()
    }

    public func startEmail() {
        guard busy == nil else { return }
        emailOpen = true
        failure = nil
        sync()
    }

    /// Back from the email step to the offer. What was typed is kept while Plain runs.
    public func closeEmail() {
        guard busy == nil else { return }
        emailOpen = false
        failure = nil
        sync()
    }

    private func closeEmailState() {
        emailOpen = false
        emailStep = .address
        codeText = ""
        resendAt = nil
        codeResent = false
    }

    /// "Did you mean ana@gmail.com?" for a likely typo in a common domain.
    public var emailSuggestion: String? { EmailRules.suggestion(for: emailText) }

    public func takeEmailSuggestion() {
        guard let emailSuggestion else { return }
        setEmailText(emailSuggestion)
    }

    /// The server has the last word.
    public var canSendCode: Bool { busy == nil && Self.looksLikeEmail(emailText) }

    static func looksLikeEmail(_ text: String) -> Bool {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }

    public func sendCode() async {
        guard busy == nil else { return }
        guard Self.looksLikeEmail(emailText) else {
            failure = .emailInvalid
            Haptic.nothingThere.play()
            return
        }
        await send(resend: false)
    }

    public func resendCode() async {
        guard busy == nil, canResend() else { return }
        await send(resend: true)
    }

    public func canResend(now: Date = Date()) -> Bool { resendAt.map { now >= $0 } ?? true }

    private func send(resend: Bool) async {
        let email = emailText.lowercased()
        busy = .email
        failure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportSignIn, "email.send")
        do {
            try await service.emailSignInStart(email: email)
            Signposts.signposter.endInterval(Signposts.passportSignIn, interval, "ok")
            sentTo = email
            codeText = ""
            codeResent = resend
            sentAt = Date()
            resendAt = Date().addingTimeInterval(FixedChoices.emailResendDelay)
            emailStep = .code
        } catch {
            Signposts.signposter.endInterval(Signposts.passportSignIn, interval, "failed")
            fail(error)
            if case .rateLimited(let after)? = error as? MessagesError, sentTo == email {
                // The last code is still out: back to it, Resend on when the server allows.
                resendAt = Date().addingTimeInterval(after)
                emailStep = .code
            }
        }
        busy = nil
    }

    public func changeEmail() {
        guard busy == nil else { return }
        emailStep = .address
        codeText = ""
        codeResent = false
        failure = nil
    }

    public var canSubmitCode: Bool { busy == nil && codeText.count == 6 }

    public func submitCode(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        guard canSubmitCode, let email = sentTo else { return }
        let code = codeText
        await signIn(.code, "email", preparedDelivery: preparedDelivery) {
            try await service.emailSignInFinish(email: email, code: code)
        }
    }

    /// Plain Dev against the dev server: the code the server just sent, typed in for the
    /// simulator, which has no mailbox.
    public func fillDevelopmentCode() async {
        guard service.allowsDevelopmentSignIn, let email = sentTo, busy == nil else { return }
        guard let code = try? await service.developmentEmailCode(email: email) else { return }
        setCodeText(code)
    }

    public func signInForDevelopment(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        guard service.allowsDevelopmentSignIn else { return }
        await signIn(.development, "development", preparedDelivery: preparedDelivery) {
            try await service.signInForDevelopment(name: Self.developmentAccountName())
        }
    }

    /// Empty in Release builds, which never read `-PlainDevAccount`.
    private static var launchArguments: [String] {
        #if DEBUG
        ProcessInfo.processInfo.arguments
        #else
        []
        #endif
    }

    /// The dev server's account is its name: `-PlainDevAccount <name>` picks one (a fresh name is
    /// a new account), "tester" without it. Lowercased: the server takes only `[a-z0-9_]`.
    static func developmentAccountName(arguments: [String] = launchArguments) -> String {
        guard let index = arguments.firstIndex(of: "-PlainDevAccount"), arguments.indices.contains(index + 1),
              !arguments[index + 1].isEmpty else { return "tester" }
        return arguments[index + 1].lowercased()
    }

    // MARK: The handle step

    private func seedHandle() {
        failure = nil
        let id = service.account.account?.id
        if id != profileAccount {
            // Another account's profile: nothing of the last one's fields carries over.
            if profileAccount != nil {
                nameText = ""
                handleEdited = false
                handleText = ""
                handleChanged()
            }
            profileAccount = id
        }
        // Apple's for a new account, or what was typed before Not Now, a swipe or a restart.
        let kept = service.profile.name
        if nameText.isEmpty, suggestedName?.isEmpty ?? true, !kept.isEmpty {
            suggestedName = kept
            if suggestedHandle == nil {
                let parts = kept.split(separator: " ", maxSplits: 1).map(String.init)
                suggestedHandle = HandleRules.suggestion(givenName: parts.first, familyName: parts.count > 1 ? parts[1] : nil)
            }
        }
        if nameText.isEmpty, let suggestedName, !suggestedName.isEmpty { nameText = String(suggestedName.prefix(FixedChoices.profileNameMax)) }
        guard handleText.isEmpty, !handleEdited, let suggestedHandle else { return }
        fillHandle(suggestedHandle)
    }

    private func endHandleCheckInterval() {
        if let interval = handleCheckInterval { Signposts.signposter.endInterval(Signposts.passportHandleCheck, interval) }
        handleCheckInterval = nil
    }

    private func handleChanged() {
        handleCheck?.cancel()
        endHandleCheckInterval()
        continuesWhenChecked = false
        pendingSignUpDelivery = nil
        failure = nil
        let handle = handleText
        guard !handle.isEmpty else {
            handleStatus = .empty
            return
        }
        if let problem = HandleRules.problem(handle) {
            handleStatus = .problem(problem)
            return
        }
        handleStatus = .checking
        handleCheckInterval = Signposts.signposter.beginInterval(Signposts.passportHandleCheck)
        handleCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.handleCheckDelay))
            guard !Task.isCancelled, let self else { return }
            let status: HandleStatus
            do {
                switch try await self.service.checkHandle(handle) {
                case .available: status = .available
                case .unavailable(let reason): status = .problem(HandleProblem(reason))
                }
            } catch {
                status = .failed(PassportFailure(error, isOnline: self.isOnline()))
            }
            // Only the answer for what is in the field now counts.
            guard !Task.isCancelled, self.handleText == handle else { return }
            self.endHandleCheckInterval()
            self.handleStatus = status
            if case .problem = status { Haptic.nothingThere.play() }
            // Return during the check: Continue now that the answer is in, or the line says why not.
            if self.continuesWhenChecked {
                self.continuesWhenChecked = false
                if status == .available {
                    await self.setHandle()
                } else {
                    self.pendingSignUpDelivery = nil
                }
            }
        }
    }

    /// Return on the username: Continue when it can run. While the name is being checked, Continue
    /// runs as soon as it is free; after a failed check, the check runs again first. Otherwise the
    /// line under the field already says why, and the haptic says the key was heard.
    public func submitHandle(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        switch handleStatus {
        case .available:
            await setHandle(preparedDelivery: preparedDelivery)
        case .checking:
            if let preparedDelivery {
                pendingSignUpDelivery = preparedDelivery
            } else if pendingSignUpDelivery == nil {
                pendingSignUpDelivery = prepareSignedUp?()
            }
            continuesWhenChecked = true
        case .failed:
            retryHandleCheck()
            if let preparedDelivery {
                pendingSignUpDelivery = preparedDelivery
            } else if pendingSignUpDelivery == nil {
                pendingSignUpDelivery = prepareSignedUp?()
            }
            continuesWhenChecked = true
        case .empty, .problem:
            Haptic.nothingThere.play()
        }
    }

    public func retryHandleCheck() { handleChanged() }

    public var canSetHandle: Bool { busy == nil && handleStatus == .available }

    public func setHandle(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        guard canSetHandle else { return }
        if let preparedDelivery {
            pendingSignUpDelivery = preparedDelivery
        } else if pendingSignUpDelivery == nil {
            pendingSignUpDelivery = prepareSignedUp?()
        }
        let handle = handleText
        busy = .handle
        failure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportHandleSet)
        let account = service.account.account?.id
        do {
            // The engine keeps the name with the session and saves it to the account once the keys are made.
            let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
            if name != service.profile.name {
                try await service.setProfile(MessagesProfile(name: name, photoJPEG: service.profile.photoJPEG))
            }
            // The print shows before the account state moves on, so the home never flashes.
            printingAccount = account
            try await service.setHandle(handle)
            // The account event lands after the call: until it does, Continue stays busy, so a
            // second tap can't send the username again.
            await accountArrived { $0.account?.handle != nil || $0.account == nil }
            if service.account.account != nil, service.account.account?.handle == nil {
                Signposts.signposter.endInterval(Signposts.passportHandleSet, interval)
                return
            }
        } catch {
            printingAccount = nil
            pendingSignUpDelivery = nil
            let failure = PassportFailure(error, isOnline: isOnline())
            if case .handle(let problem) = failure {
                handleStatus = .problem(problem)
                Haptic.nothingThere.play()
            } else {
                fail(error)
            }
        }
        Signposts.signposter.endInterval(Signposts.passportHandleSet, interval)
        busy = nil
        sync()
    }

    // MARK: The name step

    private func seedName() {
        failure = nil
        profileAccount = service.account.account?.id
        if nameText.isEmpty { nameText = String(service.profile.name.prefix(FixedChoices.profileNameMax)) }
    }

    public var canSaveName: Bool { busy == nil }

    /// The name (empty is an answer too) becomes the account's profile, and the account goes on
    /// to its conversations.
    public func saveName(preparedDelivery: (@MainActor () -> Void)? = nil) async {
        guard stage == .name, canSaveName else { return }
        if awaitingSignIn, pendingSignInDelivery == nil {
            pendingSignInDelivery = preparedDelivery ?? prepareSignedIn?()
        }
        busy = .name
        failure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportProfileSave, "name")
        do {
            let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
            try await service.setProfile(MessagesProfile(name: name, photoJPEG: service.profile.photoJPEG))
        } catch {
            fail(error)
        }
        Signposts.signposter.endInterval(Signposts.passportProfileSave, interval)
        busy = nil
        sync()
    }

    // MARK: The print

    /// The stamp landed.
    public func stamped() { music?.stamp() }

    public func finishPrint() {
        guard printingAccount != nil else { return }
        printingAccount = nil
        let delivery = pendingSignUpDelivery
        pendingSignUpDelivery = nil
        music?.resolve()
        musicStage = .home
        // Messages is real now: the Turn On card first, once, while iOS has never asked.
        offerNotifications(then: .signedUp, delivery: delivery) { [weak self] in
            self?.sync()
            self?.deliverSignedUp(delivery)
        }
    }

    private func deliverSignedIn(_ delivery: (@MainActor () -> Void)?) {
        if let delivery {
            if let deliver = onDeliverPreparedSignedIn { deliver(delivery) } else { delivery() }
        } else {
            onSignedIn?()
        }
    }

    private func deliverSignedUp(_ delivery: (@MainActor () -> Void)?) {
        if let delivery {
            if let deliver = onDeliverPreparedSignedUp { deliver(delivery) } else { delivery() }
        } else {
            onSignedUp?()
        }
    }

    // MARK: Notifications

    enum NotificationsNext { case signedUp, signedIn }

    /// iOS's answer, read as the flow opens, so the card's decision after the sign-in is fresh.
    private func prepareNotifications() {
        let notifications = notifications
        Task { await notifications.refresh() }
    }

    /// Shows the Turn On card when the rules allow it, else runs `otherwise`. iOS's answer not
    /// read yet: read first, then decide.
    private func offerNotifications(
        then next: NotificationsNext, delivery: (@MainActor () -> Void)?, otherwise: @escaping @MainActor () -> Void
    ) {
        guard notifications.hasStatus else {
            let notifications = notifications
            Task { [weak self] in
                await notifications.refresh()
                guard let self else { return }
                if !self.showNotificationsCard(then: next, delivery: delivery) { otherwise() }
            }
            return
        }
        if !showNotificationsCard(then: next, delivery: delivery) { otherwise() }
    }

    /// True when it shows.
    private func showNotificationsCard(then next: NotificationsNext, delivery: (@MainActor () -> Void)?) -> Bool {
        guard !isClosed, notifications.offersStep, let account = service.account.account?.id else { return false }
        askingNotifications = (account, next, delivery)
        sync()
        return stage == .notifications
    }

    /// Whatever the answer to iOS's question, the flow goes on.
    public func turnOnNotifications() async {
        guard stage == .notifications, !isAskingNotifications else { return }
        isAskingNotifications = true
        await notifications.turnOn()
        isAskingNotifications = false
        finishNotifications()
    }

    /// An answer: never asked again on a timer.
    public func notificationsNotNow() {
        guard stage == .notifications, !isAskingNotifications else { return }
        notifications.notNow()
        finishNotifications()
    }

    private func finishNotifications() {
        guard let asked = askingNotifications else { return }
        askingNotifications = nil
        sync()
        switch asked.then {
        case .signedUp: deliverSignedUp(asked.delivery)
        case .signedIn: if !isClosed { deliverSignedIn(asked.delivery) }
        }
    }
}
