import BrowserCore
import DesignSystem
import Foundation
import Messages
import Network
import Observation
import os
import PerfSignposts

/// The system sheet Passport needs: Sign in with Apple (docs/messages-auth.md §4.1). The app's
/// is `PassportAuthorizer`; tests script one. A sheet the user closes throws
/// `PassportFailure.cancelled`. Apple is the only way in (decisions, 2026-12-05): the engine
/// keeps its passkey calls for phase 2, and no screen uses them.
@MainActor
public protocol PassportAuthorizing: AnyObject {
    func apple(nonce: String) async throws -> AppleCredential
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

/// Signing in and signing up: the offer, the handle and the print
/// (docs/research/messages-placement.md §5, "Sign in or sign up"; docs/messages-auth.md).
/// Continue with Apple is the one way in, and sign-up is open: no invite step (decisions,
/// 2026-12-05).
/// The screen is a function of `stage`; the engine's account state decides it, except the print,
/// which this flow shows once after a new account's handle is set.
@MainActor
@Observable
public final class PassportFlow {
    public enum Stage: Equatable, Sendable {
        case loading
        /// Signed out: Continue with Apple.
        case offer
        case handle
        /// Once, after sign-up.
        case print
        /// Signed in: the Passport.
        case home
        /// The server refuses this build, or the account is banned: one line, no controls.
        case stopped(String)
    }

    public enum Busy: Equatable, Sendable { case apple, development, handle }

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

    public private(set) var stage: Stage = .loading
    public private(set) var busy: Busy?
    /// The line under the controls of the current stage.
    public private(set) var failure: PassportFailure?
    // The handle.
    public private(set) var handleText = ""
    public private(set) var handleStatus = HandleStatus.empty

    /// The print's handle and numbers, kept for the card after the account is ready.
    public var account: MessagesAccount? { service.account.account }

    /// A new account finished its print: the host opens Messages. An existing account signing
    /// in calls `onSignedIn`.
    @ObservationIgnored public var onSignedUp: (() -> Void)?
    @ObservationIgnored public var onSignedIn: (() -> Void)?

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let authorizer: any PassportAuthorizing
    @ObservationIgnored let environment: PassportEnvironment
    @ObservationIgnored private let music: (any PassportMusic)?
    @ObservationIgnored private let isOnline: @Sendable () -> Bool
    /// The account whose print is showing; nil when none is.
    @ObservationIgnored private var printingAccount: String?
    /// The Passport closed: a sign-in still waiting on the network must not raise a system sheet.
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var handleCheck: Task<Void, Never>?
    @ObservationIgnored private var handleCheckInterval: OSSignpostIntervalState?
    @ObservationIgnored private var suggestedHandle: String?
    @ObservationIgnored private var musicStage: Stage?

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
        case .signedOut, .signInAgain: next = .offer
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
        cue(next)
    }

    /// The offer's own line: the session ended, or what Messages is.
    public var offerLine: String {
        service.account == .signInAgain ? "Sign in again to get messages." : "For friends who use Plain."
    }

    public var canUseDevelopmentSignIn: Bool { service.allowsDevelopmentSignIn }

    private func cue(_ stage: Stage) {
        guard let music, stage != musicStage else { return }
        switch stage {
        case .offer:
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

    /// The handle field's text: lowercase, no `@`, no spaces, at most 20. Each change asks again.
    public func setHandleText(_ typed: String) {
        let normal = String(HandleRules.normalize(typed).prefix(FixedChoices.handleLength.upperBound))
        guard normal != handleText else { return }
        handleText = normal
        handleChanged()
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
            let nonce = try await service.appleNonce(.signIn)
            try stillOpen()
            let credential = try await authorizer.apple(nonce: nonce)
            suggestedHandle = HandleRules.suggestion(givenName: credential.givenName, familyName: credential.familyName)
            try await service.signInWithApple(credential)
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
        onSignedUp?()
    }
}
