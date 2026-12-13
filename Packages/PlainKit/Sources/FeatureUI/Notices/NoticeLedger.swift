import Foundation
import Messages

/// The server's word on the account's Notices: for each entry the newest fact the app was told,
/// and the order of the list its newest first page began. Every answer comes in through
/// `apply(_:startedAt:)`; the list the screens show is derived from it (`NoticesCenter.notices`),
/// never written by a flow of its own.
///
/// One ordering rule decides which fact stands. Each fact carries the tick its request started
/// at. Of two presences, the higher revision stands, and the same revision merges forward
/// (`reconciled`). Between a presence and an absence, the later start stands.
///
/// An entry is absent on two kinds of fact only: its own (a 404, or an acknowledgment that leaves
/// it out), or a complete first page (no `next`) that leaves it out, an entry first heard of
/// after that page included. A page that leaves it out otherwise says nothing of it: it is
/// unplaced, never gone.
struct NoticeLedger: Sendable {
    enum Answer: Sendable {
        /// A first page. `ordered`: a read of the list, whose order replaces the list's when it
        /// is the newest; a page read only to look for one entry orders nothing.
        case firstPage(NoticesPage, ordered: Bool)
        /// A later page asked with `cursor`, of the list whose first page started at `list`.
        case page(NoticesPage, cursor: String, list: Int)
        /// One entry's own answer: its read, an appeal's answer, or a conflict's entry.
        case entry(ModerationNotice)
        /// One entry's own 404.
        case gone(String)
        /// An acknowledgment: the keys asked and the entries answered. An asked entry the answer
        /// leaves out is gone.
        case seen(asked: [ModerationNotice.Key], answered: [ModerationNotice])
    }

    private struct Record: Sendable {
        /// The newest revision the server said, merged.
        var notice: ModerationNotice?
        /// The latest start of a request that said the entry is there, and that it is gone.
        var presentAt = 0
        var absentAt = 0
        /// The latest start of a request that said the held revision (`notice.rev`): of two
        /// answers about the same revision the later request's word is the later one. An older
        /// revision's answer starts later sometimes; it says nothing of this one (review 116-1).
        var revisionAt = 0
        var isPresent: Bool { notice != nil && presentAt > absentAt }
    }

    private var records: [String: Record] = [:]
    private var tick = 0
    /// The newest complete first page: its start and the entries it held. Every entry it left out
    /// is gone as of that start, one first heard of afterwards too (`present`).
    private var complete: (at: Int, held: Set<String>)?
    /// When the first page the list's order began with was asked (0: none yet).
    private(set) var list = 0
    /// The list's entries in the server's order: its first page, then each later page read since.
    private var order: [String] = []
    private var listed: Set<String> = []
    private(set) var next: String?
    /// The server's count of unseen entries, from the list's first page.
    private(set) var unseen = 0
    /// The cursors the list's later pages were asked with.
    private(set) var cursors: Set<String> = []

    /// The newest request's start so far.
    var lastStart: Int { tick }

    /// The next request's start.
    mutating func start() -> Int {
        tick += 1
        return tick
    }

    /// Takes an answer to a request that started at `started`. Returns the entries it made gone.
    @discardableResult
    mutating func apply(_ answer: Answer, startedAt started: Int) -> Set<String> {
        var gone: Set<String> = []
        switch answer {
        case .firstPage(let page, let ordered):
            for notice in page.notices { present(notice, at: started) }
            if page.next == nil {
                let held = Set(page.notices.map(\.id))
                for id in Array(records.keys) where !held.contains(id) {
                    if absent(id, at: started) { gone.insert(id) }
                }
                if started > (complete?.at ?? 0) { complete = (started, held) }
            }
            if ordered, started > list {
                list = started
                order = page.notices.map(\.id)
                listed = Set(order)
                next = page.next
                unseen = page.unseen
                cursors = []
            }
        case .page(let page, let cursor, let of):
            for notice in page.notices { present(notice, at: started) }
            // A page of an older list places nothing: its facts stand, its order does not.
            guard of == list else { break }
            for notice in page.notices where !listed.contains(notice.id) {
                order.append(notice.id)
                listed.insert(notice.id)
            }
            cursors.insert(cursor)
            next = page.next
        case .entry(let notice):
            present(notice, at: started)
        case .gone(let id):
            if absent(id, at: started) { gone.insert(id) }
        case .seen(let asked, let answered):
            for notice in answered { present(notice, at: started) }
            let held = Set(answered.map(\.id))
            for key in asked where !held.contains(key.id) {
                if absent(key.id, at: started) { gone.insert(key.id) }
            }
        }
        return gone
    }

