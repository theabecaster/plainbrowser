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
        account.isReady || (bannedRule != nil && sessionAccountID != nil)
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

    /// The Passport row's value: "None", the count, or blank while it loads.
    public var value: String? {
        guard phase == .loaded, let count else { return nil }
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
    /// The account the list was opened for; nil until the first read.
    @ObservationIgnored private var account: String?
    /// Which load is the current one: a Try Again or a reopen makes an earlier answer stale.
    @ObservationIgnored private var generation = 0
    /// A row tapped: the comment where it stands (a tab at the site, the sheet at the comment).
    @ObservationIgnored public var onOpen: @MainActor (CommentMentionTarget) -> Void = { _ in }

    public init(source: any CommentNamesSource) {
        self.source = source
    }

    /// The first page once the list can be read (Codex code round 33, item 4: a phone still
    /// setting up read too early and kept a blank value once it was ready).
    public func loadWhenReady() async {
        guard await Self.waitUntilReady(source) else { return }
        await load()
    }

    /// Waits until `source` can list (true), or the task is cancelled (false). Holds no model.
    static func waitUntilReady(_ source: any CommentNamesSource) async -> Bool {
        while !source.canListNames {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = source.canListNames } onChange: { done.resume() }
            }
            if Task.isCancelled { return false }
        }
        return true
    }

    /// Follows the signed-in account while the list lives (independent round 30, item 1): when
    /// it changes (a Sign Out, an account deleted elsewhere, another account), the rows go at
    /// once, every read and removal still out is dropped, and the new account's list is read once
    /// it can be.
    /// `model` is asked anew at each change and holds nothing (a weak reference): the loop
    /// ends once the Passport let the list go.
    public static func followAccount(of source: any CommentNamesSource, model: @escaping @MainActor () -> PassportNamesModel?) async {
        while !Task.isCancelled {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = source.sessionAccountID } onChange: { done.resume() }
            }
            guard !Task.isCancelled else { return }
            // Nil: the list is gone. No strong reference outlives this line, across the wait below.
            let changed: Bool? = model().map { current in
                guard !current.isOwn(source.sessionAccountID) else { return false }
                current.forget()
                return true
            }
            guard let changed else { return }
            guard changed, source.sessionAccountID != nil, await waitUntilReady(source) else { continue }
            await model()?.load()
        }
    }

    /// Whether `id` is the account this list was read for.
    private func isOwn(_ id: String?) -> Bool {
        id?.lowercased() == account?.lowercased()
    }

    /// Another account's list, or none: nothing of the last one stays.
    private func forget() {
        generation += 1
        account = source.sessionAccountID
        rows = []
        count = nil
        cursor = nil
        isPaging = false
        pagingFailed = false
        removalFailed = false
        phase = .loading
    }

    /// The first page, for the account signed in now.
    public func load() async {
        generation += 1
        let mine = generation
        let account = source.sessionAccountID
        self.account = account
        let state = Signposts.signposter.beginInterval(Signposts.commentsNamesList)
        defer { Signposts.signposter.endInterval(Signposts.commentsNamesList, state) }
        if phase != .loaded { phase = .loading }
        pagingFailed = false
        do {
            let page = try await source.namesInComments(cursor: nil, as: account)
            guard mine == generation else { return }
            rows = page.rows
            cursor = page.cursor
            count = page.count ?? page.rows.count
            phase = .loaded
        } catch CommentsError.notFound {
            guard mine == generation else { return }
            phase = .unavailable
        } catch {
            guard mine == generation else { return }
            if phase != .loaded { phase = .failed }
        }
    }

    /// The next page, as the last rows come on screen; once at a time.
    public func loadMore() async {
        guard phase == .loaded, let cursor, !isPaging else { return }
        let mine = generation
        isPaging = true
        pagingFailed = false
        defer { if mine == generation { isPaging = false } }
        do {
            let page = try await source.namesInComments(cursor: cursor, as: account)
            guard mine == generation else { return }
            let known = Set(rows.map(\.id))
            rows += page.rows.filter { !known.contains($0.id) }
            self.cursor = page.cursor
        } catch {
            guard mine == generation else { return }
            pagingFailed = true
        }
    }

    /// Remove My Name: the row leaves at once; a refusal brings it back and says so. A comment
    /// deleted or hidden since the list loaded answers as a removal (the server's answer is the
    /// same for every comment), so its row simply goes.
    public func remove(_ row: CommentNameRow) async {
        guard let index = rows.firstIndex(of: row) else { return }
        rows.remove(at: index)
        if let count { self.count = max(0, count - 1) }
        let mine = generation
        do {
            try await source.removeMyName(fromComment: row.commentID, as: account)
        } catch CommentsError.notFound {
            // Gone meanwhile: nothing shows the name, which is what was asked.
        } catch {
            // The list was forgotten or read anew meanwhile: the row is not put back into it.
            guard mine == generation else { return }
            putBack(row)
            if let count { self.count = count + 1 }
            removalFailed = true
            Haptic.failed.play()
        }
    }

    /// A refused removal's row, back in its place by the list's own order (newest first, then
    /// by id, as the server pages): other removals out at the same time may have moved every
    /// index since (Codex code round 33, item 3).
    private func putBack(_ row: CommentNameRow) {
        guard !rows.contains(row) else { return }
        let index = rows.firstIndex { other in
            other.createdAt < row.createdAt || (other.createdAt == row.createdAt && other.commentID.uuidString < row.commentID.uuidString)
        } ?? rows.count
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
