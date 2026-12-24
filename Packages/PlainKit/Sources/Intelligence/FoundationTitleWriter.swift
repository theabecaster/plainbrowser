#if canImport(FoundationModels)
import BrowserCore
import Foundation
import FoundationModels
import os
import PerfSignposts

/// Short titles from Apple's on-device model (`SystemLanguageModel`), never Private Cloud Compute
/// (`FixedChoices.shortTitlesOnDeviceOnly`): the title never leaves the phone. Each title gets a
/// fresh session (a title has no history); the answer is a `String`, so Apple's permissive
/// guardrails apply and a headline about a war is shortened, not refused (docs/research/notes.md,
/// "On-device model: guardrails and refusals"). Measured on the corpus: about 0.2 s a title once
/// the model is loaded (docs/research/notes.md, "Short tab titles").
@available(iOS 27, macOS 27, *)
public nonisolated final class FoundationTitleWriter: ShortTitleWriter {
    private let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "shortTitle")

    public init() {}

    /// Made on first use, off the main thread (reading eligibility takes about 5 ms).
    private static let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    public func shortTitle(for title: String, host: String?) async -> String? {
        let model = Self.model
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.shortTitleModel)
        guard model.isAvailable, model.supportsLocale(Locale.current) else {
            signposter.endInterval(Signposts.shortTitleModel, interval, "unavailable")
            return nil
        }
        let session = LanguageModelSession(model: model, instructions: ShortTitlePrompt.instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: FixedChoices.shortTitleResponseTokens)
        do {
            let response = try await session.respond(to: ShortTitlePrompt.prompt(title: title, host: host), options: options)
            signposter.endInterval(Signposts.shortTitleModel, interval, "answered")
            return response.content
        } catch {
            // `respond`, not a stream: Apple's advice for work that may run in the background.
            logger.error("short title failed: \(String(describing: type(of: error)), privacy: .public)")
            signposter.endInterval(Signposts.shortTitleModel, interval, "failed")
            return nil
        }
    }
}
#endif
