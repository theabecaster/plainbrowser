#if canImport(UIKit)
import BrowserCore
import Foundation
import LocalAuthentication
import PerfSignposts

/// The one way Plain asks for the device's owner: Face ID, Touch ID or Optic ID, falling back to
/// the passcode. The private lock (`PrivateLock`) and hidden messages (`HiddenMessages`) both ask
/// through it but never share an answer (docs/decisions.md, "Hidden messages").
@MainActor
public final class DeviceOwner {
    public enum Outcome: Sendable { case confirmed, cancelled, failed }

    public static let shared = DeviceOwner()

    #if DEBUG
    /// `-PlainPrivateLock faceID|touchID|opticID|none|system|noPasscode` (test runs): Plain behaves as
    /// on a device with that enrolled and a passcode (`system`: the device itself asks; `noPasscode`:
    /// no passcode is set). `-PlainPrivateLockAnswer fail|cancel|unlock` lists the answers the asks
    /// get, in turn, the last one repeating (`cancel,unlock`); with none given, every ask confirms.
    /// The private lock and hidden messages take from the same queue, in the order they ask.
    private let debugBiometry: PrivateLockBiometry?
    private var debugAnswers: [Outcome]
    private let debugLacksPasscode: Bool
    private let debugAsksSystem: Bool
    #endif

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        #if DEBUG
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        debugLacksPasscode = value(after: "-PlainPrivateLock") == "noPasscode"
        debugAsksSystem = value(after: "-PlainPrivateLock") == "system"
        debugBiometry = value(after: "-PlainPrivateLock").flatMap(PrivateLockBiometry.init(rawValue:))
        debugAnswers = (value(after: "-PlainPrivateLockAnswer") ?? "").split(separator: ",").map { answer in
            switch answer {
            case "fail": .failed
            case "cancel": .cancelled
            default: .confirmed
            }
        }
        #endif
    }

    private var isTestRun: Bool {
        #if DEBUG
        if debugAsksSystem { return false }
        #endif
        return TestIsolation.isActive
    }

    /// Whether the device can ask at all (a passcode is set), and what it asks with. Read it each
    /// time: Face ID can be turned off for Plain at any moment.
    public func availability() -> (canAsk: Bool, biometry: PrivateLockBiometry) {
        #if DEBUG
        if let debugBiometry { return (true, debugBiometry) }
        if debugLacksPasscode { return (false, .none) }
        #endif
        // A test run never asks for the owner's face or passcode: only `-PlainPrivateLock` asks.
        if isTestRun { return (false, .none) }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return (false, .none) }
        // Enrolled and usable now; else the passcode asks.
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return (true, .none) }
        return switch context.biometryType {
        case .faceID: (true, .faceID)
        case .touchID: (true, .touchID)
        case .opticID: (true, .opticID)
        default: (true, .none)
        }
    }

    /// The device has no passcode at all, so a cover is only a cover (hidden messages show on a tap).
    /// When asking is unavailable for any other reason, hidden messages ask anyway and stay covered
    /// when it fails.
    public func lacksPasscode() -> Bool {
        #if DEBUG
        if debugBiometry != nil { return false }
        if debugLacksPasscode { return true }
        #endif
        if isTestRun { return true }
        var error: NSError?
        guard !LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        return error?.domain == LAErrorDomain && error?.code == LAError.Code.passcodeNotSet.rawValue
    }

    /// Asks. `reason` shows under the app's name in Touch ID's and the passcode's sheet (Face ID
    /// shows `NSFaceIDUsageDescription` once, then nothing).
    public func ask(reason: String) async -> Outcome {
        #if DEBUG
        if debugBiometry != nil {
            try? await Task.sleep(for: .milliseconds(150))
            let outcome = debugAnswers.first ?? .confirmed
            if debugAnswers.count > 1 { debugAnswers.removeFirst() }
            return outcome
        }
        #endif
        return await withCheckedContinuation { continuation in
            let context = LAContext()
            context.localizedFallbackTitle = nil
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
                if success {
                    continuation.resume(returning: .confirmed)
                    return
                }
                switch (error as? LAError)?.code {
                case .userCancel, .appCancel, .systemCancel, .userFallback: continuation.resume(returning: .cancelled)
                default: continuation.resume(returning: .failed)
                }
            }
        }
    }
}
#endif
