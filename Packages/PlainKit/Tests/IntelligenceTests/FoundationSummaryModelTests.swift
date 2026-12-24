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
            // Plain's own mistakes: the generic line.
            (LanguageModelSession.Error.transcriptMutationWhileResponding, .failed),
            // The model service failed without a cause the framework names: one more try.
            (NSError(domain: "ModelManagerServices.ModelManagerError", code: 1026), .interrupted),
            (URLError(.cancelled), .interrupted),
        ]
        for (error, failure) in cases {
            #expect(FoundationSummaryModel.map(error) == failure, "\(error)")
        }
    }

    /// The log names a failure by its codes, with those under it, and never by its text.
    @available(iOS 27, macOS 27, *)
    @Test func theLogHasTheCodesAndNoText() {
        let cause = NSError(domain: "Model", code: 1026, userInfo: [NSLocalizedDescriptionKey: "a private question"])
        let error = NSError(domain: "Outer", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "a private question", NSMultipleUnderlyingErrorsKey: [cause],
        ])
        #expect(FoundationSummaryModel.codes(error) == "Outer -1 < Model 1026")
    }
}
#endif
