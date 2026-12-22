#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import Messages
import MessagesCore
import SwiftUI
import Testing
import UIKit

/// Comment mentions in the sheet (docs/research/comment-mentions-design.md §1.4 to §2.2, §6):
/// the comment field's names, what a Post hands the client, the page capsule, a mention in a
/// comment, Remove My Name and a Delete within the window. Each test names its edge case row.
@MainActor @Suite(.serialized) struct SiteCommentMentionFieldTests {
    nonisolated static let me = "00000000-0000-7000-8000-000000000001"
    nonisolated static let robinID = "00000000-0000-7000-8000-000000000002"
    nonisolated static let leoID = "00000000-0000-7000-8000-000000000004"
    nonisolated static let page = "https://www.nytimes.com/2026/12/09/tech/x.html?page=2"

    /// Holds whoever waits until opened.
    actor Hold {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// The account the sheet's `ownAccountID` reports, changed by a test.
    final class Owner {
        var id: String?
        init(_ id: String?) { self.id = id }
    }

    /// Answers from its settings, and keeps what it was asked.
    final class Client: SiteCommentsClient, @unchecked Sendable {
        struct Post {
            let id: UUID
            let body: String
            let mentioning: SiteCommentMentionPost?
            var parent: UUID?
        }

        private let lock = NSLock()
        private var _posts: [Post] = []
        private var _removed: [UUID] = []
        private var _deletes: [UUID] = []
        private var _windowDeletes: [UUID] = []
        var page = SiteCommentsPage(comments: [], mentionsOn: true)
        var readStarted: Hold?
        var readHold: Hold?
        var nextPage: SiteCommentsPage?
        var nextPageStarted: Hold?
        var nextPageHold: Hold?
        var repliesPage: SiteCommentsPage?
        var postFailure: SiteCommentsPostFailure?
        var removeFails = false
        /// Holds each Remove My Name until opened.
        var removeHold: Hold?
        /// Holds each post until opened.
        var postHold: Hold?
        private var _postsAsked = 0
        var postsAsked: Int { lock.withLock { _postsAsked } }
        private var _accounts: [String?] = []
        /// The account each post was sent as.
        var accounts: [String?] { lock.withLock { _accounts } }
        private var _removesAnswered = 0
        var removesAnswered: Int { lock.withLock { _removesAnswered } }
        var deleteOutcome = SiteCommentDeleteOutcome.outsideWindow
        /// Holds each Delete within the window until opened.
        var deleteHold: Hold?
        private var _truth: [UUID: (comment: SiteComment, parent: SiteComment?)] = [:]
        private var _deletedOnServer: Set<UUID> = []
        private var _blockedOnServer: Set<String> = []
        private var _blockedMentionsByAuthor: [String: Set<String>] = [:]
        private var _postedRoots: [UUID] = []
        private var _postedReplies: [UUID: [UUID]] = [:]
        var posts: [Post] { lock.withLock { _posts } }
        var removed: [UUID] { lock.withLock { _removed } }
        /// The account each Remove My Name and each Delete within the window was sent as.
        private var _actionAccounts: [String?] = []
        var actionAccounts: [String?] { lock.withLock { _actionAccounts } }
        var deletes: [UUID] { lock.withLock { _deletes } }
        var windowDeletes: [UUID] { lock.withLock { _windowDeletes } }

        func makeID() -> UUID { UUID() }

        private func seedTruth(_ comments: [SiteComment], parent: SiteComment? = nil) {
            lock.withLock {
                for comment in comments where _truth[comment.id] == nil && !_deletedOnServer.contains(comment.id) {
                    var stored = comment
                    if let author = stored.authorID?.lowercased(), let blocked = _blockedMentionsByAuthor[author] {
                        stored.mentions.removeAll { blocked.contains($0.accountID.lowercased()) }
                    }
                    _truth[stored.id] = (stored, parent)
                }
            }
        }

        func blockOnServer(_ blockedAccount: String, by blocker: String) {
            let blocked = blockedAccount.lowercased(), blocker = blocker.lowercased()
            lock.withLock {
                _blockedOnServer.insert(blocked)
                _blockedMentionsByAuthor[blocker, default: []].insert(blocked)
                for (id, entry) in _truth {
                    var updated = entry
                    if updated.comment.authorID?.lowercased() == blocker {
                        updated.comment.mentions.removeAll { $0.accountID.lowercased() == blocked }
                    }
                    if updated.parent?.authorID?.lowercased() == blocker {
                        updated.parent?.mentions.removeAll { $0.accountID.lowercased() == blocked }
                    }
                    _truth[id] = updated
                }
            }
        }

        func unblockOnServer(_ account: String) {
            let account = account.lowercased()
            lock.withLock {
                _blockedOnServer.remove(account)
                for key in _blockedMentionsByAuthor.keys { _blockedMentionsByAuthor[key]?.remove(account) }
            }
        }

        func removeNameOnServer(from comment: UUID, account: String) {
            let account = account.lowercased()
            lock.withLock {
                if var entry = _truth[comment] {
                    entry.comment.mentions.removeAll { $0.accountID.lowercased() == account }
                    _truth[comment] = entry
                }
            }
        }

        func deleteOnServer(_ comment: UUID) {
            lock.withLock {
                _deletedOnServer.insert(comment)
                _truth[comment] = nil
            }
        }

        private func projectLocked(_ base: SiteCommentsPage, extraIDs: [UUID], prependExtra: Bool) -> SiteCommentsPage {
            var seen: Set<UUID> = []
            var comments: [SiteComment] = []
            func appendIfVisible(_ comment: SiteComment) {
                guard !_deletedOnServer.contains(comment.id), seen.insert(comment.id).inserted else { return }
                let live = _truth[comment.id]?.comment ?? comment
                if live.state != .deleted, let author = live.authorID?.lowercased(), _blockedOnServer.contains(author) {
                    return
                }
                comments.append(live)
            }
            if prependExtra {
                for id in extraIDs {
                    if let entry = _truth[id] { appendIfVisible(entry.comment) }
                }
            }
            for comment in base.comments { appendIfVisible(comment) }
            if !prependExtra {
                for id in extraIDs {
                    if let entry = _truth[id] { appendIfVisible(entry.comment) }
                }
            }
            return SiteCommentsPage(comments: comments, next: base.next, isReadOnly: base.isReadOnly, mentionsOn: base.mentionsOn)
        }

        func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
            if cursor != nil {
                if let nextPageStarted { await nextPageStarted.open() }
                let base = nextPage ?? self.page
                seedTruth(base.comments)
                let snapshot = lock.withLock { projectLocked(base, extraIDs: [], prependExtra: false) }
                if let nextPageHold { await nextPageHold.wait() }
                return snapshot
            }
            if let readStarted { await readStarted.open() }
            let base = page
            seedTruth(base.comments)
            let snapshot = lock.withLock { projectLocked(base, extraIDs: _postedRoots, prependExtra: true) }
            if let readHold { await readHold.wait() }
            return snapshot
        }

        func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
            let base = repliesPage ?? SiteCommentsPage(comments: [])
            let parentComment = lock.withLock { _truth[parent]?.comment }
            seedTruth(base.comments, parent: parentComment)
            return lock.withLock { projectLocked(base, extraIDs: _postedReplies[parent] ?? [], prependExtra: false) }
        }