    // MARK: Reading it

    /// The entry as the server last had it, while it stands (nil: gone, or never heard of).
    func entry(_ id: String) -> ModerationNotice? {
        guard let record = records[id], record.isPresent else { return nil }
        return record.notice
    }

    /// The server's newest word is that the entry went.
    func isGone(_ id: String) -> Bool {
        guard let record = records[id] else { return false }
        return record.absentAt > 0 && !record.isPresent
    }

    /// The list's pages hold the entry (it may have gone since).
    func isListed(_ id: String) -> Bool { listed.contains(id) }

    /// The newest word on the entry is as new as the list's first page: what it says stands now.
    /// An older word (an entry the newest first page left unplaced) says nothing of now.
    func isCurrent(_ id: String) -> Bool {
        guard let record = records[id] else { return false }
        return max(record.presentAt, record.absentAt) >= list
    }

    /// The list's entries that stand, in the server's order.
    var placed: [ModerationNotice] { order.compactMap { entry($0) } }

    /// How many entries the list's pages placed (a page that brought none moved nothing).
    var listedCount: Int { order.count }

    // MARK: Pieces

    private mutating func present(_ incoming: ModerationNotice, at started: Int) {
        var record = known(incoming.id)
        if let held = record.notice {
            if incoming.rev > held.rev {
                record.notice = incoming
                record.revisionAt = started
            } else if incoming.rev == held.rev {
                // The later request's word is the later one, whichever arrived last.
                record.notice = started > record.revisionAt ? Self.reconciled(held, incoming) : Self.reconciled(incoming, held)
                record.revisionAt = max(record.revisionAt, started)
            }
        } else {
            record.notice = incoming
            record.revisionAt = started
        }
        record.presentAt = max(record.presentAt, started)
        records[incoming.id] = record
    }

    /// The entry's record; one first heard of after the newest complete first page that left it
    /// out (an older request's answer arriving late) starts with that page's absence.
    private func known(_ id: String) -> Record {
        if let record = records[id] { return record }
        var record = Record()
        if let complete, !complete.held.contains(id) { record.absentAt = complete.at }
        return record
    }

    /// True when this fact made a standing entry gone.
    private mutating func absent(_ id: String, at started: Int) -> Bool {
        var record = known(id)
        let was = record.isPresent
        record.absentAt = max(record.absentAt, started)
        records[id] = record
        return was && !record.isPresent
    }

    /// Two answers about the same revision, `b` the later: what only moves forward stays forward
    /// (seen, the window once started, an appeal once in), whichever arrived last.
    static func reconciled(_ a: ModerationNotice, _ b: ModerationNotice) -> ModerationNotice {
        var out = b
        // At the same revision, currency only moves from true to false (making a decision current
        // again always bumps its revision).
        out.current = a.current && b.current
        out.seen = a.seen || b.seen
        out.toast = out.current && a.toast && b.toast && !out.seen
        // Which phone counted the revision seen never changes once it did: a seen answer says,
        // and a claim never outlives currency.
        out.claimed = out.current && (b.seen ? b.claimed : (a.seen ? a.claimed : b.claimed))
        out.appealUntil = b.appealUntil ?? a.appealUntil
        out.appeal = advanced(a.appeal, b.appeal)
        // The later answer says whether the window is open, unless it was taken before the
        // acknowledgment that opened it. A window the server closed on a seen entry never opens
        // again at the same revision, whatever order the answers arrive in.
        let closed = (a.seen && !a.canAppeal && a.appeal == nil) || (b.seen && !b.canAppeal && b.appeal == nil)
        out.canAppeal = out.appeal == nil && out.state == .active && !closed && (b.canAppeal || (a.canAppeal && !b.seen))
        return out
    }

    private static func advanced(_ a: ModerationNotice.Appeal?, _ b: ModerationNotice.Appeal?) -> ModerationNotice.Appeal? {
        guard let a else { return b }
        guard let b else { return a }
        func step(_ x: ModerationNotice.Appeal) -> Int { x.state == .waiting ? 0 : 1 }
        return step(a) > step(b) ? a : b
    }
}
