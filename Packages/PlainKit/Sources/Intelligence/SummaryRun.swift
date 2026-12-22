import BrowserCore
import Foundation
import os
import PerfSignposts
import Reader

/// Reads a results page's links in a hidden view (`HiddenResultsReader`).
@MainActor public protocol ResultsReading: AnyObject, Sendable {
    /// The links on `page`, in page order. Throws `BrowseReadError` or a `URLError` when the page
    /// can't be read, `CancellationError` when cancelled (the view is torn down either way).
    func links(on page: BrowseForMe.ResultsPage) async throws -> [BrowseForMe.Link]
}

/// Reads one page's text in a hidden view (`HiddenPageReader`).
@MainActor public protocol PageReading: AnyObject, Sendable {
    /// The page's readable text, or nil when it has none. Throws when it can't load; cancelling
    /// tears its view down at once.
    func text(of url: URL) async throws -> ReaderText?
}

/// A results page that loaded but can't be used.
public enum BrowseReadError: Error, Equatable {
    /// The engine showed a challenge (a captcha, "unusual traffic").
    case blocked
}

/// How long each step may take. Real runs use `FixedChoices`; tests shorten them.
public struct SummaryBudgets: Sendable {
    public var results: Duration
    public var reading: Duration
    public var firstSourceGrace: Duration
    public var pageRead: Duration
    public var retryBackoff: Duration
    public var recoveryWindow: Duration
    public var modelSilence: Duration

    public init(
        results: Duration = FixedChoices.browseResultsTimeout, reading: Duration = FixedChoices.browseReadBudget,
        firstSourceGrace: Duration = FixedChoices.browseFirstSourceGrace, pageRead: Duration = FixedChoices.summaryPageReadTimeout,
        retryBackoff: Duration = FixedChoices.summaryRetryBackoff, recoveryWindow: Duration = FixedChoices.summaryRecoveryWindow,
        modelSilence: Duration = FixedChoices.summaryModelSilence
    ) {
        self.results = results
        self.reading = reading
        self.firstSourceGrace = firstSourceGrace
        self.pageRead = pageRead
        self.retryBackoff = retryBackoff
        self.recoveryWindow = recoveryWindow
        self.modelSilence = modelSilence
    }
}

/// One summary, from the tap to the last word: Browse for Me (results page, sources in parallel,
/// then the model) or Summarize Page (the page's text, then the model). Every step reports a new
/// `SummaryProgress` through `onProgress`, on the main actor. `cancel()` stops everything at once
/// and tears down every hidden view; nothing is reported after it.
///
/// It owns no web view itself: the readers make and release them through the pool, at most
/// `FixedChoices.browseSources` at a time, each released as soon as its text is read.
@MainActor public final class SummaryRun {
    public enum Input: Sendable {
        case search(String, engine: SearchEngine)
        /// Summarize Page: `read` gets the page's text (`ReaderExtractor.text`), within
        /// `FixedChoices.summaryPageReadTimeout`. When the text is too thin to summarize, `settle`
        /// waits for a page still loading (up to `FixedChoices.summaryLoadWait`) and says whether
        /// a second read is worth it: true only when it was loading and still shows the same
        /// page. Both reads and the wait share the one read timeout.
        case page(
            title: String, url: URL, read: @MainActor @Sendable () async throws -> ReaderText?,
            settle: (@MainActor @Sendable () async -> Bool)? = nil
        )
    }

    private let input: Input
    private let model: any SummaryModel
    private let results: (any ResultsReading)?
    private let pages: (any PageReading)?
    private let budgets: SummaryBudgets
    private let modelIsFree: (@MainActor () async -> Void)?
    private let onProgress: (SummaryProgress) -> Void
    /// Loads the model once `modelIsFree` returns; nil when it was loaded at the start.
    private var loading: Task<Void, Never>?
    nonisolated private static let logger = Logger(subsystem: Signposts.subsystem, category: "summary")
    private var task: Task<Void, Never>?
    private(set) public var progress: SummaryProgress
    private var signpost: (state: OSSignpostIntervalState, firstWords: OSSignpostIntervalState)?
    /// The read texts, by index into `progress.sources`.
    private var texts: [Int: ReaderText] = [:]

