#if canImport(UIKit)
import Testing

/// For a suite that puts a model, a service or a door of its own in `MessagesEntry`: they are one
/// for the whole process, and suites run side by side. Its tests take turns with every other such
/// suite's.
struct OwnMessages: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    /// Around a test with all its cases, and not around each case, as `OwnMotion`.
    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase != nil ? nil : self
    }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        await MessagesTurn.shared.take()
        do {
            try await function()
        } catch {
            await MessagesTurn.shared.give()
            throw error
        }
        await MessagesTurn.shared.give()
    }
}

extension Trait where Self == OwnMessages {
    static var ownMessages: Self { Self() }
}

@MainActor private final class MessagesTurn {
    static let shared = MessagesTurn()
    private var isTaken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if isTaken {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            isTaken = true
        }
    }

    func give() {
        if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() }
    }
}
#endif
