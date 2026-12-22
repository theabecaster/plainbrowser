import BrowserCore
import Foundation
import Messages
import Observation

// Passport's data seam: the narrow protocol its screens are built against, the values that cross
// it, and a scripted fixture. The app's implementation is `MessagesService+Passport.swift`, an
// adapter over the engine's `MessagesService`; nothing else in Passport knows the engine.

// MARK: - Values

/// What Sign in with Apple hands back (docs/messages-auth.md §4.1). The name stays on the device:
/// it only seeds the handle suggestion.
public nonisolated struct AppleCredential: Sendable, Equatable {
    public var identityToken: String
    public var authorizationCode: String
    /// The server's raw nonce; the request carried its SHA-256.
    public var nonce: String
    public var givenName: String?
    public var familyName: String?
    /// Apple's stable id for this person in this app (`ASAuthorizationAppleIDCredential.user`):
    /// the key for the name Apple sends only once (`AppleNameMemory`).
    public var user: String = ""

    public init(identityToken: String, authorizationCode: String, nonce: String, givenName: String? = nil, familyName: String? = nil) {
        self.identityToken = identityToken
        self.authorizationCode = authorizationCode
        self.nonce = nonce
        self.givenName = givenName
        self.familyName = familyName
    }
    /// The name Apple shared, as one line; nil when it shared none.
    public var fullName: String? {
        let name = [givenName, familyName].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .joined(separator: " ")
        return name.isEmpty ? nil : name
    }
}

/// A scanned or linked code after its check (docs/research/messages-share-profile.md §3): who it
/// is, whether the seal shows, and which action the found card offers.
public nonisolated struct PassportCheck: Sendable, Equatable {
    public var friend: Friend
    public var verified: Bool
    public var state: PersonCheck.State
    /// The engine's own check, which `add` acts on. Nil in fixtures.
    public var source: PersonCheck?

    public init(friend: Friend, verified: Bool, state: PersonCheck.State, source: PersonCheck? = nil) {
        self.friend = friend
        self.verified = verified
        self.state = state
        self.source = source
    }
}

/// "@ana scanned your code." (share-profile §5.4): a scan of a code this phone showed.
public nonisolated struct PassportScan: Sendable, Equatable, Identifiable {
    /// A code this phone showed, or an Add from People Nearby (its meet code).
    public enum Via: Sendable, Equatable { case code, nearby }

    public var n: String
    public var from: Friend
    /// The request to accept, when the scanner is not accepted yet.
    public var requestID: String?
    public var via: Via
    public var id: String { n }

    public init(n: String, from: Friend, requestID: String?, via: Via = .code) {
        self.n = n
        self.from = from
        self.requestID = requestID
        self.via = via
    }
}

