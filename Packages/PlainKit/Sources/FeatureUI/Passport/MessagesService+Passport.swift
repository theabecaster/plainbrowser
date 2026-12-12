import BrowserCore
import Foundation
import Messages
import Observation

/// Passport's seam over the engine: every call goes to `MessagesService`, which owns the
/// session, the keys and the network. The observable properties read the service's own, so the
/// screens follow them.
@MainActor
@Observable
public final class MessagesPassportService: PassportService {
    @ObservationIgnored private let messages: MessagesService
    @ObservationIgnored private let environment: PassportEnvironment

    public init(_ messages: MessagesService, environment: PassportEnvironment = .current()) {
        self.messages = messages
        self.environment = environment
    }

    public var account: MessagesAccountState { messages.account }
    public var bannedRule: Int? { messages.bannedRule }
    public var profile: MessagesProfile { messages.profile }
    public var requests: [FriendRequest] { messages.requests }
    public var friends: [Friend] { messages.friends }
    public var blockedAccountIDs: Set<String> { messages.blockedAccountIDs }
    public var codeFingerprint: String? { messages.codeFingerprint }
    public var signInMethod: SignInMethod? { messages.signInMethod }
    public var unsentCount: Int { messages.unsentCount }

    /// Debug builds of Plain Dev only (the dev server refuses it elsewhere), and the fixtures.
    public var allowsDevelopmentSignIn: Bool {
        #if DEBUG
        environment.isDev || MessagesService.wantsFixtures
        #else
        false
        #endif
    }

    public func appleNonce(_ purpose: AuthPurpose) async throws -> String {
        try await messages.appleNonce(purpose: purpose)
    }

    public func signInWithApple(_ credential: AppleCredential) async throws {
        try await messages.signInWithApple(
            identityToken: credential.identityToken, authorizationCode: credential.authorizationCode, nonce: credential.nonce,
            inviteCode: nil, name: credential.fullName
        )
    }

    public func reauthenticateWithApple(_ credential: AppleCredential) async throws {
        try await messages.reauthenticateWithApple(
            identityToken: credential.identityToken, authorizationCode: credential.authorizationCode, nonce: credential.nonce
        )
    }

    public func signInForDevelopment(name: String) async throws { try await messages.signInForDevelopment(name: name) }

    public func emailSignInStart(email: String) async throws { try await messages.emailSignInStart(email: email) }
    public func emailSignInFinish(email: String, code: String) async throws {
        try await messages.emailSignInFinish(email: email, code: code)
    }
    public func emailReauthStart() async throws { try await messages.emailReauthStart() }
    public func emailReauthFinish(code: String) async throws { try await messages.emailReauthFinish(code: code) }
    public func developmentEmailCode(email: String) async throws -> String { try await messages.developmentEmailCode(email: email) }

    public func checkHandle(_ handle: String) async throws -> HandleAvailability { try await messages.checkHandle(handle) }
    public func setHandle(_ handle: String) async throws { try await messages.setHandle(handle) }

    public func setProfile(_ profile: MessagesProfile) async throws {
        try await messages.setProfile(name: profile.name, photoJPEG: profile.photoJPEG)
    }

    public func declineProfileName() async { await messages.declineProfileName() }

    public func check(_ code: PassportCode, scanned: Bool) async throws -> PassportCheck {
        let check = try await messages.check(handle: code.handle, k: code.k, scanned: scanned)
        return PassportCheck(friend: check.friend, verified: check.verified, state: check.state, source: check)
    }

    public func add(_ check: PassportCheck, n: String?) async throws -> String {
        guard let source = check.source else { throw MessagesError.notAllowed }
        return try await messages.add(source, n: n)
    }

    public func addFromNearby(_ check: PassportCheck, meetCode: String) async throws -> String {
        guard let source = check.source else { throw MessagesError.notAllowed }
        return try await messages.addFromNearby(source, meetCode: meetCode)
    }

    public func makeCodeNonce() async -> String { await messages.makeCodeNonce() }

    public func scans() -> AsyncStream<PassportScan> {
        let scans = messages.scans
        return AsyncStream { continuation in
            let task = Task {
                for await scan in scans {
                    continuation.yield(PassportScan(n: scan.n, from: scan.from, requestID: scan.requestID, via: scan.via == .nearby ? .nearby : .code))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func accepts() -> AsyncStream<String> { messages.accepts }
    public func peerAccepted(accountID: String) async -> Bool? { await messages.peerAccepted(accountID: accountID) }

    public func accept(_ request: FriendRequest) async throws { try await messages.accept(request) }
    public func delete(_ request: FriendRequest) async throws { try await messages.delete(request) }
    public func unblock(accountID: String) async throws { try await messages.unblock(accountID: accountID) }
    public func signOut() async throws { try await messages.signOut() }
    public func refreshBan() async { _ = try? await messages.banRule() }
    public func deleteAccount() async throws { try await messages.deleteAccount() }

    public var setupStep: MessagesSetupStep { messages.setupStep }
    public var joinAvailability: JoinAvailability { messages.joinAvailability }
    public var joinCode: JoinCodeState { messages.joinCode }
    public var pendingJoins: [PendingJoin] { messages.pendingJoins }
    public var setupProblem: SetupProblem? { messages.setupProblem }
    public var holdsJoinedKey: Bool { messages.holdsJoinedKey }
    public func refreshJoinAvailability() { messages.refreshJoinAvailability() }
    public func startJoinCode(isPad: Bool) { messages.startJoinCode(isPad: isPad) }
    public func stopJoinCode() { messages.stopJoinCode() }
    public func refreshLiveJoins() { messages.refreshLiveJoins() }
    public func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest { try await messages.inspectJoin(text: text) }
    public func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome { try await messages.allowJoin(request) }
    public func replaceAccountKey() async throws { try await messages.replaceAccountKey() }
    public func retrySetup() { messages.retrySetup() }
    public var sessionEnd: MessagesSessionEnd? { messages.sessionEnd }
    public func clearSessionEnd() { messages.clearSessionEnd() }
    public func confirmAccountSwitch() async throws { try await messages.confirmAccountSwitch() }
    public func cancelAccountSwitch() async { await messages.cancelAccountSwitch() }
}
