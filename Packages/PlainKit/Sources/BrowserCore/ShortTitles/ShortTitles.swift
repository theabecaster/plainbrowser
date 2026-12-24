import Foundation

/// Writes a short title with a model. `FoundationTitleWriter` (Intelligence) is Apple's on-device
/// model; tests use a scripted one.
public protocol ShortTitleWriter: Sendable {
    /// The model's raw answer for `title`, or nil when it can't run now (unavailable, busy,
    /// declined). `ShortTitles` checks the answer with `ShortTitleGuard`.
    func shortTitle(for title: String, host: String?) async -> String?
}

/// A short title's key: the page, the title it was made from (a new title on the same page is
/// shortened again) and whether the page is private, so a private row never shares a regular
/// row's entry (or its model answer).
public struct ShortTitleKey: Hashable, Sendable {
    public let url: String
    public let title: String
    public let isPrivate: Bool

    public init(url: URL?, title: String, isPrivate: Bool = false) {
        self.url = url?.absoluteString ?? ""
        self.title = title
        self.isPrivate = isPrivate
    }
}

/// Short titles for rows too narrow for a page's title (docs/decisions.md, "Short tab titles").
///
/// The rules' result (`TitleShortener`) is made off the main thread the first time a title is
/// seen; a row asks `improve` only when even that doesn't fit, and Apple's model then writes one
/// in the background, one request at a time, at most once per title. Rows read `cached` on the
/// main thread (a dictionary read under a lock) and refit on `didChange`. Results live in memory only
/// (`FixedChoices.shortTitleCacheLimit`); private pages never reach the model.
public final class ShortTitles: @unchecked Sendable {
    /// Whether the model may run now. Read for each request: Low Power Mode and heat change.
    public typealias Conditions = @Sendable () -> Bool

    /// Posted on the main thread, with this object, when a short title changed: lists refit their
    /// visible rows. Every list that shows titles observes it, so one `ShortTitles` serves them all.
    public static let didChange = Notification.Name("ShortTitles.didChange")

    private struct Entry {
        var rules: ShortTitle
        var model: String?
        /// The model was asked, or the rules left nothing for it to cut: don't ask again.
        var modelDone = false
    }

    private let writer: (any ShortTitleWriter)?
    private let conditions: Conditions
    private let lock = NSLock()
    private var entries: [ShortTitleKey: Entry] = [:]
    /// Keys oldest first, for the cache limit.
    private var order: [ShortTitleKey] = []
    private var pendingRules: Set<ShortTitleKey> = []
    private var modelQueue: [(key: ShortTitleKey, host: String?, generation: Int)] = []
    private var modelQueued: Set<ShortTitleKey> = []
    private var modelRunning = false
    /// Bumped by every clear: work started before it is dropped when it ends.
    private var generation = 0

    /// - Parameter writer: Apple's model, or nil where it can't exist (rules only).
    /// - Parameter conditions: whether the model may run now; by default not in Low Power Mode
    ///   and not under serious heat (`FixedChoices.shortTitleModelSkipsLowPower`).
    public init(writer: (any ShortTitleWriter)?, conditions: @escaping Conditions = ShortTitles.deviceAllowsModel) {
        self.writer = writer
        self.conditions = conditions
    }