/// Why something in Passport did not happen, in the words the screen uses
/// (docs/messages-auth.md §10, docs/research/messages-placement.md §5).
public nonisolated enum PassportFailure: Error, Sendable, Equatable {
    /// The phone has no connection.
    case offline
    /// The server did not answer.
    case unreachable
    /// A limit, with the server's real wait (`retry_after_s`): "Try again in 3 hours", never a
    /// vague "a few minutes" for a limit that lasts the day (review N16).
    case rateLimited(retryAfter: TimeInterval)
    /// A refused token, credential or challenge: "Couldn't sign in."
    case signIn
    /// The server is not taking new accounts (the account cap, or a gate the owner turned back
    /// on: the engine's `inviteRequired` and `inviteInvalid`). Sign-up is open otherwise.
    case signUpsClosed
    /// Today's new accounts reached the server's daily limit (review N19). It opens again at
    /// 00:00 UTC.
    case signUpsPausedToday
    case banned
    case updateRequired
    case reauthRequired
    case handle(HandleProblem)
    case notFound
    case notAllowed
    /// Email sign-in (docs/research/messages-signin-flow.md, "Words for what goes wrong").
    case emailInvalid
    case codeWrong
    case codeExpired
    case codeNotSent
    /// "Sign in again" found no account for that sign-in (review M10).
    case noAccount
    /// "Sign in again" reached another account; the Passport asks before erasing (review M10).
    case differentAccount
    /// Too many devices, all in use (review M12).
    case tooManyDevices
    /// The user closed the system sheet. Nothing is shown.
    case cancelled

    /// The one line shown where it happened; nil shows nothing.
    public var line: String? {
        switch self {
        case .offline: String(localized: "You're offline. Check your connection, then try again.")
        case .unreachable: String(localized: "Messages can't be reached right now.")
        case .rateLimited(let seconds): String(localized: "Too many tries. Try again \(MessagesLimit.when(seconds)).")
        case .signIn, .reauthRequired, .notAllowed, .notFound: String(localized: "Couldn't sign in. Try again.")
        case .signUpsClosed: String(localized: "New accounts are paused for now.")
        case .signUpsPausedToday: String(localized: "New accounts are paused for now. Try again tomorrow.")
        case .emailInvalid: String(localized: "Enter a full email address, like name@example.com.")
        case .codeWrong: String(localized: "That code didn't match. Try the newest email.")
        case .codeExpired: String(localized: "That code has expired. Tap Resend Code for a new one.")
        case .codeNotSent: String(localized: "We couldn't send your code. Try again in a moment.")
        case .banned: String(localized: "This account can't use Messages.")
        case .updateRequired: String(localized: "Update Plain to use Messages.")
        case .handle(let problem): problem.line
        case .noAccount: String(localized: "No account uses that. Sign in the way you did before.")
        case .differentAccount: nil
        case .tooManyDevices: String(localized: "Messages is on too many devices. Sign out on one you don't use, then try again.")
        case .cancelled: nil
        }
    }

    /// The engine's error in Passport's terms. `isOnline` tells "You're offline." from a server
    /// that did not answer: the engine reports both as `.offline`.
    public init(_ error: any Error, isOnline: Bool = true) {
        if let failure = error as? PassportFailure {
            self = failure
            return
        }
        guard let error = error as? MessagesError else {
            self = error is CancellationError ? .cancelled : .unreachable
            return
        }
        switch error {
        case .offline: self = isOnline ? .unreachable : .offline
        case .handleUnavailable(let reason): self = .handle(HandleProblem(reason))
        case .inviteRequired, .inviteInvalid: self = .signUpsClosed
        case .notFound: self = .notFound
        case .notAllowed: self = .notAllowed
        case .rateLimited(let seconds): self = .rateLimited(retryAfter: seconds)
        case .updateRequired: self = .updateRequired
        case .banned: self = .banned
        case .reauthRequired: self = .reauthRequired
        case .server(let code) where code == "signups_paused": self = .signUpsPausedToday
        case .server(let code) where code == "email_invalid": self = .emailInvalid
        case .server(let code) where code == "email_code_wrong": self = .codeWrong
        case .server(let code) where code == "email_code_expired": self = .codeExpired
        case .server(let code) where code == "email_send_failed" || code == "email_unavailable": self = .codeNotSent
        case .noAccount: self = .noAccount
        case .differentAccount: self = .differentAccount
        case .tooManyDevices: self = .tooManyDevices
        case .accountKeyMissing, .notSignedIn, .tooLate, .tooLong, .server: self = .signIn
        }
    }
}

extension HandleProblem {
    /// The server's reason for a refused handle, as the field says it.
    public nonisolated init(_ reason: HandleAvailability.Reason) {
        switch reason {
        case .taken, .reserved: self = .unavailable
        case .length: self = .tooShort
        case .characters: self = .characters
        case .dots: self = .doubleDot
        case .digits: self = .digitsOnly
        }
    }
}

// MARK: - The seam

