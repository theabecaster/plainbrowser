import BrowserCore
import DesignSystem
import Foundation
import Messages
import Network
import Observation
import os
import PerfSignposts

/// The system sheets Passport needs: Sign in with Apple and passkeys
/// (docs/messages-auth.md §4.1, §5.1). The app's is `PassportAuthorizer`; tests script one.
/// A sheet the user closes throws `PassportFailure.cancelled`.
@MainActor
public protocol PassportAuthorizing: AnyObject {
    func apple(nonce: String) async throws -> AppleCredential
    /// - Parameter onlyLocal: only passkeys on this device (no "use a phone nearby" sheet).
    func passkeyAssertion(_ challenge: PasskeyChallenge, onlyLocal: Bool) async throws -> PasskeyAssertion
    func passkeyRegistration(_ challenge: PasskeyRegistrationChallenge) async throws -> PasskeyRegistration
    /// The Passwords app shows the handle instead of "Plain". Failure is ignored.
    func passkeyRenamed(relyingParty: String, userID: Data, handle: String)
    /// A passkey the server does not know leaves the user's Keychain.
    func passkeyUnknown(relyingParty: String, credentialID: Data)
}

/// The music of one Passport sign-up (docs/research/intro-sound.md §7): the offer, the handle,
/// the print and its stamp. The app's plays the intro's soundtrack; tests record the cues.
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

/// Whether the phone has a connection, to tell "You're offline." from a server that did not
/// answer. Read off the main thread by the system; this only keeps the last answer.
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

/// A lock around one value.
nonisolated final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ new: Value) { lock.withLock { value = new } }
}

/// Signing in and signing up: the offer, the invite, the handle and the print
/// (docs/research/messages-placement.md §5, "Sign in or sign up"; docs/messages-auth.md).
/// The screen is a function of `stage`; the engine's account state decides it, except the print,
/// which this flow shows once after a new account's handle is set.
@MainActor
@Observable
public final class PassportFlow {
    public enum Stage: Equatable, Sendable {
        case loading
        /// Signed out: Continue with Apple, Use a Passkey.
        case offer
        /// A new account behind the gate: the invite field.
        case invite
        case handle
        /// Once, after sign-up.
        case print
        /// Signed in: the Passport.
        case home
        /// The server refuses this build, or the account is banned: one line, no controls.
        case stopped(String)
    }

    public enum Busy: Equatable, Sendable { case apple, passkey, development, invite, handle }

    public enum HandleStatus: Equatable, Sendable {
        case empty
        /// A local rule fails; nothing was asked.
        case problem(HandleProblem)
        case checking
        case available
        case failed(PassportFailure)

        var line: String? {
            switch self {
            // While it is still too short nothing is wrong yet: the button waits.
            case .problem(.tooShort): nil
            case .problem(let problem): problem.line
            case .failed(let failure): failure.line
            case .empty, .checking, .available: nil
            }
        }

        var isUnavailable: Bool {
            if case .problem(let problem) = self { problem != .tooShort } else { false }
        }
    }

    /// What the invite belongs to, kept while the field is up.
    private enum InviteContext { case apple(AppleCredential), passkey }

    public private(set) var stage: Stage = .loading
    public private(set) var busy: Busy?
    /// The line under the controls of the current stage.
    public private(set) var failure: PassportFailure?
    /// "No passkey was used.": Create Passkey, Use Another Device, Cancel (auth §5.1).
    public var asksAboutPasskey = false

    // The invite.
    public private(set) var inviteText = ""
    /// "@ana invited you.", "This invite was already used." or "This invite has expired.", in
    /// place of the offer's first line (share-plain §5, step 4a).
    public private(set) var inviteLine: String?

    // The handle.
    public private(set) var handleText = ""
    public private(set) var handleStatus = HandleStatus.empty

    /// The print's handle and numbers, kept for the card after the account is ready.
    public var account: MessagesAccount? { service.account.account }

