import AppIntents
import PlainShared
import os

// Compiled into both the app and the widget extension (project.yml): a Live Activity's button runs
// its `LiveActivityIntent` in the app's process, so the answer goes through Plain's own engine.

/// In, Late or Can't from a countdown's card.
struct CountdownAnswerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer a Countdown"
    static let isDiscoverable = false
    /// Only the app's process: with no target named iOS 27 may perform it in the widget extension,
    /// where no handler is set and the answer goes nowhere.
    static var allowedExecutionTargets: IntentExecutionTargets { [.main] }

    @Parameter(title: "Countdown")
    var key: String

    @Parameter(title: "Answer")
    var answer: String

    @Parameter(title: "Account")
    var accountTag: String?

    /// The card was drawn with an answer waiting when this button was made: a tap on it does nothing,
    /// however late iOS hands it to Plain. Nil on cards from older builds.
    @Parameter(title: "During a Wait")
    var duringWait: Bool?

    init() {}

    init(key: String, answer: String, accountTag: String? = nil, duringWait: Bool = false) {
        self.key = key
        self.answer = answer
        self.accountTag = accountTag
        self.duringWait = duringWait ? true : nil
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let handler = CountdownActivityActions.answer else {
            // Only the app sets the handler.
            Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "countdown-card")
                .error("card answer dropped: performed with no handler (\(Bundle.main.bundleIdentifier ?? "-", privacy: .public))")
            return .result()
        }
        if duringWait == true {
            await CountdownActivityActions.tappedDuringWait?(key, accountTag)
            return .result()
        }
        await handler(key, answer, accountTag)
        return .result()
    }
}