/// Everything Passport asks of Messages' engine. Main actor, observable: the screens read the
/// properties and follow their changes; every method runs its work off the main thread.
@MainActor
public protocol PassportService: AnyObject, Observable {
    var account: MessagesAccountState { get }
    /// The rule a ban names (moderation §7.4) while `account` is `.banned`, once the server said.
    var bannedRule: Int? { get }
    var profile: MessagesProfile { get }
    var requests: [FriendRequest] { get }
    /// People with an accepted DM (not waiting for an accept either way).
    var friends: [Friend] { get }
    /// Every account this one blocked, friends or not. Compare ids without case.
    var blockedAccountIDs: Set<String> { get }
    /// `k` of this account's key (22 base64url characters); nil before the keys are published.
    var codeFingerprint: String? { get }
    var signInMethod: SignInMethod? { get }
    /// Messages still waiting to send: Sign Out's confirmation names them.
    var unsentCount: Int { get }
    /// Plain Dev against the dev server only: an account without Apple, for the simulator.
    var allowsDevelopmentSignIn: Bool { get }

    func appleNonce(_ purpose: AuthPurpose) async throws -> String
    /// Signs in, or makes the account when the Apple ID has none: one call for both.
    func signInWithApple(_ credential: AppleCredential) async throws
    func reauthenticateWithApple(_ credential: AppleCredential) async throws
    func signInForDevelopment(name: String) async throws

    /// Email sign-in (docs/messages-auth.md §4A): a code to the address, then the code signs in
    /// or makes the account.
    func emailSignInStart(email: String) async throws
    func emailSignInFinish(email: String, code: String) async throws
    func emailReauthStart() async throws
    func emailReauthFinish(code: String) async throws
    /// Plain Dev against the dev server: the code the server just sent, for the simulator.
    func developmentEmailCode(email: String) async throws -> String

    func checkHandle(_ handle: String) async throws -> HandleAvailability
    func setHandle(_ handle: String) async throws

    /// The account's name and photo (protocol §9A): from the sign-in on, kept by the engine and
    /// saved to the account once its keys exist.
    func setProfile(_ profile: MessagesProfile) async throws
    /// Not Now on the name step (`profile.needsName`).
    func declineProfileName() async

    func check(_ code: PassportCode, scanned: Bool) async throws -> PassportCheck
    /// Pins, opens (or creates) the DM and returns its conversation id.
    func add(_ check: PassportCheck, n: String?) async throws -> String
    /// Add from People Nearby: as `add`, and the person's phone shows it live (their meet code).
    func addFromNearby(_ check: PassportCheck, meetCode: String) async throws -> String
    /// A live one-time number for a code about to be drawn.
    func makeCodeNonce() async -> String
    func scans() -> AsyncStream<PassportScan>
    /// The account ids of people who accept this account's requests, live.
    func accepts() -> AsyncStream<String>
    /// Whether the person accepted this account's DM (nil: no DM, or no answer).
    func peerAccepted(accountID: String) async -> Bool?

    func accept(_ request: FriendRequest) async throws
    func delete(_ request: FriendRequest) async throws
    func unblock(accountID: String) async throws

    /// Throws when the phone could not keep what Sign Out must keep (auth §7.8): nothing changed.
    func signOut() async throws
    /// Asks the server for the ban's rule again (moderation §7.4), for the notice.
    func refreshBan() async
    /// Throws `.reauthRequired` when the sign-in is not fresh: reauthenticate, then call again.
    func deleteAccount() async throws

    /// Setting up this device (review B3): where it stands, and the person's choice when the
    /// account key did not arrive.
    var setupStep: MessagesSetupStep { get }
    /// Start Fresh: a new account key. Throws `.reauthRequired` like Delete Account.
    func replaceAccountKey() async throws
    /// Keep Waiting.
    func retrySetup()
    /// Why the session ended, when the server said (auth §7.6).
    var sessionEnd: MessagesSessionEnd? { get }
    func clearSessionEnd()
    /// "Sign in again" reached another account (`.differentAccount`): use it, or keep the device.
    func confirmAccountSwitch() async throws
    func cancelAccountSwitch() async

