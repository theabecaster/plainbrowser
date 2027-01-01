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
    /// Kept through a ban: a banned account can still remove its name.
    var sessionAccountID: String? { get }
    /// Signed in and this phone is ready, or banned (it can still remove its name). Observable.
    var canListNames: Bool { get }
    func namesInComments(cursor: String?, as account: String?) async throws(CommentsError) -> CommentNamesPage
    func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError)
}

extension MessagesService: CommentNamesSource {
    public var canListNames: Bool {
        // A failed rule lookup must not hide the list from a banned account.
        account.isReady || (account == .banned && sessionAccountID != nil)
    }
}

/// Passport > Your Name in Comments: every comment that shows this account's name, newest first.
/// Every read and removal is bound to the account that opened the list.
@MainActor
@Observable
public final class PassportNamesModel {
    public enum Phase: Equatable {
        case loading
        case loaded
        /// The first page failed or the phone is offline.
        case failed
        /// A server without the list (an older one): the Passport shows no row.
        case unavailable
    }

    public private(set) var phase: Phase = .loading
    public private(set) var rows: [CommentNameRow] = []
    /// Kept in step with the removals.
    public private(set) var count: Int?
    public private(set) var isPaging = false
    /// The next page failed: a Try Again row in the spinner's place.
    public private(set) var pagingFailed = false
    /// The server refused a removal: the row is back.
    public var removalFailed = false

    /// "None", the count, or blank while it loads or while any removal is out.
    public var value: String? {
        guard phase == .loaded, !countStale, removing.isEmpty, let count else { return nil }
        return count == 0 ? String(localized: "None") : count.formatted()
    }

    public var isAvailable: Bool { phase != .unavailable && source.canListNames }

    public var hasMore: Bool { cursor != nil }

    public var isEmpty: Bool { rows.isEmpty && !hasMore && !pagingFailed && !isPaging }

    @ObservationIgnored private let source: any CommentNamesSource
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var account: String?
    /// Which read is current: a reopen, a Try Again or an account change makes an earlier answer stale.
    /// A removal outlives a reread.
    @ObservationIgnored private var generation = 0
    /// Which account's list this is: an account change drops every read and removal still out.
    @ObservationIgnored private var epoch = 0
    /// Bumped whenever `load()` or `loadMore()` starts a read.
    @ObservationIgnored private var readStarted = 0
    /// Removals still out, and removals the server took (with `readStarted` as each settled): a read
    /// started by then never shows that row again, a later one can show a new comment reusing the id.
    /// Observed, so `value` hides the count while a removal is out.
    private var removing: [UUID: CommentNameRow] = [:]
    @ObservationIgnored private var removed: [UUID: Int] = [:]
    /// A first page is being read: paging waits for its cursor.
    @ObservationIgnored private var readsFirstPage = false
    @ObservationIgnored private var pagingWanted = false
    /// A reread came back while a removal was out: its count may or may not hold that removal, so the
    /// list is read again once all have settled.
    @ObservationIgnored private var countUnsure = false
    /// How many removals have settled: a read that saw one settle meanwhile is not sure of its count.
    @ObservationIgnored private var settled = 0
    /// The oldest row the loaded pages reached, removed or not: a refused row up to it goes back here,
    /// as no later page will bring it.
    @ObservationIgnored private var reached: CommentNameRow?
    var loadedThrough: CommentNameRow? { reached }
    /// Each row's place in the server's own order; removed rows keep theirs. A refused row goes back by
    /// it, never by times: the server orders by the microsecond, the app has only the millisecond.
    @ObservationIgnored private var places: [UUID: Int] = [:]
    /// A needed reread could not be made: no value until one succeeds.
    private var countStale = false
    /// Following the account and the phone's readiness (`startFollowing`).
    @ObservationIgnored private var follows = false
    @ObservationIgnored public var onOpen: @MainActor (CommentMentionTarget) -> Void = { _ in }

    public init(source: any CommentNamesSource) {
        self.source = source
    }

    /// One list per Messages service, so nothing piles up per Passport opening.
    private static var shared: [ObjectIdentifier: PassportNamesModel] = [:]

    public static func shared(for source: any CommentNamesSource) -> PassportNamesModel {
        let key = ObjectIdentifier(source)
        if let model = shared[key] { return model }
        let model = PassportNamesModel(source: source)
        shared[key] = model
        model.startFollowing()
        return model
    }

    /// An account change forgets the last account's rows at once; the list is read as soon as it can
    /// be. The observation holds the model weakly and is registered again after each change.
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

    public func refresh() async {
        guard source.canListNames else { return }
        await load()
    }

    private func isOwn(_ id: String?) -> Bool {
        id?.lowercased() == account?.lowercased()
    }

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

    /// Rows a removal is taking, or took after `read` started, never come back from that read.
    private func shown(_ list: [CommentNameRow], read: Int) -> [CommentNameRow] {
        list.filter { row in
            guard removing[row.commentID] == nil else { return false }
            if let at = removed[row.commentID], read <= at { return false }
            return true
        }
    }

    /// The first page, for the account signed in now. Paging starts over with it.
    public func load() async {
        // Before anything waits, so a failed read never keeps another account's rows.
        if !isOwn(source.sessionAccountID), account != nil || phase != .loading { forget() }
        generation += 1
        let mine = generation
        readStarted += 1
        let read = readStarted
        let account = source.sessionAccountID
        self.account = account
        // A next page still out is dropped but not its demand: the last row may already be on screen, and
        // would not ask again.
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
            // A removal still out may or may not be in the server's count: taken as not yet, and read again
            // once it settles.
            count = max(0, (page.count ?? page.rows.count) - removing.count)
            phase = .loaded
            if !removing.isEmpty {
                // The server's count may already omit the removal: subtracting it again could show "None" beside a
                // row.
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
            // Over a kept list too, so an old one never stands as all there is.
            phase = .failed
            pagingWanted = false
        }
    }

    /// Once at a time.
    public func loadMore() async {
        // Asked again once the first page lands: the last row is already on screen and will not appear
        // again.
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

    /// The row leaves at once; a refusal brings it back and says so. A reread while the removal is out
    /// neither brings the row back nor drops its outcome; an account change drops it.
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
            // Done, or gone meanwhile: the server answers both the same. A "not found" is no such answer: a
            // server without the route removed nothing. Scoped to reads already started, so a later one can
            // show a new comment that reused this id.
            removed[row.commentID] = readStarted
            if let at = rows.firstIndex(of: row) { rows.remove(at: at) }
        case .failure:
            if let count { self.count = count + 1 }
            // Back only where the loaded rows reach; past them, the next page brings it.
            if !rows.contains(row), places[row.commentID] != nil { putBack(row) }
            removalFailed = true
            Haptic.failed.play()
        }
        // Set before the last entry leaves `removing`, so `value` stays nil without flashing a stale count.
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

    /// By the server's order: other removals may have moved every index since.
    private func putBack(_ row: CommentNameRow) {
        guard !rows.contains(row), let place = places[row.commentID] else { return }
        let index = rows.firstIndex { (places[$0.commentID] ?? .max) > place } ?? rows.count
        rows.insert(row, at: index)
    }

    public func open(_ row: CommentNameRow) {
        onOpen(CommentMentionTarget(host: row.host, comment: row.commentID, page: nil))
    }
}

#if DEBUG
/// `-PlainPassport names`: three comments, the first the scripted Site Comments thread's own
/// (`-PlainTestComments shared` on `nytimes.com`). Remove My Name always works.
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
