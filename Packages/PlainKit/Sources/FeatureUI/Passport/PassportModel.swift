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

    public init(identityToken: String, authorizationCode: String, nonce: String, givenName: String? = nil, familyName: String? = nil) {
        self.identityToken = identityToken
        self.authorizationCode = authorizationCode
        self.nonce = nonce
        self.givenName = givenName
        self.familyName = familyName
    }
}

/// A passkey assertion, as the system sheet returns it (docs/messages-auth.md §5.4).
public nonisolated struct PasskeyAssertion: Sendable, Equatable {
    public var challengeID: String
    public var credentialID: Data
    public var clientDataJSON: Data
    public var authenticatorData: Data
    public var signature: Data
    public var userHandle: Data?
}

/// A new passkey, as the system sheet returns it (docs/messages-auth.md §5.3).
public nonisolated struct PasskeyRegistration: Sendable, Equatable {
    public var challengeID: String
    public var credentialID: Data
    public var clientDataJSON: Data
    public var attestationObject: Data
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
    public var n: String
    public var from: Friend
    /// The request to accept, when the scanner is not accepted yet.
    public var requestID: String?
    public var id: String { n }

    public init(n: String, from: Friend, requestID: String?) {
        self.n = n
        self.from = from
        self.requestID = requestID
    }
}