    /// Use Another Device (docs/research/key-recovery-design.md §4).
    var joinAvailability: JoinAvailability { get }
    var joinCode: JoinCodeState { get }
    var pendingJoins: [PendingJoin] { get }
    var setupProblem: SetupProblem? { get }
    var holdsJoinedKey: Bool { get }
    func refreshJoinAvailability()
    func startJoinCode(isPad: Bool)
    func stopJoinCode()
    func refreshLiveJoins()
    func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest
    func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome
}

// MARK: - The fixture

/// A scripted Passport service: unit tests, previews and the Debug `-PlainPassport` captures.
/// In memory only; it never reaches a network or a Keychain.
@MainActor
@Observable
public final class PassportFixtureService: PassportService {
    /// What the fixture answers. Change it before or between calls.
    public struct Script {
        /// New accounts are refused (the server's cap).
        public var signUpsClosed = false
        /// The email code the fixture accepts.
        public var emailCode = "123456"
        public var takenHandles: Set<String> = ["ana", "ben", "leo", "admin"]
        /// Thrown by the next call of any kind, once.
        public var nextFailure: MessagesError?
        /// Thrown by the next call whose name starts with the key, once (`emailReauthStart`,
        /// `emailReauthFinish`, `deleteAccount`...): a failure at one step of a flow.
        public var failOn: [String: MessagesError] = [:]
        /// Every call waits this long first (a slow network, for the captures).
        public var delay: Duration = .zero
        /// The calls whose name starts with the key wait this long first: one slow step.
        public var delayOn: [String: Duration] = [:]
        /// The sign-in is an existing account's: it comes back with its handle.
        public var existingHandle: String?
        /// People a check finds, by handle.
        public var people: [String: PassportCheck] = [:]
        /// What `peerAccepted` answers; nil: accepted when they are a friend.
        public var peerAccepted: Bool?
        /// Delete Account asks for a fresh sign-in first.
        public var needsReauth = true
        /// The account state lands this long after a sign-in or a username returns, one state
        /// at a time, as the engine's events reach `MessagesService` (its pump runs after the
        /// call). Zero: at once, inside the call.
        public var accountDelay: Duration = .zero
        /// The id of the account the next sign-in finds.
        public var accountID = "00000000-0000-7000-8000-000000000001"
        /// The profile an existing account's sign-in restores; `needsName` when it has none
        /// this device can read.
        public var restoredProfile = MessagesProfile()
        /// Start Fresh asks for a fresh sign-in first.
        public var setUpNeedsReauth = false
        public init() {}
    }

    public var setupStep: MessagesSetupStep = .publishing
    public var sessionEnd: MessagesSessionEnd?

    // Use Another Device, scripted (key-recovery-design §4): set these for the captures.
    public var joinAvailability: JoinAvailability = .none
    public var joinCode: JoinCodeState = .idle
    public var pendingJoins: [PendingJoin] = []
    public var setupProblem: SetupProblem?
    public var holdsJoinedKey = false
    /// What a scanned code answers (nil: the question).
    public var joinRefusal: JoinRefusal?
    /// What Allow ends in.
    public var joinOutcome: JoinOutcome = .done

    /// The same fixed code in every capture.
    public static let sampleJoinCode = DeviceJoinSample.text

    public func refreshJoinAvailability() { calls.append("refreshJoinAvailability") }

    /// What the code screen shows instead of the plain code (a failed scan, offline).
    public var joinCodeScript: JoinCodeState?

    public func startJoinCode(isPad: Bool) {
        calls.append("startJoinCode")
        joinCode = joinCodeScript ?? .code(text: Self.sampleJoinCode, generation: 1, didFail: false)
    }

    /// The other phone's answer arrives while the code shows: Bringing your messages.
    public func landJoin() {
        guard case .code = joinCode else { return }
        joinCode = .bringing
    }

    /// The key that came is set up: the code goes and Messages is ready.
    public func finishLandedJoin() {
        guard joinCode == .bringing, let account = account.account else { return }
        joinCode = .idle
        setupStep = .publishing
        publish([.ready(account)])
    }

