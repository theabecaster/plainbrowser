import BrowserCore
import DesignSystem
import Foundation
import Messages
import MessagesCore
import Observation
import PerfSignposts

/// What Your Name in Comments needs from Messages: `MessagesService` in the app, a fake in tests.
@MainActor
public protocol CommentNamesSource: AnyObject {
    /// The signed-in account's id, kept through a ban (a banned account can still remove its name).
    var sessionAccountID: String? { get }
    /// The list can be read: the account is signed in and this phone is ready, or it is banned
    /// (it can still remove its name). Observable: the Passport's row waits for it.
    var canListNames: Bool { get }
    func namesInComments(cursor: String?, as account: String?) async throws(CommentsError) -> CommentNamesPage
    func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError)
}

extension MessagesService: CommentNamesSource {
    public var canListNames: Bool {
        // The ban is recorded before its rule is read; a failed rule lookup must not hide the
        // list from a banned account (Codex round 46, item 4).
        account.isReady || (account == .banned && sessionAccountID != nil)
    }
}

/// Passport > Your Name in Comments (docs/research/comment-mentions-design.md §1.4a): every
/// comment that shows this account's name, newest first, each with Remove My Name. It owns the
/// rows, the paging and the removals. Every read and removal is bound to the account that
/// opened the list.
@MainActor
@Observable
public final class PassportNamesModel {
    public enum Phase: Equatable {
        case loading
        case loaded
        /// The first page failed or the phone is offline: "Couldn't load." with Try Again.
        case failed
        /// A server without the list (an older one): the Passport shows no row.
        case unavailable
    }

    public private(set) var phase: Phase = .loading
    public private(set) var rows: [CommentNameRow] = []
    /// Every listed comment, from the first page, kept in step with the removals.
    public private(set) var count: Int?
    /// The next page is loading: a spinner row under the list.
    public private(set) var isPaging = false
    /// The next page failed: a Try Again row in the spinner's place.
    public private(set) var pagingFailed = false
    /// A removal the server refused: the row is back, and the alert says so.
    public var removalFailed = false

    /// The Passport row's value: "None", the count, or blank while it loads or while any removal
    /// is outstanding (Codex round 51, item 7).
    public var value: String? {
        guard phase == .loaded, !countStale, removing.isEmpty, let count else { return nil }
        return count == 0 ? String(localized: "None") : count.formatted()
    }

    /// The row shows while the list can be read (signed in and this phone ready, or banned)
    /// and the server has it (its first read did not say there is none).
    public var isAvailable: Bool { phase != .unavailable && source.canListNames }

    /// More rows wait past the last one loaded: the list is not at its end.
    public var hasMore: Bool { cursor != nil }

    /// Nothing to show and nothing more to load: the empty state.
    public var isEmpty: Bool { rows.isEmpty && !hasMore && !pagingFailed && !isPaging }

