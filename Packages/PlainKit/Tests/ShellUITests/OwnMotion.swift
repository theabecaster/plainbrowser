#if os(iOS)
@testable import DesignSystem
import Testing

/// For a suite that sets `Motion`'s test switches or takes the private shield down: they are one
/// for the whole process, and suites run side by side. Its tests take turns with every other such
/// suite's, and each test starts with the switches off and no crossfade held.
struct OwnMotion: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    /// Around a test with all its cases, and not around each case: a case's time limit counts what
    /// its own scope waits for, and here it waits for the other suites.
    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase != nil ? nil : self
    }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        await MotionTurn.shared.take()
        do {
            try await function()
        } catch {
            await MotionTurn.shared.give()
            throw error
        }
        await MotionTurn.shared.give()
    }
}

extension Trait where Self == OwnMotion {
    static var ownMotion: Self { Self() }
}

@MainActor private final class MotionTurn {
    static let shared = MotionTurn()
    private var isTaken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if isTaken {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            isTaken = true
        }
        // The interval of a bounded poll: a shield's leaving holds crossfades for half a second.
        for _ in 0..<500 where Motion.crossfadesAtOnce { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func give() {
        Motion.debugPlaysPaper = nil
        Motion.debugReducesMotion = false
        if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() }
    }
}
#endif