    public func stopJoinCode() {
        calls.append("stopJoinCode")
        if joinCode != .bringing { joinCode = .idle }
    }

    public func refreshLiveJoins() { calls.append("refreshLiveJoins") }

    public func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest {
        calls.append("inspectJoin")
        if let joinRefusal { throw joinRefusal }
        return JoinRequest(joinID: "fixture-join", isPad: false, text: text)
    }

    public func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome {
        calls.append("allowJoin")
        try? await Task.sleep(for: .seconds(1.5))
        pendingJoins = []
        return joinOutcome
    }

    public func replaceAccountKey() async throws {
        try await step("replaceAccountKey")
        if script.setUpNeedsReauth { throw MessagesError.reauthRequired }
        guard let account = account.account else { throw MessagesError.notSignedIn }
        setupStep = .publishing
        publish([.ready(account)])
    }

    public func retrySetup() {
        calls.append("retrySetup")
        setupStep = .waitingForKey
    }

    public func clearSessionEnd() {
        calls.append("clearSessionEnd")
        sessionEnd = nil
    }

    public func confirmAccountSwitch() async throws {
        try await step("confirmAccountSwitch")
        try signIn(.email)
    }

    public func cancelAccountSwitch() async { calls.append("cancelAccountSwitch") }

    /// Tests and Debug scenes: the account as the engine would leave it.
    public func show(
        _ state: MessagesAccountState, setup: MessagesSetupStep = .publishing, end: MessagesSessionEnd? = nil, method: SignInMethod? = nil
    ) {
        account = state
        setupStep = setup
        sessionEnd = end
        if let method { signInMethod = method }
    }

    public var script = Script()
    public private(set) var account: MessagesAccountState
    public var bannedRule: Int?
    public private(set) var profile = MessagesProfile()
    public var requests: [FriendRequest] = []
    public var friends: [Friend] = []
    /// The people this account blocked: the script's blocked people at first.
    public var blockedAccountIDs: Set<String> = []
    public private(set) var codeFingerprint: String?
    public private(set) var signInMethod: SignInMethod?
    public var unsentCount = 0
    public var allowsDevelopmentSignIn = true
    /// The calls made, in order, for the tests.
    public private(set) var calls: [String] = []
    #if DEBUG
    /// Optional async hook run at the start of each step (used by tests to suspend acceptance/add/sign-in).
    @ObservationIgnored public var onStep: (@MainActor (String) async -> Void)?
    #endif

    @ObservationIgnored private var scanContinuations: [AsyncStream<PassportScan>.Continuation] = []
    @ObservationIgnored private var acceptContinuations: [AsyncStream<String>.Continuation] = []
    @ObservationIgnored private var nonces = 0

    public static let fingerprint = "q83vEjRWeJCrze8SNFZ4kA"
    public static let created = Date(timeIntervalSince1970: 1_796_378_400)

    public init(account: MessagesAccountState = .signedOut) {
        self.account = account
        if account.account?.handle != nil { codeFingerprint = Self.fingerprint }
        var people: [String: PassportCheck] = [:]
        func person(_ n: Int, _ handle: String, _ name: String?, _ state: PersonCheck.State, verified: Bool = false, blocked: Bool = false) {
            let friend = Friend(id: String(format: "00000000-0000-7000-8000-%012d", n), handle: handle, name: name, isBlocked: blocked)
            people[handle] = PassportCheck(friend: friend, verified: verified, state: state)
        }
        person(2, "ana", "Ana", .contact, verified: true)
        person(3, "ben", "Ben", .new, verified: true)
        person(4, "leo", nil, .new)
        person(5, "mia", "Mia", .identityChanged, verified: true)
        person(6, "sam", "Sam", .devicesChanged)
        person(7, "eve", nil, .mismatch)
        person(8, "newbie", nil, .notReady)
        person(9, "max", "Max", .blocked, blocked: true)
        script.people = people
        blockedAccountIDs = Set(people.values.filter(\.friend.isBlocked).map(\.friend.id))
    }