    /// `modelIsFree` returns once whatever holds the phone's speech and language models has let go
    /// (dictation that is still ending). Only the model waits for it, never the search or the
    /// pages, and the caller keeps the wait short.
    public init(
        _ input: Input, model: any SummaryModel, results: (any ResultsReading)? = nil, pages: (any PageReading)? = nil,
        budgets: SummaryBudgets = SummaryBudgets(), modelIsFree: (@MainActor () async -> Void)? = nil,
        onProgress: @escaping (SummaryProgress) -> Void
    ) {
        self.input = input
        self.model = model
        self.results = results
        self.pages = pages
        self.budgets = budgets
        self.modelIsFree = modelIsFree
        self.onProgress = onProgress
        switch input {
        case .search(let query, let engine):
            progress = SummaryProgress(subject: .search(query), stage: .searching(engine: engine.name))
        case .page(let title, let url, _, _):
            progress = SummaryProgress(subject: .page(title: title, url: url), stage: .writing)
        }
    }

    public var isRunning: Bool { task != nil }

    public func start() {
        guard task == nil else { return }
        startedAt = .now
        let signposter = Signposts.signposter
        signpost = (signposter.beginInterval(Signposts.summary), signposter.beginInterval(Signposts.summaryFirstWords))
        let kind = SummaryKind(progress.subject)
        if let modelIsFree {
            loading = Task { [model] in
                await modelIsFree()
                guard !Task.isCancelled else { return }
                model.prewarm(kind)
            }
        } else {
            model.prewarm(kind)
        }
        onProgress(progress)
        task = Task { [weak self] in
            await self?.run()
        }
    }

    /// Stops the run: hidden views are torn down, the model stops writing, nothing more is reported.
    public func cancel() {
        guard let task else { return }
        task.cancel()
        loading?.cancel()
        self.task = nil
        endSignposts(.cancelled)
    }

    /// Ends a run that can't go on (Apple Intelligence became unavailable on the way): it stops
    /// like `cancel()`, then shows `failure`'s one line in place of what was being written.
    public func end(with failure: SummaryFailure) {
        guard task != nil else { return }
        cancel()
        Self.logger.error("summary ended: \(String(describing: failure), privacy: .public)")
        progress.draft = SummaryDraft()
        progress.stage = .failed(failure)
        onProgress(progress)
    }

    /// Waits for the run to finish (tests).
    public func finished() async {
        await task?.value
    }

    private func run() async {
        switch input {
        case .search(let query, let engine):
            guard let found = await search(query, engine: engine), !Task.isCancelled else { return }
            await read(found)
            guard !Task.isCancelled else { return }
            let read = numberReadSources()
            // Nothing read because the connection went: say that, not "in time".
            guard !read.isEmpty else { return finish(.failed(readsWentOffline ? .offline : .nothingReadable)) }
            update { $0.stage = .writing }
            await write(SummaryRequest(subject: progress.subject, sources: read))
        case .page(let title, let url, let read, let settle):
            // Three endings, each its own line: the read ran out of time (outer nil), it failed
            // (a script error: a second try can work), or it found too little text (inner nil).
            let answer: ReaderText??
            do {
                answer = try await abandoning(after: budgets.pageRead) {
                    let first = try await read()
                    // Too thin, perhaps because the page is still loading: wait for it, read again.
                    guard (first?.text.count ?? 0) < FixedChoices.browseMinimumText, let settle, await settle() else {
                        return first
                    }
                    try Task.checkCancellation()
                    Signposts.signposter.emitEvent(Signposts.summaryRecovery, "loading")
                    return try await read()
                }
            } catch {
                guard !Task.isCancelled else { return }
                return finish(.failed(.failed))
            }
            guard !Task.isCancelled else { return }
            guard let answer else { return finish(.failed(.pageTooSlow)) }
            guard let text = answer, text.text.count >= FixedChoices.browseMinimumText else {
                return finish(.failed(.pageUnreadable))
            }
            let source = SourceText(number: 1, title: title, site: BrowseForMe.siteName(url), text: text.text)
            await write(SummaryRequest(subject: progress.subject, sources: [source]), condense: true)
        }
    }