/// Why something in Passport did not happen, in the words the screen uses
/// (docs/messages-auth.md §10, docs/research/messages-placement.md §5).
public nonisolated enum PassportFailure: Error, Sendable, Equatable {
    /// The phone has no connection.
    case offline
    /// The server did not answer.
    case unreachable
    case rateLimited
    /// A refused token, credential or challenge: "Couldn't sign in."
    case signIn
    case inviteRequired
    case inviteInvalid
    case banned
    case updateRequired
    case reauthRequired
    case handle(HandleProblem)
    case notFound
    case notAllowed
    case inviteLimit
    /// The user closed the system sheet. Nothing is shown.
    case cancelled

    /// The one line shown where it happened; nil shows nothing.
    public var line: String? {
        switch self {
        case .offline: "You're offline."
        case .unreachable: "Messages can't be reached right now."
        case .rateLimited: "Try again later."
        case .signIn, .reauthRequired, .notAllowed, .notFound: "Couldn't sign in."
        case .inviteRequired: nil
        case .inviteInvalid: "That invite code doesn't work."
        case .banned: "This account can't use Messages."
        case .updateRequired: "Update Plain to use Messages."
        case .handle(let problem): problem.line
        case .inviteLimit: "You can't invite friends right now."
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
        case .inviteRequired: self = .inviteRequired
        case .inviteInvalid: self = .inviteInvalid
        case .notFound: self = .notFound
        case .notAllowed: self = .notAllowed
        case .rateLimited: self = .rateLimited
        case .updateRequired: self = .updateRequired
        case .banned: self = .banned
        case .reauthRequired: self = .reauthRequired
        case .server(let code) where code == "invite_limit": self = .inviteLimit
        case .notSignedIn, .tooLate, .tooLong, .server: self = .signIn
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
    var profile: MessagesProfile { get }
    var requests: [FriendRequest] { get }
    /// `k` of this account's key (22 base64url characters); nil before the keys are published.
    var codeFingerprint: String? { get }
    var signInMethod: SignInMethod? { get }
    /// Messages still waiting to send: Sign Out's confirmation names them.
    var unsentCount: Int { get }
    /// Plain Dev against the dev server only: an account without Apple, for the simulator.
    var allowsDevelopmentSignIn: Bool { get }

    func appleNonce(_ purpose: AuthPurpose) async throws -> String
    /// Throws `.inviteRequired` for a new account behind the gate: call again with the code.
    func signInWithApple(_ credential: AppleCredential, inviteCode: String?) async throws
    func reauthenticateWithApple(_ credential: AppleCredential) async throws
    func signInForDevelopment(name: String) async throws

    func passkeySignInBegin(_ purpose: AuthPurpose) async throws -> PasskeyChallenge
    func passkeySignInFinish(_ assertion: PasskeyAssertion) async throws
    func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge
    func passkeyRegisterFinish(_ registration: PasskeyRegistration) async throws

    func checkHandle(_ handle: String) async throws -> HandleAvailability
    func setHandle(_ handle: String) async throws

    func previewInvite(_ code: String) async throws -> InvitePreview
    func inviteAllowance() async throws -> InviteAllowance
    func mintInvite() async throws -> Invite

    func setProfile(_ profile: MessagesProfile) async throws

    func check(_ code: PassportCode, scanned: Bool) async throws -> PassportCheck
    /// Pins, opens (or creates) the DM and returns its conversation id.
    func add(_ check: PassportCheck, n: String?) async throws -> String
    /// A live one-time number for a code about to be drawn.
    func makeCodeNonce() async -> String
    func scans() -> AsyncStream<PassportScan>

    func accept(_ request: FriendRequest) async throws
    func delete(_ request: FriendRequest) async throws
    func unblock(accountID: String) async throws

    func signOut() async
    /// Throws `.reauthRequired` when the sign-in is not fresh: reauthenticate, then call again.
    func deleteAccount() async throws
}

// MARK: - The fixture

/// A scripted Passport service: unit tests, previews and the Debug `-PlainPassport` captures.
/// In memory only; it never reaches a network or a Keychain.
@MainActor
@Observable
public final class PassportFixtureService: PassportService {
    /// What the fixture answers. Change it before or between calls.
    public struct Script {
        /// A new account needs this code (nil: the gate is off).
        public var inviteCode: String? = "PASSPART2026"
        public var inviter: String? = "ana"
        public var takenHandles: Set<String> = ["ana", "ben", "leo", "admin"]
        /// Thrown by the next call of any kind, once.
        public var nextFailure: MessagesError?
        /// Every call waits this long first (a slow network, for the captures).
        public var delay: Duration = .zero
        /// The sign-in is an existing account's: it comes back with its handle.
        public var existingHandle: String?
        public var allowance = InviteAllowance(validCount: 1, canMint: true)
        /// People a check finds, by handle.
        public var people: [String: PassportCheck] = [:]
        /// Delete Account asks for a fresh sign-in first.
        public var needsReauth = true
        public var passkeyExists = false
        public init() {}
    }

    public var script = Script()
    public private(set) var account: MessagesAccountState
    public private(set) var profile = MessagesProfile()
    public private(set) var requests: [FriendRequest] = []
    public private(set) var codeFingerprint: String?
    public private(set) var signInMethod: SignInMethod?
    public var unsentCount = 0
    public var allowsDevelopmentSignIn = true
    /// The calls made, in order, for the tests.
    public private(set) var calls: [String] = []

    @ObservationIgnored private var scanContinuations: [AsyncStream<PassportScan>.Continuation] = []
    @ObservationIgnored private var nonces = 0
    @ObservationIgnored private var minted = 0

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
    }

    /// A signed-in fixture, as the captures show it.
    public static func signedIn(handle: String = "abe", name: String = "Abe", number: Int = 4213) -> PassportFixtureService {
        let account = MessagesAccount(id: "00000000-0000-7000-8000-000000000001", handle: handle, memberNumber: number, createdAt: created)
        let service = PassportFixtureService(account: .ready(account))
        service.profile = MessagesProfile(name: name)
        service.signInMethod = .apple
        service.requests = [
            FriendRequest(
                id: "00000000-0000-7000-8000-000000000101", direction: .incoming,
                from: Friend(id: "00000000-0000-7000-8000-000000000004", handle: "leo"), preview: "Hey, it's Leo from the climbing gym.",
                receivedAt: created.addingTimeInterval(3600)
            ),
        ]
        return service
    }

    private func step(_ name: String) async throws {
        calls.append(name)
        if script.delay > .zero { try? await Task.sleep(for: script.delay) }
        if let failure = script.nextFailure {
            script.nextFailure = nil
            throw failure
        }
    }

    private func signIn(_ method: SignInMethod, inviteCode: String?) throws {
        let handle = script.existingHandle
        if handle == nil, let needed = script.inviteCode {
            guard let inviteCode else { throw MessagesError.inviteRequired }
            guard InviteCode.normalize(inviteCode) == needed else { throw MessagesError.inviteInvalid }
        }
        let account = MessagesAccount(id: "00000000-0000-7000-8000-000000000001", handle: handle, memberNumber: 4213, createdAt: Self.created)
        signInMethod = method
        if handle == nil {
            self.account = .needsHandle(account)
        } else {
            self.account = .ready(account)
            codeFingerprint = Self.fingerprint
        }
    }

    public func appleNonce(_ purpose: AuthPurpose) async throws -> String {
        try await step("appleNonce:\(purpose.rawValue)")
        return "fixture-nonce"
    }

    public func signInWithApple(_ credential: AppleCredential, inviteCode: String?) async throws {
        try await step("signInWithApple:\(inviteCode ?? "-")")
        try signIn(.apple, inviteCode: inviteCode)
    }

    public func reauthenticateWithApple(_ credential: AppleCredential) async throws {
        try await step("reauthApple")
        script.needsReauth = false
    }

    public func signInForDevelopment(name: String) async throws {
        try await step("signInForDevelopment")
        try signIn(.development, inviteCode: script.inviteCode)
    }

    public func passkeySignInBegin(_ purpose: AuthPurpose) async throws -> PasskeyChallenge {
        try await step("passkeySignInBegin:\(purpose.rawValue)")
        return PasskeyChallenge(challengeID: "c1", challenge: Data(repeating: 1, count: 32), rpID: PassportEnvironment.dev.relyingParty)
    }

    public func passkeySignInFinish(_ assertion: PasskeyAssertion) async throws {
        try await step("passkeySignInFinish")
        if assertion.challengeID == "reauth" || signInMethod != nil {
            script.needsReauth = false
            return
        }
        guard script.passkeyExists else { throw MessagesError.server(code: "passkey_unknown") }
        if script.existingHandle == nil { script.existingHandle = "abe" }
        try signIn(.passkey, inviteCode: nil)
    }

    public func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        try await step("passkeyRegisterBegin:\(inviteCode ?? "-")")
        if let needed = script.inviteCode {
            guard let inviteCode else { throw MessagesError.inviteRequired }
            guard InviteCode.normalize(inviteCode) == needed else { throw MessagesError.inviteInvalid }
        }
        return PasskeyRegistrationChallenge(
            challengeID: "r1", challenge: Data(repeating: 2, count: 32), rpID: PassportEnvironment.dev.relyingParty,
            userID: Data(repeating: 3, count: 16), userName: "Plain"
        )
    }

    public func passkeyRegisterFinish(_ registration: PasskeyRegistration) async throws {
        try await step("passkeyRegisterFinish")
        try signIn(.passkey, inviteCode: script.inviteCode)
    }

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
        self.account = .ready(account)
        codeFingerprint = Self.fingerprint
    }

    public func previewInvite(_ code: String) async throws -> InvitePreview {
        try await step("previewInvite")
        guard InviteCode.normalize(code) == script.inviteCode else { throw MessagesError.notFound }
        return .valid(inviterHandle: script.inviter)
    }

    public func inviteAllowance() async throws -> InviteAllowance {
        try await step("inviteAllowance")
        return script.allowance
    }

    public func mintInvite() async throws -> Invite {
        try await step("mintInvite")
        guard script.allowance.canMint else { throw MessagesError.server(code: "invite_limit") }
        minted += 1
        return Invite(id: "invite-\(minted)", code: "7KQ2M9XB4T0\(minted % 10)", url: nil, expiresAt: Date().addingTimeInterval(7 * 24 * 3600))
    }

    public func setProfile(_ profile: MessagesProfile) async throws {
        try await step("setProfile")
        self.profile = profile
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
        if var person = script.people[check.friend.handle] {
            person.state = .contact
            script.people[check.friend.handle] = person
        }
        return "conversation-\(check.friend.handle)"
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
    }

    public func delete(_ request: FriendRequest) async throws {
        try await step("delete:\(request.id)")
        requests.removeAll { $0.id == request.id }
    }

    public func unblock(accountID: String) async throws {
        try await step("unblock")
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

    public func signOut() async {
        calls.append("signOut")
        if script.delay > .zero { try? await Task.sleep(for: script.delay) }
        clear()
    }

    public func deleteAccount() async throws {
        try await step("deleteAccount")
        if script.needsReauth { throw MessagesError.reauthRequired }
        clear()
    }
}