    /// A signed-in fixture, as the captures show it.
    public static func signedIn(handle: String = "abe", name: String = "Abe", number: Int = 4213) -> PassportFixtureService {
        let account = MessagesAccount(id: "00000000-0000-7000-8000-000000000001", handle: handle, memberNumber: number, createdAt: created)
        let service = PassportFixtureService(account: .ready(account))
        service.profile = MessagesProfile(name: name)
        #if DEBUG && os(iOS)
        // `-PlainFixturePhotos`: the user's own made-up photo too.
        service.profile.photoJPEG = FixturePhotos.own
        #endif
        service.signInMethod = .apple
        service.friends = [Friend(id: "00000000-0000-7000-8000-000000000002", handle: "ana", name: "Ana", conversationID: "conversation-ana")]
        // Leo's request is a link's card with its picture (owner, 2026-12-07).
        var leo = FriendRequest(
            id: "00000000-0000-7000-8000-000000000101", direction: .incoming,
            from: Friend(id: "00000000-0000-7000-8000-000000000004", handle: "leo"), preview: "Hey, it's Leo from the climbing gym.",
            receivedAt: created.addingTimeInterval(3600)
        )
        leo.text = "Hey, it's Leo from the climbing gym. This is the trail."
        leo.card = MessageCard(
            // A made-up site: this scene is in the App Store screenshots, which show no real brand.
            url: URL(string: "https://longwalk.example/trails/mist-ridge")!, title: "Mist Ridge Loop",
            imageAspect: 16.0 / 9.0, imageFile: fixtureCardPicture()
        )
        service.requests = [
            leo,
            FriendRequest(
                id: "00000000-0000-7000-8000-000000000102", direction: .incoming,
                from: Friend(id: "00000000-0000-7000-8000-000000000006", handle: "sam", name: "Sam"), preview: nil,
                receivedAt: created.addingTimeInterval(1800), isGroup: true, groupTitle: "Climbing Saturdays"
            ),
        ]
        return service
    }

    /// The fixture card's picture, written once to a temporary file as a received one is kept.
    private static func fixtureCardPicture() -> URL? {
        let file = FileManager.default.temporaryDirectory.appending(path: "plain-fixture-request-card.jpg")
        if FileManager.default.fileExists(atPath: file.path()) { return file }
        guard let jpeg = FixturePictures.jpeg(index: 1, aspect: 16.0 / 9.0, width: 720), (try? jpeg.write(to: file, options: .atomic)) != nil else { return nil }
        return file
    }

    /// A banned account, as the ban notice's captures show it.
    public static func banned(rule: Int? = 3) -> PassportFixtureService {
        let service = PassportFixtureService(account: .banned)
        service.bannedRule = rule
        service.signInMethod = .apple
        return service
    }

    private func step(_ name: String) async throws {
        calls.append(name)
        #if DEBUG
        if let onStep { await onStep(name) }
        #endif
        if script.delay > .zero { try? await Task.sleep(for: script.delay) }
        if let key = script.delayOn.keys.sorted().first(where: { name.hasPrefix($0) }), let delay = script.delayOn[key] {
            try? await Task.sleep(for: delay)
        }
        if let failure = script.nextFailure {
            script.nextFailure = nil
            throw failure
        }
        if let key = script.failOn.keys.sorted().first(where: { name.hasPrefix($0) }), let failure = script.failOn.removeValue(forKey: key) {
            throw failure
        }
    }

    private func signIn(_ method: SignInMethod) throws {
        let handle = script.existingHandle
        if handle == nil, script.signUpsClosed { throw MessagesError.inviteRequired }
        let account = MessagesAccount(id: script.accountID, handle: handle, memberNumber: 4213, createdAt: Self.created)
        signInMethod = method
        if handle == nil {
            publish([.needsHandle(account)])
        } else {
            // A returning account makes its keys and restores its profile, then is ready.
            profile = script.restoredProfile
            publish([.settingUp(account), .ready(account)])
            codeFingerprint = Self.fingerprint
        }
    }

