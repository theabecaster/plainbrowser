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
    public var profile: MessagesProfile { messages.profile }
    public var requests: [FriendRequest] { messages.requests }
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

    public func signInWithApple(_ credential: AppleCredential, inviteCode: String?) async throws {
        try await messages.signInWithApple(
            identityToken: credential.identityToken, authorizationCode: credential.authorizationCode, nonce: credential.nonce,
            inviteCode: inviteCode
        )
    }

    public func reauthenticateWithApple(_ credential: AppleCredential) async throws {
        try await messages.reauthenticateWithApple(
            identityToken: credential.identityToken, authorizationCode: credential.authorizationCode, nonce: credential.nonce
        )
    }

    public func signInForDevelopment(name: String) async throws { try await messages.signInForDevelopment(name: name) }

    public func passkeySignInBegin(_ purpose: AuthPurpose) async throws -> PasskeyChallenge {
        try await messages.passkeySignInBegin(purpose: purpose)
    }

    public func passkeySignInFinish(_ assertion: PasskeyAssertion) async throws {
        try await messages.passkeySignInFinish(
            challengeID: assertion.challengeID, credentialID: assertion.credentialID, clientDataJSON: assertion.clientDataJSON,
            authenticatorData: assertion.authenticatorData, signature: assertion.signature, userHandle: assertion.userHandle
        )
    }

    public func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        try await messages.passkeyRegisterBegin(inviteCode: inviteCode)
    }

    public func passkeyRegisterFinish(_ registration: PasskeyRegistration) async throws {
        try await messages.passkeyRegisterFinish(
            challengeID: registration.challengeID, credentialID: registration.credentialID,
            clientDataJSON: registration.clientDataJSON, attestationObject: registration.attestationObject
        )
    }

    public func checkHandle(_ handle: String) async throws -> HandleAvailability { try await messages.checkHandle(handle) }
    public func setHandle(_ handle: String) async throws { try await messages.setHandle(handle) }

    public func previewInvite(_ code: String) async throws -> InvitePreview { try await messages.previewInvite(code: code) }
    public func inviteAllowance() async throws -> InviteAllowance { try await messages.invites() }
    public func mintInvite() async throws -> Invite { try await messages.mintInvite() }

    public func setProfile(_ profile: MessagesProfile) async throws {
        try await messages.setProfile(name: profile.name, photoJPEG: profile.photoJPEG)
    }

    public func check(_ code: PassportCode, scanned: Bool) async throws -> PassportCheck {
        let check = try await messages.check(handle: code.handle, k: code.k, scanned: scanned)
        return PassportCheck(friend: check.friend, verified: check.verified, state: check.state, source: check)
    }

    public func add(_ check: PassportCheck, n: String?) async throws -> String {
        guard let source = check.source else { throw MessagesError.notAllowed }
        return try await messages.add(source, n: n)
    }

    public func makeCodeNonce() async -> String { await messages.makeCodeNonce() }

    public func scans() -> AsyncStream<PassportScan> {
        let scans = messages.scans
        return AsyncStream { continuation in
            let task = Task {
                for await scan in scans {
                    continuation.yield(PassportScan(n: scan.n, from: scan.from, requestID: scan.requestID))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func accept(_ request: FriendRequest) async throws { try await messages.accept(request) }
    public func delete(_ request: FriendRequest) async throws { try await messages.delete(request) }
    public func unblock(accountID: String) async throws { try await messages.unblock(accountID: accountID) }
    public func signOut() async { await messages.signOut() }
    public func deleteAccount() async throws { try await messages.deleteAccount() }
}