    // MARK: Results

    /// The organic results of the first results page that has any, or nil after reporting why
    /// none could be found.
    private func search(_ query: String, engine: SearchEngine) async -> [BrowseForMe.Result]? {
        guard let results else {
            finish(.failed(.noResults))
            return nil
        }
        // Why the results pages gave nothing: offline first; then an engine that answered with no
        // results (the search has none); else none could be read (a challenge, a timeout, a load
        // error), which searching by hand gets past.
        var offline = false, unreadable = false, answered = false
        for page in BrowseForMe.resultsPages(for: query, engine: engine) {
            update { $0.stage = .searching(engine: page.engineName) }
            let signposter = Signposts.signposter
            let state = signposter.beginInterval(Signposts.summaryResults, "\(page.engineName)")
            do {
                let links = try await Self.within(budgets.results) { try await results.links(on: page) }
                let organic = BrowseForMe.organicResults(links ?? [], engineHosts: page.engineHosts)
                signposter.endInterval(Signposts.summaryResults, state, "\(organic.count) results")
                if !organic.isEmpty { return organic }
                if links == nil { unreadable = true } else { answered = true }
            } catch is CancellationError {
                signposter.endInterval(Signposts.summaryResults, state, "cancelled")
                return nil
            } catch {
                signposter.endInterval(Signposts.summaryResults, state, "failed")
                if let error = error as? URLError, Self.offlineCodes.contains(error.code) { offline = true } else { unreadable = true }
            }
            if Task.isCancelled { return nil }
        }
        finish(.failed(offline ? .offline : answered ? .noResults : unreadable ? .resultsUnreadable : .noResults))
        return nil
    }

    private static let offlineCodes: Set<URLError.Code> = [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed]

    // MARK: Sources

