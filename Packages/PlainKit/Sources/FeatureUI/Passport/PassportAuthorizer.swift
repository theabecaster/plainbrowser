#if os(iOS)
import AuthenticationServices
import BrowserCore
import CryptoKit
import Messages
import Soundtrack
import UIKit

/// The system's sign-in sheets (docs/messages-auth.md §4.1, §5.1): Sign in with Apple asking for
/// the name only (never the email), and platform passkeys on Plain's relying party. One request
/// at a time; a closed sheet throws `PassportFailure.cancelled`.
@MainActor
public final class PassportAuthorizer: NSObject, PassportAuthorizing {
    /// The window the sheets present over.
    public weak var anchor: UIWindow?
    private var pending: CheckedContinuation<ASAuthorization, any Error>?
    private var controller: ASAuthorizationController?

    public init(anchor: UIWindow? = nil) {
        self.anchor = anchor
    }

    private func perform(_ request: ASAuthorizationRequest, onlyLocal: Bool = false) async throws -> ASAuthorization {
        // A second request while one is up would orphan the first sheet's answer.
        guard pending == nil else { throw PassportFailure.cancelled }
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        self.controller = controller
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            if onlyLocal {
                controller.performRequests(options: .preferImmediatelyAvailableCredentials)
            } else {
                controller.performRequests()
            }
        }
    }

    private func finish(_ result: Result<ASAuthorization, any Error>) {
        let continuation = pending
        pending = nil
        controller = nil
        continuation?.resume(with: result)
    }

    public func apple(nonce: String) async throws -> AppleCredential {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = [.fullName]
        // Lowercase hex of SHA-256 over the server nonce; the raw nonce goes only to Plain's server.
        request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
        let authorization = try await perform(request)
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let token = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }),
              let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) })
        else { throw PassportFailure.signIn }
        return AppleCredential(
            identityToken: token, authorizationCode: code, nonce: nonce,
            givenName: credential.fullName?.givenName, familyName: credential.fullName?.familyName
        )
    }

    public func passkeyAssertion(_ challenge: PasskeyChallenge, onlyLocal: Bool) async throws -> PasskeyAssertion {
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: challenge.rpID)
        let request = provider.createCredentialAssertionRequest(challenge: challenge.challenge)
        request.userVerificationPreference = .required
        request.allowedCredentials = challenge.allowCredentials.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }
        let authorization = try await perform(request, onlyLocal: onlyLocal)
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            throw PassportFailure.signIn
        }
        return PasskeyAssertion(
            challengeID: challenge.challengeID, credentialID: credential.credentialID, clientDataJSON: credential.rawClientDataJSON,
            authenticatorData: credential.rawAuthenticatorData, signature: credential.signature,
            userHandle: credential.userID.isEmpty ? nil : credential.userID
        )
    }

    public func passkeyRegistration(_ challenge: PasskeyRegistrationChallenge) async throws -> PasskeyRegistration {
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: challenge.rpID)
        let request = provider.createCredentialRegistrationRequest(
            challenge: challenge.challenge, name: challenge.userName, userID: challenge.userID
        )
        request.attestationPreference = .none
        request.userVerificationPreference = .required
        request.excludedCredentials = challenge.excludeCredentials.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }
        let authorization = try await perform(request)
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject
        else { throw PassportFailure.signIn }
        return PasskeyRegistration(
            challengeID: challenge.challengeID, credentialID: credential.credentialID, clientDataJSON: credential.rawClientDataJSON,
            attestationObject: attestation
        )
    }

    public func passkeyRenamed(relyingParty: String, userID: Data, handle: String) {
        Task.detached(priority: .utility) {
            try? await ASCredentialUpdater().reportPublicKeyCredentialUpdate(
                relyingPartyIdentifier: relyingParty, userHandle: userID, newName: handle
            )
        }
    }

    public func passkeyUnknown(relyingParty: String, credentialID: Data) {
        Task.detached(priority: .utility) {
            try? await ASCredentialUpdater().reportUnknownPublicKeyCredential(
                relyingPartyIdentifier: relyingParty, credentialID: credentialID
            )
        }
    }
}

extension PassportAuthorizer: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    public func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        finish(.success(authorization))
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        // Closed by the user, or (for a local-only passkey request) nothing to offer: iOS says
        // `.canceled` for both. Anything else is a failed sign-in.
        let code = (error as? ASAuthorizationError)?.code
        finish(.failure(code == .canceled ? PassportFailure.cancelled : PassportFailure.signIn))
    }

    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        if let anchor { return anchor }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
    }
}

/// A sign-in sheet for the fixtures (Debug captures and UI tests): no system sheet, always the
/// same answer.
@MainActor
final class PassportFixtureAuthorizer: PassportAuthorizing {
    func apple(nonce: String) async throws -> AppleCredential {
        AppleCredential(identityToken: "fixture", authorizationCode: "fixture", nonce: nonce, givenName: "Abe", familyName: nil)
    }

    func passkeyAssertion(_ challenge: PasskeyChallenge, onlyLocal: Bool) async throws -> PasskeyAssertion {
        if onlyLocal { throw PassportFailure.cancelled }
        return PasskeyAssertion(
            challengeID: challenge.challengeID, credentialID: Data([1]), clientDataJSON: Data(), authenticatorData: Data(),
            signature: Data(), userHandle: nil
        )
    }

    func passkeyRegistration(_ challenge: PasskeyRegistrationChallenge) async throws -> PasskeyRegistration {
        PasskeyRegistration(challengeID: challenge.challengeID, credentialID: Data([2]), clientDataJSON: Data(), attestationObject: Data())
    }

    func passkeyRenamed(relyingParty: String, userID: Data, handle: String) {}
    func passkeyUnknown(relyingParty: String, credentialID: Data) {}
}

/// The sign-up's music (docs/research/intro-sound.md §7): the intro's soundtrack and its haptic
/// companion, on the cues made for Passport. At most one run per launch, so a second visit is
/// quiet; nothing plays when signed in.
@MainActor
final class PassportSoundtrack: PassportMusic {
    private static var playedThisLaunch = false
    private var run: IntroMusicRun?

    func offer() {
        if let run {
            run.move(to: .messages)
            return
        }
        guard !Self.playedThisLaunch || !FixedChoices.passportMusicOncePerLaunch else { return }
        Self.playedThisLaunch = true
        run = IntroMusic.begin(.messages)
    }

    func handle() { run?.move(to: .passportHandle) }
    func print() { run?.move(to: .passportPrint) }
    func stamp() { run?.accent(.stamp) }

    func resolve() {
        run?.end(.resolve)
        run = nil
    }

    func fade() {
        run?.end(.fade)
        run = nil
    }
}
#endif
