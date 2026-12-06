#if canImport(FoundationModels)
import Foundation
import FoundationModels
@testable import Intelligence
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
}
#endif