    /// The account's next states: at once, or after `accountDelay` each, in order.
    private func publish(_ states: [MessagesAccountState]) {
        let delay = script.accountDelay
        guard delay > .zero else {
            if let last = states.last { account = last }
            return
        }
        Task { @MainActor [weak self] in
            for state in states {
                try? await Task.sleep(for: delay)
                self?.account = state
            }
        }
    }

    public func appleNonce(_ purpose: AuthPurpose) async throws -> String {
        try await step("appleNonce:\(purpose.rawValue)")
        return "fixture-nonce"
    }

    public func signInWithApple(_ credential: AppleCredential) async throws {
        try await step("signInWithApple")
        try signIn(.apple)
        // As the engine: a new account keeps Apple's name as its profile's.
        if script.existingHandle == nil, profile.name.isEmpty, let name = credential.fullName { profile.name = name }
    }

    public func reauthenticateWithApple(_ credential: AppleCredential) async throws {
        try await step("reauthApple")
        script.needsReauth = false
        script.setUpNeedsReauth = false
    }

    public func signInForDevelopment(name: String) async throws {
        try await step("signInForDevelopment")
        try signIn(.development)
    }

    public func emailSignInStart(email: String) async throws {
        try await step("emailSignInStart:\(email)")
    }

    public func emailSignInFinish(email: String, code: String) async throws {
        try await step("emailSignInFinish:\(code)")
        guard code == script.emailCode else { throw MessagesError.server(code: "email_code_wrong") }
        try signIn(.email)
    }

    public func emailReauthStart() async throws { try await step("emailReauthStart") }

    public func emailReauthFinish(code: String) async throws {
        try await step("emailReauthFinish:\(code)")
        guard code == script.emailCode else { throw MessagesError.server(code: "email_code_wrong") }
        script.needsReauth = false
        script.setUpNeedsReauth = false
    }

    public func developmentEmailCode(email: String) async throws -> String { script.emailCode }

    public func checkHandle(_ handle: String) async throws -> HandleAvailability {
        try await step("checkHandle:\(handle)")
        if script.takenHandles.contains(handle) { return .unavailable(.taken) }
        if handle.hasPrefix("plain") { return .unavailable(.reserved) }
        return .available
    }

    public func setHandle(_ handle: String) async throws {
        try await step("setHandle:\(handle)")
        if script.takenHandles.contains(handle) { throw MessagesError.handleUnavailable(.taken) }
        guard var account = account.account else { throw MessagesError.notSignedIn }
        account.handle = handle
        publish([.settingUp(account), .ready(account)])
        codeFingerprint = Self.fingerprint
    }

    public func setProfile(_ profile: MessagesProfile) async throws {
        try await step("setProfile")
        // As the engine: any signed-in account; it is saved to the account once its keys exist.
        guard account.account != nil else { throw MessagesError.notSignedIn }
        self.profile = MessagesProfile(name: profile.name, photoJPEG: profile.photoJPEG)
    }

    public func declineProfileName() async {
        calls.append("declineProfileName")
        profile.needsName = false
    }

    public func check(_ code: PassportCode, scanned: Bool) async throws -> PassportCheck {
        try await step("check:\(code.handle):\(scanned ? "scan" : "link")")
        guard var found = script.people[code.handle] else { throw MessagesError.notFound }
        // A link never shows a seal, and no fingerprint verifies nothing (share-profile §3).
        if !scanned || code.k == nil { found.verified = false }
        return found
    }

    public func add(_ check: PassportCheck, n: String?) async throws -> String {
        try await step("add:\(check.friend.handle):\(n == nil ? "-" : "n")")
        let conversation = "conversation-\(check.friend.handle)"
        // A new person: the request waits for their accept, as the engine lists it.
        if check.state == .new, !requests.contains(where: { $0.id == conversation }) {
            requests.append(FriendRequest(id: conversation, direction: .outgoing, from: check.friend, preview: nil, receivedAt: Date()))
        }
        if var person = script.people[check.friend.handle] {
            person.state = .contact
            script.people[check.friend.handle] = person
        }
        return conversation
    }

