#if canImport(FoundationModels)
import Foundation
import FoundationModels
@testable import Intelligence
import Synchronization
import Testing

/// How the on-device model's errors become Plain's failures (`FoundationSummaryModel.map`): each
/// picks the line the summary screen shows and whether Try Again is worth it. A refusal offered
/// as "try again" would fail the same way; a busy model shown as "can't summarize" never gets
/// its second try.
@Suite struct FoundationSummaryModelTests {
    @available(iOS 27, macOS 27, *)
    @Test func theModelsErrorsMapToTheirFailures() {
        let cases: [(any Error, SummaryModelError)] = [
            (LanguageModelError.guardrailViolation(.init(debugDescription: "")), .declined),
            (LanguageModelError.refusal(.init(explanation: "", debugDescription: "")), .declined),
            (LanguageModelError.unsupportedLanguageOrLocale(.init(languageCode: "xx", debugDescription: "")), .unsupportedLanguage),
            (LanguageModelError.contextSizeExceeded(.init(contextSize: 4096, tokenCount: 5000, debugDescription: "")), .contextExceeded),
            (LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "")), .busy),
            (LanguageModelError.timeout(.init(debugDescription: "")), .timedOut),
            // A prewarmed session asked again too soon.
            (LanguageModelSession.Error.concurrentRequests, .busy),
            // The model itself is missing (assets not on the device yet).
            (SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: "")), .unavailable),
            // Plain's own mistakes and anything else: the generic line.
            (LanguageModelSession.Error.transcriptMutationWhileResponding, .failed),
            (URLError(.cancelled), .failed),
            (CancellationError(), .failed),
        ]
        for (error, failure) in cases {
            #expect(FoundationSummaryModel.map(error) == failure, "\(error)")
        }
    }

    /// The model's synchronous checks (`availability`, `supportsLocale`) wait on the system's
    /// daemons, for minutes on a fresh boot. More of them waiting at once than the machine has
    /// cores must still leave Swift's cooperative pool free: other tasks go on meanwhile. On the
    /// pool (`Task.detached`), they took every thread of a 3-core runner and froze the process.
    @available(iOS 27, macOS 27, *)
    @Test func blockedModelChecksLeaveThePoolFree() async {
        let gate = DispatchSemaphore(value: 0)
        let rescued = Atomic<Bool>(false)
        let waiting = ProcessInfo.processInfo.activeProcessorCount + 2
        // A guard against a frozen pool, never a measurement: it frees the checks so a broken
        // build fails here instead of hanging, and says so. Its own serial queue: GCD gives one a
        // thread when its work is due, while `DispatchQueue.global()` waits for a free core's
        // worth of the pool, which never comes when the pool is the thing frozen.
        DispatchQueue(label: "FoundationSummaryModelTests.rescue").asyncAfter(deadline: .now() + 30) {
            rescued.store(true, ordering: .sequentiallyConsistent)
            for _ in 0..<waiting { gate.signal() }
        }
        // Where each check ran, and the first one's arrival: the probe below starts only once a
        // check is blocked, so it can never pass by running before the checks.
        let queues = Mutex<[String]>([])
        let firstIn = Mutex<CheckedContinuation<Void, Never>?>(nil)
        var checks: [Task<Bool, Never>] = []
        await withCheckedContinuation { continuation in
            firstIn.withLock { $0 = continuation }
            checks = (0..<waiting).map { _ in
                Task {
                    await FoundationSummaryModel.offThePool {
                        queues.withLock { $0.append(String(cString: __dispatch_queue_get_label(nil))) }
                        firstIn.withLock { $0.take() }?.resume()
                        gate.wait()
                        return true
                    }
                }
            }
        }
        let ran = await Task.detached { true }.value
        #expect(ran && !rescued.load(ordering: .sequentiallyConsistent), "a task waited for the blocked model checks")
        if !rescued.load(ordering: .sequentiallyConsistent) {
            for _ in 0..<waiting { gate.signal() }
        }
        for check in checks { _ = await check.value }
        // Every check waited on a queue of its own, never on a thread of Swift's pool.
        let seen = queues.withLock { $0 }
        #expect(seen.count == waiting)
        #expect(!seen.contains { $0.contains("cooperative") }, "\(Set(seen))")
    }
}
#endif