    /// A new account finished its print (the inviter's handle, when one is known): the host
    /// opens Messages on a composer to them. An existing account signing in calls `onSignedIn`.
    @ObservationIgnored public var onSignedUp: ((_ inviter: String?) -> Void)?
    @ObservationIgnored public var onSignedIn: (() -> Void)?

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let authorizer: any PassportAuthorizing
    @ObservationIgnored let environment: PassportEnvironment
    @ObservationIgnored private let music: (any PassportMusic)?
    @ObservationIgnored private let isOnline: @Sendable () -> Bool
    @ObservationIgnored private var inviteContext: InviteContext?
    @ObservationIgnored private var pendingInvite: (code: String, generation: Int)?
    @ObservationIgnored private var inviteGeneration = 0
    @ObservationIgnored private var inviter: String?
    @ObservationIgnored private var pendingInviter: String?
    /// The account whose print is showing; nil when none is.
    @ObservationIgnored private var printingAccount: String?
    /// The Passport closed: a sign-in still waiting on the network must not raise a system sheet.
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var handleCheck: Task<Void, Never>?
    @ObservationIgnored private var handleCheckInterval: OSSignpostIntervalState?
    @ObservationIgnored private var suggestedHandle: String?
    @ObservationIgnored private var passkeyUserID: Data?
    @ObservationIgnored private var musicStage: Stage?
    @ObservationIgnored private var didSilentRetry = false

    public init(
        service: any PassportService, authorizer: any PassportAuthorizing, environment: PassportEnvironment = .current(),
        music: (any PassportMusic)? = nil, isOnline: (@Sendable () -> Bool)? = nil
    ) {
        self.service = service
        self.authorizer = authorizer
        self.environment = environment
        self.music = music
        self.isOnline = isOnline ?? { PassportReachability.shared.isOnline }
        sync()
        follow()
    }

    // MARK: Stage

