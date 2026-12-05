#if os(iOS) && DEBUG
import DesignSystem
import Foundation
import SwiftUI

/// The design prototype's states, on fake data with a scripted client: every screen and state of
/// docs/research/site-comments.md, section 8, reachable in Plain Dev with `-PlainDesign`
/// (`BrowserViewController+Design`). Nothing here reaches a network.
public enum SiteCommentsDesignScenario: String, CaseIterable, Sendable {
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
    case sharedReply = "shared-reply"
    case sharedGone = "shared-gone"
    case report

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
        case .shared: "Opened at a shared comment"
        case .sharedReply: "Opened at a shared reply"
        case .sharedGone: "The shared comment is gone"
        case .report: "Report"
        }
    }
}

@MainActor public enum SiteCommentsDesign {
    public static let host = "nytimes.com"
    static let me = "robin"

    /// The sheet's model for a scenario, set up to show it once the first read answers.
    /// - Parameter tintHold: how long a shared comment keeps its tint (longer for a still capture).
    public static func model(
        for scenario: SiteCommentsDesignScenario, host: String = host, tintHold: Duration = SiteCommentsChoices.sharedTintHold
    ) -> SiteCommentsModel {
        let now = Date()
        let data = FakeThread(now: now)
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
        case .pending: script.post = .never
        case .postOffline: script.post = .fails(.offline)
        case .postRefused: script.post = .fails(.linksNotAllowed)
        case .postLimit: script.post = .fails(.limited(seconds: 240))
        case .toast: script.likeFails = true
        case .shared: openAt = data.jules
        case .sharedReply:
            openAt = data.miraReply
            script.shared = (data.replies[data.ana]![1], data.roots[0])
        case .sharedGone: openAt = UUID()
        default: break
        }
        let model = SiteCommentsModel(
            host: host, account: account, client: ScriptedSiteComments(script: script), openAt: openAt, tintHold: tintHold,
            now: { now }
        )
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
            default: break
            }
        }
        return model
    }

    /// Runs one of the motions on an open thread, for the frame strips (`-PlainDesignPlay`).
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
        case "off": model.show(.failure(.off(.optedOut)))
        case "report":
            Task { _ = await model.sendReport(first.root, category: .spam, note: "") }
        default: break
        }
    }

    private static let longDraft = "The new reader is calmer than the old one, and the type is finally large enough to read on a train. "

    /// The fake thread: friends first without a mark, a link, one's own comments, a deleted
    /// parent, a long comment and an old one.
    struct FakeThread {
        let ana = UUID(), sam = UUID(), jules = UUID(), miraReply = UUID(), theo = UUID(), gone = UUID()
        let roots: [SiteComment]
        let replies: [UUID: [SiteComment]]

        init(now: Date) {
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
        }
    }
}

/// The prototype's client: answers from a script, after a short pause where the design shows a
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
        var shared: (comment: SiteComment, parent: SiteComment?)?
    }

    private let script: Script
    /// A page of replies (section 7).
    private static let repliesPage = 20

    init(script: Script) {
        self.script = script
    }

    private func forever() async {
        try? await Task.sleep(for: .seconds(3600))
    }

    func read(host: String, after: UUID?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        switch script.read {
        case .succeeds: return script.page
        case .fails(let error): throw error
        case .never:
            await forever()
            throw .failed(.server)
        }
    }

    func replies(to parent: UUID, after: UUID?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
        let all = script.replies[parent] ?? []
        let start = after.flatMap { id in all.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        let page = Array(all[start...].prefix(Self.repliesPage))
        return SiteCommentsPage(comments: page, hasMore: start + page.count < all.count)
    }

    func post(_ comment: SiteComment, host: String, parent: UUID?) async throws(SiteCommentsPostFailure) -> SiteComment {
        try? await Task.sleep(for: .milliseconds(700))
        switch script.post {
        case .succeeds:
            var stored = comment
            stored.isPending = false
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

    func delete(_ comment: UUID) async throws(SiteCommentsActionError) {}

    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {
        try? await Task.sleep(for: .milliseconds(300))
    }

    func one(_ comment: UUID, host: String) async -> (comment: SiteComment, parent: SiteComment?)? {
        guard let shared = script.shared, shared.comment.id == comment else { return nil }
        return shared
    }
}

/// The comment card as a Messages chat shows it: received and sent, between text bubbles, at the
/// conversation's card width (`ProofMessageCell.cardWidth`).
public struct SiteCommentCardDesignView: View {
    let onDone: () -> Void

    public init(onDone: @escaping () -> Void) {
        self.onDone = onDone
    }

    public var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Comment Card", leading: EmptyView(), trailing: SheetDone(onDone: onDone))
            GeometryReader { geometry in
                let width = min(320, (geometry.size.width - 2 * Spacing.l) * 0.78)
                ScrollView {
                    VStack(spacing: Spacing.s) {
                        bubble("Did you see this about the paywall?", fromMe: false)
                        SiteCommentCard(
                            host: "nytimes.com", handle: "sam_k",
                            text: "Shared links count toward the paywall now, so send gift links instead."
                        )
                        .frame(width: width)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        bubble("That explains last week.", fromMe: true)
                        SiteCommentCard(
                            host: "cooking.nytimes.com", handle: "jules",
                            text: "Long reads are better in Reader here. The page's own layout puts a video above the first "
                                + "paragraph, and it follows you down the page. In Reader it is just the words and the photographs."
                        )
                        .frame(width: width)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .padding(Spacing.l)
                }
            }
        }
        .paperSheet()
        .accessibilityIdentifier("siteCommentCardDesign")
    }

    private func bubble(_ text: String, fromMe: Bool) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(fromMe ? Color.white : Style.ink)
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.s)
            .background(fromMe ? Color(uiColor: Palette.accent) : Style.card, in: RoundedRectangle(cornerRadius: SiteCommentCard.radius, style: .continuous))
            .frame(maxWidth: .infinity, alignment: fromMe ? .trailing : .leading)
    }
}
#endif
