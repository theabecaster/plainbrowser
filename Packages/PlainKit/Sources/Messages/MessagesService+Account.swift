import Foundation
import MessagesCore

// Sign-in methods, Delete Account, the profile and the share-profile checks
// (docs/messages-auth.md §5, §8; docs/research/messages-share-profile.md §3 to §5).

/// What a sign-in ceremony is for (docs/messages-auth.md §4.2, §5.2).
public enum AuthPurpose: String, Hashable, Sendable {
    case signIn = "sign_in"
    case reauth
}

/// How this device signed in.
public enum SignInMethod: String, Hashable, Sendable {
    case apple, email, passkey, development
}

/// `POST /v1/auth/passkey/sign-in/begin`'s answer.
public struct PasskeyChallenge: Hashable, Sendable {
    public let challengeID: String
    public let challenge: Data
    public let rpID: String
    /// Empty for a sign-in (a discoverable credential); the account's passkeys for a reauth.
    public let allowCredentials: [Data]

    public init(challengeID: String, challenge: Data, rpID: String, allowCredentials: [Data] = []) {
        self.challengeID = challengeID
        self.challenge = challenge
        self.rpID = rpID
        self.allowCredentials = allowCredentials
    }
}

/// `POST /v1/auth/passkey/register/begin`'s answer.
public struct PasskeyRegistrationChallenge: Hashable, Sendable {
    public let challengeID: String
    public let challenge: Data
    public let rpID: String
    public let userID: Data
    public let userName: String
    public let excludeCredentials: [Data]

    public init(challengeID: String, challenge: Data, rpID: String, userID: Data, userName: String, excludeCredentials: [Data] = []) {
        self.challengeID = challengeID
        self.challenge = challenge
        self.rpID = rpID
        self.userID = userID
        self.userName = userName
        self.excludeCredentials = excludeCredentials
    }
}

/// The name and photo this account shows the people it talks to (protocol §9 `profile`). They
/// belong to the account: the engine restores them on every device that signs in (§9A).
public struct MessagesProfile: Hashable, Sendable {
    public var name: String
    public var photoJPEG: Data?
    /// The account has no profile this device can read (a replaced account key, or none ever
    /// saved) and nothing here to save: ask for the name once. Saving or declining clears it.
    public var needsName: Bool

    /// The largest photo friends take (protocol §9 `profile`): the profile screen makes its JPEG
    /// fit.
    public static let photoMaxBytes = MessagesRules.profilePhotoMaxBytes

    public init(name: String = "", photoJPEG: Data? = nil, needsName: Bool = false) {
        self.name = name
        self.photoJPEG = photoJPEG
        self.needsName = needsName
    }
}

/// A scanned or linked code, checked against the server's list and this device's pins
/// (share-profile §3's table). `add` acts on exactly this check.
public struct PersonCheck: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        /// Not a contact yet: Add.
        case new
        /// Already a contact: Message.
        case contact
        /// The same key with another device list: the choice stays with the conversation's Accept row.
        case devicesChanged
        /// A new account key waits for Accept, and the code matches it.
        case identityChanged
        /// "This code doesn't match @ben."
        case mismatch
        /// The account has not published keys yet: "@ben can't get messages yet."
        case notReady
        case blocked
    }

    public let friend: Friend
    /// The seal: the pin is, or this action will make it, `verified`.
    public let verified: Bool
    public let state: State
    /// The fence of share-profile §5.2 step 6: `add` refuses a check that is no longer current.
    let token: String

    init(friend: Friend, verified: Bool, state: State, token: String) {
        self.friend = friend
        self.verified = verified
        self.state = state
        self.token = token
    }
}

/// "@ana scanned your code." (share-profile §5.4), or "Ana wants to add you" from People Nearby.
public struct CodeScan: Hashable, Sendable {
    /// Where the `n` came from: a code this phone showed, or People Nearby (docs/research/nearby.md).
    public enum Via: Hashable, Sendable { case code, nearby }

    public let n: String
    public let from: Friend
    /// The request to accept, when the scanner is not accepted yet.
    public let requestID: String?
    public let via: Via

    public init(n: String, from: Friend, requestID: String?, via: Via = .code) {
        self.n = n
        self.from = from
        self.requestID = requestID
        self.via = via
    }
}

extension MessagesService {
    // MARK: Email (docs/messages-auth.md §4A)

    /// Sends a 6-digit code to `email`. Throws `.server(code:)` with "email_invalid",
    /// "email_send_failed" or "email_unavailable", or `.rateLimited` (a resend within 30 s).
    public func emailSignInStart(email: String) async throws { try await backend.emailSignInStart(email: email) }

    /// Signs in with the code, or makes the account when the address has none. Throws
    /// `.server(code:)` with "email_code_wrong" or "email_code_expired".
    public func emailSignInFinish(email: String, code: String) async throws {
        try await backend.emailSignInFinish(email: email, code: code)
    }

