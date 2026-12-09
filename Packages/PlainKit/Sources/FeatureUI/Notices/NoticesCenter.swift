import BrowserCore
import Foundation
import Messages
import Observation
import PerfSignposts

/// The account's Notices in the app (docs/research/mod-notices-design.md §4; api §12b): the list
/// the Passport's row and the Notices screen show, the toast at the next open, the appeals and
/// the banned Passport's appeal. One per process, made with Messages; nothing runs at launch: the
/// list is read when Plain becomes active with a session.
///
/// **An entry is drawn only once the server agreed it was shown** at that revision (`seen`):
/// the appeal window starts when the person could first read it, never at a background read,
/// and no toast shows for an entry the operator just retracted. So `shown` holds what may be
/// drawn; the rest waits for its acknowledgment.
@MainActor
@Observable
public final class NoticesCenter {
    public enum Availability: Equatable, Sendable {
        /// Not read yet (or signed out).
        case unknown
        case available
        /// The server has no Notices (`404`): an old server, or the routes are off. Nothing shows.
        case unavailable
    }

    /// The screen's one line when its read or an acknowledgment did not go through.
    public enum Line: Equatable, Sendable { case offline, couldNotLoad }

    /// An appeal's field, while it is open.
    public enum AppealState: Equatable, Sendable {
        case editing
        case sending
        case failed(AppealFailure)
    }

    public enum AppealFailure: Equatable, Sendable {
        case offline, couldNotSend
        /// The server's limit: try again after this moment.
        case limited(until: Date)
    }

    public private(set) var availability: Availability = .unknown
    /// In the server's order (the standing ban, waiting appeals, unseen, the rest).
    public private(set) var notices: [ModerationNotice] = []
    public private(set) var next: String?
    public private(set) var isLoadingMore = false
    /// Under way: the first read, or acknowledging what the screen is about to draw.
    public private(set) var isWorking = false
    public private(set) var line: Line?
    /// Open appeal fields by entry id.
    public private(set) var appeals: [String: AppealState] = [:]
    /// What the person has written, by entry id: kept through a failure, a change of decision and
    /// a closed field, until it is sent.
    public var drafts: [String: String] = [:]
    /// Entries whose appeal this screen just sent: "Appeal sent" lands on them.
    public private(set) var justSent: Set<String> = []
    /// Revisions this app acknowledged.
    public private(set) var acknowledged: Set<ModerationNotice.Key> = []

    @ObservationIgnored private let client: NoticesClient
    @ObservationIgnored private let isOnline: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lastRead: Date?
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// One toast per open (design §7): set when one was offered in this activation.
    @ObservationIgnored private var toldThisOpen = false
    /// Bumped by `reset`, so an answer for a session that has gone is dropped.
    @ObservationIgnored private var generation = 0

    public init(client: NoticesClient, isOnline: @escaping @MainActor () -> Bool = { true }, now: @escaping () -> Date = { Date() }) {
        self.client = client
        self.isOnline = isOnline
        self.now = now
    }

    // MARK: What shows

    /// The Passport's Notices row, and anything else of Notices, shows only while the server has
    /// them and the account has an entry (design §4: no row, no empty state, for the 99%).
    public var showsRow: Bool { availability == .available && !notices.isEmpty }

    /// The entries that may be drawn: seen by the server, or acknowledged by this app.
    public var shown: [ModerationNotice] {
        notices.filter { $0.seen || acknowledged.contains($0.key) }
    }

    /// Entries still waiting for their acknowledgment.
    public var unacknowledged: [ModerationNotice] {
        notices.filter { !$0.seen && !acknowledged.contains($0.key) }
    }

    /// The standing ban's entry, once it may be drawn.
    public var ban: ModerationNotice? {
        shown.first { $0.kind == .ban && $0.state == .active }
    }

    /// Entries other than the standing ban (the banned Passport lists them under its notice).
    public var others: [ModerationNotice] {
        notices.filter { !($0.kind == .ban && $0.state == .active) }
    }

    public func notice(_ id: String) -> ModerationNotice? { notices.first { $0.id == id } }

    // MARK: Reading

    /// Plain became active with a session: read the list once (design §7: "each activation reads
    /// once") and allow one toast.
    public func becameActive() async {
        toldThisOpen = false
        await refresh(force: true)
    }

