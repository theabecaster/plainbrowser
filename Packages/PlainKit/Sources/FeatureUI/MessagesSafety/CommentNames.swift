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
    func namesInComments(cursor: String?, as account: String?) async throws(CommentsError) -> CommentNamesPage
    func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError)
}

extension MessagesService: CommentNamesSource {}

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

    /// The row shows while the server has the list (its first read did not say there is none).
    public var isAvailable: Bool { phase != .unavailable }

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
        do {
            try await source.removeMyName(fromComment: row.commentID, as: account)
        } catch CommentsError.notFound {
            // Gone meanwhile: nothing shows the name, which is what was asked.
        } catch {
            rows.insert(row, at: min(index, rows.count))
            if let count { self.count = count + 1 }
            removalFailed = true
            Haptic.failed.play()
        }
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