    /// Reads up to `FixedChoices.browseSources` results in parallel within the read budget. A
    /// result that fails early is replaced by the next one while the budget lasts; past it,
    /// whatever was read is used, or, with nothing read, the first page to arrive within the
    /// grace period.
    private func read(_ found: [BrowseForMe.Result]) async {
        guard let pages else { return }
        update { progress in
            progress.stage = .reading
            progress.sources = found.prefix(FixedChoices.browseSources).map { SummarySource(url: $0.url, title: $0.title) }
        }
        let clock = ContinuousClock()
        let deadline = clock.now + budgets.reading
        let replaceBefore = deadline - FixedChoices.browseReplacementCutoff
        let minimum = FixedChoices.browseMinimumText
        let limit = FixedChoices.summaryMaxPageText
        let graceTimer = -2, budgetTimer = -1
        var next = progress.sources.count
        inFlight = 0
        await withTaskGroup(of: (Int, ReaderText?).self) { group in
            for index in progress.sources.indices {
                let url = startReading(index)
                group.addTask { await self.readOne(index, url, with: pages) }
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: clock)
                return (budgetTimer, nil)
            }
            while let (index, text) = await group.next() {
                if index == budgetTimer {
                    if texts.isEmpty, inFlight > 0 {
                        let grace = budgets.firstSourceGrace
                        group.addTask {
                            try? await Task.sleep(for: grace)
                            return (graceTimer, nil)
                        }
                        continue
                    }
                    break
                }
                if index == graceTimer { break }
                inFlight -= 1
                if let text, text.text.count >= minimum {
                    texts[index] = ReaderText(
                        title: text.title, siteName: text.siteName, text: String(text.text.prefix(limit)), lang: text.lang,
                        url: text.url, isArticle: text.isArticle
                    )
                    update { $0.sources[index].state = .read }
                    // Past the budget, the first page read is enough to write from.
                    if clock.now >= deadline { break }
                } else {
                    update { $0.sources[index].state = .skipped }
                    if next < found.count, clock.now < replaceBefore, !Task.isCancelled {
                        let result = found[next]
                        next += 1
                        update { $0.sources.append(SummarySource(url: result.url, title: result.title)) }
                        let index = progress.sources.count - 1
                        let url = startReading(index)
                        group.addTask { await self.readOne(index, url, with: pages) }
                    }
                }
                if inFlight == 0 { break }
            }
            group.cancelAll()
        }
        guard !Task.isCancelled else { return }
        update { progress in
            for index in progress.sources.indices where progress.sources[index].state != .read {
                progress.sources[index].state = .skipped
            }
        }
    }

    /// One source's text, or nil when it can't be read (a failure is a skip, not an error). A
    /// read that failed because the connection went is noted, for the line if nothing is read.
    private func readOne(_ index: Int, _ url: URL, with pages: any PageReading) async -> (Int, ReaderText?) {
        do {
            return (index, try await pages.text(of: url))
        } catch {
            if let error = error as? URLError, Self.offlineCodes.contains(error.code) { readsWentOffline = true }
            return (index, nil)
        }
    }

    /// A source read failed because the phone went offline.
    private var readsWentOffline = false

    /// Reads in flight now.
    private var inFlight = 0

    /// Marks a source as being read and returns its address.
    private func startReading(_ index: Int) -> URL {
        update { $0.sources[index].state = .reading }
        inFlight += 1
        return progress.sources[index].url
    }

    /// Numbers the read sources 1, 2, 3… in results order and returns their texts.
    private func numberReadSources() -> [SourceText] {
        var read: [SourceText] = []
        update { progress in
            var number = 0
            for index in progress.sources.indices {
                guard progress.sources[index].state == .read, let text = texts[index] else { continue }
                number += 1
                progress.sources[index].number = number
                let source = progress.sources[index]
                let title = source.title.isEmpty ? text.title : source.title
                read.append(SourceText(number: number, title: title, site: source.site, text: text.text))
            }
        }
        texts = [:]
        return read
    }

    // MARK: Writing

    private func write(_ request: SummaryRequest, condense: Bool = false) async {
        await loading?.value
        guard !Task.isCancelled else { return }
        let signposter = Signposts.signposter
        let fitState = signposter.beginInterval(Signposts.summaryFit)
        var fitted = await fit(request, condense: condense, scale: 1)
        signposter.endInterval(Signposts.summaryFit, fitState)
        guard !Task.isCancelled else { return }
        let writeState = signposter.beginInterval(Signposts.summaryWrite)
        var smaller = FixedChoices.summaryContextRetryScales[...]
        while true {
            do {
                for try await draft in drafts(for: fitted) {
                    guard !Task.isCancelled else { break }
                    let cleaned = draft.cleaned(sourceCount: request.sources.count, cites: SummaryKind(request.subject) == .browse)
                    if !firstWordsShown, !cleaned.isEmpty, let signpost {
                        signposter.endInterval(Signposts.summaryFirstWords, signpost.firstWords)
                        firstWordsShown = true
                    }
                    update { $0.draft = cleaned }
                }
                signposter.endInterval(Signposts.summaryWrite, writeState, "done")
                guard !Task.isCancelled else { return }
                return finish(.done)
            } catch SummaryModelError.contextExceeded where !progress.draft.hasPoints {
                // A heading alone is not worth keeping: the smaller try starts clean.
                if !progress.draft.isEmpty { update { $0.draft = SummaryDraft() } }
                // The estimate was off for this text: again with less room, a step at a time.
                guard let scale = smaller.popFirst(), !Task.isCancelled else {
                    signposter.endInterval(Signposts.summaryWrite, writeState, "too long")
                    guard !Task.isCancelled else { return }
                    // A page's text is all one source: past the last step it is simply too long.
                    // A search's room is shared by its sources, so this is a plain failure there.
                    return finish(.failed(SummaryKind(request.subject) == .page ? .tooLong : .failed))
                }
                fitted = await fit(request, condense: condense, scale: scale)
                guard !Task.isCancelled else {
                    signposter.endInterval(Signposts.summaryWrite, writeState, "cancelled")
                    return
                }
            } catch let error where retryReason(after: error) != nil {
                // A passing failure before a point: once more after a short wait, if still early.
                let reason = retryReason(after: error) ?? ""
                retried = true
                if !progress.draft.isEmpty { update { $0.draft = SummaryDraft() } }
                try? await Task.sleep(for: budgets.retryBackoff)
                guard !Task.isCancelled else {
                    signposter.endInterval(Signposts.summaryWrite, writeState, "cancelled")
                    return
                }
                // A model that is really gone (not only held for a moment) is not asked again.
                var isGone = false
                if error as? SummaryModelError == .unavailable {
                    let answer = try? await abandoning(after: budgets.modelSilence) { [model] in await model.availability() }
                    isGone = (answer ?? nil)?.isAvailable != true
                }
                guard !Task.isCancelled else {
                    signposter.endInterval(Signposts.summaryWrite, writeState, "cancelled")
                    return
                }
                guard !isGone, ContinuousClock.now - startedAt < budgets.recoveryWindow else {
                    signposter.endInterval(Signposts.summaryWrite, writeState, "failed")
                    return finish(.failed(Self.failure(for: error)))
                }
                signposter.emitEvent(Signposts.summaryRecovery, "\(reason, privacy: .public)")
            } catch {
                signposter.endInterval(Signposts.summaryWrite, writeState, "failed")
                // Only this run's own cancel ends it without a word. A `CancellationError` the
                // model threw by itself (the run goes on) is a failure like any other: the sheet
                // must not stay on "writing".
                guard !Task.isCancelled else { return }
                let failure = Self.failure(for: error)
                // A summary cut short (the answer's room or the model's time ran out) is still
                // worth reading when it has a point; one the model declined is not shown at all.
                if failure.keepsWrittenPoints, progress.draft.hasPoints { return finish(.done) }
                update { $0.draft = SummaryDraft() }
                return finish(.failed(failure))
            }
        }
    }

    /// Whether the first words reached the screen (the first-words interval then ends there).
    private var firstWordsShown = false
    /// When the run started, for `FixedChoices.summaryRecoveryWindow`.
    private var startedAt = ContinuousClock.now
    /// The run's one model retry (`retryReason`) is spent.
    private var retried = false

    /// Whether a model that failed with `error` before writing a point gets its one more try:
    /// only for a failure that can pass (busy, out of time, a model service that stopped or was
    /// held back), once a run, and early enough in the run.
    /// The signpost's reason, or nil for no retry.
    private func retryReason(after error: any Error) -> String? {
        guard !retried, !progress.draft.hasPoints, ContinuousClock.now - startedAt < budgets.recoveryWindow else {
            return nil
        }
        // The run was not cancelled: the model gave up by itself.
        if error is CancellationError { return Task.isCancelled ? nil : "cancelled" }
        switch error as? SummaryModelError {
        case .busy: return "busy"
        case .interrupted: return "interrupted"
        case .unavailable: return "unavailable"
        case .timedOut: return "timeout"
        default: return nil
        }
    }

    static func failure(for error: any Error) -> SummaryFailure {
        switch error as? SummaryModelError {
        case .declined: .declined
        case .unsupportedLanguage: .unsupportedLanguage
        case .unavailable: .unavailable
        case .busy: .busy
        case .timedOut: .tookTooLong
        case .contextExceeded, .interrupted, .failed, nil: .failed
        }
    }

    /// The model's drafts, ending as `.timedOut` when it sends nothing for `budgets.modelSilence`: a
    /// model that is stuck never answers and never fails. The silence is counted in short sleeps,
    /// so time Plain spends suspended does not count as the model's.
    private func drafts(for request: SummaryRequest) -> AsyncThrowingStream<SummaryDraft, any Error> {
        let source = model.write(request)
        let beats = 12
        let beat = budgets.modelSilence / beats
        return AsyncThrowingStream { continuation in
            let silence = Silence()
            let reader = Task { @MainActor in
                do {
                    for try await draft in source {
                        silence.beats = 0
                        continuation.yield(draft)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            let watch = Task { @MainActor in
                while silence.beats < beats {
                    do { try await Task.sleep(for: beat) } catch { return }
                    silence.beats += 1
                }
                Self.logger.error("summary failed: the model sent nothing")
                continuation.finish(throwing: SummaryModelError.timedOut)
            }
            continuation.onTermination = { _ in
                reader.cancel()
                watch.cancel()
            }
        }
    }

    /// How long the model has sent nothing, in beats.
    @MainActor private final class Silence {
        var beats = 0
    }

    /// The request with each source cut to its share of the context: the estimate first, then the
    /// model's own count, shrinking once if the real prompt is over.
    private func fit(_ request: SummaryRequest, condense: Bool, scale: Double) async -> SummaryRequest {
        let contextTokens = model.contextTokens
        let budget = Int(Double(BrowseForMe.sourceCharacters(contextTokens: contextTokens)) * scale)
        let texts = request.sources.map(\.text)
        var fitted = request.with(texts: await Self.fit(texts, budget: budget, condense: condense))
        let limit = contextTokens - FixedChoices.summaryResponseTokens
        // A count that never comes is no count: the estimate stands.
        let counted = fitted
        let count = try? await abandoning(after: budgets.modelSilence) { [model] in await model.tokenCount(for: counted) }
        if let count = count ?? nil, count > limit {
            let ratio = Double(limit) / Double(count) * FixedChoices.summaryRefitMargin
            fitted = request.with(texts: await Self.fit(texts, budget: Int(Double(budget) * ratio), condense: condense))
        }
        return fitted
    }

    /// Fitting walks up to five pages of text: off the main thread.
    @concurrent private static func fit(_ texts: [String], budget: Int, condense: Bool) async -> [String] {
        if condense, texts.count == 1 { return [BrowseForMe.condense(texts[0], limit: budget)] }
        return BrowseForMe.fit(texts, budget: budget)
    }

    // MARK: Reporting

    private func update(_ change: (inout SummaryProgress) -> Void) {
        // After `cancel()` the run's task sees the cancellation: nothing more reaches the screen.
        guard !Task.isCancelled else { return }
        change(&progress)
        onProgress(progress)
    }

    private func finish(_ stage: SummaryStage) {
        if case .failed(let failure) = stage, !Task.isCancelled {
            Self.logger.error("summary ended: \(String(describing: failure), privacy: .public)")
        }
        update { $0.stage = stage }
        endSignposts(stage == .done ? .done : .failed)
        loading?.cancel()
        task = nil
    }

    private enum Ending { case done, failed, cancelled }

    private func endSignposts(_ ending: Ending) {
        guard let signpost else { return }
        let signposter = Signposts.signposter
        if !firstWordsShown { signposter.endInterval(Signposts.summaryFirstWords, signpost.firstWords, "none") }
        switch ending {
        case .done: signposter.endInterval(Signposts.summary, signpost.state, "done")
        case .failed: signposter.endInterval(Signposts.summary, signpost.state, "failed")
        case .cancelled: signposter.endInterval(Signposts.summary, signpost.state, "cancelled")
        }
        self.signpost = nil
    }

    /// `operation`'s result, or nil when it takes longer than `limit` (it is then cancelled).
    static func within<Value: Sendable>(
        _ limit: Duration, _ operation: @escaping @Sendable @MainActor () async throws -> Value
    ) async throws -> Value? {
        try await withThrowingTaskGroup(of: Optional<Value>.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            let first = try await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }
}