    /// Reads the first page; inside the app (the Passport, the screen) at most every 30 s.
    /// `force` reads anyway (an activation, Try Again, a push).
    public func refresh(force: Bool = false) async {
        if let reading {
            await reading.value
            if !force { return }
        }
        if !force, let lastRead, now().timeIntervalSince(lastRead) < FixedChoices.noticesRefreshInterval { return }
        let task = Task { await read() }
        reading = task
        await task.value
        reading = nil
    }

    private func read() async {
        let generation = self.generation
        let interval = Signposts.signposter.beginInterval(Signposts.noticesLoad)
        defer { Signposts.signposter.endInterval(Signposts.noticesLoad, interval) }
        if notices.isEmpty { isWorking = true }
        defer { if generation == self.generation { isWorking = false } }
        do {
            let page = try await client.list()
            guard generation == self.generation else { return }
            lastRead = now()
            availability = .available
            notices = page.notices
            next = page.next
            line = nil
            // Appeals open on entries that moved on lose their field (their draft stays).
            appeals = appeals.filter { id, _ in notice(id)?.canAppeal == true }
        } catch {
            guard generation == self.generation else { return }
            handle(error, line: true)
        }
    }

    /// The next page, as the list scrolls to its end.
    public func loadMore() async {
        guard let cursor = next, !isLoadingMore else { return }
        let generation = self.generation
        isLoadingMore = true
        defer { if generation == self.generation { isLoadingMore = false } }
        do {
            let page = try await client.list(before: cursor)
            guard generation == self.generation else { return }
            let known = Set(notices.map(\.id))
            notices += page.notices.filter { !known.contains($0.id) }
            next = page.next
        } catch {
            guard generation == self.generation else { return }
            handle(error, line: true)
        }
    }

    /// Signed out, or another account: everything goes.
    public func reset() {
        generation += 1
        reading?.cancel()
        reading = nil
        availability = .unknown
        notices = []
        next = nil
        line = nil
        appeals = [:]
        drafts = [:]
        justSent = []
        acknowledged = []
        lastRead = nil
        isWorking = false
        isLoadingMore = false
    }

    // MARK: Acknowledging

    /// Acknowledges every entry not yet acknowledged, so the screen may draw it (design §4:
    /// "Opening Notices acknowledges the entries on screen"). True when nothing is left waiting.
    @discardableResult
    public func acknowledgeAll() async -> Bool {
        let waiting = unacknowledged
        guard !waiting.isEmpty else { return true }
        if shown.isEmpty { isWorking = true }
        defer { isWorking = false }
        return await acknowledge(waiting)
    }