    /// Follows the engine's account state for as long as the flow lives.
    private func follow() {
        withObservationTracking {
            _ = service.account
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.sync()
                self.follow()
            }
        }
    }

    private func sync() {
        let next: Stage
        switch service.account {
        case .loading: next = .loading
        case .signedOut: next = inviteContext == nil ? .offer : .invite
        case .signInAgain: next = inviteContext == nil ? .offer : .invite
        case .needsHandle: next = .handle
        case .settingUp(let account), .ready(let account): next = printingAccount == account.id ? .print : .home
        case .updateRequired: next = .stopped(PassportFailure.updateRequired.line ?? "")
        case .banned: next = .stopped(PassportFailure.banned.line ?? "")
        }
        // A print belongs to the account it was made for: a session that ends takes it along.
        if service.account.account == nil { printingAccount = nil }
        guard next != stage else { return }
        stage = next
        if next == .handle { seedHandle() }
        if next == .offer || next == .home { inviteContext = nil }
        cue(next)
    }

    /// The offer's own line: the session ended, or who invited.
    public var offerLine: String {
        if service.account == .signInAgain { return "Sign in again to get messages." }
        return inviteLine ?? "For friends who use Plain."
    }

    public var canUseDevelopmentSignIn: Bool { service.allowsDevelopmentSignIn }

    private func cue(_ stage: Stage) {
        guard let music, stage != musicStage else { return }
        switch stage {
        case .offer, .invite:
            if musicStage == nil || musicStage == .handle { music.offer() }
        case .handle: music.handle()
        case .print: music.print()
        case .home:
            // An existing account, or the print's Done (which resolved it already).
            if musicStage != .print, musicStage != nil { music.fade() }
        case .loading, .stopped: return
        }
        musicStage = stage
    }

    /// The sheet is closing: whatever plays fades.
    public func closing() {
        isClosed = true
        handleCheck?.cancel()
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

    /// The invite field's text: a code is grouped as it is typed; a pasted link stays whole.
    public func setInviteText(_ typed: String) {
        let shown = Self.inviteFieldText(typed)
        guard shown != inviteText else { return }
        inviteText = shown
        if failure == .inviteInvalid { failure = nil }
    }

    /// The handle field's text: lowercase, no `@`, no spaces, at most 20. Each change asks again.
    public func setHandleText(_ typed: String) {
        let normal = String(HandleRules.normalize(typed).prefix(FixedChoices.handleLength.upperBound))
        guard normal != handleText else { return }
        handleText = normal
        handleChanged()
    }

    // MARK: Invite links

    static func inviteFieldText(_ typed: String) -> String {
        // A pasted link stays as it is until it is read; a code is grouped as it is typed.
        typed.contains("/") || typed.contains(":") ? typed : InviteCode.typing(typed)
    }

    /// An invite arrived (a link, the `/join` page's button): kept until it is used, and
    /// previewed once so the offer can say who invited (share-plain §5). Never redeemed without
    /// the user's tap on a sign-in button.
    public func receiveInvite(_ code: String) {
        guard let code = InviteCode.normalize(code) else { return }
        inviteGeneration += 1
        let generation = inviteGeneration
        pendingInvite = (code, generation)
        pendingInviter = nil
        inviteLine = nil
        if stage == .invite { setInviteText(InviteCode.display(code)) }
        Task {
            let preview = try? await service.previewInvite(code)
            // A newer invite, or a sign-up that started meanwhile, owns the screen now.
            guard pendingInvite?.generation == generation, busy == nil, service.account == .signedOut else { return }
            switch preview {
            case .valid(let handle)?:
                inviteLine = handle.map { "@\($0) invited you." }
                pendingInviter = handle
            case .used?:
                inviteLine = "This invite was already used."
                pendingInvite = nil
            case .expired?:
                inviteLine = "This invite has expired."
                pendingInvite = nil
            case nil: break
            }
        }
    }

    /// A sign-in went through. The pending invite goes only if it is the one this attempt
    /// started with (`generation`), or the attempt typed its own code (`typed`).
    private func inviteWasUsed(_ generation: Int? = nil, typed: Bool = false) {
        inviteText = ""
        inviteContext = nil
        guard typed || pendingInvite == nil || pendingInvite?.generation == generation else { return }
        if pendingInvite != nil, !typed { inviter = pendingInviter }
        pendingInviter = nil
        pendingInvite = nil
        inviteLine = nil
    }

    // MARK: Sign in

    private func signIn(_ kind: Busy, _ name: String, _ work: () async throws -> Void) async {
        guard busy == nil else { return }
        busy = kind
        failure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportSignIn, "\(name, privacy: .public)")
        let wasNew = service.account.account == nil
        do {
            try await work()
            Signposts.signposter.endInterval(Signposts.passportSignIn, interval, "ok")
        } catch {
            Signposts.signposter.endInterval(Signposts.passportSignIn, interval, "failed")
            fail(error)
        }
        busy = nil
        sync()
        // An existing account came back whole: straight to its conversations.
        if wasNew, case .home = stage, printingAccount == nil, !isClosed { onSignedIn?() }
    }

    public func continueWithApple() async {
        await signIn(.apple, "apple") {
            // The invite as it was at the tap: a newer link that arrives meanwhile is not this
            // attempt's to spend or clear.
            let invite = pendingInvite
            let nonce = try await service.appleNonce(.signIn)
            try stillOpen()
            let credential = try await authorizer.apple(nonce: nonce)
            suggestedHandle = HandleRules.suggestion(givenName: credential.givenName, familyName: credential.familyName)
            do {
                try await service.signInWithApple(credential, inviteCode: invite?.code)
                inviteWasUsed(invite?.generation)
            } catch MessagesError.inviteRequired {
                askForInvite(.apple(credential), failed: false)
            } catch MessagesError.inviteInvalid {
                // The pending code did not work; it stays in the field (share-plain §5).
                askForInvite(.apple(credential), failed: true)
            }
        }
    }

    private func askForInvite(_ context: InviteContext, failed: Bool) {
        inviteContext = context
        if let pending = pendingInvite { setInviteText(InviteCode.display(pending.code)) }
        failure = failed ? .inviteInvalid : nil
    }

    public func usePasskey() async {
        await signIn(.passkey, "passkey") {
            do {
                try await passkeySignIn(onlyLocal: true)
            } catch PassportFailure.cancelled {
                // iOS answers the same for "no passkey here" and a closed sheet, so the app never
                // registers on that alone: one dialog asks (auth §5.1).
                asksAboutPasskey = true
            }
        }
    }

    public func useAnotherDevice() async {
        await signIn(.passkey, "passkey.other") { try await passkeySignIn(onlyLocal: false) }
    }

    private func passkeySignIn(onlyLocal: Bool) async throws {
        let invite = pendingInvite
        let challenge = try await service.passkeySignInBegin(.signIn)
        try stillOpen()
        let assertion = try await authorizer.passkeyAssertion(challenge, onlyLocal: onlyLocal)
        do {
            try await service.passkeySignInFinish(assertion)
            inviteWasUsed(invite?.generation)
        } catch MessagesError.server(let code) where code == "passkey_unknown" {
            authorizer.passkeyUnknown(relyingParty: challenge.rpID, credentialID: assertion.credentialID)
            throw PassportFailure.signIn
        } catch MessagesError.server(let code) where code == "passkey_challenge" && !didSilentRetry {
            // A sheet left open past the challenge's five minutes: once more, silently.
            didSilentRetry = true
            try await passkeySignIn(onlyLocal: onlyLocal)
        }
    }

    public func createPasskey() async {
        await signIn(.passkey, "passkey.create") {
            do {
                let invite = pendingInvite
                try await registerPasskey(inviteCode: invite?.code, generation: invite?.generation)
            } catch MessagesError.inviteRequired {
                // The code comes before the passkey, so a refused code never leaves an orphan
                // passkey in the user's Keychain (auth §5.3).
                askForInvite(.passkey, failed: false)
            } catch MessagesError.inviteInvalid {
                askForInvite(.passkey, failed: true)
            }
        }
    }

    private func registerPasskey(inviteCode: String?, generation: Int? = nil, typed: Bool = false) async throws {
        let challenge = try await service.passkeyRegisterBegin(inviteCode: inviteCode)
        try stillOpen()
        let registration = try await authorizer.passkeyRegistration(challenge)
        do {
            try await service.passkeyRegisterFinish(registration)
        } catch MessagesError.server(let code) where code == "passkey_exists" {
            // The server has it: that is a sign-in.
            try await passkeySignIn(onlyLocal: true)
            return
        } catch let error as MessagesError where Self.refusesRegistration(error) {
            authorizer.passkeyUnknown(relyingParty: challenge.rpID, credentialID: registration.credentialID)
            throw error
        }
        passkeyUserID = challenge.userID
        inviteWasUsed(generation, typed: typed)
    }

    /// The definitive refusals of a registration itself (auth §5.1): only these report the new
    /// passkey unknown. A network failure or a 5xx keeps it: a stray passkey is better than a
    /// destroyed one.
    static func refusesRegistration(_ error: MessagesError) -> Bool {
        switch error {
        case .inviteInvalid, .inviteRequired, .banned: true
        case .server(let code):
            ["passkey_challenge", "passkey_malformed", "passkey_rp", "passkey_flags", "passkey_key", "passkey_origin"].contains(code)
        default: false
        }
    }

    /// Plain Dev against the dev server: an account without Apple, for the simulator.
    public func signInForDevelopment() async {
        guard service.allowsDevelopmentSignIn else { return }
        await signIn(.development, "development") {
            try await service.signInForDevelopment(name: Self.developmentAccountName())
        }
    }

    /// The dev server's account is its name: `-PlainDevAccount <name>` picks one (a fresh name is
    /// a new account, for a sign-up walk), "Tester" without it.
    static func developmentAccountName(arguments: [String] = ProcessInfo.processInfo.arguments) -> String {
        guard let index = arguments.firstIndex(of: "-PlainDevAccount"), arguments.indices.contains(index + 1),
              !arguments[index + 1].isEmpty else { return "Tester" }
        return arguments[index + 1]
    }

    // MARK: The invite step

    public var canSubmitInvite: Bool {
        busy == nil && InviteCode.extract(from: inviteText, environment: environment) != nil
    }

    public func submitInvite() async {
        guard let context = inviteContext else { return }
        guard let code = InviteCode.extract(from: inviteText, environment: environment) else {
            failure = .inviteInvalid
            Haptic.nothingThere.play()
            return
        }
        setInviteText(InviteCode.display(code))
        let interval = Signposts.signposter.beginInterval(Signposts.passportInvite)
        await signIn(.invite, "invite") {
            do {
                switch context {
                case .apple(let credential): try await service.signInWithApple(credential, inviteCode: code)
                case .passkey: try await registerPasskey(inviteCode: code, typed: true)
                }
                // A typed code that is the pending one keeps its inviter.
                if pendingInvite?.code == code { inviteWasUsed(pendingInvite?.generation) } else { inviteWasUsed(typed: true) }
            } catch MessagesError.inviteInvalid, MessagesError.inviteRequired {
                throw PassportFailure.inviteInvalid
            } catch let error as MessagesError where Self.needsNewSheet(error) {
                // Apple's code lives five minutes and is single use: a refused token here means
                // the sheet again (auth §6.3). Back to the offer with its line.
                if case .apple = context { inviteContext = nil }
                throw error
            }
        }
        Signposts.signposter.endInterval(Signposts.passportInvite, interval)
    }

    static func needsNewSheet(_ error: MessagesError) -> Bool {
        switch error {
        case .server(let code): code.hasPrefix("apple_")
        case .notSignedIn: true
        default: false
        }
    }

    /// Back from the invite field to the offer.
    public func cancelInvite() {
        guard busy == nil else { return }
        inviteContext = nil
        failure = nil
        sync()
    }

    // MARK: The handle step

    private func seedHandle() {
        failure = nil
        guard handleText.isEmpty, let suggestedHandle else { return }
        setHandleText(suggestedHandle)
    }

    private func endHandleCheckInterval() {
        if let interval = handleCheckInterval { Signposts.signposter.endInterval(Signposts.passportHandleCheck, interval) }
        handleCheckInterval = nil
    }

    private func handleChanged() {
        handleCheck?.cancel()
        endHandleCheckInterval()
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
        }
    }

    /// Asks again after a failed check ("You're offline.").
    public func retryHandleCheck() { handleChanged() }

    public var canSetHandle: Bool { busy == nil && handleStatus == .available }

    public func setHandle() async {
        guard canSetHandle else { return }
        let handle = handleText
        busy = .handle
        failure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportHandleSet)
        do {
            // The print shows before the account state moves on, so the home never flashes.
            printingAccount = service.account.account?.id
            try await service.setHandle(handle)
            if let passkeyUserID { authorizer.passkeyRenamed(relyingParty: environment.relyingParty, userID: passkeyUserID, handle: "@" + handle) }
        } catch {
            printingAccount = nil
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

    // MARK: The print

    /// The stamp landed.
    public func stamped() { music?.stamp() }

    /// Done on the print: the Passport, and the host learns a new account is in.
    public func finishPrint() {
        guard printingAccount != nil else { return }
        printingAccount = nil
        music?.resolve()
        musicStage = .home
        sync()
        onSignedUp?(inviter)
    }
}
