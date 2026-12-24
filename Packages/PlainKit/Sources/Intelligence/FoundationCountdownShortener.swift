#if canImport(FoundationModels)
import BrowserCore
import Foundation
import FoundationModels
import os
import PerfSignposts

/// Short text for a countdown's Live Activity from Apple's on-device model (owner, 2026-12-14:
/// "if it's too long use the on-device model to shorten it"), never Private Cloud Compute: the
/// message never leaves the phone. As `FoundationTitleWriter`: a fresh session per message,
/// greedy, a token cap, `respond` (not a stream, it may run in the background), and nil on any
/// failure so the card cuts the text at a word instead. The caller checks the answer's length:
/// the model stops at its cap without saying so (docs/research/notes.md, "On-device model:
/// shortening countdown labels").
@available(iOS 27, macOS 27, *)
public nonisolated final class FoundationCountdownShortener: Sendable {
    private let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "countdownShortLabel")

    public init() {}

    /// Made on first use, off the main thread.
    private static let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    public func shorten(_ text: String, maxCharacters: Int) async -> String? {
        let model = Self.model
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.countdownShortLabelModel)
        guard model.isAvailable, model.supportsLocale(Locale.current) else {
            signposter.endInterval(Signposts.countdownShortLabelModel, interval, "unavailable")
            return nil
        }
        let session = LanguageModelSession(model: model, instructions: CountdownShortenPrompt.instructions(maxCharacters: maxCharacters))
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: FixedChoices.messagesCountdownShortenTokens)
        do {
            let response = try await session.respond(to: CountdownShortenPrompt.prompt(text), options: options)
            signposter.endInterval(Signposts.countdownShortLabelModel, interval, "answered")
            return response.content
        } catch {
            // The error's type only: never the message.
            logger.error("countdown short label failed: \(String(describing: type(of: error)), privacy: .public)")
            signposter.endInterval(Signposts.countdownShortLabelModel, interval, "failed")
            return nil
        }
    }
}
#endif

/// What the on-device model is told when it shortens a countdown's message.
nonisolated enum CountdownShortenPrompt {
    static func instructions(maxCharacters: Int) -> String {
        """
        You shorten a chat message so it fits one line on a phone's Lock Screen. \
        Reply with only the shortened message, at most \(maxCharacters) characters, on one line, with no quotes. \
        Keep its language, meaning and tone. Keep names, times, places and emoji that carry meaning. \
        Drop filler words first. Never add words, never answer the message.
        """
    }

    static func prompt(_ text: String) -> String { "Message: \(text)" }
}