    /// Delete Account's fresh sign-in for an email account: a code to the account's address.
    public func emailReauthStart() async throws { try await backend.emailReauthStart() }
    public func emailReauthFinish(code: String) async throws { try await backend.emailReauthFinish(code: code) }

    /// Plain Dev against the dev server: the last code the server sent to `email`, so the
    /// simulator can finish without a mailbox. Throws `.notAllowed` elsewhere.
    public func developmentEmailCode(email: String) async throws -> String {
        try await backend.developmentEmailCode(email: email)
    }

    // MARK: Passkeys (docs/messages-auth.md §5)

    public func passkeySignInBegin(purpose: AuthPurpose = .signIn) async throws -> PasskeyChallenge {
        try await backend.passkeySignInBegin(purpose: purpose)
    }

    /// Finishes a passkey sign-in, or a reauth when the challenge was begun for one. Throws
    /// `.server(code:)` with auth §10's code, for example "passkey_unknown".
    public func passkeySignInFinish(
        challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data,
        userHandle: Data?
    ) async throws {
        try await backend.passkeySignInFinish(
            challengeID: challengeID, credentialID: credentialID, clientDataJSON: clientDataJSON,
            authenticatorData: authenticatorData, signature: signature, userHandle: userHandle
        )
    }

    /// Begins creating an account with a passkey. Throws `.inviteRequired` or `.inviteInvalid`.
    public func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        try await backend.passkeyRegisterBegin(inviteCode: inviteCode)
    }

    public func passkeyRegisterFinish(
        challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data
    ) async throws {
        try await backend.passkeyRegisterFinish(
            challengeID: challengeID, credentialID: credentialID, clientDataJSON: clientDataJSON,
            attestationObject: attestationObject
        )
    }

    // MARK: Delete Account (docs/messages-auth.md §8)

    /// Deletes the account on the server, then Messages' data and keys on this device. Throws
    /// `.reauthRequired` when the last sign-in is older than 5 minutes: reauthenticate, then call again.
    public func deleteAccount() async throws { try await backend.deleteAccount() }

    /// The Apple nonce for a purpose; `appleNonce()` is `.signIn`.
    public func appleNonce(purpose: AuthPurpose) async throws -> String { try await backend.appleNonce(purpose: purpose) }

    public func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) async throws {
        try await backend.reauthenticateWithApple(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce)
    }

    // MARK: Profile

    /// Sets the name and photo, saves them to the account (protocol §9A) and sends the name to
    /// accepted conversations. The empty name clears it. Works from the sign-in on: before the
    /// account's keys exist, the engine keeps it and saves it once they do.
    public func setProfile(name: String, photoJPEG: Data?) async throws {
        try await backend.setProfile(MessagesProfile(name: name, photoJPEG: photoJPEG))
    }

    /// Not Now on the name step (`profile.needsName`): it is not asked again on this device.
    public func declineProfileName() async { await backend.declineProfileName() }

    // MARK: Share profile (docs/research/messages-share-profile.md)

    /// Looks a code's handle up and applies share-profile §3's trust table. `k` is the code's 22
    /// characters, or nil; `scanned` is true only for Plain's own scanner. Nothing is pinned
    /// here. Throws `.notFound` (no such handle, or a deleted account), `.offline`, `.rateLimited`.
    public func check(handle: String, k: String?, scanned: Bool) async throws -> PersonCheck {
        try await backend.check(handle: handle, k: k, scanned: scanned)
    }

    /// Acts on a check: pins per the trust table, opens the DM (creating it when new) and, for a
    /// scan that carried `n`, queues `met`. Returns the conversation id. Throws `.notAllowed` for
    /// a check that is refused or no longer current.
    public func add(_ check: PersonCheck, n: String?) async throws -> String {
        try await backend.add(check, n: n)
    }

    /// Makes a live `n` for a code this device is about to draw (share-profile §5.1): 22
    /// characters, live 10 minutes, at most 4 at once, memory only.
    public func makeCodeNonce() async -> String { await backend.makeCodeNonce() }
    /// People Nearby: this phone's meet code for its published id (`NearbyCard.meetCode`). An
    /// Add from someone who found it carries the code, and shows here live (`scans`, `.nearby`).
    public func allowNearbyMeetCode(_ code: String) async { await backend.allowNearbyMeetCode(code) }
    /// The account id (lowercase) of each person who accepts this account's request, live.
    public var accepts: AsyncStream<String> { backend.accepts() }
    /// Whether the person accepted this account's DM: true, false (still a request on their side),
    /// nil (no DM, or no answer).
    public func peerAccepted(accountID: String) async -> Bool? { await backend.peerAccepted(accountID: accountID) }
    /// Add from People Nearby: as `add`, and the person's phone is told live (`met` with their
    /// meet code). Never verified: a network can be relayed, a code on a screen can't.
    public func addFromNearby(_ check: PersonCheck, meetCode: String) async throws -> String {
        try await backend.addFromNearby(check, meetCode: meetCode)
    }

    /// Someone scanned a code this device showed while its `n` was live. One stream per call.
    public var scans: AsyncStream<CodeScan> { backend.scans() }
}
