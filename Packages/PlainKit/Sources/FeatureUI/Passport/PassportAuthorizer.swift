#if os(iOS)
import AuthenticationServices
import BrowserCore
import CryptoKit
import Messages
import Soundtrack
import UIKit

/// The system's sign-in sheet (docs/messages-auth.md §4.1): Sign in with Apple asking for the
/// name only (never the email). One request at a time; a closed sheet throws
/// `PassportFailure.cancelled`.
@MainActor
public final class PassportAuthorizer: NSObject, PassportAuthorizing {
    /// The window the sheets present over.
    public weak var anchor: UIWindow?
    private var pending: CheckedContinuation<ASAuthorization, any Error>?
    private var controller: ASAuthorizationController?

    public init(anchor: UIWindow? = nil) {
        self.anchor = anchor
    }

    private func perform(_ request: ASAuthorizationRequest) async throws -> ASAuthorization {
        // A second request while one is up would orphan the first sheet's answer.
        guard pending == nil else { throw PassportFailure.cancelled }
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        self.controller = controller
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            controller.performRequests()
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
        var made = AppleCredential(
            identityToken: token, authorizationCode: code, nonce: nonce,
            givenName: credential.fullName?.givenName, familyName: credential.fullName?.familyName
        )
        made.user = credential.user
        return made
    }

}

extension PassportAuthorizer: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    public func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        finish(.success(authorization))
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        // Closed by the user. Anything else is a failed sign-in.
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
