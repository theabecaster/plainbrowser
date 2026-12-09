import BrowserCore
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// Why the password store could not do what was asked. No case carries a site, a username or a
/// password: an error can be logged or shown without telling anything.
public enum PasswordStoreError: Error, Equatable, Sendable {
    /// The user said no to Face ID, Touch ID or the passcode, or it was taken away (a call, the
    /// app leaving, the store locking while the system asked).
    case cancelled
    /// Face ID, Touch ID and the passcode all failed.
    case notAuthenticated
    /// The device has no passcode: nothing is kept or read (`FixedChoices.passwordsNeedPasscode`).
    case noPasscode
    /// The unlock is not good for this: used already, for another login or another purpose, too
    /// old, or from before the store locked.
    case locked
    case notFound
    /// A login with this site and username is already saved.
    case exists
    /// As many as Plain keeps (`FixedChoices.passwordsLimit`). Saved logins are never dropped to
    /// make room, and one that arrived from another device past the limit stays.
    case full
    /// An empty password, or a username or password longer than Plain keeps.
    case invalid
    /// A newer Plain wrote this login in a form this build can't read: it is listed, never
    /// filled, never written over.
    case newerFormat
    /// The item's bytes are not a saved login. Never written over without the user's say.
    case damaged
    case keychain(Int32)
}

/// Who asks the person holding the phone (docs/research/passwords-design.md, "The lock"). A seam:
/// the real one is `DeviceOwnerAuthenticator`; tests and isolated runs script the answer.
public protocol PasswordAuthenticating: Sendable {
    /// Whether iOS can ask at all: the device has a passcode.
    func canAuthenticate() -> Bool
    /// Asks, showing `reason`. Blocks nothing: the answer comes when the person gave it.
    func authenticate(reason: String) async -> Result<Void, PasswordStoreError>
}

/// What a password leaves the store for. Only the store makes one, only after the system said
/// the person holding the phone is its owner, and the store checks each against its own record:
/// a copy, a kept one or one made up is worth nothing.
public struct PasswordUnlock: Sendable, Hashable {
    public enum Purpose: Sendable, Hashable {
        /// Read one login's password, once: a fill.
        case fill(LoginID)
        /// Replace one login's password, once: the Update offer.
        case change(LoginID)
        /// The Passwords screen: list, read, change, rename, delete, until it locks.
        case manage
    }

    public let purpose: Purpose
    let token: UUID

    fileprivate init(purpose: Purpose) {
        self.purpose = purpose
        token = UUID()
    }

    /// The only place an unlock is made.
    static func mint(_ purpose: Purpose) -> PasswordUnlock {
        PasswordUnlock(purpose: purpose)
    }
}

/// The scripted stand-in for Face ID, for tests and isolated runs.
public final class ScriptedPasswordAuthenticator: PasswordAuthenticating, @unchecked Sendable {
    private let lock = NSLock()
    private var hasPasscode: Bool
    private var answer: Result<Void, PasswordStoreError>
    private var asked: [String] = []
    private var beforeAnswer: (@Sendable () async -> Void)?

    public init(hasPasscode: Bool = true, answer: Result<Void, PasswordStoreError> = .success(())) {
        self.hasPasscode = hasPasscode
        self.answer = answer
    }

    /// Every reason asked with, in order.
    public var asks: [String] { lock.withLock { asked } }

    public func set(hasPasscode: Bool) { lock.withLock { self.hasPasscode = hasPasscode } }
    public func set(answer: Result<Void, PasswordStoreError>) { lock.withLock { self.answer = answer } }
    /// Runs while the ask is up, before the answer: what happens while Face ID is on screen.
    public func set(beforeAnswer: (@Sendable () async -> Void)?) { lock.withLock { self.beforeAnswer = beforeAnswer } }

    public func canAuthenticate() -> Bool { lock.withLock { hasPasscode } }

    public func authenticate(reason: String) async -> Result<Void, PasswordStoreError> {
        let (work, result): ((@Sendable () async -> Void)?, Result<Void, PasswordStoreError>) = lock.withLock {
            asked.append(reason)
            return (beforeAnswer, hasPasscode ? answer : .failure(.noPasscode))
        }
        await work?()
        return result
    }
}

#if canImport(LocalAuthentication)
/// The real ask: Face ID, Touch ID or Optic ID, else the passcode
/// (`.deviceOwnerAuthentication`). A fresh context each time, so one yes is never used twice.
public struct DeviceOwnerAuthenticator: PasswordAuthenticating {
    public init() {}

    public func canAuthenticate() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    public func authenticate(reason: String) async -> Result<Void, PasswordStoreError> {
        let context = LAContext()
        // No grace period: a Face ID from a moment ago (the unlock, another fill) does not count.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        do {
            let passed = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return passed ? .success(()) : .failure(.notAuthenticated)
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel: return .failure(.cancelled)
            case .passcodeNotSet: return .failure(.noPasscode)
            default: return .failure(.notAuthenticated)
            }
        } catch {
            return .failure(.notAuthenticated)
        }
    }
}
#endif