        func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
            try await performPost(comment, mentioning: nil, parent: parent, as: nil)
        }

        func post(
            _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost
        ) async throws(SiteCommentsPostFailure) -> SiteComment {
            try await performPost(comment, mentioning: mentioning, parent: parent, as: nil)
        }

        func post(
            _ comment: SiteComment, host: String, parent: UUID?, replyTo: String?, mentioning: SiteCommentMentionPost?, as account: String?
        ) async throws(SiteCommentsPostFailure) -> SiteComment {
            lock.withLock { _accounts.append(account) }
            return try await performPost(comment, mentioning: mentioning, parent: parent, as: account)
        }

        private func performPost(
            _ comment: SiteComment, mentioning: SiteCommentMentionPost?, parent: UUID?, as account: String?
        ) async throws(SiteCommentsPostFailure) -> SiteComment {
            var stored = comment
            stored.isPending = false
            if stored.authorID == nil, stored.isOwn { stored.authorID = account ?? SiteCommentMentionFieldTests.me }
            let failure = postFailure
            let hold = lock.withLock { () -> Hold? in
                _postsAsked += 1
                if failure == nil {
                    let parentComment = parent.flatMap { _truth[$0]?.comment }
                    _truth[stored.id] = (stored, parentComment)
                    if let parent {
                        if !(_postedReplies[parent] ?? []).contains(stored.id) {
                            _postedReplies[parent, default: []].append(stored.id)
                        }
                    } else if !_postedRoots.contains(stored.id) {
                        _postedRoots.insert(stored.id, at: 0)
                    }
                }
                return postHold
            }
            if let hold { await hold.wait() }
            lock.withLock { _posts.append(Post(id: comment.id, body: comment.body, mentioning: mentioning, parent: parent)) }
            if let failure { throw failure }
            return stored
        }

        func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) { (liked, 0) }
        func delete(_ comment: UUID) async throws(SiteCommentsActionError) {
            lock.withLock {
                _deletes.append(comment)
                _deletedOnServer.insert(comment)
                _truth[comment] = nil
            }
        }

        func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {}
        func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? {
            lock.withLock {
                guard !_deletedOnServer.contains(comment), let found = _truth[comment] else { return nil }
                if found.comment.state != .deleted, let author = found.comment.authorID?.lowercased(), _blockedOnServer.contains(author) {
                    return nil
                }
                if let parent = found.parent, parent.state != .deleted, let author = parent.authorID?.lowercased(), _blockedOnServer.contains(author) {
                    return nil
                }
                return found
            }
        }

        func removeMyName(from comment: UUID) async throws(SiteCommentsActionError) {
            try await removeMyName(from: comment, as: SiteCommentMentionFieldTests.me)
        }

        func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date) async -> SiteCommentDeleteOutcome {
            lock.withLock {
                _windowDeletes.append(comment)
                if deleteOutcome == .deleted {
                    _deletedOnServer.insert(comment)
                    _truth[comment] = nil
                }
            }
            return deleteOutcome
        }

        func removeMyName(from comment: UUID, as account: String?) async throws(SiteCommentsActionError) {
            lock.withLock {
                _actionAccounts.append(account)
                _removed.append(comment)
            }
            if let removeHold { await removeHold.wait() }
            lock.withLock { _removesAnswered += 1 }
            if removeFails { throw .offline }
            if let account = account?.lowercased() { removeNameOnServer(from: comment, account: account) }
        }

        func deleteWithinWindow(_ comment: UUID, host: String, tappedAt: Date, as account: String?) async -> SiteCommentDeleteOutcome {
            lock.withLock { _actionAccounts.append(account) }
            let outcome = await deleteWithinWindow(comment, host: host, tappedAt: tappedAt)
            if let deleteHold { await deleteHold.wait() }
            return outcome
        }
    }

    static let friends = [
        Friend(id: robinID, handle: "robin", name: "Robin García", conversationID: "dm-robin"),
        Friend(id: leoID, handle: "leo", name: nil, conversationID: "dm-leo"),
    ]

    private var robin: ChatPerson { SiteCommentsField.person(CommentFriend(accountID: Self.robinID, handle: "robin", name: "Robin García"))! }
    private var leo: ChatPerson { SiteCommentsField.person(CommentFriend(accountID: Self.leoID, handle: "leo", name: nil))! }

    /// A signed-in sheet with mentions on, its field in a window with the caret.
    private func sheet(
        _ client: Client = Client(), friends: [Friend] = Self.friends, account: SiteCommentsAccount = .signedIn(handle: "me", hasConversations: true)
    ) async -> (SiteCommentsModel, SiteCommentsField, UIWindow) {
        let model = SiteCommentsModel(host: "nytimes.com", account: account, client: client)
        model.mentionFriends = { friends }
        model.ownAccountID = { Self.me }
        await model.load()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let field = model.field
        field.textView.frame = CGRect(x: 16, y: 600, width: 358, height: 40)
        field.stripContainer.frame = CGRect(x: 16, y: 300, width: 358, height: 280)
        window.addSubview(field.stripContainer)
        window.addSubview(field.textView)
        window.makeKeyAndVisible()
        _ = field.textView.becomeFirstResponder()
        return (model, field, window)
    }

    private func type(_ text: String, in field: SiteCommentsField) {
        field.textView.insertText(text)
    }

    /// Backspace as the keyboard sends it: the delegate is asked first.
    private func backspace(_ field: SiteCommentsField) {
        let view = field.textView
        let caret = view.selectedRange.location
        guard caret > 0 else { return }
        let range = (view.text as NSString).rangeOfComposedCharacterSequence(at: caret - 1)
        if field.textView(view, shouldChangeTextIn: range, replacementText: "") { view.deleteBackward() }
    }

    /// Ends the run loop's turn, so each step is an Undo step of its own, as a keystroke is:
    /// nothing reports the end of an undo group, so this pause stays (as in ComposerMentionTests).
    private func nextTurn() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    /// A bounded wait: the sleep is the poll's interval.
    /// The composer's measure, at the layout the composer last reported (a fixed one here: the
    /// tests lay out the field, not the composer) and a fixed text size.
    private func measured(_ model: SiteCommentsModel, fits: Bool, page: String) {
        model.textSizeNow = { Self.textSize }
        let layout = model.pageLayout ?? SiteCommentsModel.PageLayout(width: 358, textSize: Self.textSize)
        model.pageLayoutChanged(layout)
        model.pageMeasured(fits: fits, page: page, layout: layout)
    }

    static let textSize = UIContentSizeCategory.large

    private func until(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// The model's turn after the client answered.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func pasteboard() -> UIPasteboard {
        UIPasteboard(name: UIPasteboard.Name("plain-comment-mentions-\(UUID().uuidString)"), create: true)!
    }

    // MARK: The strip

    @Test func row2_noStripSignedOutWithoutFriendsOrWithTheFeatureOff() async {
        let (model, field, window) = await sheet(friends: [])
        defer { window.isHidden = true; model.close() }
        type("hi @r", in: field)
        #expect(!field.mentions.isListShown, "no friends: no strip")

        let (outModel, outField, outWindow) = await sheet(account: .signedOut)
        defer { outWindow.isHidden = true; outModel.close() }
        type("hi @r", in: outField)
        #expect(!outField.mentions.isListShown, "signed out: no strip")

        let off = Client()
        off.page = SiteCommentsPage(comments: [], mentionsOn: false)
        let (offModel, offField, offWindow) = await sheet(off)
        defer { offWindow.isHidden = true; offModel.close() }
        type("hi @r", in: offField)
        #expect(!offField.mentions.isListShown, "the thread's answer said nothing of mentions: no strip")

        let (onModel, onField, onWindow) = await sheet()
        defer { onWindow.isHidden = true; onModel.close() }
        type("hi @r", in: onField)
        #expect(onField.mentions.isListShown, "a friend matches: the strip")
    }

    @Test func row8_theStripStopsAtFive() async {
        let six = (0..<6).map { Friend(id: String(format: "00000000-0000-7000-8000-%012d", 100 + $0), handle: "f\($0)", name: "F\($0)", conversationID: "dm-\($0)") }
        let (model, field, window) = await sheet(friends: six)
        defer { window.isHidden = true; model.close() }
        for index in 0..<5 {
            type("@f\(index)", in: field)
            let person = field.mentions.people.first { $0.handle == "f\(index)" }!
            field.mentions.pick(person, how: "test")
            await nextTurn()
        }
        #expect(field.tokens.count == FixedChoices.commentMentionsPerComment)
        type("@f5", in: field)
        #expect(!field.mentions.isListShown, "5 named: @ opens nothing more")
    }

    /// Independent review (round 5), item 2: a larger text size with the strip open grew the
    /// card's own height, but its container kept the sheet's `stripHeight`, which moved only when
    /// the suggestions changed; the container clips, so the card's last row could not be reached.
    /// The same suggestions at a new text size: the container takes the card's new height.
    @Test func c5_2_aTextSizeChangeWithTheStripOpenResizesItsContainer() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @", in: field)
        #expect(field.mentions.isListShown)
        let before = model.stripHeight
        #expect(before > 0)
        let people = field.strip.people
        field.stripContainer.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        field.stripContainer.updateTraitsIfNeeded()
        await until { model.stripHeight != before }
        #expect(field.strip.people == people, "the suggestions did not change")
        let fitted = field.stripHeight()
        #expect(fitted > before, "the rows grew with the text")
        #expect(model.stripHeight == fitted, "the container is as tall as the card: nothing clipped")
        field.stripContainer.layoutIfNeeded()
        #expect(field.strip.bounds.height == fitted, "the card itself measured its rows at the new size")
        // And back: the container shrinks with the card.
        field.stripContainer.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        field.stripContainer.updateTraitsIfNeeded()
        await until { model.stripHeight == before }
        #expect(
            model.stripHeight == before,
            "back: fitted now \(field.stripHeight()), strip \(field.strip.bounds.size), \(field.strip.traitCollection.preferredContentSizeCategory.rawValue)"
        )
        field.stripContainer.layoutIfNeeded()
        #expect(field.strip.bounds.height == before, "and the card itself shrank")
    }

    /// Lead, 2026-12-11 (c5_2's tier 1 failure): a text size change made while the strip opens,
    /// in the same turn as the `@`, before the open has played. The card measures its rows at the
    /// new size and the container follows, both ways.
    @Test func c5_2b_aTextSizeChangeWhileTheStripOpensResizesItsContainer() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @", in: field)
        #expect(field.mentions.isListShown)
        let opened = model.stripHeight
        field.stripContainer.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        field.stripContainer.updateTraitsIfNeeded()
        let large = field.stripHeight()
        #expect(large > opened, "the card's rows took the new size at once: \(large) after \(opened)")
        await until { model.stripHeight == large }
        #expect(model.stripHeight == large, "the container is as tall as the card at the new size")
        field.stripContainer.layoutIfNeeded()
        #expect(field.strip.bounds.height == large)
        field.stripContainer.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        field.stripContainer.updateTraitsIfNeeded()
        let small = field.stripHeight()
        #expect(small < large, "the rows went back to the smaller text")
        await until { model.stripHeight == small }
        #expect(model.stripHeight == small)
        field.stripContainer.layoutIfNeeded()
        #expect(field.strip.bounds.height == small)
    }

    /// The 2026-12-11 matrix (row 48's UI test): a closed strip's rows stayed in the accessibility
    /// tree under SwiftUI's host though hidden. Closed: the container lists no element at once,
    /// and the strip leaves it once the close has played; an open puts it back with its rows.
    @Test func row48_aClosedStripsRowsLeaveTheAccessibilityTree() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @", in: field)
        #expect(field.mentions.isListShown)
        #expect(field.strip.superview === field.stripContainer)
        #expect(field.stripContainer.accessibilityElements == nil, "open: the container's own subviews")
        backspace(field)
        #expect(!field.mentions.isListShown)
        #expect(field.stripContainer.accessibilityElements?.isEmpty == true, "closed: no element, at once")
        await until { field.strip.superview == nil }
        #expect(field.strip.superview == nil, "the close has played: the strip is out of the container")
        type("@", in: field)
        #expect(field.mentions.isListShown)
        #expect(field.strip.superview === field.stripContainer, "an open puts it back")
        #expect(!field.strip.isHidden && !field.stripContainer.accessibilityElementsHidden)
        #expect(model.stripHeight == field.stripHeight() && model.stripHeight > 0, "measured in place")
    }

    /// A close then an open before the close has played: the strip stays in its container.
    @Test func row48_anOpenDuringTheCloseKeepsTheStrip() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @", in: field)
        backspace(field)
        type("@", in: field)
        // Past the earlier close's removal (the strip's settling, well under `until`'s 2 s).
        await until { field.strip.superview == nil }
        #expect(field.mentions.isListShown)
        #expect(field.strip.superview === field.stripContainer, "the earlier close's removal did nothing")
    }

    /// The same review item, the room the strip has: the sheet's height changing with the strip
    /// open gives the strip its share of the new height, the container with it.
    @Test func c5_2_theSheetsHeightChangingWithTheStripOpenResizesIt() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        // Both friends: two rows, well inside the default room's share.
        type("hi @", in: field)
        #expect(field.strip.people.count == 2)
        let full = model.stripHeight
        #expect(full > 0)
        // A share below one row: one row whole, and the card scrolls.
        field.room = 100
        #expect(model.stripHeight < full)
        #expect(model.stripHeight == field.stripHeight())
        field.room = 700
        #expect(model.stripHeight == full)
    }

    /// Codex round 6, item 5: the friends or the daily counts change while the strip is open and
    /// the text does not (only `@` typed). The strip follows at once: a friend blocked, removed or
    /// at the daily limit leaves it, and with nobody left it closes; a friend eligible again comes
    /// back. Nothing waits for another keystroke.
    @Test func c6_5_theStripFollowsAFriendsChangeWithTheTextUnchanged() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @", in: field)
        #expect(field.mentions.isListShown)
        #expect(Set(field.strip.people.map(\.handle)) == ["robin", "leo"])

        // Robin blocked: she leaves the open strip.
        var friends = Self.friends
        friends[0].isBlocked = true
        let blocked = friends
        model.mentionFriends = { blocked }
        model.friendsChanged()
        #expect(field.text == "hi @", "the text did not change")
        #expect(field.mentions.isListShown, "Leo is still offered")
        #expect(field.strip.people.map(\.handle) == ["leo"], "Robin left the strip without a keystroke")

        // Leo reaches the daily limit (the counts are read off the main actor): the last one
        // offered leaves, and the strip closes.
        model.mentionCounts = { _, _ in [Self.leoID: FixedChoices.commentMentionsPerFriendPerDay] }
        model.friendsChanged()
        await until { !field.mentions.isListShown }
        #expect(field.text == "hi @")
        #expect(!field.mentions.isListShown, "nobody left to offer: the strip closed")
        #expect(field.stripContainer.accessibilityElementsHidden, "and VoiceOver no longer reaches its rows")

        // Robin unblocked: the strip opens again for the same `@`.
        model.mentionFriends = { Self.friends }
        model.friendsChanged()
        await until { field.mentions.isListShown }
        #expect(field.text == "hi @")
        #expect(field.mentions.isListShown)
        #expect(field.strip.people.map(\.handle) == ["robin"], "Leo is still at the limit")
    }

    /// Row 48, the strip as in a chat (design §5, "Accessibility"): as it arrives VoiceOver hears
    /// how many people it offers; narrowing it says nothing more; a new arrival says it again.
    @Test func row48_theStripSaysHowManyItOffersAsItArrives() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        var said: [String] = []
        field.mentions.announce = { said.append($0) }
        type("hi @", in: field)
        #expect(field.mentions.isListShown)
        #expect(said == [MessagesWording.mentionPeople(2)], "Robin and Leo: 2 people")
        type("r", in: field)
        #expect(field.strip.people.map(\.handle) == ["robin"])
        #expect(said.count == 1, "narrowing the open strip says nothing new")
        type(" ", in: field)
        #expect(!field.mentions.isListShown)
        type("@le", in: field)
        #expect(field.mentions.isListShown)
        #expect(said == [MessagesWording.mentionPeople(2), MessagesWording.mentionPeople(1)], "a new arrival: 1 person")
    }

    @Test func row10_aFriendAlreadyNamedIsNotOfferedAndASecondTokenBecomesTheirHandle() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("@ro", in: field)
        field.mentions.pick(robin, how: "test")
        type("@r", in: field)
        #expect(!field.mentions.isListShown, "Robin is in the field already: nobody left to offer for @r")
        // A second token for one person by any other path (a draft put back) is the handle.
        let text = "Robin García and Robin García"
        let friend = CommentFriend(accountID: Self.robinID, handle: "robin", name: "Robin García")
        field.setText(text, tokens: [
            CommentToken(range: NSRange(location: 0, length: 12), friend: friend),
            CommentToken(range: NSRange(location: 17, length: 12), friend: friend),
        ])
        #expect(field.text == "Robin García and @robin")
        #expect(field.tokens.count == 1)
    }

    // MARK: The names in the field

    @Test func row4_aPickIsOneTokenAndBackspaceTakesItWhole() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        #expect(field.mentions.isListShown)
        field.mentions.pick(robin, how: "test")
        #expect(field.text == "hi Robin García ")
        #expect(field.tokens.map(\.friend.accountID) == [Self.robinID])
        await nextTurn()
        backspace(field)
        await nextTurn()
        backspace(field)
        await nextTurn()
        #expect(field.text.trimmingCharacters(in: .whitespaces) == "hi", "Backspace at the name's end takes it whole")
        #expect(field.tokens.isEmpty)
        // A friend with no name: their handle, as a token.
        type(" @le", in: field)
        field.mentions.pick(leo, how: "test")
        #expect(field.text.hasSuffix("@leo "))
        #expect(field.tokens.map(\.friend.handle) == ["leo"])
    }

    /// A name that turns into its handle while the person types further on leaves the caret
    /// where they were typing, moved by the change in length before it; a caret before the name
    /// stays put.
    @Test func aNameThatBecomesItsHandleLeavesTheCaretWhereThePersonTypes() async {
        var friends = Self.friends
        let (model, field, window) = await sheet(friends: friends)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        type("and more", in: field)
        friends[0].isBlocked = true
        let blocked = friends
        model.mentionFriends = { blocked }
        model.friendsChanged()
        #expect(field.text == "hi @robin and more")
        #expect(field.textView.selectedRange == NSRange(location: (field.text as NSString).length, length: 0), "still at the end")
        type("!", in: field)
        #expect(field.text == "hi @robin and more!")

        let (other, otherField, otherWindow) = await sheet(friends: Self.friends)
        defer { otherWindow.isHidden = true; other.close() }
        type("hi @ro", in: otherField)
        otherField.mentions.pick(robin, how: "test")
        otherField.textView.selectedRange = NSRange(location: 1, length: 0)
        other.mentionFriends = { blocked }
        other.friendsChanged()
        #expect(otherField.text == "hi @robin ")
        #expect(otherField.textView.selectedRange == NSRange(location: 1, length: 0), "before the name: where it was")
    }

    @Test func row4a_anEditOverPartOfANameTakesTheWholeName() async throws {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        // Typing over "bin Ga".
        let partial = NSRange(location: 5, length: 6)
        if field.textView(field.textView, shouldChangeTextIn: partial, replacementText: "x") {
            field.textView.selectedRange = partial
            field.textView.insertText("x")
        }
        #expect(field.text == "hi x ", "the edit covered the whole name, never half of it")
        #expect(field.tokens.isEmpty)
        // Paste over part of a name.
        let board = pasteboard()
        board.string = "pasted"
        field.textView.pasteboard = board
        // The typing goes at the end, after the space: the edit above left the caret before it.
        field.textView.selectedRange = NSRange(location: (field.text as NSString).length, length: 0)
        type("@ro", in: field)
        field.mentions.pick(robin, how: "test")
        let name = (field.text as NSString).range(of: "Robin García")
        try #require(name.location != NSNotFound, "the name went in")
        field.textView.selectedRange = NSRange(location: name.location + 2, length: 3)
        field.textView.paste(nil)
        #expect(!field.text.contains("Rob"), "the paste took the whole name")
        #expect(field.text.contains("pasted"))
        #expect(field.tokens.isEmpty)
        UIPasteboard.remove(withName: board.name)
    }

    @Test func row4b_copyAndCutPutHandlesOnThePasteboard() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        let board = pasteboard()
        field.textView.pasteboard = board
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        type("there", in: field)
        field.textView.selectedRange = NSRange(location: 0, length: (field.text as NSString).length)
        field.textView.copy(nil)
        #expect(board.string == "hi @robin there", "Copy never hands out the name")
        // Cut from inside the name takes the whole name.
        field.textView.selectedRange = NSRange(location: 4, length: 2)
        field.textView.cut(nil)
        #expect(board.string == "@robin")
        #expect(field.text == "hi  there")
        #expect(field.tokens.isEmpty)
        UIPasteboard.remove(withName: board.name)
    }

    @Test func row4c_undoAndAFailedPostBringTheTokenBack() async throws {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        await nextTurn()
        field.mentions.pick(robin, how: "test")
        await nextTurn()
        backspace(field)
        await nextTurn()
        backspace(field)
        await nextTurn()
        #expect(field.tokens.isEmpty)
        let undo = try #require(field.textView.undoManager)
        undo.undo()
        await nextTurn()
        #expect(field.text == "hi Robin García")
        #expect(field.tokens.map(\.friend.accountID) == [Self.robinID], "the name is a name again")

        // A refused post: the draft comes back with its names.
        client.postFailure = .offline
        model.post()
        await until { !model.isPosting && model.postFailure != nil }
        #expect(field.text == "hi Robin García")
        #expect(field.tokens.map(\.friend.accountID) == [Self.robinID])
        #expect(model.draftHasMention)
    }

    @Test func row6_aNameWhosePersonIsBlockedBecomesTheirHandle() async {
        var friends = Self.friends
        let (model, field, window) = await sheet(friends: friends)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        type("!", in: field)
        friends[0].isBlocked = true
        let blocked = friends
        model.mentionFriends = { blocked }
        model.friendsChanged()
        #expect(field.text == "hi @robin !", "never the name as plain words")
        #expect(field.tokens.isEmpty)
        #expect(model.draft == "hi @robin !")
        // Unfriended (the DM gone) the same.
        type(" @le", in: field)
        field.mentions.pick(leo, how: "test")
        model.mentionFriends = { [] }
        model.friendsChanged()
        #expect(field.text.hasSuffix("@leo "))
        #expect(field.tokens.isEmpty)
    }

    /// Codex round 45, item 1: a name lost to a block becomes `@handle` and clears undo history so
    /// Undo can never bring the blocked friend's name back as plain words.
    @Test func aNameLostToABlockNeverComesBackThroughUndo() async throws {
        var friends = Self.friends
        let (model, field, window) = await sheet(friends: friends)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        await nextTurn()
        field.mentions.pick(robin, how: "test")
        await nextTurn()
        #expect(field.text == "hi Robin García ")
        friends[0].isBlocked = true
        let blocked = friends
        model.mentionFriends = { blocked }
        model.friendsChanged()
        await nextTurn()
        #expect(field.text == "hi @robin ")
        #expect(field.tokens.isEmpty)
        let undo = try #require(field.textView.undoManager)
        undo.undo()
        await nextTurn()
        #expect(!field.text.contains("Robin"))
        #expect(!field.text.contains("García"))
        #expect(field.tokens.isEmpty)
    }

    /// Codex round 45, item 5: a read-only thread whose next page opens up again refreshes the
    /// mention strip's eligibility once `isReadOnly` flips, so typing `@` offers friends.
    @Test func row_c45_5_aThreadThatOpensUpOffersFriends() async {
        let client = Client()
        let first = SiteComment(authorID: "00000000-0000-7000-8000-000000000011", handle: "ana", body: "first", created: Date())
        let second = SiteComment(authorID: "00000000-0000-7000-8000-000000000012", handle: "bo", body: "second", created: Date())
        client.page = SiteCommentsPage(comments: [first], next: "p2", isReadOnly: true, mentionsOn: true)
        client.nextPage = SiteCommentsPage(comments: [second], next: nil, isReadOnly: false, mentionsOn: true)
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        #expect(model.isReadOnly)
        #expect(field.mentions.people.isEmpty, "read-only: nobody offered")
        model.loadMore()
        await until { !model.isReadOnly && model.threads.count == 2 }
        #expect(!model.isReadOnly)
        type("hi @", in: field)
        #expect(field.mentions.isListShown, "writable now: @ offers friends")
        #expect(Set(field.strip.people.map(\.handle)) == ["robin", "leo"])
    }

    /// Independent round 15 (minor): a friend who changed their handle after the pick, then
    /// reached the daily limit at Post, went out as the handle they had at the pick. Plain words
    /// show the handle they have now.
    @Test func i15_1_aNameUnnamedAtPostShowsTheCurrentHandle() async {
        var friends = Self.friends
        let (model, field, window) = await sheet(friends: friends)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        friends[0].handle = "robin_g"
        let renamed = friends
        model.mentionFriends = { renamed }
        model.friendsChanged()
        await until { field.friends[UUID(uuidString: Self.robinID)!]?.handle == "robin_g" }
        #expect(field.tokens.count == 1, "still her name")
        field.unname([Self.robinID])
        #expect(field.tokens.isEmpty)
        #expect(field.text == "hi @robin_g ", "her handle now, not the one at the pick")
    }

    // MARK: Post

    @Test func row7_row11_postSendsHandlesRangesNamesAndTheFrozenRecipients() async {
        let client = Client()
        var friends = Self.friends
        let (model, field, window) = await sheet(client, friends: friends)
        defer { window.isHidden = true; model.close() }
        model.setPage(Self.page)
        measured(model, fits: true, page: Self.page)
        type("  Olé @ro", in: field)
        field.mentions.pick(robin, how: "test")
        type("and @le", in: field)
        field.mentions.pick(leo, how: "test")
        // Robin renamed their handle before Post: the current one goes.
        friends[0].handle = "robin_g"
        let renamed = friends
        model.mentionFriends = { renamed }
        model.friendsChanged()
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        let post = client.posts[0]
        #expect(post.body == "Olé @robin_g and @leo")
        let mentions = post.mentioning?.mentions ?? []
        #expect(mentions.map { (post.body as NSString).substring(with: NSRange(location: $0.start, length: $0.length)) } == ["@robin_g", "@leo"])
        #expect(mentions.map(\.name) == ["Robin García", nil], "no name for a friend without one")
        #expect(post.mentioning?.recipients == [Self.robinID, Self.leoID])
        #expect(post.mentioning?.page == Self.page, "the page the capsule showed")
        #expect(field.text.isEmpty)
        #expect(model.threads.first?.root.mentions.count == 2, "the comment shows with its mentions")
    }

    /// Review C2 item 8: Post took the name from the friend's current profile, so a name changed
    /// while composing went out although the token still showed the old one. The post sends the
    /// name the token shows (none when it shows `@handle`), with the current handle.
    @Test func row7b_c2_8_aProfileNameChangedBetweenPickAndPostSendsTheNameTheTokenShows() async throws {
        let client = Client()
        var friends = Self.friends
        let (model, field, window) = await sheet(client, friends: friends)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        type("and @le", in: field)
        field.mentions.pick(leo, how: "test")
        // Between the pick and Post: Robin renames herself and changes her handle, Leo sets a
        // name. The tokens still show what was picked.
        friends[0].name = "Robin Other"
        friends[0].handle = "robin_g"
        friends[1].name = "Leo Ruiz"
        let changed = friends
        model.mentionFriends = { changed }
        model.friendsChanged()
        #expect(field.text == "hi Robin García and @leo ")
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        let post = client.posts[0]
        #expect(post.body == "hi @robin_g and @leo", "the current handles")
        #expect(post.mentioning?.mentions.map(\.name) == ["Robin García", nil], "the names the tokens showed, never the new ones")
        // A name picked that fails the sendable rules sends none, even once it would pass.
        let long = String(repeating: "n", count: FixedChoices.commentMentionNameScalars + 1)
        var unsendable = [Friend(id: Self.robinID, handle: "robin", name: long, conversationID: "dm-robin")]
        window.isHidden = true
        let second = Client()
        let first = unsendable
        let (model2, field2, window2) = await sheet(second, friends: first)
        defer { window2.isHidden = true; model2.close() }
        type("again @ro", in: field2)
        let person = try #require(field2.mentions.people.first { $0.id.uuidString.lowercased() == Self.robinID })
        field2.mentions.pick(person, how: "test")
        unsendable[0].name = "Robin"
        let fixed = unsendable
        model2.mentionFriends = { fixed }
        model2.friendsChanged()
        #expect(field2.tokens.count == 1)
        model2.post()
        await until { second.posts.count == 1 && !model2.isPosting }
        #expect(second.posts.first?.mentioning?.mentions.map(\.name) == [nil])
    }

    /// Codex round 19 (minor): the pick's name was kept per person, so an Undo back to a token
    /// picked before a name change found the later pick's words and sent no name. Each pick is
    /// kept by the words it shows.
    @Test func c19_1_anUndoBackToAnEarlierPickSendsTheNameItShows() async throws {
        let client = Client()
        var friends = Self.friends
        let (model, field, window) = await sheet(client, friends: friends)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        await nextTurn()
        field.mentions.pick(robin, how: "test")
        await nextTurn()
        backspace(field)
        await nextTurn()
        backspace(field)
        await nextTurn()
        #expect(field.tokens.isEmpty)
        friends[0].name = "Robin Other"
        let renamed = friends
        model.mentionFriends = { renamed }
        model.friendsChanged()
        await until { field.friends[UUID(uuidString: Self.robinID)!]?.name == "Robin Other" }
        type("@ro", in: field)
        await nextTurn()
        let person = try #require(field.mentions.people.first { $0.id.uuidString.lowercased() == Self.robinID })
        field.mentions.pick(person, how: "test")
        await nextTurn()
        #expect(field.text.contains("Robin Other"))
        let undo = try #require(field.textView.undoManager)
        for _ in 0..<10 where !field.text.contains("Robin García") {
            undo.undo()
            await nextTurn()
        }
        #expect(field.text.contains("Robin García") && !field.text.contains("Robin Other"))
        #expect(field.tokens.count == 1)
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts.first?.mentioning?.mentions.map(\.name) == ["Robin García"], "the name the restored token shows")
    }

    @Test func row7a_postRefusesPastTheLimitOfTheSerializedText() async {
        let long = [Friend(id: Self.robinID, handle: String(repeating: "r", count: 30), name: "R", conversationID: "dm")]
        let (model, field, window) = await sheet(friends: long)
        defer { window.isHidden = true; model.close() }
        type(String(repeating: "a", count: 470) + " @r", in: field)
        let person = field.mentions.people[0]
        field.mentions.pick(person, how: "test")
        #expect(model.draft.unicodeScalars.count < FixedChoices.commentBodyLimit, "what shows is short")
        #expect(model.charactersLeft < 0, "what goes is past 500")
        #expect(!model.canPost)
    }

    @Test func aFriendAtTheDailyLimitAtPostBecomesTheirHandle() async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.mentionCounts = { _, _ in [Self.robinID: FixedChoices.commentMentionsPerFriendPerDay] }
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts[0].body == "hi @robin")
        #expect(client.posts[0].mentioning == nil, "nobody is told")
    }

    /// Independent round 42, item 2: an over-limit name right next to typed words still posts with
    /// a space between `@handle` and the word, whether the sheet stays open or closes.
    @Test(arguments: [false, true])
    func row2_i42_2_anOverLimitNameNextToWordsStaysItsOwnHandle(closes: Bool) async throws {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        type("@ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(field.text == "Robin García ")
        backspace(field)
        #expect(field.text == "Robin García")
        #expect(field.tokens.map(\.friend.accountID) == [Self.robinID], "only the space went")
        type("hello", in: field)
        #expect(field.text == "Robin Garcíahello")
        #expect(field.tokens.map(\.friend.accountID) == [Self.robinID])
        let hold = Hold(), asked = Hold()
        model.mentionCounts = { _, _ in
            await asked.open()
            await hold.wait()
            return [Self.robinID: FixedChoices.commentMentionsPerFriendPerDay]
        }
        model.post()
        await asked.wait()
        if closes { model.close() }
        await hold.open()
        await until { client.posts.count == 1 && (closes || !model.isPosting) }
        let post = try #require(client.posts.first)
        #expect(post.body == "@robin hello", "separating space preserved (closes: \(closes))")
        #expect(post.mentioning == nil, "Robin is at the limit: no mention (closes: \(closes))")
    }

    /// Codex round 46, item 3: when an over-limit friend goes as plain `@handle` and the post's
    /// answer is lost, the restored draft keeps the over-limit friend as spaced plain words and
    /// the remaining friend as a name, so an unchanged retry matches `failedPost`, excludes this
    /// comment's own reservation from the daily count, and sends the same comment id with the
    /// remaining friend still a recipient.
    @Test func row_c46_3_aLostAnswerRetriesAsTheSamePost() async throws {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        let limit = FixedChoices.commentMentionsPerFriendPerDay
        var reserved: [(id: UUID, account: String)] = []
        var excludedSeen: [UUID?] = []
        model.mentionCounts = { _, excluding in
            excludedSeen.append(excluding)
            let leoReserved = reserved.filter { $0.account == Self.leoID && $0.id != excluding }.count
            return [Self.robinID: limit, Self.leoID: (limit - 1) + leoReserved]
        }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        backspace(field)
        type("hello @le", in: field)
        field.mentions.pick(leo, how: "test")
        client.postFailure = .offline
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        let first = try #require(client.posts.first)
        #expect(first.body == "hi @robin hello @leo")
        #expect(first.mentioning?.recipients == [Self.leoID])
        for recipient in first.mentioning?.recipients ?? [] { reserved.append((first.id, recipient)) }
        #expect(field.text == "hi @robin hello @leo ")
        #expect(field.tokens.map(\.friend.accountID) == [Self.leoID])
        client.postFailure = nil
        model.post()
        await until { client.posts.count == 2 && !model.isPosting }
        let second = client.posts[1]
        #expect(excludedSeen.contains(first.id), "the retry is recognized as the same post")
        #expect(second.id == first.id, "the same comment id is sent")
        #expect(second.body == first.body)
        #expect(second.mentioning?.recipients == [Self.leoID], "Leo stayed a recipient")
    }

    /// Review C5 item 1 (both reviewers): Post reads the daily counts first, and the account
    /// changed meanwhile (here to Robin's; then to none). The draft was the old account's:
    /// nothing is sent. Robin's sheet starts empty (owner, 2026-12-12: comment drafts clear on
    /// account switch); signed out, the field still holds the words for the same person.
    @Test func row2_c5_1_anAccountChangeWhileTheCountsAreReadSendsNothing() async {
        for signsOut in [false, true] {
            let client = Client()
            let (model, field, window) = await sheet(client)
            let owner = Owner(Self.me)
            model.ownAccountID = { owner.id }
            type("hi @ro", in: field)
            field.mentions.pick(robin, how: "test")
            let hold = Hold()
            let asked = Hold()
            model.mentionCounts = { _, _ in
                await asked.open()
                await hold.wait()
                return [:]
            }
            model.post()
            await asked.wait()
            if signsOut {
                owner.id = nil
                model.accountChanged(.signedOut)
            } else {
                owner.id = Self.robinID
                model.accountChanged(.signedIn(handle: "robin", hasConversations: true))
            }
            // What the field holds now: nothing for Robin, the words signed out.
            let draft = model.draft
            #expect(draft.isEmpty == !signsOut, "Robin never sees the old account's words (signed out: \(signsOut))")
            await hold.open()
            await until { !model.isPosting }
            await settle()
            #expect(client.postsAsked == 0, "nothing sent (signed out: \(signsOut))")
            #expect(!model.isPosting)
            #expect(model.draft == draft, "the words stay (signed out: \(signsOut))")
            window.isHidden = true
            model.close()
        }
    }

    /// Review C5 item 1: the post was on its way when the account changed, and Messages refused
    /// it (it sends a post only as the account that tapped). The new account's sheet stays
    /// quiet: no line, not told it is signed out, and (owner, 2026-12-12: comment drafts clear on
    /// account switch) the old account's words never come back into its field.
    @Test func row2_c5_1b_aPostRefusedAfterAnAccountChangeNeverGivesTheWordsToTheNewAccount() async {
        let client = Client()
        client.postFailure = .changed(.signedOut)
        let hold = Hold()
        client.postHold = hold
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        let owner = Owner(Self.me)
        model.ownAccountID = { owner.id }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.postsAsked == 1 }
        owner.id = Self.robinID
        model.accountChanged(.signedIn(handle: "robin", hasConversations: true))
        await hold.open()
        await until { !model.isPosting }
        await settle()
        #expect(model.account == .signedIn(handle: "robin", hasConversations: true), "still Robin's sheet")
        #expect(model.postFailure == nil, "no line")
        #expect(model.threads.isEmpty, "the faded comment went")
        #expect(model.draft.isEmpty, "the old account's words stay away from Robin's field")
        #expect(field.tokens.isEmpty, "no names of the old account's friends")
    }

    /// Independent round 40, item 1: the post was on its way when the account changed, and it
    /// went (as the account that tapped). The new account's sheet shows it as someone else's:
    /// no Delete, Report instead.
    /// Right after the account change, the previous account's pending row leaves at once (Codex round 57, item 1).
    @Test func row2_i40_1_aPostThatWentAfterAnAccountChangeIsNotTheNewAccounts() async throws {
        let client = Client()
        let hold = Hold()
        client.postHold = hold
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        let owner = Owner(Self.me)
        model.ownAccountID = { owner.id }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.postsAsked == 1 }
        owner.id = Self.robinID
        model.accountChanged(.signedIn(handle: "robin", hasConversations: true))
        #expect(!model.threads.contains { $0.root.isPending || $0.root.body.contains("hi @robin") }, "pending row leaves at once on account change")
        #expect(model.threads.isEmpty, "no row with the previous account's pending text remains")
        await hold.open()
        await until { client.posts.count == 1 && !model.isPosting && model.isIdleForTesting }
        let posted = try #require(model.threads.first?.root)
        #expect(model.threads.count == 1, "the posted comment shows once from the server")
        #expect(!posted.isPending)
        #expect(!posted.isOwn, "posted: still someone else's")
        #expect(model.canReport(posted), "Report is offered")
        #expect(!model.canDelete(posted), "Delete is not offered")
    }

    /// Review C6 item 1: the account that tapped Post goes with the post, with names, without
    /// them, and when the daily limit took every name at Post.
    @Test func row2_c6_1_everyPostCarriesTheAccountThatTappedPost() async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        type("plain words", in: field)
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.posts.count == 2 && !model.isPosting }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.mentionCounts = { _, _ in [Self.robinID: FixedChoices.commentMentionsPerFriendPerDay] }
        model.post()
        await until { client.posts.count == 3 && !model.isPosting }
        #expect(client.posts[2].mentioning == nil, "the limit took the only name")
        #expect(client.accounts == Array(repeating: Optional(Self.me.lowercased()), count: 3))
    }

    // MARK: The page capsule (D3)

    @Test func row20_theCapsuleShowsOnlyAPageThatPassesAndIsNotLeftOut() async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        #expect(model.page == Self.page)
        measured(model, fits: true, page: Self.page)
        #expect(!model.showsPage, "no mention yet: no capsule")
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(model.showsPage)
        measured(model, fits: false, page: Self.page)
        #expect(!model.showsPage, "too long for 3 lines: never sent")
        measured(model, fits: true, page: Self.page)
        model.removePage()
        #expect(!model.showsPage)
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts[0].mentioning?.page == nil, "left out: no page")
        #expect(!model.pageRemoved, "the next draft shows it again")
        // Pages that fail a rule never show.
        model.pageChanged(URL(string: "http://www.nytimes.com/x"), isPrivate: false)
        #expect(model.page == nil)
        model.pageChanged(URL(string: Self.page), isPrivate: true)
        #expect(model.page == nil, "a private tab never gives one")
        #expect(SiteCommentsComposer.pageFits("www.nytimes.com/x", width: 300))
        #expect(!SiteCommentsComposer.pageFits(String(repeating: "www.nytimes.com/abcdefgh/", count: 40), width: 300))
    }

    /// Codex code round 3, item 4: Leave Out Page lasted past a post that no longer named anyone,
    /// so the next draft's mention never showed its page.
    @Test func row20b_c3_4_leaveOutPageEndsWithAnyPostEvenOneWithNoMention() async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        measured(model, fits: true, page: Self.page)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.removePage()
        #expect(model.pageRemoved)
        // The last name goes: Backspace takes the space, then the name whole.
        await nextTurn()
        backspace(field)
        await nextTurn()
        backspace(field)
        await nextTurn()
        #expect(field.tokens.isEmpty)
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts.first?.mentioning == nil, "nobody named: an ordinary post")
        #expect(!model.pageRemoved, "the left-out page was that draft's")
        // The next draft names someone: its capsule shows.
        type("again @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(model.showsPage)
    }

    @Test func row20a_aNewAddressReplacesTheCapsuleAndPostSendsTheStringOnScreen() async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        measured(model, fits: true, page: Self.page)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        let next = "https://www.nytimes.com/2026/12/10/tech/y.html"
        model.pageChanged(URL(string: next), isPrivate: false)
        #expect(model.page == next)
        #expect(!model.showsPage, "not on screen until the composer measured it")
        measured(model, fits: true, page: next)
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts[0].mentioning?.page == next)
    }

    /// Review C11 item 2: a new address took the earlier one's measure, so a Post waiting on the
    /// daily counts could send an address too long for 3 lines that never showed. A page goes
    /// only once measured as it is now.
    @Test func row20c_c11_2_anAddressNotYetMeasuredNeverGoes() async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        measured(model, fits: true, page: Self.page)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(model.showsPage)
        let hold = Hold(), asked = Hold()
        model.mentionCounts = { _, _ in
            await asked.open()
            await hold.wait()
            return [:]
        }
        model.post()
        await asked.wait()
        // The tab commits another address while Post waits; the composer has not measured it
        // (it may not fit in 3 lines).
        let next = "https://www.nytimes.com/2026/12/10/tech/y.html"
        model.pageChanged(URL(string: next), isPrivate: false)
        #expect(model.page == next)
        await hold.open()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts[0].mentioning?.page == nil, "never sent unseen")
    }

    /// Independent round 11 item 1: closing the sheet while Post waited on the daily counts
    /// cancelled the post: neither the comment nor its cards went. The post is the person's from
    /// the tap; it goes, a friend at the limit as plain `@handle`.
    @Test(arguments: [false, true])
    func row17c_i11_1_closingTheSheetWhilePostWaitsStillPosts(robinAtLimit: Bool) async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        measured(model, fits: true, page: Self.page)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(model.showsPage)
        let hold = Hold(), asked = Hold()
        model.mentionCounts = { _, _ in
            await asked.open()
            await hold.wait()
            return robinAtLimit ? [Self.robinID: FixedChoices.commentMentionsPerFriendPerDay] : [:]
        }
        model.post()
        await asked.wait()
        model.close()
        await hold.open()
        await until { client.posts.count == 1 }
        #expect(client.accounts == [Self.me.lowercased()], "as the account that tapped")
        if robinAtLimit {
            #expect(client.posts[0].mentioning == nil, "the limit took the only name")
            #expect(client.posts[0].body == "hi @robin")
        } else {
            #expect(client.posts[0].mentioning?.recipients == [Self.robinID])
            #expect(client.posts[0].mentioning?.page == Self.page, "review C15 item 1: the page shown at the tap still goes")
        }
    }

    /// Codex round 44, item 1: removing the page while Post waits on the daily counts keeps the
    /// page out of the post, whether the sheet closes before the counts return or stays open.
    @Test(arguments: [true, false])
    func row17c_r44_1_aPageRemovedWhilePostWaitsIsNeverSent(closes: Bool) async throws {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        measured(model, fits: true, page: Self.page)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(model.showsPage)
        let hold = Hold(), asked = Hold()
        model.mentionCounts = { _, _ in
            await asked.open()
            await hold.wait()
            return [:]
        }
        model.post()
        await asked.wait()
        model.removePage()
        #expect(model.pageRemoved)
        #expect(!model.showsPage)
        if closes { model.close() }
        await hold.open()
        await until { client.posts.count == 1 && (closes || !model.isPosting) }
        #expect(client.posts.count == 1)
        let posted = try #require(client.posts.first)
        #expect(posted.mentioning?.recipients == [Self.robinID], "the mention itself still goes")
        #expect(posted.mentioning?.page == nil, "the removed page never leaves (closes: \(closes))")
    }

    /// Independent round 12 item 1: the reply's place was read after the counts came back, so
    /// Cancel Reply, or Reply on another comment, meanwhile moved the words. They go where the
    /// tap sent them; a place that left the sheet meanwhile sends nothing and says so.
    @Test(arguments: ["cancel", "other", "gone"])
    func row17d_i12_1_aPostGoesWhereItWasTappedWhateverTheWait(change: String) async {
        let client = Client()
        let first = SiteComment(authorID: "00000000-0000-7000-8000-000000000011", handle: "ana", body: "first", created: Date())
        let second = SiteComment(authorID: "00000000-0000-7000-8000-000000000012", handle: "bo", body: "second", created: Date())
        client.page = SiteCommentsPage(comments: [first, second], mentionsOn: true)
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.reply(to: first)
        #expect(model.replyTarget?.thread == first.id)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        let hold = Hold(), asked = Hold()
        model.mentionCounts = { _, _ in
            await asked.open()
            await hold.wait()
            return [:]
        }
        model.post()
        await asked.wait()
        switch change {
        case "cancel": model.cancelReply()
        case "other": model.reply(to: second)
        default:
            // Blocking its author takes the thread out of the sheet.
            model.onBlock = { _ in
                client.blockOnServer(first.authorID!, by: Self.me)
                return true
            }
            model.block(first)
            await until { !model.threads.contains { $0.id == first.id } }
        }
        await hold.open()
        if change == "gone" {
            await until { !model.isPosting && model.toast != nil }
            #expect(client.posts.isEmpty, "never as a comment of its own")
            #expect(model.draft.contains("hi"), "the words stay")
        } else {
            await until { client.posts.count == 1 && !model.isPosting }
            #expect(client.posts[0].parent == first.id, "where the tap sent it (\(change))")
        }
    }

    /// Review C12 item 2: the page's approval was bound to its address only, so a Post waiting
    /// on the daily counts could send an address measured at a wider composer or a smaller text
    /// size, which may run past 3 lines as the composer is now. A new width, a text size the
    /// composer has laid out, and one it has not laid out yet each stop the page until measured.
    @Test(arguments: ["width", "laidOutTextSize", "liveTextSize"])
    func row20d_c12_2_aPageMeasuredAtAnotherLayoutNeverGoes(change: String) async {
        let client = Client()
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.pageChanged(URL(string: Self.page), isPrivate: false)
        measured(model, fits: true, page: Self.page)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(model.showsPage)
        let hold = Hold(), asked = Hold()
        model.mentionCounts = { _, _ in
            await asked.open()
            await hold.wait()
            return [:]
        }
        model.post()
        await asked.wait()
        let before = model.pageLayout!
        switch change {
        case "width":
            // The sheet narrows (a fold, a rotation): the composer lays out narrower.
            model.pageLayoutChanged(SiteCommentsModel.PageLayout(width: before.width - 120, textSize: before.textSize))
        case "laidOutTextSize":
            model.textSizeNow = { .accessibilityExtraLarge }
            model.pageLayoutChanged(SiteCommentsModel.PageLayout(width: before.width, textSize: .accessibilityExtraLarge))
        default:
            // Larger text, before the composer has laid out again.
            model.textSizeNow = { .accessibilityExtraLarge }
        }
        #expect(!model.showsPage, "measured at another layout: not shown")
        await hold.open()
        await until { client.posts.count == 1 && !model.isPosting }
        #expect(client.posts[0].mentioning?.page == nil, "never sent unmeasured (\(change))")
        #expect(client.posts[0].mentioning != nil, "the mention itself still goes")
    }

    /// The composer's own measure: an address that fits at one width runs past 3 lines at a
    /// much narrower one, and at the largest text size.
    @Test func row20e_c12_2_theMeasureFollowsWidthAndTextSize() {
        let page = "www.nytimes.com/2026/12/10/climate/a-rather-long-story-name-for-the-capsule.html"
        #expect(SiteCommentsComposer.pageFits(page, width: 320, textSize: .large))
        #expect(!SiteCommentsComposer.pageFits(page, width: 60, textSize: .large))
        #expect(!SiteCommentsComposer.pageFits(page, width: 320, textSize: .accessibilityExtraExtraExtraLarge))
    }

    // MARK: A mention in a comment

    private func comment(by author: String = "ana", mentioning mentions: [SiteCommentMention]) -> SiteComment {
        SiteComment(authorID: "00000000-0000-7000-8000-000000000009", handle: author, body: "@me and @robin, look", created: Date(), mentions: mentions)
    }

    private var mine: SiteCommentMention { SiteCommentMention(accountID: Self.me, handle: "me", start: 0, length: 3, name: "Me Myself") }
    private var robinMention: SiteCommentMention { SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 8, length: 6, name: "Robin G") }

    @Test func row49_aTapOnAMentionFollowsTheUsernamesRules() async throws {
        let client = Client()
        let comment = comment(mentioning: [mine, robinMention])
        client.page = SiteCommentsPage(comments: [comment], mentionsOn: true)
        var asked: [SiteCommentsIntent] = []
        var passports = 0
        var people: [SiteComment] = []

        let out = SiteCommentsModel(host: "nytimes.com", account: .signedOut, client: client)
        out.makePerson = { people.append($0); return nil }
        out.onNeedsPassport = { asked.append($0) }
        await out.load()
        #expect(out.mentionTap(robinMention, in: comment) == .signIn)
        out.openMention(robinMention, in: comment)
        #expect(asked == [.mention(comment.id, account: Self.robinID)], "signed out: the sign-in first")
        out.close()

        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me }
        model.makePerson = { people.append($0); return nil }
        model.onOpenPassport = { passports += 1 }
        await model.load()
        #expect(model.mentionTap(mine, in: comment) == .own)
        model.openMention(mine, in: comment)
        #expect(passports == 1, "one's own: one's own Passport")
        #expect(model.mentionTap(robinMention, in: comment) == .person)
        model.openMention(robinMention, in: comment)
        let met = try #require(people.last)
        #expect(met.authorID == Self.robinID)
        #expect(met.handle == "robin", "the card has the @handle")
        #expect(met.body.isEmpty && met.handle != "Robin G", "never the comment's name")
        var deleted = comment
        deleted.state = .deleted
        #expect(model.mentionTap(robinMention, in: deleted) == .none)
        model.close()
    }

    /// Owner, 2026-12-10 (dev's `mention-no-wash`): one's own mention keeps the semibold accent
    /// and its tap, with no wash behind it.
    @Test func row50_onesOwnMentionHasNoWash() async {
        let client = Client()
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me.uppercased() }
        #expect(model.isOwnMention(mine))
        #expect(!model.isOwnMention(robinMention))
        let text = SiteCommentText.attributed(
            "@me and @robin, look", accent: .blue, quiet: .gray, mentions: [mine, robinMention], tappable: true
        )
        #expect(text.runs.allSatisfy { $0.backgroundColor == nil }, "no wash anywhere")
        let named = text.runs.filter { $0.foregroundColor == .blue }.map { String(text[$0.range].characters) }
        #expect(named == ["Me Myself", "Robin G"], "both in the accent")
        let tappable = text.runs.compactMap { $0.link }.compactMap { SiteCommentText.mentionAccount($0) }
        #expect(tappable == [Self.me, Self.robinID], "each mention is a button")
        model.close()
    }

    /// Independent review round 3, row 48: the comment as VoiceOver reads it, from the row's own
    /// accessibility elements. The username, then the words with each name in place (the menu's
    /// items as that element's actions), then each mention as a button of its own; VoiceOver's
    /// activation (a double tap) of a mention does what a tap does (design §1.5): someone else's
    /// opens their person by account and @handle, one's own opens one's own Passport.
    @Test func row48_aMentionIsAButtonAfterTheWordsAndVoiceOversActivationOpensItsPerson() async throws {
        let client = Client()
        let comment = comment(mentioning: [mine, robinMention])
        client.page = SiteCommentsPage(comments: [comment], mentionsOn: true)
        var people: [SiteComment] = []
        var passports = 0
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me }
        model.makePerson = { people.append($0); return nil }
        model.onOpenPassport = { passports += 1 }
        await model.load()
        let automation = try #require(AccessibilityAutomation.on(), "the accessibility runtime's switch")
        defer { automation.restore() }
        let host = UIHostingController(rootView: SiteCommentRow(comment: comment, model: model, isManaged: false))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; model.close() }
        host.view.layoutIfNeeded()
        await until { Self.elements(in: host.view).contains { $0.accessibilityLabel == "Robin G" } }
        let elements = Self.elements(in: host.view)
        let labels = elements.map { $0.accessibilityLabel ?? "" }

        // The reading order.
        let author = try #require(labels.firstIndex(of: SiteCommentsWording.commenter("ana")), "the username: \(labels)")
        let words = try #require(labels.firstIndex { $0.hasSuffix("Me Myself and Robin G, look") }, "the words, each name in place: \(labels)")
        let own = try #require(labels.firstIndex(of: "Me Myself"), "one's own mention: \(labels)")
        let robin = try #require(labels.firstIndex(of: "Robin G"), "Robin's mention: \(labels)")
        #expect(author < words && words < own && own < robin, "username, words, then the mentions in the text's order: \(labels)")
        let actions = elements[words].accessibilityCustomActions?.map(\.name) ?? []
        #expect(actions.contains(SiteCommentsWording.removeMyName), "the menu is the words' actions, Remove My Name with it: \(actions)")
        #expect(actions.contains("Copy Text"), "\(actions)")
        for index in [own, robin] {
            #expect(elements[index].accessibilityTraits.contains(.button), "a mention is a button: \(labels[index])")
            #expect(elements[index].accessibilityHint == SiteCommentsWording.openHint)
        }

        // VoiceOver's activation.
        #expect(elements[robin].accessibilityActivate(), "Robin's mention takes the activation")
        await until { !people.isEmpty }
        let met = try #require(people.last, "the person card was asked for")
        #expect(met.authorID == Self.robinID)
        #expect(met.handle == "robin", "by the current @handle, never the comment's name")
        #expect(passports == 0)
        #expect(elements[own].accessibilityActivate(), "one's own mention takes the activation")
        await until { passports == 1 }
        #expect(passports == 1, "one's own: one's own Passport")
        #expect(people.count == 1)
    }

    /// The elements VoiceOver steps through under `root`, in its order: each container's
    /// `accessibilityElements` (or its counted elements, or a view's subviews), depth first.
    private static func elements(in root: NSObject) -> [NSObject] {
        if root.isAccessibilityElement { return [root] }
        var children = root.accessibilityElements as? [NSObject] ?? []
        if children.isEmpty {
            let count = root.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                children = (0..<count).compactMap { root.accessibilityElement(at: $0) as? NSObject }
            }
        }
        if children.isEmpty, let view = root as? UIView { children = view.subviews }
        return children.flatMap { elements(in: $0) }
    }

    /// The accessibility runtime's automation switch for one test, on as XCUITest has it for an
    /// app (the switch KIF and AccessibilitySnapshot turn on): SwiftUI builds the elements
    /// VoiceOver reads and activates only while something asks for them. Put back as it was.
    @MainActor struct AccessibilityAutomation {
        private typealias IsOn = @convention(c) () -> Int32
        private typealias SetOn = @convention(c) (Int32) -> Void
        private let setOn: SetOn
        private let before: Int32

        static func on() -> AccessibilityAutomation? {
            let path = "/usr/lib/libAccessibility.dylib"
            let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"]
            guard let library = root.flatMap({ dlopen($0 + path, RTLD_LAZY) }) ?? dlopen(path, RTLD_LAZY),
                  let isOn = dlsym(library, "_AXSAutomationEnabled"), let setOn = dlsym(library, "_AXSSetAutomationEnabled")
            else { return nil }
            let automation = AccessibilityAutomation(
                setOn: unsafeBitCast(setOn, to: SetOn.self), before: unsafeBitCast(isOn, to: IsOn.self)()
            )
            automation.setOn(1)
            return automation
        }

        func restore() { setOn(before) }
    }

    @Test func row51_removeMyNameIsInTheMenuOfTheMentionedAndTurnsItToWords() async {
        let client = Client()
        let comment = comment(mentioning: [mine, robinMention])
        client.page = SiteCommentsPage(comments: [comment], mentionsOn: true)
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me }
        await model.load()
        #expect(model.canRemoveMyName(comment))
        #expect(!model.canRemoveMyName(self.comment(mentioning: [robinMention])), "not mentioned: not offered")
        model.removeMyName(from: comment)
        await until { model.threads.first?.root.mentions.count == 1 }
        #expect(client.removed == [comment.id])
        #expect(client.actionAccounts == [Self.me.lowercased()], "review C13 item 1: sent as the account that tapped")
        #expect(model.threads.first?.root.mentions == [robinMention], "only one's own name went")
        #expect(!model.removeNameFailed)
        model.close()
    }

    /// Independent round 34: a read that left before Remove My Name was answered never shows the
    /// removed name again, and a later read after Sign Out sees the server's updated comment too.
    @Test func row51_aReadAfterTheRemovalNeverShowsTheNameAgain() async {
        let client = Client()
        let comment = comment(mentioning: [mine, robinMention])
        client.page = SiteCommentsPage(comments: [comment], mentionsOn: true)
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me }
        await model.load()
        // Start a read before Remove My Name runs and hold its stale answer on the network.
        let started = Hold(), hold = Hold()
        client.readStarted = started
        client.readHold = hold
        let staleRead = Task { await model.load() }
        await started.wait()

        model.removeMyName(from: comment)
        await until { client.removesAnswered == 1 }
        // The stale read carrying the old name arrives after the removal: the window re-read wins.
        client.readStarted = nil
        client.readHold = nil
        await hold.open()
        await staleRead.value
        await until { model.isIdleForTesting }
        #expect(model.threads.first?.root.mentions == [robinMention], "the name stays gone")
        // Codex round 38, item 2: after Sign Out, a fresh read from the server also sees it gone.
        var updated = comment
        updated.mentions = [robinMention]
        client.page = SiteCommentsPage(comments: [updated], mentionsOn: true)
        model.ownAccountID = { nil }
        await model.load()
        #expect(model.threads.first?.root.mentions == [robinMention], "gone for any reader of this sheet")
        model.close()
    }

    @Test func row51b_aFailedRemoveSaysSoAndKeepsTheName() async {
        let client = Client()
        client.removeFails = true
        let comment = comment(mentioning: [mine])
        client.page = SiteCommentsPage(comments: [comment], mentionsOn: true)
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me }
        await model.load()
        model.removeMyName(from: comment)
        await until { model.removeNameFailed }
        #expect(model.removeNameFailed, "Couldn't remove your name., with OK")
        #expect(model.threads.first?.root.mentions == [mine], "the item stays")
        model.close()
    }

    /// Review C4, class C: a Remove My Name answered after the sheet's account changed is not
    /// the new account's. Robin signed in meanwhile: her own name stays (it is still public), and
    /// a failure after a Sign Out shows no line.
    @Test func row51d_c4_anAnswerForAnotherAccountLeavesTheSheetAlone() async {
        for fails in [false, true] {
            let client = Client()
            client.removeFails = fails
            let hold = Hold()
            client.removeHold = hold
            let comment = comment(mentioning: [mine, robinMention])
            client.page = SiteCommentsPage(comments: [comment], mentionsOn: true)
            let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
            let owner = Owner(Self.me)
            model.ownAccountID = { owner.id }
            await model.load()
            model.removeMyName(from: comment)
            await until { client.removed.count == 1 }
            if fails {
                owner.id = nil
                model.accountChanged(.signedOut)
            } else {
                owner.id = Self.robinID
                model.accountChanged(.signedIn(handle: "robin", hasConversations: true))
            }
            // Wait for the account-switch window re-read before releasing the old account's removal
            // (Codex round 53, item 1).
            await until { model.windowReadsForTesting >= 1 }
            await hold.open()
            await until { client.removesAnswered == 1 }
            await settle()
            #expect(model.threads.first?.root.mentions == [mine, robinMention], "no name went (failing: \(fails))")
            #expect(!model.removeNameFailed, "no failure line (failing: \(fails))")
            model.close()
        }
    }

    @Test func row51a_row51b_row51c_theCardsMenuOffersRemoveMyNameOnlyOnAnIncomingMentionCard() async throws {
        let model = MessagesFixtureModel(.standard)
        let id = try #require(model.conversations.first { !$0.isGroup }?.id)
        let controller = ConversationViewController(conversation: id, model: model, host: QuietHost())
        controller.loadViewIfNeeded()
        let them = ChatPerson(id: UUID(), name: "Ana", handle: "ana")
        let comment = UUID()
        var incoming = ChatMessage(id: UUID(), sender: them, isOwn: false, text: "", date: Date())
        incoming.commentMention = ChatCommentMention(comment: comment, nameRemoved: false)
        #expect(controller.removeMyNameAction(for: incoming)?.title == SiteCommentsWording.removeMyName)
        var sent = incoming
        sent.isOwn = true
        #expect(controller.removeMyNameAction(for: sent) == nil, "row 51a: a sent card never offers it")
        var removed = incoming
        removed.commentMention?.nameRemoved = true
        #expect(controller.removeMyNameAction(for: removed) == nil, "row 51b: once removed the item leaves")
        var ordinary = incoming
        ordinary.commentMention = nil
        #expect(controller.removeMyNameAction(for: ordinary) == nil, "row 51c: an ordinary comment card (a group, a request)")
        #expect(await model.removeMyName(fromComment: comment, as: model.me.id), "the fixture's server says yes while online")
    }

    // MARK: Delete within the window (D5)

    private func ownComment() -> SiteComment {
        SiteComment(authorID: Self.me, handle: "me", isOwn: true, body: "mine", created: Date())
    }

    @Test func row52b2_row52e_aDeleteThatCertainlyDidNotHappenComesBack() async {
        for outcome in [SiteCommentDeleteOutcome.notDeleted(.offline), .notDeleted(.server)] {
            let client = Client()
            let own = ownComment()
            client.page = SiteCommentsPage(comments: [own], mentionsOn: true)
            client.deleteOutcome = outcome
            let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
            await model.load()
            model.delete(own)
            await until { model.toast != nil && model.threads.map(\.id) == [own.id] }
            #expect(model.threads.map(\.id) == [own.id], "\(outcome): the comment is back")
            #expect(model.toast != nil, "with a line")
            #expect(client.deletes.isEmpty, "Messages owned the delete: the sheet sent none of its own")
            model.close()
        }
    }

    /// Row 52b2: a Delete answered after another account signed in. The comment is still there
    /// and comes back as someone else's; the sheet keeps the new account and says nothing.
    @Test func row52b2_aDeleteAnsweredAfterAnAccountSwitchLeavesTheNewAccount() async {
        let client = Client()
        let own = ownComment()
        client.page = SiteCommentsPage(comments: [own], mentionsOn: true)
        client.deleteOutcome = .notDeleted(.changed(.signedOut))
        let hold = Hold()
        client.deleteHold = hold
        let owner = Owner(Self.me)
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { owner.id }
        await model.load()
        model.delete(own)
        await until { client.windowDeletes.count == 1 }
        owner.id = Self.robinID
        let robin = SiteCommentsAccount.signedIn(handle: "robin", hasConversations: true)
        model.accountChanged(robin)
        await hold.open()
        await until { !model.threads.isEmpty }
        await settle()
        #expect(model.threads.map(\.id) == [own.id], "still there: it comes back")
        #expect(model.account == robin, "the new account stays")
        #expect(model.threads.first?.root.isOwn == false, "someone else's now")
        #expect(model.toast == nil, "the old account's answer says nothing")
        model.close()
    }

    @Test func row52f_row52b3_anUnknownOutcomeStaysHiddenAndSaysNothing() async {
        let client = Client()
        let own = ownComment()
        client.page = SiteCommentsPage(comments: [own], mentionsOn: true)
        client.deleteOutcome = .pending
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.isDeleting = { $0 == own.id }
        await model.load()
        #expect(model.threads.isEmpty, "row 52b3: a reopened thread keeps it hidden while Messages deletes it")
        await model.load()
        #expect(model.threads.isEmpty)
        let shown = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        await shown.load()
        shown.delete(own)
        await until { client.windowDeletes.count == 1 }
        await settle()
        #expect(shown.threads.isEmpty, "row 52f: still gone")
        #expect(shown.toast == nil, "no Couldn't delete. for an unknown outcome")
        model.close()
        shown.close()
    }

    @Test func row52f3_aLaterRefusalPutsTheCommentBackWithALine() async {
        let client = Client()
        let own = ownComment()
        client.page = SiteCommentsPage(comments: [own], mentionsOn: true)
        client.deleteOutcome = .pending
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        await model.load()
        model.delete(own)
        #expect(model.threads.isEmpty)
        await until { client.windowDeletes == [own.id] }
        #expect(model.deleteRefused(own.id))
        await until { model.threads.map(\.id) == [own.id] }
        #expect(model.threads.map(\.id) == [own.id])
        #expect(model.toast == String(localized: "Couldn't delete."))
        #expect(!model.deleteRefused(own.id), "once")
        model.close()
    }

    /// Review C10 item 1: a refusal this sheet put back from Messages' word was remembered past
    /// its attempt, so the next Delete's own definite failure was taken as already shown and the
    /// comment stayed hidden. Each attempt starts clean: the second failure puts it back too.
    @Test func row52f4_c10_1_aSecondDeletesFailureIsShownAfterARefusalWasPutBack() async {
        let client = Client()
        let own = ownComment()
        client.page = SiteCommentsPage(comments: [own], mentionsOn: true)
        client.deleteOutcome = .pending
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        defer { model.close() }
        await model.load()
        model.delete(own)
        await until { client.windowDeletes == [own.id] }
        #expect(model.deleteRefused(own.id))
        await until { model.threads.map(\.id) == [own.id] }
        #expect(model.threads.map(\.id) == [own.id], "the first attempt's refusal put it back")
        // A second tap; this time the answer itself is a definite failure.
        client.deleteOutcome = .notDeleted(.server)
        model.delete(own)
        await until { client.windowDeletes.count == 2 && model.threads.map(\.id) == [own.id] }
        #expect(model.threads.map(\.id) == [own.id], "the second failure puts it back too")
        #expect(model.toast != nil)
    }

    @Test func aDeleteOutsideTheWindowIsTheSheetsOwn() async {
        let client = Client()
        let own = ownComment()
        client.page = SiteCommentsPage(comments: [own], mentionsOn: true)
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        await model.load()
        model.delete(own)
        await until { !client.deletes.isEmpty }
        #expect(client.deletes == [own.id])
        model.close()
    }

    /// Independent round 43, item 4: blocking a mentioned friend strips their mentions from the
    /// signed-in writer's own loaded comments, loaded replies and in-flight reads while keeping
    /// the comment's words and other people's mentions intact.
    @Test func row_i43_4_aBlockedFriendLeavesYourOwnCommentsMentions() async {
        let client = Client()
        let robinMention = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 3, length: 6, name: "Robin García")
        let leoMention = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 14, length: 4, name: nil)
        let ownRoot = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "hi @robin and @leo", created: Date(), replyCount: 1,
            mentions: [robinMention, leoMention]
        )
        let ownReply = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "yo @robin", created: Date(),
            mentions: [SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 3, length: 6, name: "Robin García")]
        )
        let otherComment = SiteComment(
            authorID: "00000000-0000-7000-8000-000000000099", handle: "ana", isOwn: false, body: "hi @robin", created: Date(),
            mentions: [robinMention]
        )
        let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
        let lateOwn = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "hi @robin later", created: Date(),
            mentions: [robinMention]
        )
        let started = Hold(), hold = Hold()
        client.page = SiteCommentsPage(comments: [ownRoot, otherComment, robinComment], next: "p2", mentionsOn: true)
        client.repliesPage = SiteCommentsPage(comments: [ownReply], mentionsOn: true)
        client.nextPage = SiteCommentsPage(comments: [lateOwn], mentionsOn: true)
        client.nextPageStarted = started
        client.nextPageHold = hold

        let (model, _, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        model.toggleReplies(of: ownRoot.id)
        await until { model.threads.first { $0.id == ownRoot.id }?.didLoadReplies == true }

        // Start a second page read before blocking Robin; it lands after the block succeeds.
        model.loadMore()
        await started.wait()

        model.onBlock = { _ in
            client.blockOnServer(Self.robinID, by: Self.me)
            return true
        }
        model.block(robinComment)
        await until {
            !model.threads.contains { $0.id == robinComment.id }
                && model.threads.first { $0.id == ownRoot.id }?.root.mentions == [leoMention]
                && model.threads.first { $0.id == ownRoot.id }?.replies.first?.mentions.isEmpty == true
        }

        let updatedRoot = model.threads.first { $0.id == ownRoot.id }?.root
        #expect(updatedRoot?.body == "hi @robin and @leo", "own comment keeps its words")
        #expect(updatedRoot?.mentions == [leoMention], "Robin's mention is stripped; Leo's stays")
        let updatedReply = model.threads.first { $0.id == ownRoot.id }?.replies.first
        #expect(updatedReply?.body == "yo @robin", "own reply keeps its words")
        #expect(updatedReply?.mentions.isEmpty == true, "Robin's mention is stripped from own reply")
        let updatedOther = model.threads.first { $0.id == otherComment.id }?.root
        #expect(updatedOther?.mentions == [robinMention], "another author's comment keeps its mention")

        // The in-flight page read arrives after the block: rereading strips Robin's mention on the own comment.
        await hold.open()
        await until { model.threads.first { $0.id == lateOwn.id }?.root.mentions.isEmpty == true }
        let updatedLate = model.threads.first { $0.id == lateOwn.id }?.root
        #expect(updatedLate?.body == "hi @robin later")
        #expect(updatedLate?.mentions.isEmpty == true, "in-flight read settles to the server's post-block truth")
    }

    /// Codex round 47, item 3: after a failed post at Robin's 4th mention of the day, changing
    /// destination (Cancel Reply) and posting the same words is a new post whose daily count
    /// check must count the earlier reservation, so Robin goes as plain `@handle` at 5.
    @Test func row_c47_3_aRetryToAnotherPlaceIsANewPostWithItsOwnCount() async throws {
        let client = Client()
        let parent = SiteComment(authorID: "00000000-0000-7000-8000-000000000099", handle: "ana", body: "parent", created: Date())
        client.page = SiteCommentsPage(comments: [parent], mentionsOn: true)
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        let limit = FixedChoices.commentMentionsPerFriendPerDay
        var reserved: [(id: UUID, account: String)] = []
        var excludedSeen: [UUID?] = []
        model.mentionCounts = { _, excluding in
            excludedSeen.append(excluding)
            let robinReserved = reserved.filter { $0.account == Self.robinID && $0.id != excluding }.count
            return [Self.robinID: (limit - 1) + robinReserved]
        }

        // First post: reply to `parent` at Robin's 4th mention, answer lost offline.
        model.reply(to: parent)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        client.postFailure = .offline
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        let first = try #require(client.posts.first)
        #expect(first.parent == parent.id)
        #expect(first.mentioning?.recipients == [Self.robinID])
        for recipient in first.mentioning?.recipients ?? [] { reserved.append((first.id, recipient)) }

        // Cancel Reply and post the same words top-level: the earlier reservation counts as 5th.
        model.cancelReply()
        client.postFailure = nil
        model.post()
        await until { client.posts.count == 2 && !model.isPosting }
        let second = client.posts[1]
        #expect(!excludedSeen.contains(first.id), "a changed destination must not exclude the earlier failed post")
        #expect(second.id != first.id, "a changed destination mints a new comment id")
        #expect(second.parent == nil)
        #expect(second.body == "hi @robin")
        #expect(second.mentioning == nil, "counting the earlier reservation reaches the limit, so Robin goes as @handle")
    }

    /// Codex round 47, item 4: blocked-mention suppression applies only to rows and reads from
    /// before the block; posting a new comment mentioning the person after an unblock keeps the
    /// mention on the success answer and on subsequent reads.
    @Test func row_c47_4_aMentionAfterUnblockShows() async throws {
        let client = Client()
        let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
        client.page = SiteCommentsPage(comments: [robinComment], mentionsOn: true)
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }

        model.onBlock = { _ in
            client.blockOnServer(Self.robinID, by: Self.me)
            return true
        }
        model.block(robinComment)
        await until { !model.threads.contains { $0.id == robinComment.id } }

        // After an unblock, posting a new comment mentioning Robin keeps the mention.
        client.unblockOnServer(Self.robinID)
        type("welcome back @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.posts.count == 1 && !model.isPosting }
        let posted = try #require(model.threads.first?.root)
        #expect(posted.body == "welcome back @robin")
        #expect(posted.mentions.map(\.accountID) == [Self.robinID], "post success keeps the mention after unblock")

        // A fresh read begun after the block also keeps the mention.
        client.page = SiteCommentsPage(comments: [posted], mentionsOn: true)
        await model.load()
        #expect(model.threads.first?.root.mentions.map(\.accountID) == [Self.robinID])
    }

    /// Independent round 44, item 1: a friend who becomes ineligible while IME marked text is
    /// active elsewhere in the field cannot be reconciled during composition; if composition ends
    /// without a text-change callback, `snapshot()` still reconciles and replaces their display
    /// name with `@handle`.
    @Test func row_i44_1_aFriendLostDuringCompositionGoesAsHandle() async {
        let (model, field, window) = await sheet()
        defer { window.isHidden = true; model.close() }
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        #expect(field.text == "hi Robin García ")
        #expect(field.tokens.map(\.friend.accountID) == [Self.robinID])

        // Start marked text elsewhere, then remove Robin from eligible friends.
        field.textView.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0))
        #expect(field.textView.markedTextRange != nil)
        field.setFriends(eligible: [], offered: [])
        #expect(field.mentions.reconcileOwed, "reconcile deferred while marked text exists")

        // End composition without firing any delegate callback, then take a post snapshot.
        let delegate = field.textView.delegate
        field.textView.delegate = nil
        field.textView.unmarkText()
        field.textView.delegate = delegate
        #expect(field.textView.markedTextRange == nil)
        #expect(field.text == "hi Robin García ka")

        let snap = field.snapshot()
        #expect(!snap.text.contains("Robin") && !snap.text.contains("García"), "no raw display name remains: \(snap.text)")
        #expect(snap.text == "hi @robin ka", "the lost friend became @handle")
        #expect(snap.tokens.isEmpty)
        #expect(!field.mentions.reconcileOwed)

        // Ending composition with a selection-change callback also reconciles the owed deferral.
        field.setText("")
        let eligible = SiteCommentMentions.eligible(Self.friends, me: Self.me)
        field.setFriends(eligible: eligible, offered: eligible)
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        field.textView.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0))
        field.setFriends(eligible: [], offered: [])
        #expect(field.mentions.reconcileOwed)
        field.textView.unmarkText()
        field.mentions.selectionChanged()
        #expect(!field.text.contains("Robin") && !field.text.contains("García"))
        #expect(field.text == "hi @robin ka")
        #expect(!field.mentions.reconcileOwed)
    }

    /// Codex round 48, item 3 / independent round 45, item 1: a block that lands while a Post is
    /// in flight strips that account's mention from the pending row and from the delayed success
    /// answer when it replaces the pending row.
    @Test func row_c48_3_aDelayedPostAnswerKeepsABlockedNameOff() async throws {
        let client = Client()
        let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
        client.page = SiteCommentsPage(comments: [robinComment], mentionsOn: true)
        let hold = Hold()
        client.postHold = hold
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }

        // Start a post mentioning Robin and hold its answer on the network.
        type("hi @ro", in: field)
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.postsAsked == 1 }
        let pendingID = try #require(model.threads.first?.id)
        #expect(model.threads.first?.root.mentions.map(\.accountID) == [Self.robinID])

        // Block Robin while the Post is still in flight.
        model.onBlock = { _ in
            client.blockOnServer(Self.robinID, by: Self.me)
            return true
        }
        model.block(robinComment)
        await until { !model.threads.contains { $0.id == robinComment.id } }

        // The delayed server answer still carries Robin's mention: the post-answer reread settles it.
        await hold.open()
        await until {
            client.posts.count == 1 && !model.isPosting
                && model.threads.first { $0.id == pendingID }?.root.mentions.isEmpty == true
        }
        let posted = try #require(model.threads.first { $0.id == pendingID }?.root)
        #expect(!posted.isPending)
        #expect(posted.body == "hi @robin")
        #expect(posted.mentions.isEmpty, "delayed Post answer never restores a blocked account's mention")
    }

    /// Codex round 48, item 3 / independent round 45, item 1 / Codex round 49, item 6: drive the
    /// blocked and unblocked friend-list transitions, verifying strip eligibility in each state,
    /// that a delayed pre-block Post settles without its mention even after unblock, and that a
    /// new Post started after unblock keeps its mention.
    @Test func row_c48_3_aPostAfterUnblockKeepsItsName() async throws {
        let client = Client()
        let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
        client.page = SiteCommentsPage(comments: [robinComment], mentionsOn: true)
        let preBlockHold = Hold()
        client.postHold = preBlockHold
        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }
        let robinUUID = try #require(UUID(uuidString: Self.robinID))

        // Before block: Robin is eligible in the strip. Start a pre-block Post and hold its answer.
        type("pre @ro", in: field)
        #expect(field.friends[robinUUID] != nil)
        #expect(field.mentions.isListShown)
        #expect(field.strip.people.map(\.handle) == ["robin"])
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.postsAsked == 1 }
        let preBlockID = try #require(model.threads.first?.id)
        #expect(model.threads.first?.root.mentions.map(\.accountID) == [Self.robinID])

        // Block Robin and update the friend list: Robin leaves the strip.
        var blockedFriends = Self.friends
        blockedFriends[0].isBlocked = true
        let blocked = blockedFriends
        model.onBlock = { _ in
            client.blockOnServer(Self.robinID, by: Self.me)
            return true
        }
        model.block(robinComment)
        await until { !model.threads.contains { $0.id == robinComment.id } }
        model.mentionFriends = { blocked }
        model.friendsChanged()
        #expect(field.friends[robinUUID] == nil, "Robin is ineligible while blocked")
        type("hi @", in: field)
        #expect(field.mentions.isListShown, "Leo is still offered while Robin is blocked")
        #expect(field.strip.people.map(\.handle) == ["leo"], "Robin is absent from the strip while blocked")
        type("ro", in: field)
        #expect(!field.mentions.isListShown, "typing @ro offers nobody while Robin is blocked")

        // Unblock Robin and restore the friend list: Robin becomes eligible in the strip again.
        client.unblockOnServer(Self.robinID)
        model.mentionFriends = { Self.friends }
        model.friendsChanged()
        await until { field.mentions.isListShown }
        #expect(field.friends[robinUUID] != nil, "Robin is eligible again after unblock")
        #expect(field.strip.people.map(\.handle) == ["robin"], "Robin returns to the strip after unblock")

        // The delayed pre-block Post finishes after the unblock: the reread settles it to the
        // server truth (Robin's mention was deleted for good by the block).
        await preBlockHold.open()
        await until {
            client.posts.count == 1 && !model.isPosting
                && model.threads.first { $0.id == preBlockID }?.root.mentions.isEmpty == true
        }
        let prePosted = try #require(model.threads.first { $0.id == preBlockID }?.root)
        #expect(!prePosted.isPending)
        #expect(prePosted.body == "pre @robin")
        #expect(prePosted.mentions.isEmpty, "delayed pre-block Post loses its mention even after unblock")

        // Start a new Post after unblock (without any read in between): it keeps Robin's mention.
        model.draft = ""
        let postUnblockHold = Hold()
        client.postHold = postUnblockHold
        type("back @ro", in: field)
        #expect(field.mentions.isListShown && field.strip.people.map(\.handle) == ["robin"])
        field.mentions.pick(robin, how: "test")
        model.post()
        await until { client.postsAsked == 2 }
        await postUnblockHold.open()
        await until { client.posts.count == 2 && !model.isPosting }
        await settle()

        let posted = try #require(model.threads.first { $0.id != preBlockID }?.root)
        #expect(!posted.isPending)
        #expect(posted.body == "back @robin")
        #expect(posted.mentions.map(\.accountID) == [Self.robinID], "a Post started after unblock keeps its mention")
    }

    /// Independent round 45, item 2: delivering a completed Remove My Name `(commentID, accountID)`
    /// pair from Passport drops the mention from an open sheet's row so it renders as plain
    /// `@handle` words and no longer offers Remove My Name, and keeps an earlier in-flight stale
    /// read from restoring it.
    @Test func row_i45_2_aPassportRemovalReachesAnOpenSheetRow() async throws {
        let client = Client()
        let row = comment(mentioning: [mine, robinMention])
        client.page = SiteCommentsPage(comments: [row], mentionsOn: true)
        let model = SiteCommentsModel(host: "nytimes.com", account: .signedIn(handle: "me", hasConversations: true), client: client)
        model.ownAccountID = { Self.me }
        defer { model.close() }
        await model.load()
        #expect(model.canRemoveMyName(try #require(model.threads.first?.root)))

        // Start a read before the removal and hold its stale answer on the network.
        let started = Hold(), hold = Hold()
        client.readStarted = started
        client.readHold = hold
        let staleRead = Task { await model.load() }
        await started.wait()

        client.removeNameOnServer(from: row.id, account: Self.me)
        model.nameRemoved(from: row.id, account: Self.me.uppercased())
        let updated = try #require(model.threads.first?.root)
        #expect(updated.body == "@me and @robin, look")
        #expect(updated.mentions == [robinMention], "only the removed account's mention left the row")
        #expect(!model.canRemoveMyName(updated), "Remove My Name is no longer offered")
        let rendered = SiteCommentText.attributed(
            updated.body, accent: .blue, quiet: .gray, mentions: updated.mentions, tappable: true
        )
        #expect(String(rendered.characters) == "@me and Robin G, look", "removed name shows as plain @handle words")

        // The earlier stale read carrying the old mention never brings it back.
        client.readStarted = nil
        client.readHold = nil
        await hold.open()
        await staleRead.value
        await until { model.isIdleForTesting }
        #expect(model.threads.first?.root.mentions == [robinMention])
    }

    /// Codex round 49, item 3: deleting one's own comment mentioning Robin, blocking Robin while
    /// the DELETE is outstanding, and receiving a refusal (either immediately or after `.pending`)
    /// must never restore Robin's blocked name.
    @Test func row_c49_3_aRefusedDeleteNeverRestoresABlockedName() async throws {
        let mention = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 3, length: 6, name: "Robin García")

        // Path 1: immediate refusal (`.notDeleted`) after blocking Robin while DELETE is in flight.
        do {
            let client = Client()
            let own = SiteComment(authorID: Self.me, handle: "me", isOwn: true, body: "hi @robin", created: Date(), mentions: [mention])
            let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
            client.page = SiteCommentsPage(comments: [own, robinComment], mentionsOn: true)
            client.deleteOutcome = .notDeleted(.server)
            let deleteHold = Hold()
            client.deleteHold = deleteHold
            let (model, _, window) = await sheet(client)
            defer { window.isHidden = true; model.close() }

            model.delete(own)
            await until { client.windowDeletes == [own.id] }
            #expect(!model.threads.contains { $0.id == own.id })

            model.onBlock = { _ in
                client.blockOnServer(Self.robinID, by: Self.me)
                return true
            }
            model.block(robinComment)
            await until { !model.threads.contains { $0.id == robinComment.id } }

            await deleteHold.open()
            await until { model.threads.contains { $0.id == own.id } }
            let restored = try #require(model.threads.first { $0.id == own.id }?.root)
            #expect(restored.body == "hi @robin")
            #expect(restored.mentions.isEmpty, "refused Delete never restores Robin's blocked name")
            #expect(model.toast == String(localized: "Couldn't delete."))
        }

        // Path 2: pending outcome (`.pending`) after blocking Robin while DELETE is in flight,
        // followed later by `deleteRefused`.
        do {
            let client = Client()
            let own = SiteComment(authorID: Self.me, handle: "me", isOwn: true, body: "hi @robin", created: Date(), mentions: [mention])
            let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
            client.page = SiteCommentsPage(comments: [own, robinComment], mentionsOn: true)
            client.deleteOutcome = .pending
            let deleteHold = Hold()
            client.deleteHold = deleteHold
            let (model, _, window) = await sheet(client)
            defer { window.isHidden = true; model.close() }

            model.delete(own)
            await until { client.windowDeletes == [own.id] }

            model.onBlock = { _ in
                client.blockOnServer(Self.robinID, by: Self.me)
                return true
            }
            model.block(robinComment)
            await until { !model.threads.contains { $0.id == robinComment.id } }

            await deleteHold.open()
            await settle()
            #expect(!model.threads.contains { $0.id == own.id })
            #expect(model.deleteRefused(own.id))
            await until { model.threads.contains { $0.id == own.id } }
            let restored = try #require(model.threads.first { $0.id == own.id }?.root)
            #expect(restored.body == "hi @robin")
            #expect(restored.mentions.isEmpty, "pending Delete refused later never restores Robin's blocked name")
            #expect(model.toast == String(localized: "Couldn't delete."))
        }
    }

    /// Codex round 50, item 4: a refusal delivered once before the `.pending` answer lands
    /// restores the comment without re-hiding it when `.pending` arrives or restoring a blocked
    /// account's mention.
    @Test func row_c50_4_aRefusalBeforeThePendingAnswerRestores() async throws {
        let mention = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 3, length: 6, name: "Robin García")
        let client = Client()
        let own = SiteComment(authorID: Self.me, handle: "me", isOwn: true, body: "hi @robin", created: Date(), mentions: [mention])
        let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
        client.page = SiteCommentsPage(comments: [own, robinComment], mentionsOn: true)
        client.deleteOutcome = .pending
        let deleteHold = Hold()
        client.deleteHold = deleteHold
        let (model, _, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }

        model.delete(own)
        await until { client.windowDeletes == [own.id] }
        #expect(!model.threads.contains { $0.id == own.id })

        model.onBlock = { _ in
            client.blockOnServer(Self.robinID, by: Self.me)
            return true
        }
        model.block(robinComment)
        await until { !model.threads.contains { $0.id == robinComment.id } }

        // Deliver the refusal once before `.pending` returns: it restores via reread right away.
        #expect(model.deleteRefused(own.id))
        await until { model.threads.contains { $0.id == own.id } }

        // Once `.pending` lands, it must not re-hide the comment or restore Robin's blocked name.
        await deleteHold.open()
        await settle()
        let restored = try #require(model.threads.first { $0.id == own.id }?.root)
        #expect(restored.body == "hi @robin")
        #expect(restored.mentions.isEmpty, "early refusal restored before `.pending` never restores Robin's blocked name")
        #expect(model.toast == String(localized: "Couldn't delete."))
        #expect(!model.deleteRefused(own.id), "reported once")
    }

    /// Blocking a friend from outside this sheet (Messages' people/block changes) rereads every
    /// loaded comment touching that account: removes their rows and strips their mention from your
    /// own loaded comment.
    @Test func aBlockFromOutsideStripsTheMentionFromYourOwnLoadedComment() async throws {
        let client = Client()
        let robinMention = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 3, length: 6, name: "Robin García")
        let leoMention = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 14, length: 4, name: nil)
        let own = SiteComment(
            authorID: Self.me, handle: "me", isOwn: true, body: "hi @robin and @leo", created: Date(),
            mentions: [robinMention, leoMention]
        )
        let other = SiteComment(
            authorID: "00000000-0000-7000-8000-000000000099", handle: "ana", isOwn: false, body: "hi @robin", created: Date(),
            mentions: [robinMention]
        )
        let robinComment = SiteComment(authorID: Self.robinID, handle: "robin", isOwn: false, body: "from robin", created: Date())
        client.page = SiteCommentsPage(comments: [own, other, robinComment], mentionsOn: true)

        let (model, _, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }

        client.blockOnServer(Self.robinID, by: Self.me)
        var blockedFriends = Self.friends
        blockedFriends[0].isBlocked = true
        let updatedFriends = blockedFriends
        model.mentionFriends = { updatedFriends }
        model.friendsChanged(blocksChanged: [Self.robinID])

        await until {
            !model.threads.contains { $0.id == robinComment.id }
                && model.threads.first { $0.id == own.id }?.root.mentions == [leoMention]
        }
        #expect(!model.threads.contains { $0.id == robinComment.id }, "blocked author's row leaves")
        #expect(model.threads.first { $0.id == own.id }?.root.mentions == [leoMention], "Robin's mention is stripped; Leo's stays")
        #expect(model.threads.first { $0.id == other.id }?.root.mentions == [robinMention], "another author's comment keeps its mention")
    }

    /// A delayed Post answer arriving after the comment was deleted elsewhere must not restore it.
    @Test func aDelayedPostAnswerAfterADeleteElsewhereDoesNotRestoreTheComment() async throws {
        let client = Client()
        let existing = SiteComment(authorID: "00000000-0000-7000-8000-000000000099", handle: "ana", body: "first", created: Date())
        client.page = SiteCommentsPage(comments: [existing], mentionsOn: true)
        let postHold = Hold()
        client.postHold = postHold

        let (model, field, window) = await sheet(client)
        defer { window.isHidden = true; model.close() }

        type("soon gone", in: field)
        model.post()
        await until { client.postsAsked == 1 }
        let postedID = try #require(model.threads.first?.id)
        #expect(postedID != existing.id)

        // Another sheet deletes the comment while this sheet's Post answer is still in flight.
        client.deleteOnServer(postedID)
        model.deleteConfirmed(postedID)
        await until { !model.threads.contains { $0.id == postedID } }

        // Release the delayed Post answer: the post-answer reread confirms it is gone.
        await postHold.open()
        await until { client.posts.count == 1 && !model.isPosting }
        await settle()
        #expect(model.threads.map(\.id) == [existing.id], "delayed Post answer does not restore a comment deleted elsewhere")
    }
}

private final class QuietHost: ConversationHost {
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {}
    func conversation(_ conversation: ConversationViewController, openLink url: URL) {}
    func conversationShowInfo(_ conversation: ConversationViewController) {}
    func conversationGoBack(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, say text: String) {}
    func conversationDidDeliverSend(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] { [] }
    var conversationCanCheckCode: Bool { false }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) {}
}
#endif
