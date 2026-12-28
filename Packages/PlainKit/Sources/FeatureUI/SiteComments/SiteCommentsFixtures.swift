#if os(iOS) && DEBUG
import BrowserCore
import DesignSystem
import Foundation
import Messages
import SwiftUI

/// Site Comments' states on fake data with a scripted client, for UI tests and captures (Debug
/// builds only): every screen and state of docs/research/site-comments.md, section 8, with
/// `-PlainTestComments <state>` (section 14). The page sheet's row then opens that state, and
/// nothing reaches a network.
public enum SiteCommentsFixture: String, CaseIterable, Sendable {
    case loaded, expanded
    case moreReplies = "more-replies"
    case loading, empty
    case emptySignedOut = "empty-signed-out"
    case signedOut = "signed-out"
    case offline, failed
    case hostOff = "host-off"
    case optedOut = "opted-out"
    case globalOff = "global-off"
    case readOnly = "read-only"
    case banned, replying, counter
    case overLimit = "over-limit"
    case pending
    case postOffline = "post-offline"
    case postRefused = "post-refused"
    case postLimit = "post-limit"
    case toast, shared
    /// The reader's own comment alone in the thread. Two others came meanwhile: the read after its
    /// Delete brings them.
    case ownAlone = "own-alone"
    /// The same, its Delete refused after a moment.
    case deleteRefused = "delete-refused"
    case sharedReply = "shared-reply"
    case sharedGone = "shared-gone"
    case report
    /// Signed in, this phone still setting up Messages (review §4).
    case settingUp = "setting-up"
    /// Comment mentions on (docs/research/comment-mentions-design.md): friends to name, a
    /// comment naming the reader (Remove My Name) and one naming a friend, the page to
    /// send.
    case mentions
    // Site claims (docs/research/site-claim-design.md).
    /// A site whose owner manages it, as anyone sees it: a pinned comment and three hidden ones.
    case claimed
    /// The same, opened at what the owner hid.
    case hidden
    /// This account is the owner: the thread, the hidden list, and the thread turned off.
    case owner
    case ownerHidden = "owner-hidden"
    case ownerOff = "owner-off"
    /// The claim screen: a new claim (its first look finds the record once Plain is left and
    /// opened again), and each of its other states.
    case claimNew = "claim-new"
    case claimStill = "claim-still"
    case claimWrong = "claim-wrong"
    case claimTaken = "claim-taken"
    case claimMissing = "claim-missing"
    case claimFound = "claim-found"
    case claimActive = "claim-active"
    case claimEnded = "claim-ended"
    case claimRefused = "claim-refused"

    /// The claim this account has on the site.
    @MainActor var claim: SiteClaim? {
        let host = SiteCommentsFixtures.host
        return switch self {
        case .owner, .ownerHidden, .claimActive: SiteClaimFixtures.claim(.active, host: host)
        case .ownerOff: SiteClaimFixtures.claim(.active, host: host, mode: .off)
        case .claimStill, .claimFound: SiteClaimFixtures.claim(.still, host: host)
        case .claimWrong: SiteClaimFixtures.claim(.wrong, host: host)
        case .claimTaken: SiteClaimFixtures.claim(.taken, host: host)
        case .claimMissing: SiteClaimFixtures.claim(.missing, host: host)
        default: nil
        }
    }

    public var title: String {
        switch self {
        case .loaded: "Thread, signed in"
        case .expanded: "A sub-thread open"
        case .moreReplies: "More Replies"
        case .loading: "Loading (after 0.5 s)"
        case .empty: "Empty"
        case .emptySignedOut: "Empty, signed out"
        case .signedOut: "Thread, signed out"
        case .offline: "Offline"
        case .failed: "Couldn't load"
        case .hostOff: "Off for this site"
        case .optedOut: "The site's owner opted out"
        case .globalOff: "Off everywhere"
        case .readOnly: "Read-only"
        case .banned: "Account ended"
        case .replying: "Replying, keyboard up"
        case .counter: "Counter (30 left)"
        case .overLimit: "Past 500"
        case .pending: "Posting (pending row)"
        case .postOffline: "Post failed: offline"
        case .postRefused: "Post refused: links"
        case .postLimit: "Post refused: a limit"
        case .toast: "Like failed (toast)"
        case .ownAlone: "One's own comment alone"
        case .deleteRefused: "Delete refused"
        case .shared: "Opened at a shared comment"
        case .sharedReply: "Opened at a shared reply"
        case .sharedGone: "The shared comment is gone"
        case .report: "Report"
        case .settingUp: "Signed in, setting up"
        case .mentions: "Mentions"
        case .claimed: "A managed site"
        case .hidden: "Hidden by the site"
        case .owner: "The site's owner"
        case .ownerHidden: "The owner's hidden list"
        case .ownerOff: "Turned off by its owner"
        case .claimNew: "Claim: new"
        case .claimStill: "Claim: still waiting"
        case .claimWrong: "Claim: wrong value"
        case .claimTaken: "Claim: someone else's"
        case .claimMissing: "Claim: record missing"
        case .claimFound: "Claim: found on the first look"
        case .claimActive: "Claim: yours"
        case .claimEnded: "Claim: ended"
        case .claimRefused: "Claim: not possible"
        }
    }
}