    @ObservationIgnored private let source: any CommentNamesSource
    @ObservationIgnored private var cursor: String?
    /// The account the list was read for; nil until the first read.
    @ObservationIgnored private var account: String?
    /// Which read is the current one: a reopen, a Try Again or an account change makes an
    /// earlier answer stale. Reads only: a removal outlives a reread (Codex round 34, item 2).
    @ObservationIgnored private var generation = 0
    /// Which account's list this is: an account change makes every read and removal still out
    /// belong to no one.
    @ObservationIgnored private var epoch = 0
    /// Monotonically increasing counter bumped whenever `load()` or `loadMore()` starts a read.
    @ObservationIgnored private var readStarted = 0
    /// Removals still out, and removals the server took (keyed by `readStarted` when the removal
    /// settled), for this account: a read started at or before the removal settled never shows
    /// that row again, while a fresh read started afterwards can show a new comment reusing the id
    /// (independent round 31, item 2; Codex round 44, item 2). Tracked by Observation so `value`
    /// hides the count as soon as a removal starts and restores it when all settle (Codex round
    /// 51, item 7).
    private var removing: [UUID: CommentNameRow] = [:]
    @ObservationIgnored private var removed: [UUID: Int] = [:]
    /// A first page is being read: paging waits for its cursor (Codex round 35, item 1).
    @ObservationIgnored private var readsFirstPage = false
    /// Paging was asked while a first page was out.
    @ObservationIgnored private var pagingWanted = false
    /// A reread came back while a removal was out: its count may hold that removal or not, so
    /// the list is read again once every removal has settled (Codex round 35, item 3).
    @ObservationIgnored private var countUnsure = false
    /// How many removals have settled for this list: a read that saw one settle meanwhile is
    /// not sure of its count either (Codex round 36, item 2).
    @ObservationIgnored private var settled = 0
    /// The oldest row the loaded pages reached, removed or not: the cursor stands past it, so a
    /// refused row up to it goes back here, never left to a page that will not bring it (Codex
    /// round 36, item 1).
    @ObservationIgnored private var reached: CommentNameRow?
    /// The oldest row the loaded pages reached (tests: the loaded range).
    var loadedThrough: CommentNameRow? { reached }
    /// Each row's place in the server's own order, as the pages gave it (removed rows keep
    /// theirs): a refused row goes back by it, never by times the app only has to the
    /// millisecond (Codex round 37, item 1: the server orders by the microsecond). A row with a
    /// place is within the loaded range by definition.
    @ObservationIgnored private var places: [UUID: Int] = [:]
    /// The count waits for a read that could not be made: the row shows no value until one
    /// succeeds (Codex round 37, item 2).
    private var countStale = false
    /// Following the account and the phone's readiness (`startFollowing`).
    @ObservationIgnored private var follows = false
    /// A row tapped: the comment where it stands (a tab at the site, the sheet at the comment).
    @ObservationIgnored public var onOpen: @MainActor (CommentMentionTarget) -> Void = { _ in }

    public init(source: any CommentNamesSource) {
        self.source = source
    }

    /// The app's one list per Messages service: every Passport opening shows the same one, so
    /// one model follows the account for the app's life and nothing piles up per opening (Codex
    /// round 34, item 4).
    private static var shared: [ObjectIdentifier: PassportNamesModel] = [:]

    public static func shared(for source: any CommentNamesSource) -> PassportNamesModel {
        let key = ObjectIdentifier(source)
        if let model = shared[key] { return model }
        let model = PassportNamesModel(source: source)
        shared[key] = model
        model.startFollowing()
        return model
    }

    /// Follows the signed-in account and the phone's readiness (independent round 30, item 1;
    /// Codex round 33, item 4): an account change forgets the last account's rows at once and
    /// drops every read and removal still out; once the list can be read, it is. The
    /// observation holds the model weakly and is registered again after each change, so no task
    /// waits and nothing outlives the model past the next change.
    public func startFollowing() {
        guard !follows else { return }
        follows = true
        observe()
        if source.canListNames, phase == .loading { Task { await load() } }
    }

