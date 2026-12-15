import AppIntents
import PlainShared

// Compiled into both the app and the widget extension (project.yml): a Live Activity's button runs
// its intent in the app's process (`LiveActivityIntent`: "the system launches your app process
// without opening the app, performs the intent"), so the answer goes through Plain's own engine.

/// In, Late or Can't from a countdown's card (docs/research/chat-timer-plan.md §5.2, §14.8 R14).
struct CountdownAnswerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer a Countdown"
    static let isDiscoverable = false

    @Parameter(title: "Countdown")
    var key: String

    @Parameter(title: "Answer")
    var answer: String

    @Parameter(title: "Account")
    var accountTag: String?

    init() {}

    init(key: String, answer: String, accountTag: String? = nil) {
        self.key = key
        self.answer = answer
        self.accountTag = accountTag
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        await CountdownActivityActions.answer?(key, answer, accountTag)
        return .result()
    }
}