    /// Sends `seen` for these entries at their revisions (50 a call), takes what comes back, and
    /// acknowledges a newer revision in turn (at most `noticesSeenRounds`). An entry the answer
    /// leaves out was retracted: it goes.
    @discardableResult
    public func acknowledge(_ entries: [ModerationNotice]) async -> Bool {
        let generation = self.generation
        var pending = entries.map(\.key)
        for _ in 0..<FixedChoices.noticesSeenRounds where !pending.isEmpty {
            var newer: [ModerationNotice.Key] = []
            for start in stride(from: 0, to: pending.count, by: FixedChoices.noticesSeenBatch) {
                let batch = Array(pending[start..<min(start + FixedChoices.noticesSeenBatch, pending.count)])
                let answer: [ModerationNotice]
                do {
                    answer = try await client.seen(batch)
                } catch {
                    guard generation == self.generation else { return false }
                    handle(error, line: true)
                    return false
                }
                guard generation == self.generation else { return false }
                let byID = Dictionary(answer.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                for key in batch {
                    guard let now = byID[key.id] else {
                        notices.removeAll { $0.id == key.id }
                        continue
                    }
                    put(now)
                    if now.rev == key.rev {
                        acknowledged.insert(key)
                    } else if now.rev > key.rev {
                        newer.append(now.key)
                    }
                }
            }
            pending = newer
        }
        line = nil
        return pending.isEmpty
    }

    // MARK: The toast

    /// What the shell's toast says, after the server agreed to its acknowledgment.
    public struct Toast: Equatable, Sendable {
        public var id: String
        public var kind: NoticeRules.ToastKind
        public var host: String?
    }

    /// The one toast of this open, if an entry deserves one (the gravest: a closed account, a
    /// removal, then answers): acknowledged first, so it is never shown for an entry the server
    /// retracted, and never again once seen. Nil when there is none or the server did not agree.
    public func claimToast() async -> Toast? {
        guard availability == .available, !toldThisOpen, let candidate = NoticeRules.toastCandidate(notices) else { return nil }
        toldThisOpen = true
        guard await acknowledge([candidate]) else { return nil }
        // The answer may have moved the entry on (a newer revision acknowledged in turn).
        guard let now = notice(candidate.id), acknowledged.contains(now.key), let kind = NoticeRules.toastKind(now) else { return nil }
        Signposts.signposter.emitEvent(Signposts.noticesToast)
        return Toast(id: now.id, kind: kind, host: now.host)
    }

    // MARK: Appeals

    /// Appeal opens the field in place (no second screen, no confirmation).
    public func startAppeal(_ id: String) {
        guard notice(id)?.canAppeal == true else { return }
        appeals[id] = .editing
    }

    /// Cancel closes the field; the words stay for the next time.
    public func cancelAppeal(_ id: String) {
        guard appeals[id] != .sending else { return }
        appeals[id] = nil
    }

    /// The person edited the text: a failure's line goes with the change.
    public func edited(_ id: String) {
        if case .failed? = appeals[id] { appeals[id] = .editing }
    }

    /// The send arrow is on: the field is open, not sending, the text fits the server's bounds,
    /// and no line says it cannot go now.
    public func canSend(_ id: String) -> Bool {
        guard appeals[id] == .editing, notice(id)?.canAppeal == true else { return false }
        return NoticeRules.appealFit(drafts[id] ?? "") == .fits
    }

    /// Sends the appeal. On success the entry shows "Appeal sent" (the waiting state the server
    /// returns); on a failure the text stays with one line saying why.
    public func sendAppeal(_ id: String) async {
        guard let current = notice(id), let phase = current.appealPhase, appeals[id] == .editing || isFailed(id) else { return }
        let text = NoticeRules.appealText(drafts[id] ?? "")
        guard NoticeRules.appealFit(text) == .fits else { return }
        guard isOnline() else {
            appeals[id] = .failed(.offline)
            return
        }
        let generation = self.generation
        appeals[id] = .sending
        let interval = Signposts.signposter.beginInterval(Signposts.noticesAppeal)
        defer { Signposts.signposter.endInterval(Signposts.noticesAppeal, interval) }
        do {
            let answer = try await client.appeal(id, text: text, phase: phase, rev: current.rev)
            guard generation == self.generation else { return }
            put(answer)
            if answer.seen { acknowledged.insert(answer.key) }
            drafts[id] = nil
            appeals[id] = nil
            justSent.insert(id)
        } catch {
            guard generation == self.generation else { return }
            switch error {
            case .changed(let moved):
                // A new decision: show it once acknowledged, and keep the draft; the field stays
                // open if the new decision can be appealed.
                put(moved)
                await acknowledge([moved])
                appeals[id] = notice(id)?.canAppeal == true ? .editing : nil
            case .appealExists(let entry):
                // A lost answer: the appeal is in.
                put(entry)
                await acknowledge([entry])
                drafts[id] = nil
                appeals[id] = nil
            case .appealClosed(let entry):
                put(entry)
                await acknowledge([entry])
                appeals[id] = nil
            case .notFound:
                notices.removeAll { $0.id == id }
                appeals[id] = nil
                drafts[id] = nil
            case .unavailable:
                handle(error, line: false)
            case .offline:
                appeals[id] = .failed(.offline)
            case .limited(let until):
                appeals[id] = .failed(.limited(until: until))
            case .notSignedIn:
                reset()
            case .server:
                appeals[id] = .failed(.couldNotSend)
            }
        }
    }

    private func isFailed(_ id: String) -> Bool {
        if case .failed? = appeals[id] { true } else { false }
    }

    /// "Appeal sent" was shown; it settles into the entry's waiting line.
    public func settledSent(_ id: String) { justSent.remove(id) }

    // MARK: Pieces

    /// Replaces an entry in place, keeping the server's order; a new one goes first.
    private func put(_ notice: ModerationNotice) {
        if let index = notices.firstIndex(where: { $0.id == notice.id }) {
            notices[index] = notice
        } else {
            notices.insert(notice, at: 0)
        }
    }

    private func handle(_ error: NoticesError, line shows: Bool) {
        switch error {
        case .unavailable:
            // No Notices on this server: nothing shows, no dead row.
            availability = .unavailable
            notices = []
            next = nil
            appeals = [:]
            line = nil
        case .notSignedIn:
            reset()
        case .offline:
            if shows { line = .offline }
        default:
            if shows { line = .couldNotLoad }
        }
    }
}