    private func observe() {
        let source = source
        withObservationTracking {
            _ = source.sessionAccountID
            _ = source.canListNames
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observe()
                self.sourceChanged()
            }
        }
    }

    private func sourceChanged() {
        let changed = !isOwn(source.sessionAccountID) && (account != nil || phase != .loading)
        if changed { forget() }
        guard source.sessionAccountID != nil, source.canListNames, changed || phase == .loading || phase == .failed else { return }
        Task { await load() }
    }

    /// Each Passport opening: the list read anew when it can be.
    public func refresh() async {
        guard source.canListNames else { return }
        await load()
    }

    /// Whether `id` is the account this list was read for.
    private func isOwn(_ id: String?) -> Bool {
        id?.lowercased() == account?.lowercased()
    }

    /// Another account's list, or none: nothing of the last one stays.
    private func forget() {
        generation += 1
        epoch += 1
        account = source.sessionAccountID
        rows = []
        count = nil
        cursor = nil
        isPaging = false
        pagingFailed = false
        removalFailed = false
        removing = [:]
        removed = [:]
        readStarted = 0
        readsFirstPage = false
        countUnsure = false
        reached = nil
        places = [:]
        countStale = false
        phase = .loading
    }

    /// Rows a removal is taking, or took after `read` started, never come back from that read
    /// (Codex round 44, item 2).
    private func shown(_ list: [CommentNameRow], read: Int) -> [CommentNameRow] {
        list.filter { row in
            guard removing[row.commentID] == nil else { return false }
            if let at = removed[row.commentID], read <= at { return false }
            return true
        }
    }

    /// The first page, for the account signed in now. A page request still out belongs to the
    /// read it was made for: paging starts over with this one (Codex round 34, item 1).
    public func load() async {
        // Another account than the list's: everything of the last one goes first, before
        // anything waits (Codex round 35, item 2: a refresh that ran before the observer kept
        // the old rows on a failed read).
        if !isOwn(source.sessionAccountID), account != nil || phase != .loading { forget() }
        generation += 1
        let mine = generation
        readStarted += 1
        let read = readStarted
        let account = source.sessionAccountID
        self.account = account
        // A next page still out, or one that failed, is dropped with the old read, but not its
        // demand: the new first page pages on by itself, as its last row may be the one already
        // on screen (Codex round 43, item 1; Codex round 44, item 3).
        if isPaging || pagingFailed { pagingWanted = true }
        isPaging = false
        pagingFailed = false
        readsFirstPage = true
        defer { if mine == generation { readsFirstPage = false } }
        let settledBefore = settled
        let state = Signposts.signposter.beginInterval(Signposts.commentsNamesList)
        defer { Signposts.signposter.endInterval(Signposts.commentsNamesList, state) }
        if phase != .loaded { phase = .loading }
        do {
            let page = try await source.namesInComments(cursor: nil, as: account)
            guard mine == generation else { return }
            rows = shown(page.rows, read: read)
            cursor = page.cursor
            if pagingWanted {
                pagingWanted = false
                if page.cursor != nil { Task { await loadMore() } }
            }
            reached = page.rows.last
            places = [:]
            for (index, row) in page.rows.enumerated() { places[row.commentID] = index }
            countStale = false
            // A removal still out may or may not be in the server's count: taken as not yet,
            // and read again once it settles; one that settled while this read was out, now.
            count = max(0, (page.count ?? page.rows.count) - removing.count)
            phase = .loaded
            if !removing.isEmpty {
                // Hide the count while any removal is still out: the server's count may already
                // omit it, so subtracting `removing.count` could show "None" beside a row until
                // the reread once removals settle (Codex round 45, item 4).
                countUnsure = true
                countStale = true
            } else if settled != settledBefore {
                countStale = true
                Task { await load() }
            }
        } catch CommentsError.notFound {
            guard mine == generation else { return }
            phase = .unavailable
        } catch {
            guard mine == generation else { return }
            // Failed or offline: "Couldn't load." with Try Again (design §1.4a), over a list
            // kept from before too, so an old list (an old "None" above all) never stands as
            // all there is (independent round 40, item 3). Paging asked meanwhile waits for
            // the read that succeeds.
            phase = .failed
            pagingWanted = false
        }
    }

    /// The next page, as the last rows come on screen; once at a time.
    public func loadMore() async {
        // Asked while a first page is out: kept, and asked again on its cursor once it lands
        // (Codex round 38, item 1: the last row was already on screen and never appeared again).
        if readsFirstPage { pagingWanted = true; return }
        guard phase == .loaded, let cursor, !isPaging else { return }
        let mine = generation
        readStarted += 1
        let read = readStarted
        isPaging = true
        pagingFailed = false
        let state = Signposts.signposter.beginInterval(Signposts.commentsNamesPage)
        defer { Signposts.signposter.endInterval(Signposts.commentsNamesPage, state) }
        do {
            let page = try await source.namesInComments(cursor: cursor, as: account)
            guard mine == generation else { return }
            isPaging = false
            let known = Set(rows.map(\.id))
            rows += shown(page.rows, read: read).filter { !known.contains($0.id) }
            self.cursor = page.cursor
            if let last = page.rows.last { reached = last }
            let start = places.count
            for (index, row) in page.rows.enumerated() where places[row.commentID] == nil { places[row.commentID] = start + index }
        } catch {
            guard mine == generation else { return }
            isPaging = false
            pagingFailed = true
        }
    }

    /// Remove My Name: the row leaves at once; a refusal brings it back and says so. A comment
    /// deleted or hidden since the list loaded answers as a removal (the server's answer is the
    /// same for every comment), so its row simply goes. A reread while it is out neither brings
    /// the row back nor drops its outcome; an account change does drop it.
    public func remove(_ row: CommentNameRow) async {
        guard let index = rows.firstIndex(of: row) else { return }
        rows.remove(at: index)
        removing[row.commentID] = row
        if let count { self.count = max(0, count - 1) }
        let mine = epoch
        let outcome: Result<Void, CommentsError>
        do {
            try await source.removeMyName(fromComment: row.commentID, as: account)
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        guard mine == epoch else { return }
        settled += 1
        switch outcome {
        case .success:
            // Done, or gone meanwhile (the server answers a removal the same for every comment):
            // nothing shows the name, which is what was asked. A "not found" is no such answer:
            // a server without the route removed nothing (independent round 38, item 2). Scoped
            // to reads already started when this removal settled, so a later fresh read can show
            // a new comment that reused this id (Codex round 44, item 2).
            removed[row.commentID] = readStarted
            if let at = rows.firstIndex(of: row) { rows.remove(at: at) }
        case .failure:
            if let count { self.count = count + 1 }
            // Back only where the loaded rows reach; past them, the next page brings it.
            if !rows.contains(row), places[row.commentID] != nil { putBack(row) }
            removalFailed = true
            Haptic.failed.play()
        }
        // The count a reread gave while removals were out is read again once all have settled.
        // Mark `countStale` before clearing the last entry in `removing` so `value` stays nil
        // without flashing a stale count (Codex round 51, item 7).
        let needsRefresh = removing.count == 1 && removing[row.commentID] != nil && countUnsure
        if needsRefresh {
            countUnsure = false
            countStale = true
        }
        removing[row.commentID] = nil
        if needsRefresh {
            Task { await load() }
        }
    }

    /// A refused removal's row, back in its place by the server's order as the pages gave it:
    /// other removals out at the same time may have moved every index since (Codex code round
    /// 33, item 3).
    private func putBack(_ row: CommentNameRow) {
        guard !rows.contains(row), let place = places[row.commentID] else { return }
        let index = rows.firstIndex { (places[$0.commentID] ?? .max) > place } ?? rows.count
        rows.insert(row, at: index)
    }

    /// A row tapped: the comment where it stands, at the site's root (no page is kept here).
    public func open(_ row: CommentNameRow) {
        onOpen(CommentMentionTarget(host: row.host, comment: row.commentID, page: nil))
    }
}