@MainActor public enum SiteCommentsFixtures {
    /// The launch argument: `-PlainTestComments <state>`.
    public static let argument = "-PlainTestComments"

    /// The state the launch asked for, nil in an ordinary run.
    public static var requested: SiteCommentsFixture? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument) else { return nil }
        return index + 1 < arguments.count ? SiteCommentsFixture(rawValue: arguments[index + 1]) ?? .loaded : .loaded
    }

    public static let host = "nytimes.com"
    static let me = "robin"

    /// The fake thread's authors' accounts, as the scripted Passport (`-PlainPassport comments`)
    /// knows them: Ana a friend, Leo asked this account, Mira was asked, Nadia is blocked, Jules a
    /// stranger it can find, Sam an account that is gone (Add finds nobody). Robin is the reader.
    public static let authors: [String: String] = [
        me: account(1), "ana": account(2), "leo": account(4), "jules": account(31), "mira": account(32), "nadia": account(33),
        "sam_k": account(34), "omar": account(35), "ines": account(36), "kai": account(37), "noor": account(38),
    ]

    public static func account(_ number: Int) -> String { String(format: "00000000-0000-7000-8000-%012d", number) }

    /// Independently fixed id for Mira's reply in `sharedReply`, never copied from `routed` so a
    /// wrong routed id cannot make a `shared-reply` test pass (Codex round 47, item 5).
    public static let sharedReplyID = UUID(uuidString: "00000000-0000-7000-8000-0000000000cd")!

    /// The sheet's model for a scenario, set up to show it once the first read answers.
    /// - Parameter tintHold: how long a shared comment keeps its tint (longer for a still capture).
    /// - Parameter routed: the comment a route opens the sheet at (a mention row's tap). In
    ///   `sharedReply` Mira's reply keeps an independently fixed id (`fixedTarget ?? sharedReplyID`),
    ///   so `routed` opens it only when it equals that id; no comment takes `routed` in
    ///   `sharedGone`; Jules's comment takes it otherwise when `fixedTarget` is nil.
    /// - Parameter fixedTarget: the scenario's target (Mira's reply in `sharedReply`, Jules's
    ///   comment otherwise) keeps this id whatever the route passes, and the sheet opens at nothing
    ///   by itself: only a route that passed exactly this id marks it (a test of the routing
    ///   itself, `-PlainTestCommentsTarget <id>`).
    public static func model(
        for scenario: SiteCommentsFixture, host: String = host, tintHold: Duration = FixedChoices.commentSharedTintHold,
        openAt routed: UUID? = nil, fixedTarget: UUID? = nil
    ) -> SiteCommentsModel {
        model(for: scenario, host: host, tintHold: tintHold, openAt: routed, fixedTarget: fixedTarget) { _, _ in }
    }

    /// The same, with the scenario's script changed by a test.
    static func model(
        for scenario: SiteCommentsFixture, host: String = host, tintHold: Duration = FixedChoices.commentSharedTintHold,
        openAt routed: UUID? = nil, fixedTarget: UUID? = nil, edit: (inout ScriptedSiteComments.Script, FakeThread) -> Void
    ) -> SiteCommentsModel {
        let now = Date()
        let julesID = scenario == .sharedReply
            ? UUID()
            : (fixedTarget ?? (scenario == .sharedGone ? nil : routed) ?? UUID())
        // Mira's reply keeps a fixed id independent of `routed` so only a matching routed id opens
        // it (Codex round 47, item 5).
        let miraID = scenario == .sharedReply ? (fixedTarget ?? Self.sharedReplyID) : UUID()
        let data = FakeThread(now: now, jules: julesID, miraReply: miraID)
        var script = ScriptedSiteComments.Script(page: SiteCommentsPage(comments: data.roots), replies: data.replies)
        var account = SiteCommentsAccount.signedIn(handle: me, hasConversations: true)
        var openAt: UUID?
        switch scenario {
        case .loading: script.read = .never
        case .empty: script.page = SiteCommentsPage(comments: [])
        case .emptySignedOut:
            script.page = SiteCommentsPage(comments: [])
            account = .signedOut
        case .signedOut: account = .signedOut
        case .offline: script.read = .fails(.failed(.offline))
        case .failed: script.read = .fails(.failed(.server))
        case .hostOff: script.read = .fails(.off(.host))
        case .optedOut: script.read = .fails(.off(.optedOut))
        case .globalOff: script.read = .fails(.off(.everywhere))
        case .readOnly: script.page.isReadOnly = true
        case .banned: account = .banned(rule: 6)
        case .settingUp: account = .settingUp
        case .pending: script.post = .never
        case .postOffline: script.post = .fails(.offline)
        case .postRefused: script.post = .fails(.linksNotAllowed)
        case .postLimit: script.post = .fails(.limited(seconds: 240))
        case .toast: script.likeFails = true
        case .ownAlone, .deleteRefused:
            script.arrivals = Array(data.roots.filter { $0.handle != me }.prefix(2))
            script.page = SiteCommentsPage(comments: [
                SiteComment(authorID: Self.account(1), handle: me, isOwn: true, body: "The new page is so easy to read.", created: now),
            ])
            script.deleteFails = scenario == .deleteRefused
            script.deleteTakes = .milliseconds(scenario == .deleteRefused ? 900 : 200)
        case .shared: openAt = data.jules
        case .sharedReply:
            // Do not fall back to Mira's reply when no routed id arrives: a dropped id must not
            // make `shared-reply` UI tests pass (independent round 43, item 5).
            script.shared = (data.replies[data.ana]![1], data.roots[0])
        case .sharedGone: openAt = UUID()
        case .mentions:
            script.page = SiteCommentsPage(comments: data.mentioning + data.roots, mentionsOn: true)
            script.handles = Dictionary(uniqueKeysWithValues: friends.map { ($0.id, $0.handle) })
        case .claimed, .hidden, .owner, .ownerHidden: script.setHidden(data)
        case .ownerOff: script.read = .fails(.off(.optedOut))
        default: break
        }
        // The scripted server takes site claims, as Plain's does; an older one never says so.
        script.page.hasSiteTools = true
        edit(&script, data)
        if fixedTarget != nil { openAt = nil }
        if let routed { openAt = routed }
        let model = SiteCommentsModel(
            host: host, account: account, client: ScriptedSiteComments(script: script), openAt: openAt, tintHold: tintHold,
            now: { now }
        )
        // Every state offers what the app does there: This Is My Site, or the owner's.
        var claim = scenario.claim
        claim?.host = host
        model.claims = SiteClaimFixtures.claims(
            claim.map { [$0] } ?? [], refuses: scenario == .claimRefused ? .notClaimable : nil, found: scenario == .claimFound
        )
        Task { [claims = model.claims] in await claims?.refresh() }
        if scenario == .mentions {
            model.mentionFriends = { friends }
            model.ownAccountID = { Self.account(1) }
            model.pageIsFixed = true
            model.setPage(page)
        }
        model.onFirstShown = { [weak model] in
            guard let model else { return }
            switch scenario {
            case .expanded: model.toggleReplies(of: data.ana)
            case .moreReplies:
                model.toggleReplies(of: data.sam)
                // The first page's last reply, so "More Replies" under it is on screen.
                if let last = data.replies[data.sam]?.prefix(20).last {
                    Task {
                        try? await Task.sleep(for: .milliseconds(600))
                        model.scroll(to: last.id)
                    }
                }
            case .replying: model.reply(to: data.roots[0])
            case .counter:
                model.draft = String(repeating: longDraft, count: 6).prefix(470).description
                model.focusField()
            case .overLimit:
                model.draft = String(repeating: longDraft, count: 6).prefix(512).description
                model.focusField()
            case .pending:
                model.draft = "The archive search got better too."
                model.post()
            case .postOffline, .postLimit:
                model.draft = "The archive search got better too."
                model.post()
            case .postRefused:
                model.draft = "Gift link: www.nytimes.com/gift/cookies"
                model.post()
            case .toast: model.toggleLike(data.roots[0])
            case .report: model.report(data.roots[2])
            case .hidden, .ownerHidden: model.openHidden()
            case .claimNew, .claimStill, .claimWrong, .claimTaken, .claimMissing, .claimFound, .claimActive, .claimRefused:
                Task {
                    await model.claims?.refresh()
                    model.openClaim()
                }
            case .claimEnded:
                // As the Passport's Sites opens it: one that ended shows as it is.
                let ended = SiteClaimFixtures.claims([SiteClaimFixtures.claim(.ended, host: host)])
                Task {
                    await ended.refresh()
                    model.claimSheet = SiteClaimSheet(model: SiteClaimModel(host: host, claims: ended, startsNew: false), managed: false)
                }
            default: break
            }
        }
        return model
    }

    /// Runs one of the motions on an open thread, for frame strips.
    public static func play(_ motion: String, on model: SiteCommentsModel) {
        let threads = model.threads
        guard let first = threads.first else { return }
        switch motion {
        case "like": model.toggleLike(first.root)
        case "expand", "collapse": model.toggleReplies(of: first.id)
        case "like-own":
            if let liked = threads.first(where: \.root.isLiked) { model.toggleLike(liked.root) }
        case "reply":
            model.reply(to: first.root)
            model.draft = "It is the service worker, I think."
            model.post()
        case "post":
            model.draft = "The archive search got better too."
            model.post()
        case "delete":
            if let own = threads.first(where: { $0.root.isOwn && $0.root.replyCount == 0 }) { model.delete(own.root) }
        case "delete-parent":
            // Brought into view first, so the capture shows it change.
            if let own = threads.first(where: { $0.root.isOwn && $0.root.replyCount > 0 }) {
                model.scroll(to: own.id)
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    model.delete(own.root)
                }
            }
        case "hide": model.setHidden(true, first.root)
        case "pin": if let last = threads.last { model.setPinned(!last.root.isPinned, last.root) }
        case "unhide":
            if let list = model.hiddenList?.model, let hidden = list.threads.first(where: \.root.isHidden) { list.setHidden(false, hidden.root) }
        case "off": model.show(.failure(.off(.optedOut)))
        case "report":
            Task { _ = await model.sendReport(first.root, category: .spam, note: "") }
        default: break
        }
    }

    /// The reader's friends with a DM (and one without, and one blocked: neither is offered).
    static let friends: [Friend] = [
        Friend(id: account(2), handle: "ana", name: "Ana Martín", conversationID: "dm-ana"),
        Friend(id: account(4), handle: "leo", name: "Leo Brandt", conversationID: "dm-leo"),
        Friend(id: account(38), handle: "noor", name: nil, conversationID: "dm-noor"),
        Friend(id: account(36), handle: "ines", name: "Inés Ruiz", conversationID: nil),
        Friend(id: account(33), handle: "nadia", name: "Nadia", conversationID: "dm-nadia", isBlocked: true),
    ]

    /// The page the capsule shows: the tab's article, as it will be sent.
    static let page = "https://www.nytimes.com/2026/12/09/technology/reader-mode-review.html?page=2"

    private static let longDraft = "The new reader is calmer than the old one, and the type is finally large enough to read on a train. "

    /// The fake thread: friends first without a mark, a link, one's own comments, a deleted
    /// parent, a long comment and an old one.
    struct FakeThread {
        let ana = UUID(), sam = UUID(), theo = UUID(), gone = UUID()
        let jules: UUID, miraReply: UUID
        var roots: [SiteComment]
        /// The `mentions` state's comments: Leo naming the reader, Ana naming Leo.
        var mentioning: [SiteComment] = []
        var replies: [UUID: [SiteComment]]

        init(now: Date, jules: UUID = UUID(), miraReply: UUID = UUID()) {
            self.jules = jules
            self.miraReply = miraReply
            func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }
            roots = [
                SiteComment(
                    id: ana, handle: "ana", body: "The crossword page finally loads fast on a phone. Whoever fixed that, thank you.",
                    created: ago(4), likeCount: 12, replyCount: 2
                ),
                SiteComment(
                    handle: me, isOwn: true,
                    body: "The cookie guide moved here: https://www.nytimes.com/2026/12/04/dining/holiday-cookies-guide.html",
                    created: ago(6), likeCount: 3, isLiked: true
                ),
                SiteComment(
                    id: sam, handle: "sam_k", body: "Shared links count toward the paywall now, so send gift links instead.",
                    created: ago(26), likeCount: 31, replyCount: 23
                ),
                SiteComment(id: gone, handle: nil, body: "", created: ago(50), replyCount: 3, state: .deleted),
                SiteComment(
                    id: jules, handle: "jules",
                    body: "Long reads are better in Reader here. The page's own layout puts a video above the first paragraph, "
                        + "and it follows you down the page. In Reader it is just the words and the photographs, in order.",
                    created: ago(72), likeCount: 5
                ),
                SiteComment(
                    id: theo, handle: me, isOwn: true, body: "Does anyone else get asked to open the app on every page?",
                    created: ago(120), likeCount: 1, replyCount: 1
                ),
                SiteComment(handle: "nadia", body: "Saving this thread.", created: ago(24 * 335)),
            ]
            let lines = [
                "Gift links work for ten articles a month.", "That explains what happened last week.",
                "It only counts once the page finishes loading.", "Does that apply to the cooking site too?",
                "No, cooking has its own count.", "Thank you, I had no idea.",
            ]
            let handles = ["leo", "mira", "omar", "ines", "kai", "noor"]
            replies = [
                ana: [
                    SiteComment(handle: "leo", body: "Agreed. The Mini still stutters for me, though.", created: ago(3), likeCount: 2),
                    SiteComment(
                        id: miraReply, handle: "mira", replyTo: "leo", body: "Turn off its animations in the puzzle's settings.",
                        created: ago(2)
                    ),
                ],
                sam: (0..<23).map { index in
                    SiteComment(
                        handle: handles[index % handles.count], body: lines[index % lines.count], created: ago(25 - Double(index)),
                        likeCount: index % 4 == 0 ? index / 4 + 1 : 0
                    )
                },
                gone: [
                    SiteComment(handle: "omar", body: "It was right, for the record.", created: ago(49), likeCount: 4),
                    SiteComment(handle: "ines", body: "The correction is at the foot of the article now.", created: ago(48)),
                    SiteComment(handle: "kai", replyTo: "ines", body: "Good to know.", created: ago(47)),
                ],
                theo: [SiteComment(handle: "noor", body: "Every single one. Reader is the way around it.", created: ago(100), likeCount: 2)],
            ]
            // Each comment names its author's account, as the server's do.
            func authored(_ comment: SiteComment) -> SiteComment {
                var comment = comment
                comment.authorID = comment.handle.flatMap { SiteCommentsFixtures.authors[$0] }
                return comment
            }
            let toRobin = "@robin you asked about this yesterday."
            let toLeo = "Reader fixed it for me too, @leo."
            mentioning = [
                SiteComment(
                    handle: "leo", body: toRobin, created: ago(1), likeCount: 1,
                    mentions: [SiteCommentMention(accountID: SiteCommentsFixtures.account(1), handle: me, start: 0, length: 6, name: "Robin García")]
                ),
                SiteComment(
                    handle: "ana", body: toLeo, created: ago(2),
                    mentions: [SiteCommentMention(
                        accountID: SiteCommentsFixtures.account(4), handle: "leo", start: (toLeo as NSString).range(of: "@leo").location, length: 4,
                        name: "Leo Brandt"
                    )]
                ),
            ]
            roots = roots.map(authored)
            replies = replies.mapValues { $0.map(authored) }
            mentioning = mentioning.map(authored)
        }
    }
}