    public func addFromNearby(_ check: PassportCheck, meetCode: String) async throws -> String {
        try await step("addNearby:\(check.friend.handle)")
        requests.append(FriendRequest(id: "conversation-\(check.friend.handle)", direction: .outgoing, from: check.friend, preview: nil, receivedAt: Date()))
        return "conversation-\(check.friend.handle)"
    }

    /// The other side accepted an outgoing request (tests and captures).
    public func simulateAccepted(_ conversationID: String) {
        guard let index = requests.firstIndex(where: { $0.id == conversationID }) else { return }
        var friend = requests[index].from
        friend.conversationID = conversationID
        requests.remove(at: index)
        friends.append(friend)
        for continuation in acceptContinuations { continuation.yield(friend.id) }
    }

    public func peerAccepted(accountID: String) async -> Bool? {
        script.peerAccepted ?? (friends.contains { $0.id.lowercased() == accountID.lowercased() } ? true : nil)
    }

    public func accepts() -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        acceptContinuations.append(continuation)
        return stream
    }

    /// Someone nearby added this phone (tests and captures).
    public func simulateNearbyAdd(by friend: Friend) {
        let request = FriendRequest(id: "conversation-\(friend.handle)", direction: .incoming, from: friend, preview: nil, receivedAt: Date())
        requests.append(request)
        let scan = PassportScan(n: "nearby-\(friend.handle)", from: friend, requestID: request.id, via: .nearby)
        for continuation in scanContinuations { continuation.yield(scan) }
    }

    public func makeCodeNonce() async -> String {
        nonces += 1
        // Canonical base64url of 16 bytes, different for each draw.
        return String(format: "AAAAAAAAAAAAAAAAAA%03dA", nonces % 1000).replacingOccurrences(of: " ", with: "0")
    }

    public func scans() -> AsyncStream<PassportScan> {
        let (stream, continuation) = AsyncStream.makeStream(of: PassportScan.self)
        scanContinuations.append(continuation)
        return stream
    }

    /// Someone scanned the code on screen (tests and captures).
    public func simulateScan(by handle: String = "ana", accepted: Bool = false) {
        let friend = script.people[handle]?.friend ?? Friend(id: "00000000-0000-7000-8000-000000000099", handle: handle)
        let scan = PassportScan(n: "n\(nonces)", from: friend, requestID: accepted ? nil : "request-\(handle)")
        for continuation in scanContinuations { continuation.yield(scan) }
    }

    public func accept(_ request: FriendRequest) async throws {
        try await step("accept:\(request.id)")
        requests.removeAll { $0.id == request.id }
        if !request.isGroup {
            var friend = request.from
            friend.conversationID = request.id
            if !friends.contains(where: { $0.id == friend.id }) { friends.append(friend) }
        }
    }

    public func delete(_ request: FriendRequest) async throws {
        try await step("delete:\(request.id)")
        requests.removeAll { $0.id == request.id }
    }

    public func unblock(accountID: String) async throws {
        try await step("unblock")
        blockedAccountIDs.remove(accountID)
        for (handle, var person) in script.people where person.friend.id == accountID {
            person.friend.isBlocked = false
            person.state = .contact
            script.people[handle] = person
        }
    }

    private func clear() {
        account = .signedOut
        profile = MessagesProfile()
        requests = []
        codeFingerprint = nil
        signInMethod = nil
        unsentCount = 0
    }

    public func refreshBan() async { calls.append("refreshBan") }

    public func signOut() async throws {
        try await step("signOut")
        clear()
    }

    public func deleteAccount() async throws {
        try await step("deleteAccount")
        if script.needsReauth { throw MessagesError.reauthRequired }
        clear()
    }
}