#if DEBUG
/// Your Name in Comments on a scripted account (`-PlainPassport names`): three comments, the
/// first the scripted Site Comments thread's own (`-PlainTestComments shared` on `nytimes.com`),
/// so a tap opens the sheet at it. Remove My Name always works.
final class CommentNamesFixtureSource: CommentNamesSource {
    let sessionAccountID: String? = "00000000-0000-7000-8000-00000000000a"
    let canListNames = true
    private var rows: [CommentNameRow]

    init(empty: Bool) {
        let now = Date()
        func id(_ tail: String) -> UUID { UUID(uuidString: "00000000-0000-7000-8000-0000000000" + tail)! }
        rows = empty ? [] : [
            CommentNameRow(commentID: id("cc"), host: "nytimes.com", authorHandle: "ana", createdAt: now.addingTimeInterval(-2 * 3600)),
            CommentNameRow(commentID: id("d1"), host: "theverge.com", authorHandle: "ben", createdAt: now.addingTimeInterval(-3 * 86400)),
            CommentNameRow(commentID: id("d2"), host: "example.org", authorHandle: "cara", createdAt: now.addingTimeInterval(-150 * 86400)),
        ]
    }

    func namesInComments(cursor: String?, as account: String?) async throws(CommentsError) -> CommentNamesPage {
        CommentNamesPage(rows: rows, cursor: nil, count: rows.count)
    }

    func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError) {
        rows.removeAll { $0.commentID == id }
    }
}
#endif