/// The scripted client: answers from a script, after a short pause where the design shows a
/// wait (a post's pending row).
actor ScriptedSiteComments: SiteCommentsClient {
    enum Answer<Failure: Sendable>: Sendable {
        case succeeds
        case fails(Failure)
        /// No answer while the sheet is open: the loading state, a pending row.
        case never
    }

    struct Script: Sendable {
        var page: SiteCommentsPage
        var replies: [UUID: [SiteComment]]
        var read = Answer<SiteCommentsReadError>.succeeds
        var post = Answer<SiteCommentsPostFailure>.succeeds
        var likeFails = false
        /// A Delete is refused; how long its answer takes.
        var deleteFails = false
        var deleteTakes = Duration.zero
        /// Others' comments posted since the first read: a Delete's own read brings them.
        var arrivals: [SiteComment] = []
        /// Hide and Pin are refused.
        var ownerActFails = false
        var shared: (comment: SiteComment, parent: SiteComment?)?
        /// What the site's owner hid: a comment alone, or a reply under the comment it answers.
        var hidden: [(comment: SiteComment, parent: UUID?)] = []

        /// Three comments hidden (one a reply), one pinned, in a site its owner manages.
        mutating func setHidden(_ thread: SiteCommentsFixtures.FakeThread) {
            page.isClaimed = true
            page.comments.removeAll { $0.id == thread.sam || $0.handle == "nadia" }
            if let jules = page.comments.firstIndex(where: { $0.id == thread.jules }) {
                var pinned = page.comments.remove(at: jules)
                pinned.isPinned = true
                page.comments.insert(pinned, at: 0)
            }
            func hide(_ comment: SiteComment?, under parent: UUID? = nil) {
                guard var comment else { return }
                comment.isHidden = true
                comment.replyCount = 0
                hidden.append((comment, parent))
            }
            hide(thread.roots.first { $0.id == thread.sam })
            if let reply = replies[thread.ana]?.removeFirst() { hide(reply, under: thread.ana) }
            if let ana = page.comments.firstIndex(where: { $0.id == thread.ana }) { page.comments[ana].replyCount -= 1 }
            hide(thread.roots.first { $0.handle == "nadia" })
        }

        /// Handles by account: a post's stored mentions carry them.
        var handles: [String: String] = [:]
    }

    private var script: Script
    /// A page of replies (section 7).
    private static let repliesPage = FixedChoices.commentRepliesPageSize

    init(script: Script) {
        self.script = script
    }

    private func forever() async {
        try? await Task.sleep(for: .seconds(3600))
    }

    nonisolated func makeID() -> UUID { UUID() }

    func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        switch script.read {
        case .succeeds:
            var page = script.page
            page.hiddenCount = script.hidden.count
            return page
        case .fails(let error): throw error
        case .never:
            await forever()
            throw .failed(.server)
        }
    }

    func hidden(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        var page = SiteCommentsPage(comments: [])
        for entry in script.hidden {
            guard let parent = entry.parent else {
                page.comments.append(entry.comment)
                continue
            }
            if page.hiddenReplies[parent] == nil, let root = script.page.comments.first(where: { $0.id == parent }) { page.comments.append(root) }
            page.hiddenReplies[parent, default: []].append(entry.comment)
        }
        return page
    }

    func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment: UUID) async throws(SiteCommentsActionError) -> Int {
        try? await Task.sleep(for: .milliseconds(300))
        if script.ownerActFails { throw .server }
        switch act {
        case .pin:
            for index in script.page.comments.indices { script.page.comments[index].isPinned = on && script.page.comments[index].id == comment }
        case .hide where on:
            if let index = script.page.comments.firstIndex(where: { $0.id == comment }) {
                var hidden = script.page.comments.remove(at: index)
                (hidden.isHidden, hidden.isPinned) = (true, false)
                script.hidden.insert((hidden, nil), at: 0)
            }
            for (parent, list) in script.replies {
                guard let index = list.firstIndex(where: { $0.id == comment }) else { continue }
                var hidden = script.replies[parent]!.remove(at: index)
                hidden.isHidden = true
                script.hidden.insert((hidden, parent), at: 0)
                if let root = script.page.comments.firstIndex(where: { $0.id == parent }) { script.page.comments[root].replyCount -= 1 }
            }
        case .hide:
            guard let index = script.hidden.firstIndex(where: { $0.comment.id == comment }) else { throw .server }
            var (shown, parent) = script.hidden.remove(at: index)
            shown.isHidden = false
            if let parent {
                script.replies[parent, default: []].append(shown)
                if let root = script.page.comments.firstIndex(where: { $0.id == parent }) { script.page.comments[root].replyCount += 1 }
            } else {
                shown.replyCount = script.replies[shown.id]?.count ?? 0
                script.page.comments.append(shown)
            }
        }
        return script.hidden.count
    }

    func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
        let all = script.replies[parent] ?? []
        let start = cursor.flatMap(Int.init) ?? 0
        let page = Array(all[start...].prefix(Self.repliesPage))
        let end = start + page.count
        return SiteCommentsPage(comments: page, next: end < all.count ? String(end) : nil)
    }

    func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
        try? await Task.sleep(for: .milliseconds(700))
        switch script.post {
        case .succeeds:
            var stored = comment
            stored.isPending = false
            store(stored, parent: parent)
            return stored
        case .fails(let failure): throw failure
        case .never:
            await forever()
            throw .server
        }
    }

    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) {
        try? await Task.sleep(for: .milliseconds(300))
        if script.likeFails { throw .offline }
        let all = script.page.comments + script.replies.values.joined()
        let stored = all.first { $0.id == comment }
        let base = (stored?.likeCount ?? 0) - (stored?.isLiked == true ? 1 : 0)
        return (liked, base + (liked ? 1 : 0))
    }

    func delete(_ comment: UUID) async throws(SiteCommentsActionError) {
        if script.deleteTakes > .zero { try? await Task.sleep(for: script.deleteTakes) }
        if script.deleteFails { throw .server }
        script.page.comments += script.arrivals
        script.arrivals = []
        if let index = script.page.comments.firstIndex(where: { $0.id == comment }) {
            let hasReplies = script.page.comments[index].replyCount > 0 || !(script.replies[comment]?.isEmpty ?? true)
            if hasReplies {
                script.page.comments[index].state = .deleted
                script.page.comments[index].authorID = nil
                script.page.comments[index].handle = nil
                script.page.comments[index].body = ""
                script.page.comments[index].isOwn = false
                script.page.comments[index].mentions = []
            } else {
                script.page.comments.remove(at: index)
            }
            return
        }
        for (parent, var list) in script.replies {
            if let index = list.firstIndex(where: { $0.id == comment }) {
                list.remove(at: index)
                script.replies[parent] = list
                if let root = script.page.comments.firstIndex(where: { $0.id == parent }) {
                    script.page.comments[root].replyCount = max(0, script.page.comments[root].replyCount - 1)
                }
                return
            }
        }
    }

    /// A post naming friends: stored with each mention, as the server answers one.
    func post(
        _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
    ) async throws(SiteCommentsPostFailure) -> SiteComment {
        var stored = try await post(comment, host: host, parent: parent, replyTo: replyTo)
        let handles = script.handles
        stored.mentions = mentioning.mentions.map {
            SiteCommentMention(accountID: $0.accountID, handle: handles[$0.accountID], start: $0.start, length: $0.length, name: $0.name)
        }
        store(stored, parent: parent)
        return stored
    }

    func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
        try? await Task.sleep(for: .milliseconds(300))
        let me = await SiteCommentsFixtures.account(1)
        if let index = script.page.comments.firstIndex(where: { $0.id == comment }) {
            script.page.comments[index].mentions.removeAll { $0.accountID.lowercased() == me }
        }
        for (parent, var list) in script.replies {
            if let index = list.firstIndex(where: { $0.id == comment }) {
                list[index].mentions.removeAll { $0.accountID.lowercased() == me }
                script.replies[parent] = list
            }
        }
    }

    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {
        try? await Task.sleep(for: .milliseconds(300))
    }

    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
        switch script.read {
        case .succeeds: break
        case .fails(let error): throw error
        case .never:
            await forever()
            throw .failed(.server)
        }
        if let root = script.page.comments.first(where: { $0.id == comment }) {
            return root.state == .visible ? (root, nil) : nil
        }
        for (parentID, list) in script.replies {
            if let reply = list.first(where: { $0.id == comment }) {
                let parent = script.page.comments.first { $0.id == parentID }
                return (reply, parent)
            }
        }
        if let entry = script.hidden.first(where: { $0.comment.id == comment }) {
            return (entry.comment, entry.parent.flatMap { id in script.page.comments.first { $0.id == id } })
        }
        if let shared = script.shared, shared.comment.id == comment {
            return shared.parent == nil && shared.comment.state != .visible ? nil : shared
        }
        return nil
    }

    private func store(_ comment: SiteComment, parent: UUID?) {
        if let parent {
            var list = script.replies[parent] ?? []
            if let index = list.firstIndex(where: { $0.id == comment.id }) {
                list[index] = comment
            } else {
                list.append(comment)
                if let root = script.page.comments.firstIndex(where: { $0.id == parent }) {
                    script.page.comments[root].replyCount += 1
                }
            }
            script.replies[parent] = list
        } else if let index = script.page.comments.firstIndex(where: { $0.id == comment.id }) {
            script.page.comments[index] = comment
        } else {
            script.page.comments.insert(comment, at: 0)
        }
    }
}
#endif
