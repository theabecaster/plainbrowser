import BrowserCore
import Foundation

/// One page's text in a summary's prompt, numbered as the summary cites it.
public struct SourceText: Sendable, Equatable {
    public var number: Int
    public var title: String
    public var site: String
    public var text: String

    public init(number: Int, title: String, site: String, text: String) {
        self.number = number
        self.title = title
        self.site = site
        self.text = text
    }
}

/// What the model is asked to write.
public struct SummaryRequest: Sendable, Equatable {
    public var subject: SummarySubject
    public var sources: [SourceText]

    public init(subject: SummarySubject, sources: [SourceText]) {
        self.subject = subject
        self.sources = sources
    }

    /// The same request with each source's text replaced by `texts` (after fitting).
    func with(texts: [String]) -> SummaryRequest {
        var copy = self
        for index in copy.sources.indices where index < texts.count { copy.sources[index].text = texts[index] }
        return copy
    }
}

/// Why the model wrote nothing, in the terms the screen needs (`SummaryFailure`).
public enum SummaryModelError: Error, Equatable {
    /// Apple's guardrails or the model declined the content.
    case declined
    case unsupportedLanguage
    /// The prompt didn't fit the context, even after fitting.
    case contextExceeded
    /// The model can't run now (assets missing, Apple Intelligence unavailable).
    case unavailable
    /// Rate limited, for example while Plain was in the background, or a request still running: a
    /// second try can work.
    case busy
    /// The model took longer than the system allows: a second try can work.
    case timedOut
    /// The model service failed without naming a cause: a second try, in a new session, can work.
    case interrupted
    case failed
}

/// Each kind has its own fixed instructions, so a session can be prewarmed before the sources
/// arrive.
public enum SummaryKind: Sendable, Equatable {
    case browse, page

    public init(_ subject: SummarySubject) {
        switch subject {
        case .search: self = .browse
        case .page: self = .page
        }
    }
}

@MainActor public protocol SummaryModel: AnyObject, Sendable {
    /// Whether the model can run now. Reads the system's answer; the caller keeps it.
    func availability() async -> AIAvailability
    /// `language` is a BCP 47 identifier. Summarize Page is left out where it could only fail.
    func supports(language: String) async -> Bool
    /// For a request that is a few seconds away (Browse for Me prewarms while the pages load).
    func prewarm(_ kind: SummaryKind)
    /// The model's context window, in tokens.
    var contextTokens: Int { get }
    /// With its instructions and schema. Nil when the model can't count (the fit then stays with
    /// its estimate).
    func tokenCount(for request: SummaryRequest) async -> Int?
    /// Each element is the whole draft so far. Throws `SummaryModelError` or `CancellationError`.
    func write(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryDraft, any Error>
}
