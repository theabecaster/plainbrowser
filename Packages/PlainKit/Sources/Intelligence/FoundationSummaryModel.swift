#if canImport(FoundationModels)
import BrowserCore
import Foundation
import FoundationModels
import os

/// Apple's on-device model (`SystemLanguageModel.default`), never Private Cloud Compute
/// (`FixedChoices.summariesOnDeviceOnly`). docs/research/browse-for-me.md has the facts this
/// follows: snapshots stream (not deltas), the context size is read at run time. The answer is
/// plain text in a fixed line layout (`SummaryPrompt`, read by `SummaryText`), not a generated
/// type: see `write`.
///
/// Each request gets a fresh session: a summary has no history, and a used session's transcript
/// would eat the context. A prewarmed session waits for the request it was made for.
@available(iOS 27, macOS 27, *)
public final class FoundationSummaryModel: SummaryModel {
    /// Summaries transform content the user chose (pages they asked to read), which is what
    /// Apple's permissive guardrails are for: news about a war or an illness is not refused.
    /// They apply only to text answers, so `write` asks for text (2026-12-03). Made on first use, after launch: making it reads the device's eligibility (about 5 ms on
    /// the main thread), which the browser's first frame must not wait for.
    private lazy var model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    private var prewarmed: (kind: SummaryKind, session: LanguageModelSession)?
    private let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "summary")

    public init() {}

    public func availability() async -> AIAvailability {
        let model = model
        return await Self.offThePool { Self.availability(of: model) }
    }

    /// The system model's answer, read off the main thread, for screens that come before the
    /// browser (the first-run intro). The same mapping as a summary's check.
    public nonisolated static func currentAvailability() async -> AIAvailability {
        await offThePool { availability(of: SystemLanguageModel.default) }
    }

    /// `availability` and `supportsLocale` are synchronous calls to the system's model daemons,
    /// which can take many seconds to answer (on a fresh boot they are busy setting up). Their
    /// thread waits all that time, so they run on a queue of their own, never on Swift's
    /// cooperative pool: a 3-core machine's whole pool is 3 threads, and blocking them stopped
    /// every other task in the process (lane ci-green, 2026-12-10).
    nonisolated static func offThePool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            modelQueue.async { continuation.resume(returning: work()) }
        }
    }

    private nonisolated static let modelQueue = DispatchQueue(label: "Plain.SummaryModel.system", qos: .userInitiated)

    nonisolated static func availability(of model: SystemLanguageModel) -> AIAvailability {
        switch model.availability {
        case .available:
            return model.supportsLocale(Locale.current) ? .available : .unsupportedLanguage
        case .unavailable(.deviceNotEligible): return .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceOff
        case .unavailable(.modelNotReady): return .modelNotReady
        case .unavailable: return .modelNotReady
        }
    }

    public func supports(language: String) async -> Bool {
        let model = model
        return await Self.offThePool { model.supportsLocale(Locale(identifier: language)) }
    }

    public var contextTokens: Int { model.contextSize }

    public func prewarm(_ kind: SummaryKind) {
        guard prewarmed?.kind != kind else { return }
        let session = makeSession(kind)
        session.prewarm()
        prewarmed = (kind, session)
    }

    private func makeSession(_ kind: SummaryKind) -> LanguageModelSession {
        LanguageModelSession(model: model, instructions: SummaryPrompt.instructions(kind))
    }

    private func session(for kind: SummaryKind) -> LanguageModelSession {
        if let prewarmed, prewarmed.kind == kind {
            self.prewarmed = nil
            return prewarmed.session
        }
        return makeSession(kind)
    }

    public func tokenCount(for request: SummaryRequest) async -> Int? {
        let model = model
        let kind = SummaryKind(request.subject)
        let prompt = SummaryPrompt.prompt(request)
        do {
            let instructions = try await model.tokenCount(for: Instructions(SummaryPrompt.instructions(kind)))
            let body = try await model.tokenCount(for: Prompt(prompt))
            return instructions + body
        } catch {
            logger.error("token count failed: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    /// The answer is text, read into a draft by `SummaryText`: Apple's permissive guardrails
    /// apply only to text answers. With a generated type the default guardrails ran and the
    /// model refused ordinary news (2026-12-03, docs/decisions.md). The stream is read and each
    /// snapshot parsed off the main thread; drafts are yielded in order.
    public func write(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryDraft, any Error> {
        let session = session(for: SummaryKind(request.subject))
        let prompt = SummaryPrompt.prompt(request)
        // A search cites its sources by number; a page's own summary cites nothing.
        let citing = SummaryKind(request.subject) == .browse ? request.sources.count : 0
        let logger = logger
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let options = GenerationOptions(
                        samplingMode: .greedy, maximumResponseTokens: FixedChoices.summaryResponseTokens
                    )
                    var text = ""
                    for try await snapshot in session.streamResponse(to: prompt, options: options) {
                        try Task.checkCancellation()
                        text = snapshot.content
                        continuation.yield(SummaryText.draft(from: text, citing: citing))
                    }
                    try Task.checkCancellation()
                    switch SummaryText.ending(of: text, citing: citing) {
                    case .summary(let draft):
                        continuation.yield(draft)
                        continuation.finish()
                    case .declined:
                        logger.error("summary failed: declined in text")
                        continuation.finish(throwing: SummaryModelError.declined)
                    case .empty:
                        logger.error("summary failed: no points")
                        continuation.finish(throwing: SummaryModelError.failed)
                    }
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    let mapped = Self.map(error)
                    logger.error("summary failed: \(String(describing: mapped), privacy: .public)")
                    continuation.finish(throwing: mapped)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    nonisolated static func map(_ error: any Error) -> SummaryModelError {
        if let error = error as? LanguageModelError {
            switch error {
            case .guardrailViolation, .refusal: return .declined
            case .unsupportedLanguageOrLocale: return .unsupportedLanguage
            case .contextSizeExceeded: return .contextExceeded
            case .rateLimited: return .busy
            case .timeout: return .timedOut
            // Capability, transcript and guide errors are Plain's own mistakes: the generic line.
            default: return .failed
            }
        }
        // A fresh session per request makes this rare (a prewarmed session reused too soon).
        if let error = error as? LanguageModelSession.Error, error == .concurrentRequests { return .busy }
        if error is SystemLanguageModel.Error { return .unavailable }
        return .failed
    }
}
#endif