    public static let deviceAllowsModel: Conditions = {
        guard FixedChoices.shortTitleModelSkipsLowPower else { return true }
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    /// The short title for `key`, if one is ready: the model's when it passed the guard, else the
    /// rules'. Cheap; safe on the main thread.
    public func cached(_ key: ShortTitleKey) -> ShortTitle? {
        lock.withLock {
            guard let entry = entries[key] else { return nil }
            guard let model = entry.model else { return entry.rules }
            return ShortTitle(core: model, site: entry.rules.site, source: .model)
        }
    }

    /// Makes the rules' short title for `title` off the main thread, if it isn't cached; `didChange`
    /// follows. Call it for every title a row may show.
    public func prepare(title: String, url: URL?, isPrivate: Bool) {
        let key = ShortTitleKey(url: url, title: title, isPrivate: isPrivate)
        let started = lock.withLock { () -> Int? in
            guard entries[key] == nil, !pendingRules.contains(key) else { return nil }
            pendingRules.insert(key)
            return generation
        }
        guard let started else { return }
        Task.detached(priority: .utility) { [weak self] in
            let rules = TitleShortener.shorten(title, url: url)
            guard let self, self.store(key, from: started, { entry in entry = entry ?? Entry(rules: rules) }) else { return }
            await self.notify(key)
        }
    }

    /// The rules' result doesn't fit the row: asks the model for a shorter one, when the page is
    /// not private, the model exists and may run, the rules left enough words to cut, and it
    /// wasn't asked before for this title. A no-op otherwise.
    public func improve(title: String, url: URL?, isPrivate: Bool) {
        // Low Power Mode or heat: the rules' result stands; a later look asks again.
        guard !isPrivate, writer != nil, conditions() else { return }
        let key = ShortTitleKey(url: url, title: title, isPrivate: false)
        let enqueue = lock.withLock { () -> Bool in
            guard let entry = entries[key], !entry.modelDone, !modelQueued.contains(key) else { return false }
            guard TitleShortener.wordCount(entry.rules.core) >= FixedChoices.shortTitleModelMinimumWords else {
                entries[key]?.modelDone = true
                return false
            }
            modelQueued.insert(key)
            // The newest request first: it is the row on screen now.
            modelQueue.insert((key, url?.host(), generation), at: 0)
            return true
        }
        if enqueue { runModelQueue() }
    }

    /// Forgets every short title (Clear History and Data).
    public func removeAll() {
        lock.withLock {
            generation += 1
            entries.removeAll()
            order.removeAll()
            pendingRules.removeAll()
            modelQueue.removeAll()
            modelQueued.removeAll()
        }
    }

    /// Forgets private pages' short titles (the private session ended).
    public func removePrivate() {
        lock.withLock {
            // Work in flight for a private page is dropped too (the model never sees one).
            generation += 1
            entries = entries.filter { !$0.key.isPrivate }
            order.removeAll { entries[$0] == nil }
            pendingRules = pendingRules.filter { !$0.isPrivate }
        }
    }

    // MARK: Model queue

    private func runModelQueue() {
        let start = lock.withLock { () -> Bool in
            guard !modelRunning, !modelQueue.isEmpty else { return false }
            modelRunning = true
            return true
        }
        guard start, let writer else { return }
        Task.detached(priority: .utility) { [weak self] in
            while let self, let job = self.nextJob() {
                guard let rules = self.lock.withLock({ self.entries[job.key]?.rules }), self.conditions() else {
                    self.lock.withLock { _ = self.modelQueued.remove(job.key) }
                    continue
                }
                let answer = await writer.shortTitle(for: job.key.title, host: job.host)
                let accepted = answer.flatMap { ShortTitleGuard.accept($0, original: job.key.title, rules: rules) }
                // Asked once per title, whatever the answer: a refusal or a busy model is not
                // worth a second run for polish.
                let stored = self.store(job.key, from: job.generation) { entry in
                    entry?.modelDone = true
                    entry?.model = accepted
                }
                self.lock.withLock { _ = self.modelQueued.remove(job.key) }
                if stored, accepted != nil { await self.notify(job.key) }
            }
        }
    }

    private func nextJob() -> (key: ShortTitleKey, host: String?, generation: Int)? {
        lock.withLock {
            guard !modelQueue.isEmpty else {
                modelRunning = false
                return nil
            }
            return modelQueue.removeFirst()
        }
    }

    // MARK: Cache

    /// Applies `change` to `key`'s entry, unless a clear came after the work started at
    /// `started`. Returns whether it applied.
    @discardableResult
    private func store(_ key: ShortTitleKey, from started: Int, _ change: (inout Entry?) -> Void) -> Bool {
        lock.withLock {
            pendingRules.remove(key)
            guard started == generation else { return false }
            let existed = entries[key] != nil
            var entry = entries[key]
            change(&entry)
            entries[key] = entry
            guard !existed, entry != nil else { return true }
            order.append(key)
            while order.count > FixedChoices.shortTitleCacheLimit {
                entries[order.removeFirst()] = nil
            }
            return true
        }
    }

    @MainActor private func notify(_ key: ShortTitleKey) {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
