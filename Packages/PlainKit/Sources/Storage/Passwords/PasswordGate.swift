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
    /// A password that is empty or not text, or a username or password longer than Plain keeps.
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
    /// One ask, not yet on screen. The store holds it from before it starts until its answer
    /// is in, so a lock can take it down at any point in between.
    func makeAsk() -> any PasswordAsk
}

/// One ask of who is holding the phone.
public protocol PasswordAsk: Sendable {
    /// Asks, showing `reason`. An ask that was cancelled, before or while it shows, answers
    /// `.cancelled` and never anything better.
    func run(reason: String) async -> Result<Void, PasswordStoreError>
    /// Takes the ask down, or stops it from ever showing. From any thread.
    func cancel()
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

    /// Internal: a value made outside the store names no grant and opens nothing.
    init(purpose: Purpose) {
        self.purpose = purpose
        token = UUID()
    }
}

/// The scripted stand-in for Face ID, for tests and isolated runs.
public final class ScriptedPasswordAuthenticator: PasswordAuthenticating, @unchecked Sendable {
    public typealias Hook = @Sendable () async -> Void

    private let lock = NSLock()
    private var hasPasscode: Bool
    private var answer: Result<Void, PasswordStoreError>
    private var asked: [String] = []
    private var cancels = 0
    private var beforeAsk: Hook?
    private var beforeAnswer: Hook?
    private var answersWhenCancelled = false

    public init(hasPasscode: Bool = true, answer: Result<Void, PasswordStoreError> = .success(())) {
        self.hasPasscode = hasPasscode
        self.answer = answer
    }

    /// Every reason an ask came on screen with, in order.
    public var asks: [String] { lock.withLock { asked } }
    /// How many asks were cancelled, shown or not.
    public var cancelledAsks: Int { lock.withLock { cancels } }

    public func set(hasPasscode: Bool) { lock.withLock { self.hasPasscode = hasPasscode } }
    public func set(answer: Result<Void, PasswordStoreError>) { lock.withLock { self.answer = answer } }
    /// Runs after the store made the ask and before it comes on screen.
    public func set(beforeAsk: Hook?) { lock.withLock { self.beforeAsk = beforeAsk } }
    /// Runs while the ask is on screen, before its answer.
    public func set(beforeAnswer: Hook?) { lock.withLock { self.beforeAnswer = beforeAnswer } }
    /// A cancelled ask gives its scripted answer anyway: a yes that raced the cancel. The store
    /// must not take that yes.
    public func set(answersWhenCancelled: Bool) { lock.withLock { self.answersWhenCancelled = answersWhenCancelled } }

    public func canAuthenticate() -> Bool { lock.withLock { hasPasscode } }

    public func makeAsk() -> any PasswordAsk { Ask(owner: self) }

    private final class Ask: PasswordAsk, @unchecked Sendable {
        private let owner: ScriptedPasswordAuthenticator
        private let lock = NSLock()
        private var cancelled = false

        init(owner: ScriptedPasswordAuthenticator) {
            self.owner = owner
        }

        private var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            let first = lock.withLock { () -> Bool in
                defer { cancelled = true }
                return !cancelled
            }
            if first { owner.lock.withLock { owner.cancels += 1 } }
        }

        func run(reason: String) async -> Result<Void, PasswordStoreError> {
            await owner.lock.withLock { owner.beforeAsk }?()
            if isCancelled, !(owner.lock.withLock { owner.answersWhenCancelled }) { return .failure(.cancelled) }
            let hook = owner.lock.withLock { () -> Hook? in
                owner.asked.append(reason)
                return owner.beforeAnswer
            }
            await hook?()
            // The answer as the script stands now: a hook may have changed it while the ask was up.
            let (races, result): (Bool, Result<Void, PasswordStoreError>) = owner.lock.withLock {
                (owner.answersWhenCancelled, owner.hasPasscode ? owner.answer : .failure(.noPasscode))
            }
            return isCancelled && !races ? .failure(.cancelled) : result
        }
    }
}

#if canImport(LocalAuthentication)
/// The real ask: Face ID, Touch ID or Optic ID, else the passcode
/// (`.deviceOwnerAuthentication`). A fresh context for every ask, so one yes is never used twice.
/// Internal: only `PasswordStore.make` hands it out, and never to an isolated test run.
struct DeviceOwnerAuthenticator: PasswordAuthenticating {
    func canAuthenticate() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    func makeAsk() -> any PasswordAsk { Ask() }

    /// `LAContext` may be used and invalidated from any thread (Apple, LocalAuthentication).
    private final class Ask: PasswordAsk, @unchecked Sendable {
        private let context = LAContext()

        init() {
            // No grace period: a Face ID from a moment ago (the unlock, another fill) does not count.
            context.touchIDAuthenticationAllowableReuseDuration = 0
        }

        /// The system's sheet comes down; a context invalidated before it showed never shows.
        func cancel() {
            context.invalidate()
        }

        func run(reason: String) async -> Result<Void, PasswordStoreError> {
            do {
                let passed = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
                return passed ? .success(()) : .failure(.notAuthenticated)
            } catch let error as LAError {
                switch error.code {
                case .userCancel, .systemCancel, .appCancel, .invalidContext: return .failure(.cancelled)
                case .passcodeNotSet: return .failure(.noPasscode)
                default: return .failure(.notAuthenticated)
                }
            } catch {
                return .failure(.notAuthenticated)
            }
        }
    }
}
#endif
