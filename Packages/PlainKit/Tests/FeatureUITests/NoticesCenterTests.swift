import BrowserCore
import Foundation
import Messages
import Observation
import Testing
@testable import FeatureUI

/// Notices in the app (design §4, api §12b) against the fixture server: what may be drawn, the
/// toast's one chance per open, every appeal state and transition the app can see, and a server
/// without Notices.
@MainActor
@Suite struct NoticesCenterTests {
    private nonisolated static let now = Date(timeIntervalSince1970: 1_796_342_400)

    private static func removed(id: String = "r1", rev: Int = 1) -> ModerationNotice {
        ModerationNotice(id: id, rev: rev, kind: .comment, phase: .removed, rule: 6, at: now, host: "example.com", text: "Buy now")
    }

    private static func make(online: Bool = true) -> (NoticesFixtureServer, NoticesCenter) {
        let server = NoticesFixtureServer(now: { now })
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { now }), isOnline: { online }, now: { now })
        return (server, center)
    }

    // MARK: Showing

    @Test func aServerWithoutNoticesShowsNothing() async {
        let (server, center) = Self.make()
        await server.setRoutesOff(true)
        await center.becameActive()
        #expect(center.availability == .unavailable)
        #expect(!center.showsRow && center.notices.isEmpty && center.line == nil)
        #expect(await center.claimToast() == nil)
    }

    @Test func anAccountWithNoEntryHasNoRow() async {
        let (_, center) = Self.make()
        await center.becameActive()
        #expect(center.availability == .available && !center.showsRow)
    }

    @Test func anEntryIsDrawnOnlyOnceTheServerAgreedItWasShown() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "seen"), seen: true)
        await server.add(Self.removed(id: "new"))
        await center.becameActive()
        #expect(center.showsRow)
        #expect(center.shown.map(\.id) == ["seen"])
        #expect(center.unacknowledged.map(\.id) == ["new"])
        #expect(await center.acknowledgeAll())
        #expect(Set(center.shown.map(\.id)) == ["seen", "new"])
        #expect(await server.acknowledged == [.init(id: "new", rev: 1)])
        // The window started at the acknowledgment.
        #expect(center.notice("new")?.canAppeal == true)
    }

    @Test func aNewerRevisionIsAcknowledgedInTurn() async {
        let (server, center) = Self.make()
        await server.add(Self.removed())
        await center.becameActive()
        await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        #expect(await center.acknowledge(center.notices, stillShown: { _ in true }))
        #expect(await server.acknowledged.map(\.rev) == [1, 2])
        #expect(center.notice("r1")?.state == .reversed && center.shown.count == 1)
    }

    @Test func anEntryRetractedBeforeItsAcknowledgmentGoes() async {
        let (server, center) = Self.make()
        await server.add(Self.removed())
        await center.becameActive()
        await server.retract("r1")
        await center.acknowledgeAll()
        #expect(center.notices.isEmpty && !center.showsRow)
    }

    @Test func aFailedAcknowledgmentDrawsNothingAndSaysWhy() async {
        let (server, center) = Self.make()
        await server.add(Self.removed())
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await !center.acknowledgeAll())
        #expect(center.shown.isEmpty && center.line == .offline)
        // Try Again.
        #expect(await center.acknowledgeAll())
        #expect(center.shown.count == 1 && center.line == nil)
    }

    @Test func eachOpenReadsOnceAndTheScreensReadAtMostEveryThirtySeconds() async {
        let (server, center) = Self.make()
        await center.becameActive()
        await center.becameActive()
        #expect(await server.calls.filter { $0 == "list" }.count == 2)
        await center.refresh()
        #expect(await server.calls.filter { $0 == "list" }.count == 2)
        await center.refresh(force: true)
        #expect(await server.calls.filter { $0 == "list" }.count == 3)
    }

    @Test func signingOutForgetsEverything() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), seen: true)
        await center.becameActive()
        center.drafts["r1"] = "A draft of an appeal"
        center.reset()
        #expect(center.availability == .unknown && center.notices.isEmpty && center.drafts.isEmpty)
    }

    @Test func moreEntriesLoadAsTheListScrolls() async {
        let (server, center) = Self.make()
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        await center.becameActive()
        #expect(center.notices.count == 50 && center.next != nil)
        await center.loadMore()
        #expect(center.notices.count == 60 && center.next == nil)
    }

    /// A read again while the person writes an appeal past the first page (a push while they
    /// are far down the list): that entry stays on screen with its field and draft, and the
    /// server is asked about it alone; one that went (retracted) goes with its field.
    @Test func aReadAgainKeepsAnOpenFieldPastTheFirstPage() async {
        let (server, center) = Self.make()
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        await center.becameActive()
        await center.loadMore()
        let far = center.notices[55].id
        let gone = center.notices[56].id
        center.rowAppeared(far) // the person sees the row they appeal from
        center.startAppeal(far)
        center.rowAppeared(gone) // the person sees the row they appeal from
        center.startAppeal(gone)
        center.drafts[far] = "It was my own shop, not spam."
        await server.retract(gone)
        await center.refresh(force: true)
        #expect(center.notices.count == 51 && center.notice(far) != nil && center.notice(gone) == nil)
        #expect(center.appeals[far] == .editing && center.drafts[far] == "It was my own shop, not spam.")
        #expect(center.canSend(far))
        #expect(center.appeals[gone] == nil)
        #expect(await server.calls.filter { $0 == "one" }.count == 2)
        // Its page later: one copy, in the page's place for it.
        await center.loadMore()
        #expect(center.notices.filter { $0.id == far }.count == 1)
        #expect(center.notices.firstIndex { $0.id == far } == 55)
    }

    /// Notices turned off between the first page and the open field's own read (its 404 looks
    /// like a retraction): the row leaves with its field closed, and the words are kept.
    @Test func anOpenFieldsEntryAskedWhileNoticesTurnOffKeepsItsWords() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server) { url in
            guard box.armed, !url.path.hasSuffix("/notices") else { return }
            await server.setRoutesOff(true)
        }
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        await center.loadMore()
        let far = center.notices[55].id
        center.rowAppeared(far) // the person sees the row they appeal from
        center.startAppeal(far)
        center.drafts[far] = "It was my own shop, not spam."
        box.armed = true
        await center.refresh(force: true)
        #expect(center.notice(far) == nil && center.appeals[far] == nil)
        #expect(center.drafts[far] == "It was my own shop, not spam.")
    }

    /// An acknowledgment that failed left placeholders on screen with Try Again; a read again
    /// (a push) asks for them again instead of clearing the line over rows that never draw.
    @Test func aReadAgainAsksAgainForPlaceholdersLeftOnScreen() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed())
        await center.becameActive()
        await server.fail("seen", with: .server)
        let entry = try #require(center.notice("r1"))
        center.entryAppeared(entry)
        await center.settled()
        #expect(center.line == .couldNotLoad && !center.isDrawable(entry))
        await center.refresh(force: true)
        await center.settled()
        let r1 = try #require(center.notice("r1"))
        #expect(center.line == nil && center.isDrawable(r1))
    }

    /// Two rows on screen acknowledged in separate batches: the first fails and the second
    /// succeeds. The shared error line stays `.couldNotLoad` while the failed placeholder remains
    /// on screen, and the next refresh retries it (review 133-2).
    @Test func oneFailedBatchKeepsTryAgain() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await server.add(Self.removed(id: "b"))
        await center.becameActive()
        await server.fail("seen", with: .server)
        center.entryAppeared(try #require(center.notice("a")))
        await center.settled()
        #expect(center.line == .couldNotLoad)
        #expect(!center.isDrawable(try #require(center.notice("a"))))

        // A second row's batch succeeds while `a` is still an unacknowledged placeholder on screen.
        center.entryAppeared(try #require(center.notice("b")))
        await center.settled()
        #expect(center.isDrawable(try #require(center.notice("b"))))
        #expect(center.line == .couldNotLoad, "a later batch succeeding must keep Try Again for `a`")

        // The next refresh retries the stuck on-screen placeholder and clears the line once it lands.
        await center.refresh(force: true)
        await center.settled()
        #expect(center.isDrawable(try #require(center.notice("a"))))
        #expect(center.line == nil)
    }

    /// A page asked while a read runs waits for the read and for the once-more a forced caller
    /// (a push) asked of it: it never asks with the old list's cursor. Both orders of the two
    /// callers, so nothing rests on which resumes first.
    @Test(arguments: [false, true]) func aPageWaitsForTheReadAndItsOnceMore(pageFirst: Bool) async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server) { url in
            guard url.path.hasSuffix("/notices") else { return }
            let more = url.query?.contains("before") == true
            box.log.append(more ? "more" : "first")
            guard box.armed, !more, box.waiters.isEmpty, let center = box.center else { return }
            // A push (a forced read) and a scroll to the end come while this read runs.
            let push = { Task { @MainActor in box.started += 1; await center.refresh(force: true) } }
            let page = { Task { @MainActor in box.started += 1; await center.loadMore() } }
            box.waiters = pageFirst ? [page(), push()] : [push(), page()]
            while box.started < 2 { await Task.yield() }
        }
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        box.log = []
        box.armed = true
        await center.refresh(force: true)
        for waiter in box.waiters { await waiter.value }
        #expect(box.log == ["first", "first", "more"], "the page waited for the read and its once-more")
        #expect(center.notices.count == 60 && Set(center.notices.map(\.id)).count == 60)
    }

    /// The rules this build names are the ones it has titles for; a newer rule shows as any
    /// newer value does (only the date and the support line).
    @Test func aRuleThisBuildDoesNotKnowIsANewerValue() {
        for number in ModerationNotice.knownRules { #expect(MessagesRule.title(number) != nil) }
        #expect(MessagesRule.title(ModerationNotice.knownRules.upperBound + 1) == nil)
        var notice = Self.removed()
        #expect(notice.isUnderstood)
        notice.rule = 12
        #expect(!notice.isUnderstood && NoticeRules.standing(notice) == .support)
    }

    // MARK: The toast

    /// The decision changes to one with no toast (the comment deleted: closed, or a recognizable
    /// reversal carrying `toast: false`) while the claim's acknowledgment is on its way: the claim
    /// does not acknowledge the newer revision, which nobody saw; it shows nothing (review 118-2,
    /// 132-2).
    @Test func aClaimDoesNotAcknowledgeARevisionWithoutAToast() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        await server.holdSeen(true)
        let claim = Task { await center.claimToast() }
        do {
            #expect(try await Self.held(server, 1), "the claim's acknowledgment went")
            await server.operatorChanges("r1") { $0.state = .closed }
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        #expect(await claim.value == nil)
        #expect(await server.acknowledged.map(\.rev) == [1], "revision 2 is not acknowledged by the claim")
        #expect(center.notice("r1")?.rev == 2)

        // A recognizable reversal whose server flag suppresses its toast (`toast: false`).
        let (server2, center2) = Self.make()
        await server2.add(Self.removed(), toast: true)
        await center2.becameActive()
        await server2.holdSeen(true)
        let claim2 = Task { await center2.claimToast() }
        do {
            #expect(try await Self.held(server2, 1), "the claim's acknowledgment went")
            await server2.operatorChanges("r1", toast: false) { $0.state = .reversed; $0.restored = true }
        } catch {
            await server2.holdSeen(false)
            await server2.releaseSeen()
            throw error
        }
        await server2.holdSeen(false)
        await server2.releaseSeen()
        #expect(await claim2.value == nil)
        #expect(await server2.acknowledged.map(\.rev) == [1], "a stale reversal with toast == false is not acknowledged")
        #expect(center2.notice("r1")?.rev == 2)
    }

    /// A push tap while a claim's first round is in flight stops the next round for the newer
    /// revision the answer brings (review 132-1).
    @Test func aPushTapDuringAClaimStopsItsNextRound() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        await server.operatorChanges("r1", toast: true) { $0.rule = 3 }
        await server.holdSeenAnswers(true)
        let claim = Task { await center.claimToast() }
        do {
            #expect(try await Self.held(server, 1), "round 1 was answered and its answer held")
            center.notificationTapped(active: true)
        } catch {
            await server.holdSeenAnswers(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeenAnswers(false)
        await server.releaseSeen()
        #expect(await claim.value == nil)
        #expect(await server.acknowledged.map(\.rev) == [1], "no second round sent after a push tap")
        #expect(center.notice("r1")?.rev == 2)
    }

    @Test func theToastShowsOnceTheServerAgreesAndNeverAgain() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = await center.claimToast()
        #expect(toast?.id == "r1" && toast?.kind == .removed && toast?.host == "example.com" && toast?.rev == 1)
        if let toast { center.didShow(toast) }
        // One per open.
        #expect(await center.claimToast() == nil)
        // Seen: never repeated at a later open.
        await center.refresh(force: true)
        await center.becameActive()
        #expect(await center.claimToast() == nil)
        #expect(await server.entry("r1")?.seen == true)
    }

    /// Nothing free for the toast when the server would be told (a sheet came up, Plain left the
    /// front, while the candidate was found): nothing is acknowledged, no window starts, and the
    /// entry's toast waits for the next free moment of the open.
    @Test func noToastIsClaimedWhenNothingWouldSeeIt() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        #expect(await center.claimToast(eligible: { false }) == nil)
        #expect(await server.acknowledged.isEmpty)
        #expect(await server.entry("r1")?.seen == false)
        #expect(await center.claimToast()?.id == "r1")
    }

    /// The same, when it changes while the candidate's page is read: free when the claim began,
    /// not when the server would be told, so nothing is told.
    @Test func noToastIsClaimedWhenASheetComesUpWhileItsPageIsRead() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            var reversal = ModerationNotice(id: "v\(i)", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(Double(i)), host: "example.com", text: "x")
            reversal.state = .reversed
            reversal.restored = true
            await server.add(reversal, toast: true)
        }
        let box = CenterBox()
        let ordered = Ordered(server: server, before: { url in
            // The page past the first, which holds the candidate: a sheet comes up meanwhile.
            if url.query?.contains("before") == true { box.release = true }
        })
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        await center.becameActive()
        #expect(center.notice("r1") == nil, "the first page is the reversals")
        #expect(await center.claimToast(eligible: { !box.release }) == nil)
        #expect(await server.entry("r1")?.seen == false)
    }

    @Test func aHoldIsListedQuietly() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"))
        await center.becameActive()
        #expect(center.showsRow)
        #expect(await center.claimToast() == nil)
        #expect(await server.acknowledged.isEmpty)
    }

    @Test func noToastForAnEntryRetractedJustBefore() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        await server.retract("r1")
        #expect(await center.claimToast() == nil)
        #expect(center.notices.isEmpty)
    }

    /// More quiet unseen entries than three pages hold come before a removal (the server lists
    /// every unseen entry first, newest first): the open reads on until every unseen one is read,
    /// and the removal is told (review 105-3).
    @Test func aRemovalPastThreePagesOfUnseenEntriesIsTold() async {
        let (server, center) = Self.make()
        for index in 0..<160 {
            await server.add(ModerationNotice(
                id: "q\(index)", rev: 1, kind: .comment, phase: .hidden, rule: 6, at: Self.now,
                changedAt: Self.now.addingTimeInterval(-Double(index) * 60), host: "example.com", text: "Buy now"
            ))
        }
        await server.add(ModerationNotice(
            id: "far", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now,
            changedAt: Self.now.addingTimeInterval(-86_400), host: "example.com", text: "Buy now"
        ), toast: true)
        await center.becameActive()
        #expect(await center.claimToast()?.id == "far")
    }

    @Test func aBanOutranksARemovalAndTheRemovalWaitsForTheNextOpen() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        #expect(await center.claimToast()?.kind == .closed)
        await center.refresh(force: true)
        await center.becameActive()
        #expect(await center.claimToast()?.kind == .removed)
    }

    @Test func noToastWhenTheServerIsUnreachable() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await center.claimToast() == nil)
        // The next open tries again: nothing was acknowledged.
        await center.becameActive()
        #expect(await center.claimToast()?.kind == .removed)
    }

    // MARK: Appeals

    private static func ready(_ server: NoticesFixtureServer, _ center: NoticesCenter, online: Bool = true) async {
        await server.add(Self.removed(), seen: true)
        await center.becameActive()
        center.rowAppeared("r1") // the person sees the row they appeal from
        center.startAppeal("r1")
        center.drafts["r1"] = "It was my own shop, not spam."
    }

    @Test func anAppealIsSentAndTheEntryWaits() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        #expect(center.canSend("r1"))
        await center.sendAppeal("r1")
        #expect(center.notice("r1")?.appeal?.state == .waiting)
        #expect(center.appeals["r1"] == nil && center.drafts["r1"] == nil)
        #expect(center.justSent.contains("r1"))
        #expect(NoticeRules.standing(center.notice("r1")!) == .waiting(since: Self.now))
    }

    @Test func theArrowStaysOffUnderTenCharactersAndWithTheFieldClosed() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        center.drafts["r1"] = " too short "
        #expect(!center.canSend("r1"))
        center.drafts["r1"] = "Long enough now."
        center.cancelAppeal("r1")
        #expect(!center.canSend("r1"))
        // Cancel keeps the words for next time.
        #expect(center.drafts["r1"] == "Long enough now.")
    }

    @Test func aFailedSendKeepsTheTextAndATryAgainSends() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.fail("appeal", with: .server)
        await center.sendAppeal("r1")
        #expect(center.appeals["r1"] == .failed(.couldNotSend))
        #expect(center.drafts["r1"] == "It was my own shop, not spam.")
        await center.sendAppeal("r1")
        #expect(center.notice("r1")?.appeal?.state == .waiting)
    }

    @Test func offlineTheDraftStaysAndNothingIsSent() async {
        let (server, center) = Self.make(online: false)
        await Self.ready(server, center)
        await center.sendAppeal("r1")
        #expect(center.appeals["r1"] == .failed(.offline))
        #expect(!center.canSend("r1"), "under \"You're offline.\" the arrow is off")
        #expect(await !server.calls.contains("appeal"))
        // Editing clears the line and turns the arrow back on.
        center.edited("r1")
        #expect(center.appeals["r1"] == .editing && center.canSend("r1"))
    }

    @Test func theRateLimitSaysWhenItLifts() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.fail("appeal", with: .limited(seconds: 3600))
        await center.sendAppeal("r1")
        #expect(center.appeals["r1"] == .failed(.limited(until: Self.now.addingTimeInterval(3600))))
        #expect(center.drafts["r1"] != nil)
    }

    @Test func aDecisionThatMovedOnShowsTheNewOneAndKeepsTheDraft() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await server.removeOnNextAppeal(rule: 6)
        await center.becameActive()
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        center.drafts["h1"] = "This was a fair point."
        await center.sendAppeal("h1")
        let moved = center.notice("h1")
        #expect(moved?.phase == .removed && moved?.rule == 6)
        // Acknowledged at once, so it is drawn and the removal can be appealed in turn.
        #expect(center.shown.contains { $0.id == "h1" } && moved?.canAppeal == true)
        #expect(center.drafts["h1"] == "This was a fair point." && center.appeals["h1"] == .editing)
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.appeal?.state == .waiting)
    }

    @Test func aLostAnswerShowsTheAppealThatIsIn() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        // The first send went through but its answer was lost: the server holds the appeal.
        _ = try? await NoticesClient(transport: server, now: { Self.now }).appeal("r1", text: "First words here.", phase: "removed", rev: 1)
        await center.sendAppeal("r1")
        #expect(center.notice("r1")?.appeal?.state == .waiting)
        #expect(center.drafts["r1"] == nil && center.appeals["r1"] == nil)
    }

    @Test func aDecisionThatEndedClosesTheField() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.operatorChanges("r1", toast: false) { $0.state = .closed }
        await center.sendAppeal("r1")
        #expect(center.appeals["r1"] == nil)
        #expect(NoticeRules.standing(center.notice("r1")!) == .support)
    }

    @Test func anAnswerArrivesAtTheNextOpenWithItsToast() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.answerNextAppeal(note: "The link went to a shop.")
        await center.sendAppeal("r1")
        await center.refresh(force: true)
        await center.becameActive()
        #expect(await center.claimToast()?.kind == .answered)
        let appeal = center.notice("r1")?.appeal
        #expect(appeal?.state == .upheld && appeal?.note == "The link went to a shop.")
    }

    @Test func theArrowTriesAgainAfterAFailureButWaitsOutTheLimit() async throws {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.fail("appeal", with: .server)
        await center.sendAppeal("r1")
        #expect(center.canSend("r1"), "Try Again is the arrow")
        await server.fail("appeal", with: .limited(seconds: 1))
        await center.sendAppeal("r1")
        #expect(!center.canSend("r1"))
        center.edited("r1")
        #expect(center.appeals["r1"] == .failed(.limited(until: Self.now.addingTimeInterval(1))), "editing never lifts the limit")
        await center.limitLifted("r1")
        #expect(center.appeals["r1"] == .editing && center.canSend("r1"), "the limit lifts at its time")
    }

    @Test func aDraftIsSentAgainstTheDecisionItWasWrittenFor() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await center.becameActive()
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        center.drafts["h1"] = "This was a fair point."
        // The hold became a removal, seen on another device; this phone reads it.
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6 }
        _ = try? await NoticesClient(transport: server, now: { Self.now }).seen([.init(id: "h1", rev: 2)])
        await center.refresh(force: true)
        #expect(center.notice("h1")?.phase == .removed && center.appeals["h1"] == .editing)
        await center.sendAppeal("h1")
        // Named the hold: the server said it changed, nothing was spent, the draft stays.
        #expect(center.notice("h1")?.appeal == nil && center.drafts["h1"] == "This was a fair point.")
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.appeal?.state == .waiting)
    }

    /// The same while the removal is not acknowledged yet (this phone reads it first): the field
    /// stays open with its words, Send off until its row is drawn, then the server's `changed`.
    @Test func aFieldStaysOpenWhileItsNewDecisionWaitsToBeShown() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await center.becameActive()
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        center.drafts["h1"] = "This was a fair point."
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6 }
        await center.refresh(force: true)
        let removal = try #require(center.notice("h1"))
        #expect(removal.phase == .removed && !removal.seen && center.appeals["h1"] == .editing)
        #expect(!center.canSend("h1"))
        await center.acknowledge([removal], stillShown: { _ in true })
        #expect(center.notice("h1")?.canAppeal == true && center.appeals["h1"] == .editing && center.canSend("h1"))
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.appeal == nil && center.drafts["h1"] == "This was a fair point.")
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.appeal?.state == .waiting)
    }

    @Test func cancelAndReopenNeverGetAroundTheLimit() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.fail("appeal", with: .limited(seconds: 3600))
        await center.sendAppeal("r1")
        center.cancelAppeal("r1")
        center.rowAppeared("r1") // the person sees the row they appeal from
        center.startAppeal("r1")
        #expect(!center.canSend("r1"))
        #expect(center.appeals["r1"] == .failed(.limited(until: Self.now.addingTimeInterval(3600))), "the limit's line comes back with the field")
    }

    @Test func wordsKeepTheirDecisionThroughCancelAndReopen() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await center.becameActive()
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        center.drafts["h1"] = "This was a fair point."
        center.cancelAppeal("h1")
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6 }
        _ = try? await NoticesClient(transport: server, now: { Self.now }).seen([.init(id: "h1", rev: 2)])
        await center.refresh(force: true)
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.appeal == nil, "the hold's words were not spent on the removal")
        #expect(center.drafts["h1"] == "This was a fair point." && center.appeals["h1"] == .editing)
    }

    @Test func aQueuedToastForADecisionThatChangedNeverShows() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        await center.refresh(force: true)
        #expect(!center.stillCurrent(toast))
    }

    @Test func aPlaceholderThatLeftTheScreenIsNotAcknowledged() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await center.becameActive()
        center.entryAppeared(try #require(center.notice("a")))
        center.entryDisappeared("a")
        await center.settled()
        #expect(await server.acknowledged.isEmpty)
        center.entryAppeared(try #require(center.notice("a")))
        center.screenClosed()
        // Proves nothing arrives: the closed screen's batch was cancelled and has nothing to send.
        try await Task.sleep(for: .milliseconds(150))
        #expect(await server.acknowledged.isEmpty)
    }

    /// Waits until `count` requests are held at the server (a test's gate).
    private static func held(_ server: NoticesFixtureServer, _ count: Int, within limit: Duration = .seconds(10)) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while await server.seenWaitingCount < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return await server.seenWaitingCount >= count
    }

    /// A row that left the screen while its acknowledgment was on the way: the newer revision
    /// the answer brings is not acknowledged in turn (its appeal window never starts unseen).
    @Test func aNewerRevisionOfARowThatLeftIsNotAcknowledged() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await center.becameActive()
        await server.holdSeen(true)
        do {
            center.entryAppeared(try #require(center.notice("a")))
            // The acknowledgment of revision 1 is on its way: arrived, held unanswered.
            #expect(try await Self.held(server, 1), "the first acknowledgment went")
            await server.operatorChanges("a") { $0.phase = .removed; $0.rule = 6 }
            center.entryDisappeared("a")
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        await center.settled()
        #expect(center.line == nil, "nothing on screen is owed")
        let sent = await server.acknowledged
        #expect(sent.map(\.rev) == [1], "only the revision on screen: \(sent)")
    }

    /// Plain leaves the front while a placeholder's acknowledgment is on its way and the server
    /// moved the entry on: the newer revision is not acknowledged while nobody can see it (its
    /// window would start unseen). Back in front, the activation's read asks for it again
    /// (review 104-4).
    @Test func nothingIsAcknowledgedWhilePlainIsOutOfTheFront() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        let box = CenterBox()
        box.armed = true
        let center = NoticesCenter(
            client: NoticesClient(transport: server, now: { Self.now }), inFront: { box.armed }, now: { Self.now }
        )
        await server.add(Self.removed(id: "a"))
        await center.becameActive()
        await server.holdSeen(true)
        do {
            center.entryAppeared(try #require(center.notice("a")))
            #expect(try await Self.held(server, 1), "the first acknowledgment went")
            await server.operatorChanges("a") { $0.phase = .removed; $0.rule = 6 }
            box.armed = false // Plain left the front
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        await center.settled()
        #expect(await server.acknowledged.map(\.rev) == [1], "nothing sent out of the front")
        let moved = try #require(center.notice("a"))
        #expect(moved.rev == 2 && !center.isDrawable(moved))
        // A ban's acknowledgment, or any caller's, is held back the same way.
        #expect(await center.acknowledge([moved], stillShown: { _ in true }) == false)
        #expect(await server.acknowledged.map(\.rev) == [1])
        box.armed = true
        await center.becameActive()
        await center.settled()
        #expect(await server.acknowledged.map(\.rev) == [1, 2])
        #expect(center.notice("a").map { center.isDrawable($0) } == true)
    }

    /// The server moves the entry on in every round, and the row leaves during the last one: it
    /// is not owed, so no Try Again line comes up.
    @Test func aRowThatLeftInTheLastRoundIsNotOwed() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await center.becameActive()
        await server.holdSeen(true)
        do {
            center.entryAppeared(try #require(center.notice("a")))
            for round in 1...FixedChoices.noticesSeenRounds {
                #expect(try await Self.held(server, 1), "round \(round) asked")
                await server.operatorChanges("a") { $0.rule = 6 }
                if round == FixedChoices.noticesSeenRounds { center.entryDisappeared("a") }
                await server.releaseSeen()
            }
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        await center.settled()
        #expect(center.line == nil, "a row that left is not owed")
        #expect(await server.acknowledged.map(\.rev) == [1, 2, 3])
    }

    /// The toast's claim moves on to a newer revision while a sheet came up: the newer revision
    /// is not acknowledged (nobody would see it, and its window would start unseen).
    @Test func aToastClaimStopsWhenItCanNoLongerShow() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"), toast: true)
        await center.becameActive()
        await server.holdSeen(true)
        let free = Flag(true)
        let claim = Task { await center.claimToast(eligible: { free.value }) }
        do {
            #expect(try await Self.held(server, 1), "the claim's first round went")
            await server.operatorChanges("a") { $0.rule = 6 }
            free.value = false
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        #expect(await claim.value == nil, "no toast while something is over the page")
        #expect(await server.acknowledged.map(\.rev) == [1], "the newer revision is not acknowledged")
        #expect(center.line == nil)
    }

    /// The person left the row before the server said the decision moved on: the new decision
    /// is not acknowledged (its window would start unseen); the words stay for the next look.
    @Test func aMovedDecisionIsNotAcknowledgedAfterThePersonLeft() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await server.removeOnNextAppeal(rule: 6)
        await center.becameActive()
        center.rowAppeared("h1")
        center.startAppeal("h1")
        center.drafts["h1"] = "This was a fair point."
        center.rowDisappeared("h1")
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.phase == .removed)
        #expect(!center.shown.contains { $0.id == "h1" }, "not drawn: never acknowledged")
        #expect(await server.acknowledged.isEmpty)
        #expect(center.drafts["h1"] == "This was a fair point." && center.appeals["h1"] == .failed(.couldNotSend))
    }

    /// An acknowledgment asked before a read, whose answer leaves the entry out, arrives after
    /// that read confirmed the entry: the older request removes nothing (the next read decides).
    @Test func aLateAnswerDoesNotRemoveWhatALaterReadConfirmed() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await center.becameActive()
        await server.holdSeen(true)
        do {
            center.entryAppeared(try #require(center.notice("a")))
            #expect(try await Self.held(server, 1), "the acknowledgment went")
            // A read that starts after it confirms the entry; then the server drops it, so the
            // held acknowledgment's answer leaves it out.
            await center.refresh(force: true)
            #expect(center.notice("a") != nil)
            await server.retract("a")
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        await center.settled()
        #expect(center.notice("a") != nil, "an older request's answer removed what a later read confirmed")
        await center.refresh(force: true)
        #expect(center.notice("a") == nil, "the next read removes it")
    }

    /// An acknowledgment answered before a retraction, its answer late: a first page asked for
    /// after it, which leaves the entry out, stands (the answer never puts it back).
    @Test func aLateAcknowledgmentDoesNotBringBackWhatALaterPageLeftOut() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await center.becameActive()
        await server.holdSeenAnswers(true)
        do {
            center.entryAppeared(try #require(center.notice("a")))
            #expect(try await Self.held(server, 1), "the acknowledgment was answered, the answer held")
            await server.retract("a")
            await center.refresh(force: true)
            #expect(center.notice("a") == nil, "the page left it out")
        } catch {
            await server.holdSeenAnswers(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeenAnswers(false)
        await server.releaseSeen()
        await center.settled()
        #expect(center.notice("a") == nil, "the late answer brought back a retracted entry")
    }

    /// A placeholder the list no longer places (an incomplete first page left it out) becomes its
    /// row when its acknowledgment's answer arrives: the placeholder's disappearance may run
    /// before the row's appearance, and the entry stays through the handoff (review 114-1).
    @Test func anUnplacedPlaceholderHandsItsPinToItsRow() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "a"))
        let lost = Endless(server: server, again: true)
        let center = NoticesCenter(client: NoticesClient(transport: lost, now: { Self.now }), now: { Self.now })
        await center.becameActive()
        await server.holdSeenAnswers(true)
        do {
            center.entryAppeared(try #require(center.notice("a")))
            #expect(try await Self.held(server, 1), "the acknowledgment was answered, the answer held")
            await lost.start()
            await center.refresh(force: true)
            #expect(center.notice("a") != nil, "the placeholder on screen keeps it")
        } catch {
            await server.holdSeenAnswers(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeenAnswers(false)
        await server.releaseSeen()
        await center.settled()
        let entry = try #require(center.notice("a"))
        #expect(center.isDrawable(entry))
        // The placeholder leaves before its row comes.
        center.entryDisappeared("a")
        center.rowAppeared("a")
        #expect(center.notice("a") != nil, "the handoff dropped a standing entry")
        for _ in 0..<20 { await Task.yield() }
        #expect(center.notice("a") != nil, "the row holds it")
        center.rowDisappeared("a")
        #expect(center.notice("a") != nil, "kept for the turn its other view could take it")
        for _ in 0..<20 { await Task.yield() }
        #expect(center.notice("a") == nil, "unplaced, it goes with its last view")
    }

    /// A toast's acknowledgment answered, its answer late, while a first page asked for after it
    /// no longer holds the entry (it moved further down, behind 50 newer ones): the server is
    /// asked about the entry, and the toast owed is told, not lost.
    @Test func aToastWhoseEntryMovedPastThePageIsStillTold() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"), toast: true)
        await center.becameActive()
        await server.holdSeenAnswers(true)
        let claim = Task { await center.claimToast() }
        do {
            #expect(try await Self.held(server, 1), "the claim's acknowledgment was answered, the answer held")
            for i in 0..<50 { await server.add(Self.removed(id: "n\(i)")) }
            await center.refresh(force: true)
            // The server's first page no longer holds it; the claim keeps it on the list while
            // the server is asked (convergence.md, App 2: a toast being claimed is pinned).
            let first = await server.exchanges.last { $0.route == "list" && !$0.later }
            #expect(first.map { !$0.complete && !$0.present.contains { $0.id == "a" } } == true, "past the first page now")
            #expect(center.notice("a") != nil, "the claim's entry left the list while the server was asked")
        } catch {
            await server.holdSeenAnswers(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeenAnswers(false)
        await server.releaseSeen()
        #expect(await claim.value?.id == "a", "the toast owed was lost")
    }

    /// A drawn row the list no longer places becomes a placeholder again when its entry's own
    /// read brings a newer revision: the row's disappearance may run before the placeholder's
    /// appearance, and the entry stays through the handoff (review 114-1, the other way).
    @Test func anUnplacedRowHandsItsPinToItsPlaceholder() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "a"), seen: true)
        let lost = Endless(server: server)
        let center = NoticesCenter(client: NoticesClient(transport: lost, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        center.rowAppeared("a")
        // A newer revision, then a list that no longer places it: past the pages, its own read
        // brings the newer revision.
        await server.operatorChanges("a") { $0.rule = 3 }
        await lost.start()
        await center.refresh(force: true)
        #expect(await Self.until { center.notice("a")?.rev == 2 }, "the entry's own read came")
        let entry = try #require(center.notice("a"))
        #expect(entry.rev == 2 && !center.isDrawable(entry), "the newer revision waits for its acknowledgment")
        // The row leaves before its placeholder comes.
        center.rowDisappeared("a")
        center.entryAppeared(entry)
        for _ in 0..<20 { await Task.yield() }
        #expect(center.notice("a") != nil, "the handoff dropped a standing entry")
    }

    /// A row drawn while Plain is not in front is not told: it is told when Plain comes back with
    /// the row still on screen, and not at all if it left meanwhile (review 116-3). The app's
    /// activation calls `beginOpen` (review 118-1).
    @Test func aRowDrawnWhilePlainIsAwayIsToldWhenItComesBack() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "a"), seen: true)
        await server.add(Self.removed(id: "b"), seen: true)
        let front = Flag(true)
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { Self.now }), inFront: { front.value }, now: { Self.now })
        await center.refresh(force: true)
        var told: [Set<ModerationNotice.Key>] = []
        center.onTold = { told.append($0) }
        let a = try #require(center.notice("a")).key
        let b = try #require(center.notice("b")).key
        front.value = false
        center.rowAppeared("a")
        center.told([a])
        center.rowAppeared("b")
        center.told([b])
        #expect(told.isEmpty, "told while Plain was away")
        center.rowDisappeared("b")
        front.value = true
        center.beginOpen()
        #expect(told == [[a]], "the row still on screen is told when Plain comes back; the one that left is not")
    }

    /// A toast's acknowledgment answered, its answer late, while a newer answer at the same
    /// revision no longer claims the entry (its target changed since): no toast, now or kept
    /// for a later open (review 115-1).
    @Test func aToastANewerAnswerNoLongerClaimsIsNotShown() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"), toast: true)
        await center.becameActive()
        await server.holdSeenAnswers(true)
        let claim = Task { await center.claimToast() }
        do {
            #expect(try await Self.held(server, 1), "the claim's acknowledgment was answered, the answer held")
            await server.seenOnAnotherPhone("a")
            await center.refresh(force: true)
            #expect(center.notice("a")?.claimed == false)
        } catch {
            await server.holdSeenAnswers(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeenAnswers(false)
        await server.releaseSeen()
        #expect(await claim.value == nil, "a toast the server no longer claims for this phone")
        center.beginOpen()
        #expect(await center.claimToast() == nil, "nor kept for a later open")
    }

    /// As above (review 100), and a second first page leaves the entry out again while the claim
    /// still waits (for its answer, or for a read of the entry alone if it asks one): the toast
    /// owed is told once, now or at the next open, and never lost.
    @Test func aToastWhoseEntryTwoPagesLeftOutStaysOwed() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"), toast: true)
        await center.becameActive()
        await server.holdSeenAnswers(true)
        let claim = Task { await center.claimToast() }
        do {
            #expect(try await Self.held(server, 1), "the claim's acknowledgment was answered, the answer held")
            for i in 0..<50 { await server.add(Self.removed(id: "n\(i)")) }
            await center.refresh(force: true)
            await server.holdSeenAnswers(false)
            await server.holdOneAnswers(true)
            await server.releaseSeen()
            // A read of the entry alone, if the claim asks one, is answered and held meanwhile.
            _ = try await Self.held(server, 1, within: .milliseconds(500))
            await center.refresh(force: true)
        } catch {
            await server.holdSeenAnswers(false)
            await server.holdOneAnswers(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdOneAnswers(false)
        await server.releaseSeen()
        let now = await claim.value
        await center.becameActive()
        let later = await center.claimToast()
        #expect([now?.id, later?.id].compactMap { $0 } == ["a"], "told once, now or at the next open: \(String(describing: now)), \(String(describing: later))")
    }

    /// A row the person reads past the first page stays in its place through a refresh (a push
    /// while they read): the pages down to it are read again; one the server no longer has leaves.
    @Test func aRowBeingReadPastTheFirstPageStaysThroughARefresh() async throws {
        let (server, center) = Self.make()
        // Newest first by change: n0 to n49 on the first page, n50 on the second.
        func entry(_ id: String, minutes: Double) -> ModerationNotice {
            ModerationNotice(id: id, rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now,
                             changedAt: Self.now.addingTimeInterval(minutes * 60), host: "example.com", text: "Buy now")
        }
        for i in 0..<51 { await server.add(entry("n\(i)", minutes: -Double(i)), seen: true) }
        await center.becameActive()
        await center.loadMore()
        let far = "n50", gone = "n49"
        #expect(center.notice(far) != nil && center.notice(gone) != nil)
        center.rowAppeared(far)
        center.rowAppeared(gone)
        // Newer entries push both further down; one of them is retracted.
        for i in 0..<5 { await server.add(entry("x\(i)", minutes: Double(i + 1)), seen: true) }
        await server.retract(gone)
        await center.refresh(force: true)
        #expect(center.notice(far) != nil, "the row being read left")
        #expect(center.notice(gone) == nil, "a retracted row stayed")
    }

    /// An appeal answered "at the next open": reads while Notices is still in front do not
    /// bring it; the first read after Plain left the front does.
    @Test func anAnswerAfterLeavingWaitsForTheNextOpen() async throws {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.answerNextAppeal(note: "Kept.", afterLeaving: true)
        await center.sendAppeal("r1")
        await center.refresh(force: true)
        #expect(center.notice("r1")?.appeal?.state == .waiting, "still in front: no answer")
        await server.leftTheFront()
        await center.refresh(force: true)
        #expect(center.notice("r1")?.appeal?.state == .upheld)
    }

    @Test func answersAboutOneRevisionOnlyMoveForward() {
        var sent = Self.removed()
        sent.seen = true
        sent.appeal = .init(state: .waiting, at: Self.now)
        var stale = Self.removed()
        stale.canAppeal = false
        // A read taken before the appeal and the acknowledgment, arriving after both.
        let kept = NoticesCenter.reconciled(sent, stale)
        #expect(kept.seen && kept.appeal?.state == .waiting && !kept.canAppeal)
        var acknowledged = Self.removed()
        acknowledged.seen = true
        acknowledged.canAppeal = true
        let open = NoticesCenter.reconciled(acknowledged, stale)
        #expect(open.seen && open.canAppeal, "a read from before the acknowledgment never closes the window")
    }

    @Test func aServerThatTurnsNoticesOffDropsWhatWasOnItsWay() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, at: Self.now), seen: true)
        await center.becameActive()
        #expect(center.ban != nil)
        await server.setRoutesOff(true)
        await center.refresh(force: true)
        #expect(center.ban == nil && center.others.isEmpty && !center.showsRow)
    }

    @Test func onlyEntriesThatComeOnScreenAreAcknowledged() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "a"))
        await server.add(Self.removed(id: "b"))
        await center.becameActive()
        center.entryAppeared(try #require(center.notice("a")))
        await center.settled()
        #expect(await server.acknowledged == [.init(id: "a", rev: 1)])
        #expect(center.shown.map(\.id) == ["a"])
    }

    @Test func aToastQueuedForAnAccountThatLeftNeverShows() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        #expect(center.stillCurrent(toast))
        center.reset()
        #expect(!center.stillCurrent(toast))
    }

    // MARK: A banned account

    @Test func theBanShowsOnceAcknowledgedAndItsAppealOpens() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await server.add(Self.removed(), seen: true)
        await center.becameActive()
        #expect(center.ban == nil)
        #expect(center.others.map(\.id) == ["r1"])
        await center.acknowledge(center.notices.filter { $0.kind == .ban }, stillShown: { _ in true })
        #expect(center.ban?.canAppeal == true)
        center.rowAppeared("b1") // the person sees the row they appeal from
        center.startAppeal("b1")
        center.drafts["b1"] = "I never sent those messages."
        await center.sendAppeal("b1")
        #expect(center.ban?.appeal?.state == .waiting)
    }

    /// A ban whose acknowledgment fails offline shows as an acknowledged one would (its words
    /// and Ask for a Review), never the support link; the next try lands, and Ask for a Review
    /// meanwhile acknowledges it first, then opens the field (review 121-2; lead, 2026-12-11).
    @Test func aBanWhoseAcknowledgmentFailedShowsAsAcknowledged() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        #expect(center.banShown == nil, "not shown before it is asked")
        await server.fail("seen", with: .offline)
        #expect(await center.acknowledgeBan(stillShown: { _ in true }) == false)
        let owed = try #require(center.banShown)
        #expect(owed.notice.id == "b1" && owed.standing == .canAppeal(until: nil), "shown as an acknowledgment shows it")
        #expect(await server.entry("b1")?.seen == false)
        // The retry (the next connection or activation) lands.
        #expect(await center.acknowledgeBan(stillShown: { _ in true }))
        let acked = try #require(center.banShown)
        #expect(acked.notice.id == "b1" && center.ban?.id == "b1")
        guard case .canAppeal(let until) = acked.standing else {
            Issue.record("the acknowledged ban can be appealed")
            return
        }
        #expect(until != nil)
        #expect(center.owedBan == nil)
        #expect(await server.entry("b1")?.seen == true)
    }

    /// A ban drawn while its acknowledgment is owed is not toasted at a later open: the person
    /// read it, though the server still counts it unseen (review 122-1).
    @Test func anOwedBanDrawnIsNotToastedLater() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await center.acknowledgeBan(stillShown: { _ in true }) == false)
        let owed = try #require(center.banShown)
        center.told([owed.notice.key])
        await center.becameActive()
        #expect(await center.claimToast() == nil, "drawn already: no toast")
        #expect(await server.entry("b1")?.seen == false)
    }

    /// The same after a kill: the owed ban drawn is not toasted by the next launch, while the
    /// server still counts it unseen. Once the server moves it on, the guard goes (review 124-2).
    @Test func anOwedBanDrawnIsNotToastedAfterAKill() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        let before = Self.relaunch(server, defaults)
        await before.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await before.acknowledgeBan(stillShown: { _ in true }) == false)
        let owed = try #require(before.banShown)
        before.told([owed.notice.key])
        // Killed here.
        let after = Self.relaunch(server, defaults)
        await after.becameActive()
        #expect(await after.claimToast() == nil, "drawn before the kill: no toast")
        #expect(await server.entry("b1")?.seen == false)
        // A newer revision is news again.
        await server.operatorChanges("b1") { $0.rule = 4 }
        let later = Self.relaunch(server, defaults)
        await later.becameActive()
        #expect(await later.claimToast()?.rev == 2)
        // Signed out: nothing kept.
        later.reset()
        #expect(defaults.array(forKey: NoticesCenter.drawnUnseenKey) == nil)
    }

    /// Sent offline, the field shows the line and keeps the words; once a read answers, the arrow
    /// is back without an edit (review 127-3).
    @Test func aFieldThatFailedOfflineSendsAgainOnceOnline() async throws {
        let online = Flag(false)
        let server = NoticesFixtureServer(now: { Self.now })
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { Self.now }), isOnline: { online.value }, now: { Self.now })
        await server.add(Self.removed(), seen: true)
        await center.becameActive()
        center.startAppeal("r1")
        center.drafts["r1"] = "It was my own shop, not spam."
        await center.sendAppeal("r1")
        #expect(center.appeals["r1"] == .failed(.offline))
        #expect(!center.canSend("r1"))
        online.value = true
        await center.refresh(force: true)
        #expect(center.appeals["r1"] == .editing)
        #expect(center.canSend("r1") && center.drafts["r1"] == "It was my own shop, not spam.")
    }

    /// Notices off for a moment: an acknowledgment asked then answers 404 after a newer read found
    /// them on. The older word changes nothing: the list stays (review 126-2).
    @Test func anOlderNotFoundForNoticesNeverClearsANewerList() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let entry = try #require(center.notice("r1"))
        await server.holdSeen(true)
        let ack = Task { await center.acknowledge([entry], stillShown: { _ in true }) }
        do {
            #expect(try await Self.held(server, 1), "the acknowledgment went")
            await center.refresh(force: true)
            await server.setRoutesOff(true)
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        #expect(await ack.value == false)
        #expect(center.availability == .available, "the newer read's word stands")
        #expect(center.notice("r1") != nil)
        // A 404 newer than every answer still turns Notices off.
        await center.refresh(force: true)
        #expect(center.availability == .unavailable)
    }

    /// The other order: the older request's 404 arrives first, while a newer read is still on its
    /// way. Nothing is cleared until a read asked after it says; the newer read's 200 stands
    /// (review 128-1).
    @Test func anOlderNotFoundArrivingFirstWaitsForTheNewerRead() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let entry = try #require(center.notice("r1"))
        await server.holdSeen(true)
        let ack = Task { await center.acknowledge([entry], stillShown: { _ in true }) }
        let read: Task<Void, Never>
        do {
            #expect(try await Self.held(server, 1), "the acknowledgment went")
            await server.hold("list", at: [.answered])
            read = Task { await center.refresh(force: true) }
            #expect(try await Self.held(server, 2), "the newer read was answered, held")
            // Notices off for a moment: the older request's 404 arrives first.
            await server.setRoutesOff(true)
            let held = await server.heldRequests
            let seen = try #require(held.first { $0.route == "seen" })
            await server.release(seen.id)
            #expect(await ack.value == false)
            #expect(center.availability == .available, "nothing cleared while a newer read is on its way")
            await server.setRoutesOff(false)
        } catch {
            await server.holdSeen(false)
            await server.hold("list", at: [])
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.hold("list", at: [])
        await server.releaseSeen()
        await read.value
        #expect(center.availability == .available)
        #expect(center.notice("r1") != nil)
    }

    /// An older revision's acknowledgment that fails after the newer one's failed never puts the
    /// older revision back as the one owed: the newer ban keeps its appeal (review 124-1).
    @Test func anOlderBanAcknowledgmentFailingLastLeavesTheNewerOwed() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        await server.holdSeen(true)
        let first = Task { await center.acknowledgeBan(stillShown: { _ in true }) }
        do {
            #expect(try await Self.held(server, 1), "revision 1's acknowledgment went")
            await server.operatorChanges("b1") { $0.rule = 4 }
            await center.refresh(force: true)
            #expect(center.standingBan?.rev == 2)
            await server.fail("seen", with: .offline)
            await server.fail("seen", with: .offline)
            let second = Task { await center.acknowledgeBan(stillShown: { _ in true }) }
            #expect(try await Self.held(server, 2), "revision 2's acknowledgment went")
            // Revision 2's fails first, then revision 1's.
            let held = await server.heldRequests.map(\.id)
            await server.release(held[1])
            #expect(await second.value == false)
            #expect(center.owedBan?.rev == 2)
            await server.release(held[0])
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        #expect(await first.value == false)
        #expect(center.owedBan?.rev == 2, "the newer ban stays owed")
        #expect(center.banShown?.notice.rev == 2, "and shows with its appeal")
    }

    /// An owed ban stays owed when its section leaves view or the window backgrounds: nothing is
    /// sent while `stillShown` is false, so the banned Passport's display stays put (review 130-1).
    @Test func anOwedBanStaysOwedWhenItsSectionIsOutOfView() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await center.acknowledgeBan(stillShown: { _ in true }) == false)
        #expect(center.owedBan?.rev == 1)
        let seenCalls = await server.calls.filter { $0 == "seen" }.count
        #expect(seenCalls == 1)
        _ = await center.acknowledgeBan(stillShown: { _ in false })
        #expect(center.owedBan?.rev == 1)
        #expect(center.banShown?.notice.id == "b1")
        #expect(await server.calls.filter { $0 == "seen" }.count == seenCalls, "no second seen request")
    }

    /// Ask for a Review on a ban whose acknowledgment is owed opens the field at once, and the
    /// acknowledgment is tried again then.
    @Test func askForAReviewOnAnOwedBanOpensAndAcknowledges() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await center.acknowledgeBan(stillShown: { _ in true }) == false)
        center.rowAppeared("b1")
        center.startAppeal("b1")
        #expect(center.appeals["b1"] == .editing, "the field opens at once")
        #expect(await Self.until { center.owedBan == nil }, "the acknowledgment went with the tap")
        #expect(center.ban?.canAppeal == true)
    }

    /// Still offline: Ask for a Review opens the field (never a dead tap), the send tries the
    /// acknowledgment first and keeps the words when it fails; the next send acknowledges the
    /// ban and the appeal goes (lead, 2026-12-11).
    @Test func askForAReviewWhileTheAcknowledgmentStillFailsOpensTheField() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await center.acknowledgeBan(stillShown: { _ in true }) == false)
        // The tap's own try and the send's both fail.
        await server.fail("seen", with: .offline)
        await server.fail("seen", with: .offline)
        center.rowAppeared("b1")
        center.startAppeal("b1")
        #expect(center.appeals["b1"] == .editing, "the field opens while the acknowledgment fails")
        center.drafts["b1"] = "I never sent those messages."
        #expect(center.canSend("b1"))
        await center.sendAppeal("b1")
        #expect(center.appeals["b1"] == .failed(.couldNotSend) && center.drafts["b1"] == "I never sent those messages.")
        #expect(await server.entry("b1")?.appeal == nil)
        var turns = 0
        while await server.failuresLeft("seen") > 0, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await server.failuresLeft("seen") == 0)
        #expect(await Self.until { center.appeals["b1"] != .sending })
        // Back online: the send acknowledges the ban, then the appeal goes.
        await center.sendAppeal("b1")
        #expect(await server.entry("b1")?.seen == true)
        #expect(await server.entry("b1")?.appeal?.state == .waiting)
        #expect(center.ban?.appeal?.state == .waiting && center.owedBan == nil)
    }

    // MARK: Review round 4

    /// A toast the server agreed to that could not show then (a sheet came up meanwhile) shows at
    /// the next open, with no second claim; Notices showing the entry first drops it.
    @Test func aClaimedToastThatCouldNotShowWaitsForTheNextOpen() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.hold(toast)
        let calls = await server.acknowledged.count
        await center.becameActive()
        let again = try #require(await center.claimToast())
        #expect(again.id == toast.id && again.rev == toast.rev)
        #expect(await server.acknowledged.count == calls, "no second claim")
        center.hold(again)
        center.told([.init(id: "r1", rev: 1)])
        await center.becameActive()
        #expect(await center.claimToast() == nil, "Notices told it: never twice")
    }

    /// A blocked offer owes a retry once the page is free; an unblocked claim clears it regardless
    /// of whether a toast is claimed (decision 127-2).
    @Test func aBlockedOfferOwesARetry() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        #expect(!center.retryOwed)
        #expect(await center.claimToast(eligible: { false }) == nil)
        #expect(await server.calls.filter { $0 == "seen" }.isEmpty, "no seen request sent")
        #expect(center.retryOwed)
        let toast = try #require(await center.claimToast(eligible: { true }))
        #expect(toast.id == "r1")
        #expect(!center.retryOwed)

        // An unblocked claim with nothing to toast still clears `retryOwed`.
        let (emptyServer, emptyCenter) = Self.make()
        await emptyServer.add(Self.removed(), toast: false)
        await emptyCenter.becameActive()
        #expect(await emptyCenter.claimToast(eligible: { false }) == nil)
        #expect(emptyCenter.retryOwed)
        #expect(await emptyCenter.claimToast(eligible: { true }) == nil)
        #expect(!emptyCenter.retryOwed)
    }

    /// Once the shell shows a toast (`didShow`), no second toast can be claimed in the same open
    /// even with another unseen toastable entry; a new open (`beginOpen`) allows one again.
    @Test func aShownToastEndsTheOpen() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "r1"), toast: true)
        await server.add(ModerationNotice(
            id: "r2", rev: 1, kind: .comment, phase: .removed, rule: 6,
            at: Self.now.addingTimeInterval(-60), host: "example.org", text: "Buy now"
        ), toast: true)
        await center.becameActive()
        let first = try #require(await center.claimToast())
        #expect(first.id == "r1")
        center.didShow(first)
        #expect(!center.retryOwed)
        #expect(await center.claimToast() == nil, "at most one toast per open")
        center.beginOpen()
        let second = try #require(await center.claimToast())
        #expect(second.id == "r2")
    }

    /// A claimed toast the shell could not show is held and owes a retry; after a fresh refresh
    /// in the same open, claiming again returns the same entry, and `didShow` ends the open
    /// (decision 127-2).
    @Test func aHeldToastIsClaimedAgainInTheSameOpen() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let first = try #require(await center.claimToast())
        center.hold(first)
        #expect(center.retryOwed)
        let seenCalls = await server.acknowledged.count
        await center.refresh(force: true)
        let again = try #require(await center.claimToast())
        #expect(again.id == first.id && again.rev == first.rev)
        #expect(!center.retryOwed)
        #expect(await server.acknowledged.count == seenCalls, "no second claim")
        center.didShow(again)
        #expect(await center.claimToast() == nil)
    }

    /// Tapping the account push clears any owed retry and bars the rest of this open from
    /// claiming a toast (decision 127-2).
    @Test func aPushTapStopsTheRetry() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        #expect(await center.claimToast(eligible: { false }) == nil)
        #expect(center.retryOwed)
        center.notificationTapped(active: true)
        #expect(!center.retryOwed)
        #expect(await center.claimToast() == nil)
    }

    /// The retry uses the same fresh read + claim path as activation: a held removal reversed on
    /// the server meanwhile (with `toast: false`) is not shown, and the reversal is not toasted.
    @Test func aRetryReadsAgainBeforeItShows() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.hold(toast)
        #expect(center.retryOwed)
        await server.operatorChanges("r1", toast: false) { $0.state = .reversed; $0.restored = true }
        await center.refresh(force: true)
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast == nil && !center.retryOwed)
        #expect(await server.entry("r1")?.seen == false, "the reversal with toast == false was not toasted")
    }

    /// A graver unseen entry (a ban) outranks a held toast (a removal) and wins this open while
    /// the removal stays kept for a later open (review 133-5).
    @Test func aGraverNewEntryWinsOverAHeldToast() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let removal = try #require(await center.claimToast())
        center.hold(removal)
        await server.add(ModerationNotice(id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now), toast: true)
        await center.refresh(force: true)
        let shown = try #require(await center.claimToast())
        #expect(shown.id == "b1" && shown.kind == .closed)
        center.didShow(shown)
        #expect(center.heldToast?.id == "r1", "the held removal stays kept for a later open")
        await center.becameActive()
        let next = try #require(await center.claimToast())
        #expect(next.id == "r1" && next.kind == .removed)
    }

    /// Fifty quiet unseen entries fill the first page: the removal behind them still gets its toast.
    @Test func aRemovalBehindAPageOfQuietEntriesStillToasts() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i)), text: "x"))
        }
        await center.becameActive()
        #expect(center.notice("r1") == nil, "the first page is the holds")
        let toast = try #require(await center.claimToast())
        #expect(toast.id == "r1" && toast.kind == .removed)
    }

    /// Fifty newer reversals, each worth a toast, fill the first page: the removal past them is
    /// graver, and it is the one told.
    @Test func aRemovalPastAPageOfReversalsIsTheToast() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            var reversal = ModerationNotice(id: "v\(i)", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(Double(i)), host: "example.com", text: "x")
            reversal.state = .reversed
            reversal.restored = true
            await server.add(reversal, toast: true)
        }
        await center.becameActive()
        #expect(center.notice("r1") == nil, "the first page is the reversals")
        let toast = try #require(await center.claimToast())
        #expect(toast.id == "r1" && toast.kind == .removed)
    }

    /// A page that failed while the toast was chosen: the next read's first page clears it, so
    /// Notices pages on by itself and shows no Try Again for the old failure.
    @Test func aFirstPageClearsAnEarlierPagesFailure() async throws {
        let (server, center) = Self.make()
        for i in 0..<51 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i)), text: "x"))
        }
        await center.becameActive()
        await server.fail("list", with: .server)
        await center.loadMore()
        #expect(center.pageFailed)
        await center.refresh(force: true)
        #expect(!center.pageFailed)
    }

    /// Notices turned off while an appeal is written: the send's 404 keeps the words, and they
    /// are there when Notices come back.
    @Test func notFoundFromRoutesOffKeepsTheDraft() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.setRoutesOff(true)
        await center.sendAppeal("r1")
        #expect(center.availability == .unavailable)
        #expect(center.drafts["r1"] == "It was my own shop, not spam.")
        await server.setRoutesOff(false)
        await center.refresh(force: true)
        #expect(center.notice("r1") != nil && center.drafts["r1"] == "It was my own shop, not spam.")
    }

    /// A 404 for an entry that really went (routes on) drops it and its words.
    @Test func notFoundForAnEntryThatWentDropsIt() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.retract("r1")
        await center.sendAppeal("r1")
        #expect(center.notice("r1") == nil && center.drafts["r1"] == nil && center.availability == .available)
    }

    /// The model test's seed 22: an appeal's 404 is the entry's own word that it went, so the
    /// list stops showing it at once. Only the words wait while the server is asked whether
    /// Notices are on; the field stays sending meanwhile, so nothing else is sent.
    @Test func anAppealsNotFoundTakesTheEntryOffTheListWhileTheServerIsAsked() async throws {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.retract("r1")
        await server.hold("list", at: [.arrived])
        let send = Task { await center.sendAppeal("r1") }
        do {
            #expect(try await Self.held(server, 1), "the read after the 404 went")
            #expect(center.notice("r1") == nil, "shown after the server's word that it is gone")
            #expect(center.appeals["r1"] == .sending && !center.canSend("r1"))
            #expect(center.drafts["r1"] == "It was my own shop, not spam.", "the words wait for the server's answer")
        } catch {
            await server.hold("list", at: [])
            await server.releaseSeen()
            throw error
        }
        await server.hold("list", at: [])
        await server.releaseSeen()
        await send.value
        #expect(center.notice("r1") == nil && center.drafts["r1"] == nil && center.appeals["r1"] == nil)
    }

    // MARK: Review round 6

    /// A held toast found on a later page outlives the next open's read of the first page alone.
    @Test func aHeldToastFromALaterPageShowsAfterTheListIsReadAgain() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i)), text: "x"))
        }
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.hold(toast)
        await center.becameActive()
        #expect(center.notice("r1") == nil, "the list read again: the first page only")
        let again = try #require(await center.claimToast())
        #expect(again.id == "r1")
    }

    /// A held removal past the first page, reversed meanwhile: the server's word on the entry
    /// keeps the old toast from showing. (The holds are newer than the reversal, so it stays on
    /// the second page.)
    @Test func aHeldToastForADecisionReversedMeanwhileNeverShows() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.hold(toast)
        await server.operatorChanges("r1", toast: false) { $0.state = .reversed; $0.restored = true }
        await center.becameActive()
        #expect(center.notice("r1") == nil)
        #expect(await center.claimToast()?.kind != .removed)
    }

    /// A send started while the read asks for an open field's entry alone, its own probe finding
    /// the entry still there: the read's older 404 (Notices off a moment) never closes the field
    /// the send left open to try again.
    @Test func anOlderNotFoundNeverClosesAFieldASendLeftOpen() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server) { url in
            guard box.armed, !box.hooked, !url.path.hasSuffix("/notices"), !url.path.hasSuffix("/appeal"),
                  let center = box.center, let far = box.log.first else { return }
            box.hooked = true
            await server.fail("appeal", with: .notFound)
            await center.sendAppeal(far)
            box.log.append("sent")
            await server.fail("one", with: .notFound)
        }
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        await center.loadMore()
        let far = center.notices[55].id
        box.log = [far]
        center.rowAppeared(far) // the person sees the row they appeal from
        center.startAppeal(far)
        center.drafts[far] = "It was my own shop, not spam."
        box.armed = true
        await center.refresh(force: true)
        #expect(box.log.last == "sent")
        #expect(center.notice(far) != nil)
        #expect(center.appeals[far] == .failed(.couldNotSend))
        #expect(center.drafts[far] == "It was my own shop, not spam.")
    }

    /// A read again while an appeal past the first page is on its way: the row stays under the
    /// first page with its field, so a send that fails leaves the words and Try Again in place;
    /// the row is not trusted for a toast until the server's word on it.
    @Test func aReadAgainWhileAnAppealIsSentKeepsItsRow() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server) { url in
            guard box.armed, !box.hooked, url.path.hasSuffix("/appeal"), let center = box.center else { return }
            box.hooked = true
            await center.refresh(force: true)
            box.log.append("read")
            await server.fail("appeal", with: .server)
        }
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        await center.loadMore()
        let far = center.notices[55].id
        center.rowAppeared(far) // the person sees the row they appeal from
        center.startAppeal(far)
        center.drafts[far] = "It was my own shop, not spam."
        box.armed = true
        await center.sendAppeal(far)
        #expect(box.log == ["read"])
        #expect(center.notice(far) != nil)
        #expect(center.appeals[far] == .failed(.couldNotSend))
        #expect(center.drafts[far] == "It was my own shop, not spam.")
        // Its page later puts it back in its place.
        await center.loadMore()
        #expect(center.notices.firstIndex { $0.id == far } == 55)
    }

    /// An appeal past the first page that succeeds while the list is read again (the server has
    /// answered the read, the answer has not arrived): its entry, newer than that page, stays (its
    /// field closed, the appeal in).
    @Test func anAppealAnsweredDuringAReadKeepsItsEntry() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server, after: { url in
            guard box.armed, !box.hooked, url.path.hasSuffix("/notices"), url.query?.contains("before") != true,
                  let center = box.center, let far = box.log.first else { return }
            box.hooked = true
            await center.sendAppeal(far)
            box.log.append("sent")
        })
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        await center.loadMore()
        let far = center.notices[55].id
        box.log = [far]
        center.rowAppeared(far) // the person sees the row they appeal from
        center.startAppeal(far)
        center.drafts[far] = "It was my own shop, not spam."
        box.armed = true
        await center.refresh(force: true)
        #expect(box.log.last == "sent")
        // The page was taken before the appeal: it does not hold the entry.
        #expect(!center.notices.prefix(50).contains { $0.id == far })
        #expect(center.notice(far)?.appeal?.state == .waiting)
        #expect(center.appeals[far] == nil)
        #expect(center.notices.filter { $0.id == far }.count == 1)
    }

    /// The keyboard comes back to a field whose row turned into a placeholder only on the same
    /// screen: a placeholder scrolled away before it was shown, or the screen closing, ends it;
    /// another screen's placeholder or closing does not.
    @Test func theKeyboardReturnsOnlyToTheRowItLeft() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await center.becameActive()
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        let mine = UUID(), other = UUID()
        let typing = NoticesCenter.TypingIn(screen: mine, id: "h1")
        center.typingIn = typing
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6 }
        await center.refresh(force: true)
        // Another screen's placeholder scrolled away, and the banned Passport's (no screen): kept.
        center.entryDisappeared("h1", on: other)
        center.entryDisappeared("h1")
        #expect(center.typingIn == typing)
        // Its own, still a placeholder: ended.
        center.entryDisappeared("h1", on: mine)
        #expect(center.typingIn == nil)
        // Shown, then its placeholder goes as the row replaces it: kept for the row.
        center.typingIn = typing
        await center.acknowledge([try #require(center.notice("h1"))], stillShown: { _ in true })
        center.entryDisappeared("h1", on: mine)
        #expect(center.typingIn == typing)
        // Another screen closing keeps it; its own closing ends it.
        center.screenClosed(other)
        #expect(center.typingIn == typing)
        center.screenClosed(mine)
        #expect(center.typingIn == nil)
    }

    /// A sign-out while the toast shows takes it down, once; its Show then opens nothing.
    @Test func aSignOutTakesTheShownToastDown() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        var downs = 0
        center.onReset = { downs += 1 }
        #expect(center.isThisSessions(toast))
        center.reset()
        center.reset()
        #expect(downs == 1)
        #expect(!center.isThisSessions(toast))
    }

    /// The account push tapped before Plain became active: that open's activation claims no
    /// toast (Notices are what it shows); the open after it does. Tapped while in front: only
    /// the open under way takes none.
    @Test(arguments: [false, true]) func aTapOnTheAccountPushTakesTheOpensToast(active: Bool) async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        if active { await center.becameActive() }
        center.notificationTapped(active: active)
        if !active { await center.becameActive() }
        #expect(await center.claimToast() == nil, "no toast over Notices")
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1", "the next open shows it")
    }

    /// A page asked of a list a push's read then replaced: its answer is dropped, and the list's
    /// end, asking again while that page is still on its way, gets the new list's page (it waits
    /// for the old one rather than giving up).
    @Test func aPageAskedAgainWhileTheOldOneUnwindsIsLoaded() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server, after: { url in
            guard box.armed, !box.hooked, url.query?.contains("before") == true, let center = box.center else { return }
            box.hooked = true
            // The server answered the page; before it arrives, a push reads the list again and
            // the list's end asks for its page once more.
            await center.refresh(force: true)
            // The waiter runs straight into loadMore's wait (nothing suspends before it): once it
            // has started, it waits on this page.
            box.waiters = [Task { @MainActor in box.started += 1; await center.loadMore() }]
            _ = await Self.until { box.started >= 1 }
        })
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        box.armed = true
        await center.loadMore()
        for waiter in box.waiters { await waiter.value }
        #expect(box.hooked)
        #expect(center.notices.count == 60, "the new list's page arrived")
    }

    /// A page asked again while an old list's page unwinds, and a read that begins meanwhile
    /// and is still on its way when that page ends: no page is asked while that read is on its
    /// way (its cursor would be the old list's); the page waits for the read, then asks, and
    /// the list ends whole, each entry once. The held read is let go either by the page waiting
    /// for it (right) or by a page asked during it (wrong, and recorded), so no timing decides.
    @Test func aPageAskedDuringAReadUsesThatReadsCursor() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let box = CenterBox()
        let ordered = Ordered(server: server, before: { url in
            guard box.armed else { return }
            if url.query?.contains("before") == true {
                guard box.hooked else { return }
                box.log.append(box.release ? "page" : "page during the read")
                box.release = true
            } else if box.started >= 1 {
                // The second read waits at the server until something lets it in.
                box.log.append("gated")
                if await !Self.until({ box.release }) { box.log.append("gate timed out") }
            }
        }, after: { url in
            guard box.armed, !box.hooked, url.query?.contains("before") == true, let center = box.center else { return }
            box.hooked = true
            await center.refresh(force: true)
            box.waiters = [Task { @MainActor in box.started += 1; await center.loadMore() }]
            _ = await Self.until { box.started >= 1 }
            for index in 0..<5 { await server.add(Self.removed(id: "m\(index)"), seen: true) }
            box.waiters.append(Task { @MainActor in await center.refresh(force: true) })
            _ = await Self.until { box.log.contains("gated") }
        })
        let center = NoticesCenter(client: NoticesClient(transport: ordered, now: { Self.now }), now: { Self.now })
        box.center = center
        // The page about to wait for the held read lets it go.
        center.waitsForRead = { if box.log.contains("gated") { box.release = true } }
        await center.refresh(force: true)
        box.armed = true
        await center.loadMore()
        for waiter in box.waiters { await waiter.value }
        #expect(box.hooked && box.log.contains("gated") && !box.log.contains("gate timed out"), "\(box.log)")
        #expect(!box.log.contains("page during the read"), "\(box.log)")
        #expect(center.notices.count == 65 && Set(center.notices.map(\.id)).count == 65, "the list whole, each entry once")
    }

    /// A page that also holds an entry already shown, at a newer revision (an answered appeal
    /// moved it down the order): the newer word replaces the shown one in its place.
    @Test func aPageTakesTheNewerWordOfAnEntryAlreadyShown() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<59 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        // Added last, so once answered it sorts last (page two); waiting, it leads page one.
        var waiting = Self.removed(id: "a")
        waiting.appeal = .init(state: .waiting, at: Self.now)
        await server.add(waiting, seen: true)
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        #expect(center.notices.first?.id == "a")
        await server.operatorChanges("a") { $0.appeal?.state = .upheld; $0.appeal?.answeredAt = Self.now; $0.appeal?.answer = .kept }
        // Seen (here, on another phone): it sorts with the rest, last, on page two.
        await server.seenOnAnotherPhone("a")
        await center.loadMore()
        #expect(await Self.pageTwoHolds("a", server))
        #expect(center.notice("a")?.appeal?.state == .upheld, "the answer, not Appeal sent")
        // The fixture pages by offset: with "a" gone from page one, n49 moves up onto page one,
        // which was already read, so page two brings n50 to n58 and "a" again (n49 is missed).
        #expect(center.notices.count == 59 && Set(center.notices.map(\.id)).count == 59)
        #expect(center.notice("a")?.rev == 2)
    }

    /// Whether the fixture's second page holds `id`.
    private static func pageTwoHolds(_ id: String, _ server: NoticesFixtureServer) async -> Bool {
        let client = NoticesClient(transport: server, now: { now })
        guard let page = try? await client.list(before: "50") else { return false }
        return page.notices.contains { $0.id == id }
    }

    /// A page with no new row whose cursor points back where it began: Try Again, not a loop.
    /// One whose cursor moved asks on.
    @Test func aPageThatGoesNowhereOffersTryAgain() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let stuck = Stuck(server: server)
        let center = NoticesCenter(client: NoticesClient(transport: stuck, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        let cursor = try #require(center.next)
        await stuck.answer(next: cursor)
        await center.loadMore()
        #expect(center.pageFailed && center.next == cursor && center.notices.count == 50)
        await stuck.answer(next: "55")
        await center.loadMore()
        #expect(!center.pageFailed && center.next == "55", "a page that moves the cursor is no failure")
        await stuck.answer(next: nil)
        await center.loadMore()
        // The server's page after "55": the last five.
        #expect(center.notices.count == 55 && center.next == nil && !center.pageFailed)
    }

    /// A row on screen the list no longer places, behind pages that bring nothing new under a new
    /// cursor each time (a broken server): it is looked for `noticesPlacePages` pages deep, then
    /// read on its own, and stays (review 113-1).
    @Test func aRowTheListLostIsLookedForAFewPagesDeepThenReadAlone() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "x"), seen: true)
        let endless = Endless(server: server)
        let center = NoticesCenter(client: NoticesClient(transport: endless, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        center.rowAppeared("x")
        await endless.start()
        await center.refresh(force: true)
        var read = false
        for _ in 0..<1_000 {
            read = await server.calls.contains("one")
            if read { break }
            await Task.yield()
        }
        #expect(read, "the row is read on its own")
        #expect(await endless.pages == FixedChoices.noticesPlacePages)
        #expect(center.notices.map(\.id) == ["x"])
    }

    /// Pages that place nothing under a fresh cursor each time (a broken server): the list's end
    /// stops at Try Again after `noticesBarrenPages` in a row, and each Try Again asks one page
    /// (review 117-1).
    @Test func emptyPagesUnderFreshCursorsStopAtTryAgain() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "a"), seen: true)
        let endless = Endless(server: server)
        let center = NoticesCenter(client: NoticesClient(transport: endless, now: { Self.now }), now: { Self.now })
        await endless.start()
        await center.refresh(force: true)
        for _ in 0..<FixedChoices.noticesBarrenPages {
            #expect(!center.pageFailed)
            await center.loadMore()
        }
        #expect(center.pageFailed && center.next != nil, "Try Again, not another page")
        #expect(await endless.pages == FixedChoices.noticesBarrenPages)
        await center.loadMore()
        #expect(center.pageFailed)
        #expect(await endless.pages == FixedChoices.noticesBarrenPages + 1, "one page a Try Again")
    }

    /// Pages that point at each other (A to B to A) with nothing new: Try Again, not a loop.
    @Test func pagesThatPointAtEachOtherOfferTryAgain() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        for index in 0..<60 { await server.add(Self.removed(id: "n\(index)"), seen: true) }
        let stuck = Stuck(server: server)
        let center = NoticesCenter(client: NoticesClient(transport: stuck, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        let first = try #require(center.next)
        await stuck.answer(next: "elsewhere")
        await center.loadMore()
        #expect(!center.pageFailed && center.next == "elsewhere")
        await stuck.answer(next: first)
        await center.loadMore()
        #expect(center.pageFailed, "back to a page already asked, with nothing new")
    }

    /// Yields until `condition` holds, at most `limit` times (a broken handshake fails the test
    /// rather than hanging it).
    @MainActor private static func until(limit: Int = 10_000, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<limit {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    /// The account push tapped while Plain was not in front, its open never coming (a sign-out
    /// meanwhile): the next open's toast is not taken.
    @Test func anAbandonedTapLeavesTheNextOpensToast() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        center.notificationTapped(active: false)
        center.reset()
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
    }

    /// An acknowledgment answered with an older revision than it asked: the entry is asked again,
    /// never left a placeholder with no Try Again.
    @Test func anOlderAcknowledgmentIsAskedAgain() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let box = CenterBox()
        let stale = Data(#"{"notices":[{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false}]}"#.utf8)
        let transport = Stale(server: server, seen: stale, box: box)
        let center = NoticesCenter(client: NoticesClient(transport: transport, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        await center.refresh(force: true)
        let reversal = try #require(center.notice("r1"))
        #expect(reversal.rev == 2 && !center.isDrawable(reversal))
        box.armed = true
        #expect(await center.acknowledge([reversal], stillShown: { _ in true }))
        #expect(box.hooked, "the older answer came first")
        let now = try #require(center.notice("r1"))
        #expect(now.rev == 2 && center.isDrawable(now) && center.line == nil)
    }

    /// Two answers about one revision in either order: a window the server closed on a seen entry
    /// never opens again.
    @Test func aClosedWindowStaysClosedWhateverOrderTheAnswersCome() {
        var closed = Self.removed()
        closed.seen = true
        closed.canAppeal = false
        var open = Self.removed()
        open.seen = true
        open.canAppeal = true
        #expect(!NoticesCenter.reconciled(closed, open).canAppeal)
        #expect(!NoticesCenter.reconciled(open, closed).canAppeal)
        // Unseen first, then the acknowledgment that opens it: open.
        var unseen = Self.removed()
        unseen.seen = false
        unseen.canAppeal = false
        #expect(NoticesCenter.reconciled(unseen, open).canAppeal)
        #expect(NoticesCenter.reconciled(open, unseen).canAppeal)
    }

    /// The same, with the entry's appeal field open past the first page and the server failing
    /// to answer for it alone: the row stays, but what it says is not trusted for the toast.
    @Test func aHeldToastForAnOpenFieldsEntryTheServerCouldNotConfirmNeverShows() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.hold(toast)
        await center.loadMore()
        center.rowAppeared("r1") // the person sees the row they appeal from
        center.startAppeal("r1")
        #expect(center.appeals["r1"] != nil)
        await server.operatorChanges("r1", toast: false) { $0.state = .reversed; $0.restored = true }
        await server.fail("one", with: .server)
        await center.becameActive()
        #expect(center.notice("r1") != nil, "kept under its open field")
        #expect(await center.claimToast()?.kind != .removed)
    }

    /// Notices opened while the server was still answering the claim: the toast is not held for
    /// a later open.
    @Test func aClaimToldWhileUnderWayIsNotHeld() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.told([.init(id: "r1", rev: 1)])
        center.hold(toast)
        await center.becameActive()
        #expect(await center.claimToast() == nil)
    }

    /// The ban notice tells the ban only: a held toast for a removal still shows.
    @Test func theBanNoticeKeepsAnotherEntrysHeldToast() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        center.hold(toast)
        center.told([.init(id: "b1", rev: 1)])
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
        center.hold(toast)
        center.told([.init(id: "r1", rev: 1)])
        await center.becameActive()
        #expect(await center.claimToast() == nil)
    }

    /// An appeal's 404 while the list still has the entry (Notices off, then on again): the entry
    /// and its words stay, and the arrow tries again.
    @Test func notFoundWhileTheListStillHasTheEntryKeepsTheWords() async {
        let (server, center) = Self.make()
        await Self.ready(server, center)
        await server.fail("appeal", with: .notFound)
        await center.sendAppeal("r1")
        #expect(center.notice("r1") != nil && center.drafts["r1"] == "It was my own shop, not spam.")
        #expect(center.availability == .available && center.canSend("r1"))
    }

    // MARK: Review round 11 (Neon)

    /// A process that starts after a quit, on the same server and the same saved defaults.
    private static func relaunch(_ server: NoticesFixtureServer, _ defaults: UserDefaults) -> NoticesCenter {
        NoticesCenter(client: NoticesClient(transport: server, now: { now }), now: { now }, defaults: defaults)
    }

    private static func scratchDefaults() -> (UserDefaults, String) {
        let name = "plain.tests.notices.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    /// The first toast kept across a quit, as saved (nil: none).
    private static func kept(_ defaults: UserDefaults?) -> [String: Any]? {
        (defaults?.array(forKey: NoticesCenter.pendingKey) as? [[String: Any]])?.first
    }

    /// A read moved an entry on while its placeholder was asking: the placeholder asks for the
    /// revision held now and is drawn, never left up.
    @Test func aPlaceholderWhoseEntryMovedOnIsAcknowledgedAtItsNewRevision() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed())
        await center.becameActive()
        // The read lands while the placeholder's rows gather: the gathering waits for the test,
        // not 50 ms (a loaded Mac took longer than that to read, and the placeholder asked for
        // revision 1 first: FLAKY in the merge gate of 2026-12-15).
        let gathering = GatherGate()
        center.askGatherForTests = { await gathering.wait() }
        center.entryAppeared(try #require(center.notice("r1")))
        await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        await center.refresh(force: true)
        #expect(center.notice("r1")?.rev == 2)
        gathering.open()
        await center.settled()
        #expect(await server.acknowledged == [.init(id: "r1", rev: 2)])
        #expect(center.shown.map(\.id) == ["r1"])
    }

    /// The words of an appeal outlive a kill, with the decision they were written against: the
    /// next launch has them in the field, and sends them against that decision. Sent, emptied or
    /// signed out, nothing is kept (review 105-1).
    @Test func anAppealDraftOutlivesAKill() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let before = Self.relaunch(server, defaults)
        await before.becameActive()
        before.startAppeal("r1")
        before.drafts["r1"] = "It was my own shop, not spam."
        before.flushDrafts()
        // Killed here: the decision moves on before the next launch.
        await server.operatorChanges("r1") { $0.rule = 3 }
        let after = Self.relaunch(server, defaults)
        #expect(after.drafts["r1"] == "It was my own shop, not spam.")
        await after.becameActive()
        await after.acknowledgeAll()
        after.startAppeal("r1")
        await after.sendAppeal("r1")
        // Written against revision 1: the server says the decision changed, nothing is spent,
        // and the words stay in the field, now against the new decision.
        #expect(after.notice("r1")?.appeal == nil)
        #expect(after.appeals["r1"] == .editing)
        #expect(after.drafts["r1"] == "It was my own shop, not spam.")
        #expect(Self.relaunch(server, defaults).drafts["r1"] == "It was my own shop, not spam.")
        // Emptied: nothing kept.
        after.drafts["r1"] = ""
        after.flushDrafts()
        #expect(Self.relaunch(server, defaults).drafts.isEmpty)
        // Signed out: nothing kept.
        after.drafts["r1"] = "Again."
        after.reset()
        #expect(Self.relaunch(server, defaults).drafts.isEmpty)
        #expect(defaults.array(forKey: NoticesCenter.draftsKey) == nil)
    }

    /// Clear History and Data takes the unsent words, here and as kept.
    /// A huge paste is kept across a kill only up to its bound, so no keystroke saves it whole;
    /// the field still holds all of it (review 125-3).
    @Test func aHugeDraftIsKeptOnlyToItsBound() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        center.startAppeal("r1")
        let paste = String(repeating: "a", count: FixedChoices.noticesDraftKeptCharacters * 2)
        center.drafts["r1"] = paste
        center.flushDrafts()
        #expect(center.drafts["r1"]?.count == paste.count)
        #expect(Self.relaunch(server, defaults).drafts["r1"]?.count == FixedChoices.noticesDraftKeptCharacters)
    }

    /// Rapid keystrokes coalesce into one write after the pause delay; backgrounding flushes at
    /// once without waiting for the delay (review 133-7).
    @Test func draftsAreSavedOncePerPause() async throws {
        let name = "plain.tests.notices.\(UUID().uuidString)"
        let defaults = CountingDefaults(suiteName: name, watching: NoticesCenter.draftsKey)!
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let center = Self.relaunch(server, defaults)
        center.draftSaveDelay = .milliseconds(50)
        let notifications = NotificationCenter()
        let background = Notification.Name("plain.tests.notices.background")
        center.flushDrafts(on: [background], in: notifications)
        await center.becameActive()
        center.startAppeal("r1")
        center.drafts["r1"] = "first"
        center.drafts["r1"] = "first second"
        center.drafts["r1"] = "first second third"
        #expect(defaults.draftWrites == 0, "keystrokes do not write synchronously")
        await center.draftsSaved()
        #expect(defaults.draftWrites == 1, "coalesced into one write after the pause")
        #expect(Self.relaunch(server, defaults).drafts["r1"] == "first second third")

        // Backgrounding flushes pending edits immediately without waiting for the pause delay.
        center.draftSaveDelay = .seconds(60)
        center.drafts["r1"] = "fourth edit before background"
        #expect(defaults.draftWrites == 1)
        notifications.post(name: background, object: nil)
        #expect(await Self.until { defaults.draftWrites == 2 }, "background notification flushes at once")
        #expect(Self.relaunch(server, defaults).drafts["r1"] == "fourth edit before background")
    }

    @Test func clearingTakesTheDrafts() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        center.startAppeal("r1")
        center.drafts["r1"] = "It was my own shop, not spam."
        center.flushDrafts()
        center.clearDrafts()
        #expect(center.drafts.isEmpty && center.appeals["r1"] == .editing)
        #expect(Self.relaunch(server, defaults).drafts.isEmpty)
    }

    /// The window closed while the appeal was sent: the words stay, still naming the decision
    /// they were written for. The comment is then removed (a new decision): the field opens with
    /// those words, and the send is told the decision changed, never spent on the removal
    /// (review 111-1).
    @Test func wordsLeftByAClosedWindowAreNeverSpentOnTheNextDecision() async throws {
        let clock = MovingClock(Self.now)
        let server = NoticesFixtureServer(now: { clock.now })
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, at: Self.now,
                                          host: "example.com", text: "Buy now"), seen: true)
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { clock.now }), now: { clock.now })
        await center.becameActive()
        center.startAppeal("h1")
        center.drafts["h1"] = "It was my own shop, not spam."
        clock.advance(by: 91 * 86_400)
        await center.sendAppeal("h1")
        #expect(center.appeals["h1"] == nil && center.drafts["h1"] == "It was my own shop, not spam.")
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6; $0.auto = false }
        await center.refresh(force: true)
        await center.acknowledgeAll()
        #expect(center.notice("h1")?.canAppeal == true)
        center.startAppeal("h1")
        await center.sendAppeal("h1")
        #expect(await server.entry("h1")?.appeal == nil, "the old words were spent on the removal")
        #expect(center.drafts["h1"] == "It was my own shop, not spam.")
    }

    /// A broken server answers a removal's appeal with the earlier hold's entry and its appeal,
    /// as a success or as `appeal_exists`: the words were not taken for this decision, so they
    /// stay and the arrow tries again (review 115-2).
    @Test(arguments: [200, 409])
    func anAppealAnswerAboutAnotherDecisionKeepsTheWords(status: Int) async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, at: Self.now,
                                          host: "example.com", text: "Buy now"), seen: true)
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6; $0.auto = false }
        let old = #"{"id":"h1","rev":1,"kind":"comment","phase":"hidden","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":{"state":"waiting","at":0,"answered_at":null,"answer":null,"note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}"#
        let body = status == 200 ? #"{"notice":"# + old + "}" : #"{"error":"appeal_exists","message":"x","notice":"# + old + "}"
        let center = NoticesCenter(client: NoticesClient(transport: OtherAppeal(server: server, status: status, body: body), now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        await center.acknowledgeAll()
        #expect(center.notice("h1")?.canAppeal == true)
        center.startAppeal("h1")
        center.drafts["h1"] = "It was my own shop, not spam."
        await center.sendAppeal("h1")
        #expect(center.drafts["h1"] == "It was my own shop, not spam.", "the words went with no appeal of this decision")
        #expect(center.appeals["h1"] == .failed(.couldNotSend))
        #expect(center.canSend("h1"), "the arrow tries again")
    }

    /// A broken server returns a matching id, phase and revision whose appeal state is impossible
    /// for the decision's state (withdrawn on an active removal on 200, or reversed on an active
    /// decision on 409 `appeal_exists`): the words stay and the arrow tries again (review 133-3).
    @Test func anImpossibleAppealAnswerKeepsTheWords() async throws {
        let cases: [(status: Int, body: String)] = [
            (
                200,
                #"{"notice":{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":true,"outcome":null,"appeal":{"state":"withdrawn","at":0,"answered_at":null,"answer":null,"note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#
            ),
            (
                409,
                #"{"error":"appeal_exists","message":"x","notice":{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":true,"outcome":null,"appeal":{"state":"reversed","at":0,"answered_at":0,"answer":null,"note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#
            ),
        ]
        for item in cases {
            let server = NoticesFixtureServer(now: { Self.now })
            await server.add(Self.removed(), seen: true)
            let center = NoticesCenter(
                client: NoticesClient(transport: OtherAppeal(server: server, status: item.status, body: item.body), now: { Self.now }),
                now: { Self.now }
            )
            await center.refresh(force: true)
            center.rowAppeared("r1")
            center.startAppeal("r1")
            center.drafts["r1"] = "It was my own shop, not spam."
            await center.sendAppeal("r1")
            #expect(center.drafts["r1"] == "It was my own shop, not spam.", "status \(item.status): words kept")
            #expect(center.appeals["r1"] == .failed(.couldNotSend), "status \(item.status): field failed")
            #expect(center.canSend("r1"), "status \(item.status): the arrow tries again")
        }
    }

    /// The appeal was already in (another phone's): the words are spent with the decision they
    /// named, before the acknowledgment waits, so a kill then keeps no words without their
    /// decision (review 120-1).
    @Test func anAppealAlreadyInDropsTheWordsBeforeItsAcknowledgmentWaits() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let other = NoticesCenter(client: NoticesClient(transport: server, now: { Self.now }), now: { Self.now })
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        await other.becameActive()
        other.startAppeal("r1")
        other.drafts["r1"] = "Sent from the other phone."
        await other.sendAppeal("r1")
        #expect(await server.entry("r1")?.appeal != nil)
        center.rowAppeared("r1")
        center.startAppeal("r1")
        center.drafts["r1"] = "It was my own shop, not spam."
        center.flushDrafts()
        await server.holdSeen(true)
        let send = Task { await center.sendAppeal("r1") }
        do {
            #expect(try await Self.held(server, 1), "the acknowledgment waits")
            #expect(center.drafts["r1"] == nil)
            #expect(defaults.array(forKey: NoticesCenter.draftsKey) == nil, "nothing saved without its decision")
        } catch {
            await server.holdSeen(false)
            await server.releaseSeen()
            throw error
        }
        await server.holdSeen(false)
        await server.releaseSeen()
        await send.value
        #expect(center.appeals["r1"] == nil && center.drafts["r1"] == nil)
    }

    /// Sent, the words are not kept.
    @Test func aSentAppealKeepsNoDraft() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        center.startAppeal("r1")
        center.drafts["r1"] = "It was my own shop, not spam."
        center.flushDrafts()
        await center.sendAppeal("r1")
        #expect(center.appeals["r1"] == nil && center.drafts["r1"] == nil)
        #expect(defaults.array(forKey: NoticesCenter.draftsKey) == nil)
    }

    /// The toast the server agreed to, held because Plain left the front, outlives a quit: the
    /// next launch shows it, with no second claim, and only once.
    @Test func aHeldToastShowsAfterAQuit() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let before = Self.relaunch(server, defaults)
        await before.becameActive()
        before.hold(try #require(await before.claimToast()))
        let calls = await server.acknowledged.count
        let after = Self.relaunch(server, defaults)
        await after.becameActive()
        #expect(await after.claimToast()?.id == "r1")
        #expect(await server.acknowledged.count == calls, "no second claim")
        let third = Self.relaunch(server, defaults)
        await third.becameActive()
        #expect(await third.claimToast() == nil, "shown: never again")
    }

    /// A claim whose answer was lost to a quit: the next launch shows the toast once the server
    /// says it counted the entry seen, and claims it as any unseen entry when it did not.
    @Test func aClaimLostToAQuitToastsOnceEitherWay() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let saved = NoticesCenter.Toast(id: "r1", kind: .removed, host: "example.com", rev: 1).saved
        // The server got the claim.
        let counted = NoticesFixtureServer(now: { Self.now })
        await counted.add(Self.removed(), seen: true)
        defaults.set([saved], forKey: NoticesCenter.pendingKey)
        let one = Self.relaunch(counted, defaults)
        await one.becameActive()
        #expect(await one.claimToast()?.id == "r1")
        #expect(await counted.acknowledged.isEmpty)
        // The server never got it: claimed again, one toast.
        let lost = NoticesFixtureServer(now: { Self.now })
        await lost.add(Self.removed(), toast: true)
        defaults.set([saved], forKey: NoticesCenter.pendingKey)
        let two = Self.relaunch(lost, defaults)
        await two.becameActive()
        #expect(await two.claimToast()?.id == "r1")
        #expect(await lost.acknowledged == [.init(id: "r1", rev: 1)])
        // The decision moved on meanwhile: no toast for the old one.
        let moved = NoticesFixtureServer(now: { Self.now })
        await moved.add(Self.removed(), seen: true)
        await moved.operatorChanges("r1", toast: false) { $0.state = .reversed; $0.restored = true }
        defaults.set([saved], forKey: NoticesCenter.pendingKey)
        let three = Self.relaunch(moved, defaults)
        await three.becameActive()
        #expect(await three.claimToast() == nil)
        #expect(Self.kept(defaults) == nil)
    }

    /// Two phones of one account claim the same toast at once: the one whose acknowledgment the
    /// server counted shows it; this one, second, shows nothing, now or at a later open.
    @Test func anotherPhoneThatCountedItFirstTakesTheToast() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen") else { return }
            await server.seenOnAnotherPhone("r1")
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now }, defaults: defaults)
        await center.becameActive()
        #expect(await center.claimToast() == nil)
        #expect(center.notice("r1")?.seen == true && center.notice("r1")?.claimed == false)
        #expect(Self.kept(defaults) == nil)
        // A toast kept from a claim whose answer was lost, that the other phone counted: never shown.
        let saved = NoticesCenter.Toast(id: "r1", kind: .removed, host: "example.com", rev: 1).saved
        let other = NoticesFixtureServer(now: { Self.now })
        await other.add(Self.removed())
        await other.seenOnAnotherPhone("r1")
        defaults.set([saved], forKey: NoticesCenter.pendingKey)
        let later = Self.relaunch(other, defaults)
        await later.becameActive()
        #expect(await later.claimToast() == nil)
        #expect(Self.kept(defaults) == nil)
    }

    /// A claim the server could not answer is kept for the next open, and a sign-out forgets it.
    @Test func aClaimWithNoAnswerIsKeptAndASignOutForgetsIt() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        await server.fail("seen", with: .offline)
        #expect(await center.claimToast() == nil)
        #expect(Self.kept(defaults) != nil)
        center.reset()
        #expect(Self.kept(defaults) == nil)
    }

    /// An appeal sent, then a new decision on the same entry: its field starts empty, not with
    /// the words already sent.
    @Test func aNewAppealOnTheSameEntryStartsFromItsOwnDraft() async {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await center.becameActive()
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        center.drafts["h1"] = "This was a fair point."
        await center.sendAppeal("h1")
        #expect(center.notice("h1")?.appeal?.state == .waiting && center.sentWords["h1"] != nil)
        await server.operatorChanges("h1") { $0.phase = .removed; $0.rule = 6 }
        _ = try? await NoticesClient(transport: server, now: { Self.now }).seen([.init(id: "h1", rev: 2)])
        await center.refresh(force: true)
        #expect(center.notice("h1")?.canAppeal == true)
        center.rowAppeared("h1") // the person sees the row they appeal from
        center.startAppeal("h1")
        #expect(center.sentWords["h1"] == nil && (center.drafts["h1"] ?? "").isEmpty)
    }

    /// Notices turned off while a later page loads, then back on: the page loads, no spinner
    /// stuck from the 404.
    @Test func aPageThatMetNoticesOffLoadsOnceTheyAreBack() async {
        let (server, center) = Self.make()
        for i in 0..<60 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i)), text: "x"), seen: true)
        }
        await center.becameActive()
        #expect(center.next != nil)
        await server.setRoutesOff(true)
        await center.loadMore()
        #expect(center.availability == .unavailable && !center.isLoadingMore && !center.isWorking)
        await server.setRoutesOff(false)
        await center.becameActive()
        await center.loadMore()
        #expect(center.notices.count == 60)
    }

    /// An appeal's 404: the field stays sending while the server is asked what happened, so no
    /// second send goes and no failure shows for a moment.
    @Test func anAppealsNotFoundStaysSendingWhileTheServerIsAsked() async {
        let server = NoticesFixtureServer(now: { Self.now })
        let box = CenterBox()
        let watch = ListWatch(server: server) { box.center.map { ($0.appeals["r1"], $0.canSend("r1")) } }
        let center = NoticesCenter(client: NoticesClient(transport: watch, now: { Self.now }), now: { Self.now })
        box.center = center
        await Self.ready(server, center)
        await server.fail("appeal", with: .notFound)
        await center.sendAppeal("r1")
        let during = await watch.states.last
        #expect(during?.0 == .sending && during?.1 == false)
        #expect(center.appeals["r1"] == .failed(.couldNotSend) && center.canSend("r1"))
    }

    // MARK: Review round 11 (Codex)

    /// The claim's first round finds the entry moved on; the round for the newer revision is
    /// counted by the server, and its answer lost. What is kept is the revision that round spent,
    /// so the next launch shows it, with no third claim.
    @Test func aClaimLostAfterTheEntryMovedOnKeepsTheRevisionItSpent() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        await server.fail("seen", with: .pass)
        await server.fail("seen", with: .lost)
        #expect(await center.claimToast() == nil)
        #expect(Self.kept(defaults)?["rev"] as? Int == 2)
        let next = Self.relaunch(server, defaults)
        await next.becameActive()
        let toast = try #require(await next.claimToast())
        #expect(toast.rev == 2 && toast.kind == .restored)
        #expect(await server.acknowledged.map(\.rev) == [1, 2], "no third claim")
    }

    /// Notices showed the entry while its claim was with the server: nothing is kept for a later
    /// launch, even if the claim's answer is lost.
    @Test func aClaimToldWhileUnderWayIsNotKeptAcrossAQuit() async {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let box = CenterBox()
        box.defaults = defaults
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen"), let center = box.center else { return }
            center.told([.init(id: "r1", rev: 1)])
            box.keptAfterTold = Self.kept(box.defaults) != nil
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now }, defaults: defaults)
        box.center = center
        await center.becameActive()
        await server.fail("seen", with: .lost)
        #expect(await center.claimToast() == nil)
        #expect(box.keptAfterTold == false)
        #expect(Self.kept(defaults) == nil)
    }

    // MARK: Review round 12 (Codex)

    /// An account's claim still with the server when the account changes: the next account's
    /// kept toast is its own, and the old claim's answer never ends it.
    @Test func aClaimFromAnAccountThatLeftNeverEndsTheNextOnesToast() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen"), !box.hooked, let center = box.center else { return }
            box.hooked = true
            // The account changes while the first claim waits for its answer.
            center.reset()
            await center.becameActive()
            if let toast = await center.claimToast() {
                center.hold(toast)
                box.later = toast
            }
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now }, defaults: defaults)
        box.center = center
        await center.becameActive()
        #expect(await center.claimToast() == nil)
        let later = try #require(box.later)
        #expect(center.heldToast == later)
        #expect(Self.kept(defaults) != nil)
        center.told([.init(id: "r1", rev: 1)])
        #expect(center.heldToast == nil && Self.kept(defaults) == nil)
    }

    /// Notices showed a kept toast's entry while the server was asked whether it still stands:
    /// nothing shows, and nothing is kept for a later launch.
    @Test func aKeptToastToldWhileItIsCheckedIsDropped() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            // The page read that checks the kept toast.
            guard box.hooked, path.hasSuffix("/notices"), let center = box.center else { return }
            center.told([.init(id: "r1", rev: 1)])
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now }, defaults: defaults)
        box.center = center
        await center.becameActive()
        center.hold(try #require(await center.claimToast()))
        await center.becameActive()
        #expect(center.notice("r1") == nil, "past the first page: read on to")
        box.hooked = true
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast == nil && Self.kept(defaults) == nil)
    }

    // MARK: Review round 13 (Codex)

    /// The open's read takes the claimed entry off the pages held while the claim is with the
    /// server, and the claim's answer is lost: the toast is still kept, and the next launch
    /// shows it.
    @Test func aLostClaimForAnEntryPastThePagesReadIsStillKept() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen"), !box.hooked, let center = box.center else { return }
            box.hooked = true
            await center.becameActive()
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now }, defaults: defaults)
        box.center = center
        await center.becameActive()
        await server.fail("seen", with: .lost)
        #expect(await center.claimToast() == nil)
        #expect(center.notice("r1") == nil && center.heldToast?.id == "r1")
        let next = Self.relaunch(server, defaults)
        await next.becameActive()
        #expect(await next.claimToast()?.id == "r1")
    }

    /// Notices off and on again on the same account: the toast it owes still shows.
    @Test func aKeptToastOutlivesNoticesGoingOffAndOn() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        center.hold(try #require(await center.claimToast()))
        await server.setRoutesOff(true)
        await center.becameActive()
        #expect(center.availability == .unavailable)
        await server.setRoutesOff(false)
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
    }

    // MARK: Review round 14 (Codex)

    /// A kept toast for an entry past the first page, then Notices off while it is checked: the
    /// 404 is not taken for the entry gone, and the toast shows once Notices are back.
    @Test func aKeptToastCheckedWhileNoticesAreOffStaysKept() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { Self.now }), now: { Self.now })
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        await center.becameActive()
        center.hold(try #require(await center.claimToast()))
        await center.becameActive()
        #expect(center.notice("r1") == nil)
        await server.setRoutesOff(true)
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast?.id == "r1" && center.availability == .unavailable)
        await server.setRoutesOff(false)
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
    }

    /// Notices opened and closed without drawing the kept toast's entry (past the first page):
    /// only the rows drawn are told, and the toast still shows.
    @Test func aKeptToastForAnEntryNeverDrawnStillShows() async throws {
        let (server, center) = Self.make()
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        await center.becameActive()
        center.hold(try #require(await center.claimToast()))
        await center.becameActive()
        center.told(Set(center.notices.map(\.key)))
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
    }

    // MARK: Review round 15 (Codex)

    /// The account push opened Notices while the claim was with the server: the toast is owed to
    /// a later open, not dropped.
    @Test func aClaimThatThisOpenCanNoLongerShowIsKeptForTheNext() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen"), let center = box.center else { return }
            center.noToastThisOpen()
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.becameActive()
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast?.id == "r1")
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
    }

    /// A kept toast past the first page is read on to (no one-entry check), and Notices going
    /// off during that read keeps it (review round 16: a 404 alone can't tell off from gone).
    @Test func aKeptToastPastTheFirstPageIsReadOnToAndSurvivesNoticesOff() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(ModerationNotice(id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "x"), toast: true)
        for i in 0..<50 {
            await server.add(ModerationNotice(id: "h\(i)", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now.addingTimeInterval(Double(i + 1)), text: "x"))
        }
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard box.hooked, path.hasSuffix("/notices") else { return }
            box.ones += 1
            // Off for the first page read of the check only.
            await server.setRoutesOff(box.ones == 1)
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        await center.becameActive()
        center.hold(try #require(await center.claimToast()))
        await center.becameActive()
        #expect(center.notice("r1") == nil)
        box.hooked = true
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast?.id == "r1" && center.availability == .unavailable)
        await center.becameActive()
        #expect(await center.claimToast()?.id == "r1")
        #expect(await !server.calls.contains("one"), "found by reading on")
    }

    // MARK: Review round 17 (Codex)

    /// Notices drew the entry while its claim was with the server, and the decision moved on
    /// meanwhile: the newer revision the claim then acknowledged still gets its toast.
    @Test func anOlderRevisionDrawnNeverStandsForANewerOne() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen"), !box.hooked, let center = box.center else { return }
            box.hooked = true
            center.told([.init(id: "r1", rev: 1)])
            await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        #expect(toast.rev == 2 && toast.kind == .restored)
    }

    // MARK: Review round 18 (Codex)

    /// A kept toast, and the decision reversed while Plain was away: an open whose read fails
    /// never shows it from the older list. It waits, and the next read ends it for the newer one.
    @Test func aKeptToastIsNeverShownFromAListThatFailedToRead() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        center.hold(try #require(await center.claimToast()))
        await server.operatorChanges("r1") { $0.state = .reversed; $0.restored = true }
        await server.fail("list", with: .offline)
        await center.becameActive()
        #expect(center.notice("r1")?.rev == 1, "the older list")
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast?.id == "r1", "kept until the server can say")
        await center.becameActive()
        let toast = try #require(await center.claimToast())
        #expect(toast.rev == 2 && toast.kind == .restored)
        #expect(center.heldToast == nil)
    }

    /// Notices opened from the account's push, a placeholder's acknowledgment counted by the
    /// server, and its answer lost as the screen closes: the entry was never drawn, so the next
    /// launch still shows its toast, with no second claim.
    @Test func aRowsAcknowledgmentLostAsTheScreenClosesStillOwesItsToast() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        center.noToastThisOpen()
        await server.fail("seen", with: .lost)
        center.entryAppeared(try #require(center.notice("r1")))
        await center.settled()
        center.screenClosed()
        #expect(center.shown.isEmpty && center.heldToast?.id == "r1")
        let next = Self.relaunch(server, defaults)
        await next.becameActive()
        #expect(await next.claimToast()?.id == "r1")
        #expect(await server.acknowledged == [.init(id: "r1", rev: 1)], "no second claim")
    }

    /// A row acknowledged and drawn: told there, so nothing is owed to a later open.
    @Test func aRowDrawnAfterItsAcknowledgmentOwesNothing() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        center.noToastThisOpen()
        center.entryAppeared(try #require(center.notice("r1")))
        await center.settled()
        #expect(center.shown.map(\.id) == ["r1"] && center.heldToast?.id == "r1", "owed until drawn")
        center.told([.init(id: "r1", rev: 1)])
        #expect(center.heldToast == nil && Self.kept(defaults) == nil)
        let next = Self.relaunch(server, defaults)
        await next.becameActive()
        #expect(await next.claimToast() == nil)
    }

    /// Two rows' acknowledgments lost as the screen closes: each owes its toast, one per open.
    @Test func twoRowsLostAsTheScreenClosesEachGetTheirToastInTurn() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "r1"), toast: true)
        await server.add(Self.removed(id: "r2"), toast: true)
        let center = Self.relaunch(server, defaults)
        await center.becameActive()
        center.noToastThisOpen()
        await server.fail("seen", with: .lost)
        for id in ["r1", "r2"] { center.entryAppeared(try #require(center.notice(id))) }
        await center.settled()
        center.screenClosed()
        var told: Set<String> = []
        for _ in 0..<2 {
            let next = Self.relaunch(server, defaults)
            await next.becameActive()
            told.insert(try #require(await next.claimToast()).id)
        }
        #expect(told == ["r1", "r2"])
        let last = Self.relaunch(server, defaults)
        await last.becameActive()
        #expect(await last.claimToast() == nil)
    }

    // MARK: Review round 19 (Codex)

    /// Two rows' acknowledgment still on its way when Plain opens again: the open's read finds
    /// both unseen and claims one. The first call then counts both seen, and its answer is lost.
    /// The other's toast was never ended by "unseen", so a later launch still shows it.
    @Test func anUnseenVerdictNeverEndsAToastWhoseCallIsStillOnItsWay() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(id: "r1"), toast: true)
        await server.add(Self.removed(id: "r2"), toast: true)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices/seen"), !box.hooked, let center = box.center else { return }
            box.hooked = true
            // The rows' call has left; the screen closes and Plain opens again before it lands.
            // The open runs in a task of its own, as the shell's does: this hook runs inside the
            // rows' call, which the closing screen cancels, and a claim made in it would see that
            // cancellation and claim nothing (the cause of this test's earlier flaky nil).
            center.screenClosed()
            box.later = await Task { @MainActor in
                await center.becameActive()
                return await center.claimToast()
            }.value
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now }, defaults: defaults)
        box.center = center
        await center.becameActive()
        center.noToastThisOpen()
        // The open's claim reaches the server first and is answered; the rows' call lands after
        // it, counting both, and its answer is lost.
        await server.fail("seen", with: .pass)
        await server.fail("seen", with: .lost)
        for id in ["r1", "r2"] { center.entryAppeared(try #require(center.notice(id))) }
        await center.settled()
        let first = try #require(box.later)
        let next = Self.relaunch(server, defaults)
        await next.becameActive()
        let second = try #require(await next.claimToast())
        #expect(Set([first.id, second.id]) == ["r1", "r2"])
        let last = Self.relaunch(server, defaults)
        await last.becameActive()
        #expect(await last.claimToast() == nil)
    }

    // MARK: Review round 21 (Codex)

    /// The account update's tap opens Notices at once, before the list is read again; the read
    /// runs behind it and its entries arrive into the screen (review 105-2). A server known to
    /// have no Notices opens the Passport alone.
    @Test func aNotificationTapOpensNoticesBeforeTheReadAnswers() async {
        let (server, center) = Self.make()
        await server.add(Self.removed(), seen: true)
        #expect(center.openFromNotification() == .notices)
        #expect(center.notices.isEmpty, "the tap waited for the read")
        await center.tapRead?.value
        #expect(center.notice("r1") != nil, "the entry arrived into the screen")
        #expect(await center.claimToast() == nil, "a toast over Notices")
        await server.setRoutesOff(true)
        await center.refresh(force: true)
        #expect(center.openFromNotification() == .passport)
    }

    /// A sign-out while the tapped account's list is read: that account's entries never arrive.
    @Test func aNotificationTapShowsNothingAfterASignOut() async {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices"), box.hooked, let center = box.center else { return }
            box.hooked = false
            center.reset()
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        box.center = center
        box.hooked = true
        #expect(center.openFromNotification() == .notices)
        await center.tapRead?.value
        #expect(!box.hooked, "the tap's read never reached the server")
        #expect(center.notices.isEmpty, "the signed-out account's entry arrived")
    }

    // MARK: Review round 44 (Codex, adversarial)

    /// Forced reads (a push, a ban) that come while another read runs read again once that one
    /// ends, all of them sharing one follow-up: the read under way was asked before the change
    /// they know of. A read that is not forced takes the answer under way.
    ///
    /// Each waiter marks itself started, then calls `refresh`, which runs on the main actor up to
    /// its wait on the read under way; the first read's answer is held until every waiter has
    /// marked itself, so each is known to be waiting on it.
    @Test func forcedRefreshesDuringAReadShareOneMoreRead() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: false)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices") else { return }
            box.ones += 1
            guard box.ones == 1, let center = box.center else { return }
            box.waiters = (0..<3).map { index in
                Task { @MainActor in
                    box.started += 1
                    // Two forced (a push, a ban), one not (a return to Plain).
                    await center.refresh(force: index < 2)
                }
            }
            while box.started < 3 { await Task.yield() }
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        for waiter in box.waiters { await waiter.value }
        #expect(box.started == 3)
        #expect(box.ones == 2, "one more read, shared by both forced waiters")
    }

    /// The account changes while a forced read waits on one under way: it reads nothing more,
    /// so nothing of the old account's moment reaches the next.
    @Test func aForcedRefreshWaitingAcrossAResetReadsNothingMore() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: false)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            guard path.hasSuffix("/notices") else { return }
            box.ones += 1
            guard box.ones == 1, let center = box.center else { return }
            box.waiters = [Task { @MainActor in
                box.started += 1
                await center.refresh(force: true)
            }]
            while box.started < 1 { await Task.yield() }
            center.reset()
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        box.center = center
        await center.refresh(force: true)
        for waiter in box.waiters { await waiter.value }
        #expect(box.ones == 1)
        #expect(center.notices.isEmpty)
    }

    /// A screen that went away acknowledges nothing: its task is cancelled before the batch
    /// goes, and no seen request leaves.
    @Test func aCancelledAcknowledgmentSendsNothing() async throws {
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: false)
        let box = CenterBox()
        let hooked = Hooked(server: server) { path in
            if path.hasSuffix("/notices/seen") { box.ones += 1 }
        }
        let center = NoticesCenter(client: NoticesClient(transport: hooked, now: { Self.now }), now: { Self.now })
        await center.refresh(force: true)
        let entry = try #require(center.notice("r1"))
        let task = Task { await center.acknowledge([entry], stillShown: { _ in true }) }
        task.cancel()
        #expect(await task.value == false)
        #expect(box.ones == 0)
    }

    // MARK: Wording

    /// A release build's entries point at production's support page, never dev's.
    @Test func theSupportLineNamesThisBuildsOwnPage() {
        #expect(NoticeWording.support(PassportEnvironment.prod.supportURL) == "Questions: plainbrowser.com/support")
        #expect(NoticeWording.support(PassportEnvironment.dev.supportURL) == "Questions: dev.plainbrowser.com/support")
    }

    /// The host is the build's configuration, never written into the line: the TestFlight app
    /// (the production bundle, a Release build) resolves to production's server and so to
    /// production's support page; Plain Dev and every Debug build to dev's. The rows take it from
    /// `PassportEnvironment.current()`, which resolves the same way (`SupportLink(url:
    /// environment.supportURL)`).
    @Test func aProductionBuildsSupportLineNamesProduction() {
        func line(_ bundleID: String, debug: Bool) -> String {
            let server = FixedChoices.MessagesServer.resolve(bundleID: bundleID, isDebugBuild: debug)
            return NoticeWording.support(PassportEnvironment(webHost: server.webHost, scheme: "plainbrowser").supportURL)
        }
        #expect(line("dev.abrahamgonzalez.plainbrowser", debug: false) == "Questions: plainbrowser.com/support")
        #expect(line("dev.abrahamgonzalez.plainbrowser.notifications", debug: false) == "Questions: plainbrowser.com/support")
        #expect(line("dev.abrahamgonzalez.plainbrowser.dev", debug: false) == "Questions: dev.plainbrowser.com/support")
        #expect(line("dev.abrahamgonzalez.plainbrowser", debug: true) == "Questions: dev.plainbrowser.com/support")
    }

    /// The banned Passport's reason and the list's rule line say where the rule was broken.
    @Test func theBanReasonSaysWhatWasActedOn() {
        #expect(NoticeWording.banReason(rule: "Harassment", basis: .messages) == "Reason: Harassment in messages you sent.")
        #expect(NoticeWording.banReason(rule: "Harassment", basis: .comments) == "Reason: Harassment in comments you posted.")
        #expect(NoticeWording.banReason(rule: "Harassment", basis: nil) == "Reason: Harassment.")
        #expect(NoticeWording.banReason(rule: nil, basis: .account) == "Reason: breaking Plain's rules on this account.")
        #expect(NoticeWording.banRule("Spam and scams", basis: .account) == "Spam and scams on this account")
        #expect(NoticeWording.banReason(rule: "Harassment", basis: .unknown("x")) == "Reason: Harassment.")
    }

    /// A superseded active entry (`current == false`) says nothing about who decided or will decide
    /// (no "A person will decide." on a superseded hold; review 142-3).
    @Test func aSupersededHoldSaysNoOneWillDecide() {
        let autoHold = ModerationNotice(
            id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, state: .active, current: true
        )
        let manualHold = ModerationNotice(
            id: "h2", rev: 1, kind: .comment, phase: .hidden, auto: false, at: Self.now, state: .active, current: true
        )
        let removal = ModerationNotice(
            id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.now, state: .active, current: true
        )
        let ban = ModerationNotice(
            id: "b1", rev: 1, kind: .ban, rule: 3, basis: .account, at: Self.now, state: .active, current: true
        )
        #expect(NoticeWording.decided(autoHold) == "Hidden after reports. A person will decide.")
        #expect(NoticeWording.decided(manualHold) == "A person at Plain will decide.")
        #expect(NoticeWording.decided(removal) == "A person at Plain decided this.")
        #expect(NoticeWording.decided(ban) == "A person at Plain decided this.")

        for active in [autoHold, manualHold, removal, ban] {
            var superseded = active
            superseded.current = false
            #expect(NoticeWording.decided(superseded) == nil)
        }
    }

    // MARK: Reviews 134 and 135 (Codex)

    /// Signing out or switching accounts inside an open never grants a second toast: only
    /// `beginOpen()` renews the open's allowance (reviews 134-3, 135-1).
    @Test func aSignOutInsideAnOpenGivesNoSecondToast() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(id: "r1"), toast: true)
        await center.becameActive()
        let first = try #require(await center.claimToast())
        #expect(first.id == "r1")
        center.didShow(first)

        // Sign out and sign into another account in the same open (no `beginOpen()`).
        center.reset()
        await server.add(Self.removed(id: "r2"), toast: true)
        await center.refresh(force: true)
        #expect(await center.claimToast() == nil, "reset does not renew the open's toast allowance")
        #expect(await server.entry("r2")?.seen == false, "nothing acknowledged for the new account")

        // The next open renews the allowance and shows the new account's toast.
        center.beginOpen()
        await center.refresh(force: true)
        let second = try #require(await center.claimToast())
        #expect(second.id == "r2")
    }

    /// A scene covered by another Plain window (the private shield or update intro) is not front,
    /// per scene and per cover, and clearing the last cover notifies Observation watchers
    /// (review 134-1).
    @Test func aCoveredSceneIsNotFront() {
        let cover = SceneCover()
        let tokenA = NSObject()
        let tokenB = NSObject()
        let sceneA = ObjectIdentifier(tokenA)
        let sceneB = ObjectIdentifier(tokenB)

        #expect(!cover.isCovered(sceneA))
        #expect(cover.isFront(active: true, scene: sceneA))
        #expect(!cover.isFront(active: false, scene: sceneA))
        #expect(!cover.isFront(active: true, scene: nil))

        cover.set(.privateShield, in: sceneA, covered: true)
        #expect(cover.isCovered(sceneA))
        #expect(!cover.isFront(active: true, scene: sceneA))
        #expect(!cover.isCovered(sceneB), "another scene is unaffected")
        #expect(cover.isFront(active: true, scene: sceneB))

        // Overlapping covers in one scene stay covered until every cover clears.
        cover.set(.updateIntro, in: sceneA, covered: true)
        cover.set(.privateShield, in: sceneA, covered: false)
        #expect(cover.isCovered(sceneA))
        #expect(!cover.isFront(active: true, scene: sceneA))

        let notified = Flag(false)
        withObservationTracking {
            _ = cover.isCovered(sceneA)
        } onChange: {
            MainActor.assumeIsolated { notified.value = true }
        }
        cover.set(.updateIntro, in: sceneA, covered: false)
        #expect(notified.value, "clearing the last cover wakes Observation watchers")
        #expect(!cover.isCovered(sceneA))
        #expect(cover.isFront(active: true, scene: sceneA))

        // Redundant clear does not spuriously fire Observation.
        let spurious = Flag(false)
        withObservationTracking {
            _ = cover.isCovered(sceneA)
        } onChange: {
            MainActor.assumeIsolated { spurious.value = true }
        }
        cover.set(.updateIntro, in: sceneA, covered: false)
        #expect(!spurious.value)
    }

    /// On the page-free retry path, a failed fresh read claims nothing and keeps `retryOwed` set
    /// for a later free moment in this open (review 134-5).
    @Test func aFailedRetryReadClaimsNothingAndStaysOwed() async throws {
        let (server, center) = Self.make()
        await server.add(Self.removed(), toast: true)
        await center.becameActive()
        #expect(await center.claimToast(eligible: { false }) == nil)
        #expect(center.retryOwed)

        // Retry triggers while offline: fresh read fails, nothing is claimed, retry stays owed.
        await server.fail("list", with: .offline)
        await center.refresh(force: true)
        #expect(!center.hasFreshList)
        #expect(await center.claimToast(eligible: { true }, requireFresh: true) == nil)
        #expect(center.retryOwed, "retry stays owed after a failed fresh read")
        #expect(await server.acknowledged.isEmpty, "no seen sent without a fresh read")

        // A later free moment reads fresh and claims the toast.
        await center.refresh(force: true)
        #expect(center.hasFreshList)
        let toast = try #require(await center.claimToast(eligible: { true }, requireFresh: true))
        #expect(toast.id == "r1")
        #expect(!center.retryOwed)
    }

    /// A `409 appeal_exists` naming the same revision is accepted only with a `.waiting` appeal;
    /// any other appeal state at the same revision keeps the words and draft and offers Try Again.
    /// A newer revision follows the existing `changed` handling (review 135-2).
    @Test func aSameRevisionAppealExistsWithoutWaitingKeepsTheWords() async throws {
        let sameRevisionBodies = [
            // Upheld on active decision (consistent state, but answering bumps rev — invalid at rev 1).
            #"{"error":"appeal_exists","message":"x","notice":{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":true,"outcome":null,"appeal":{"state":"upheld","at":0,"answered_at":0,"answer":"kept","note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#,
            // Reversed on reversed decision at the same revision.
            #"{"error":"appeal_exists","message":"x","notice":{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":"example.com","text":"Buy now","state":"reversed","restored":true,"current":true,"outcome":null,"appeal":{"state":"reversed","at":0,"answered_at":0,"answer":null,"note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#,
            // Withdrawn on closed decision at the same revision.
            #"{"error":"appeal_exists","message":"x","notice":{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":"example.com","text":"Buy now","state":"closed","restored":null,"current":true,"outcome":null,"appeal":{"state":"withdrawn","at":0,"answered_at":0,"answer":null,"note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#,
            // No appeal at all at the same revision.
            #"{"error":"appeal_exists","message":"x","notice":{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":true,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#,
        ]
        for body in sameRevisionBodies {
            let (defaults, name) = Self.scratchDefaults()
            defer { defaults.removePersistentDomain(forName: name) }
            let server = NoticesFixtureServer(now: { Self.now })
            await server.add(Self.removed(), seen: true)
            let center = NoticesCenter(
                client: NoticesClient(transport: OtherAppeal(server: server, status: 409, body: body), now: { Self.now }),
                now: { Self.now }, defaults: defaults
            )
            await center.refresh(force: true)
            center.rowAppeared("r1")
            center.startAppeal("r1")
            center.drafts["r1"] = "It was my own shop, not spam."
            center.flushDrafts()
            await center.sendAppeal("r1")
            #expect(center.drafts["r1"] == "It was my own shop, not spam.")
            #expect(Self.relaunch(server, defaults).drafts["r1"] == "It was my own shop, not spam.")
            #expect(center.appeals["r1"] == .failed(.couldNotSend))
            #expect(center.canSend("r1"))
        }

        // A newer revision on `409 appeal_exists` follows `changed` handling: updates the entry
        // while keeping the draft.
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let newer = #"{"error":"appeal_exists","message":"x","notice":{"id":"r1","rev":2,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":60,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":true,"outcome":null,"appeal":{"state":"upheld","at":0,"answered_at":60,"answer":"kept","note":null},"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}}"#
        let center = NoticesCenter(
            client: NoticesClient(transport: OtherAppeal(server: server, status: 409, body: newer), now: { Self.now }),
            now: { Self.now }, defaults: defaults
        )
        await center.refresh(force: true)
        center.rowAppeared("r1")
        center.startAppeal("r1")
        center.drafts["r1"] = "It was my own shop, not spam."
        center.flushDrafts()
        await center.sendAppeal("r1")
        #expect(center.notice("r1")?.rev == 2)
        #expect(center.drafts["r1"] == "It was my own shop, not spam.")
        #expect(center.appeals["r1"] == nil)
    }

    /// When a held toast's standing is `.unknown` because its page failed, keep it in `kept` and
    /// still let an already-known, strictly graver candidate be claimed for this open (review 135-3).
    @Test func anUnknownHeldToastLetsAGraverEntryShow() async throws {
        let (server, center) = Self.make()
        await server.setPageSize(2)
        await server.add(ModerationNotice(
            id: "r1", rev: 1, kind: .comment, phase: .removed, rule: 6,
            at: Self.now.addingTimeInterval(-3600), host: "example.com", text: "Buy now"
        ), toast: true)
        await center.becameActive()
        let removal = try #require(await center.claimToast())
        center.hold(removal)

        // Push `r1` past page 1 while placing an unseen ban `b1` on page 1.
        await server.add(ModerationNotice(
            id: "s1", rev: 1, kind: .comment, phase: .hidden, auto: true,
            at: Self.now.addingTimeInterval(-60), host: "example.com", text: "Old"
        ), seen: true)
        await server.add(ModerationNotice(
            id: "s2", rev: 1, kind: .comment, phase: .hidden, auto: true,
            at: Self.now, host: "example.com", text: "Newer"
        ), seen: true)
        await server.add(ModerationNotice(
            id: "b1", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now
        ), toast: true)

        await center.becameActive()
        #expect(center.notice("b1") != nil && center.notice("r1") == nil)
        // Page 2 fails when checking whether held `r1` still stands -> `.unknown`.
        await server.fail("list", with: .server)
        let shown = try #require(await center.claimToast())
        #expect(shown.id == "b1" && shown.kind == .closed)
        center.didShow(shown)
        #expect(center.heldToast?.id == "r1", "unknown held removal stays kept for a later open")

        // An entry that is NOT strictly graver (another removal, same gravity) does not show
        // while held `r1` is `.unknown`.
        await server.add(ModerationNotice(
            id: "r2", rev: 1, kind: .comment, phase: .removed, rule: 6,
            at: Self.now.addingTimeInterval(60), host: "example.org", text: "Another"
        ), toast: true)
        await center.becameActive()
        #expect(center.notice("r2") != nil && center.notice("r1") == nil)
        await server.fail("list", with: .server)
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast?.id == "r1")
        #expect(await server.entry("r2")?.seen == false)

        // Once page 2 succeeds on the next open, held `r1` is delivered.
        await center.becameActive()
        let next = try #require(await center.claimToast())
        #expect(next.id == "r1" && next.kind == .removed)
    }

    /// Continuous typing that never pauses for the 0.5 s debounce delay is still flushed by the
    /// 2 s ceiling (`FixedChoices.noticesDraftSaveMaxInterval`), and no timer runs when nothing
    /// is dirty (review 135-5).
    @Test func aDraftTypedWithoutPauseIsSavedByTheCeiling() async throws {
        let name = "plain.tests.notices.\(UUID().uuidString)"
        let defaults = CountingDefaults(suiteName: name, watching: NoticesCenter.draftsKey)!
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), seen: true)
        let center = Self.relaunch(server, defaults)
        let clock = VirtualDraftClock()
        center.draftSleep = { [clock] duration in try await clock.pause(for: duration) }

        #expect(center.draftSaveDelay == FixedChoices.noticesDraftSaveDelay)
        #expect(center.draftSaveMaxInterval == FixedChoices.noticesDraftSaveMaxInterval)
        #expect(!center.hasPendingDraftSave && clock.activeWaiters == 0)

        await center.becameActive()
        center.startAppeal("r1")

        // Seven edits spaced 300 ms apart (0.0 s through 1.8 s): every edit resets the 500 ms
        // pause timer before it fires, while the 2 s ceiling keeps counting from the first edit.
        for step in 0..<7 {
            center.drafts["r1"] = "continuous draft step \(step)"
            await clock.settle()
            #expect(defaults.draftWrites == 0, "step \(step): neither pause nor ceiling reached yet")
            #expect(center.hasPendingDraftSave)
            await clock.advance(by: step < 6 ? .milliseconds(300) : .milliseconds(200))
        }

        // At 2.0 s the ceiling flushed once and left no timer running.
        #expect(defaults.draftWrites == 1, "ceiling flushes continuous typing at 2 s")
        #expect(!center.hasPendingDraftSave, "no timer scheduled once clean")
        #expect(clock.activeWaiters == 0, "no live waiter when nothing is dirty")
        #expect(Self.relaunch(server, defaults).drafts["r1"] == "continuous draft step 6")

        // Staying clean schedules nothing and writes nothing more.
        await clock.advance(by: .seconds(5))
        #expect(defaults.draftWrites == 1)

        // A later edit followed by a 0.5 s pause still uses the pause timer and cleans up both.
        center.drafts["r1"] = "after pause edit"
        await clock.settle()
        await clock.advance(by: .milliseconds(500))
        #expect(defaults.draftWrites == 2)
        #expect(!center.hasPendingDraftSave && clock.activeWaiters == 0)
        #expect(Self.relaunch(server, defaults).drafts["r1"] == "after pause edit")
    }

    /// A claim never outlives currency (review 138-1): an earlier-started read answers
    /// `current: false, claimed: false`, and a later-started acknowledgment arrives after it with
    /// `current: true, claimed: true` at the same revision. Reconciling keeps `current == false`,
    /// `claimed == false`, and `toast == false`, and no toast is delivered or held. Non-current
    /// entries are never toast candidates, and a held toast is dropped once its ledger entry reads
    /// `current == false`.
    @Test func aClaimNeverOutlivesCurrency() async throws {
        // Direct reconciliation checks in both start orders.
        var notCurrent = Self.removed()
        notCurrent.current = false
        notCurrent.toast = false
        notCurrent.claimed = false
        var ackClaimed = Self.removed()
        ackClaimed.current = true
        ackClaimed.seen = true
        ackClaimed.toast = false
        ackClaimed.claimed = true
        let mergedAB = NoticesCenter.reconciled(notCurrent, ackClaimed)
        #expect(!mergedAB.current && !mergedAB.claimed && !mergedAB.toast && mergedAB.seen)
        let mergedBA = NoticesCenter.reconciled(ackClaimed, notCurrent)
        #expect(!mergedBA.current && !mergedBA.claimed && !mergedBA.toast && mergedBA.seen)
        var unseenCurrent = Self.removed()
        unseenCurrent.current = true
        unseenCurrent.toast = true
        let mergedUnseen = NoticesCenter.reconciled(notCurrent, unseenCurrent)
        #expect(!mergedUnseen.current && !mergedUnseen.claimed && !mergedUnseen.toast)

        // End-to-end race: earlier-started read answers current: false, claimed: false;
        // later-started acknowledgment arrives after it with current: true, claimed: true
        // at the same revision.
        let server = NoticesFixtureServer(now: { Self.now })
        await server.add(Self.removed(), toast: true)
        let transport = CurrencyRaceTransport(server: server)
        let center = NoticesCenter(client: NoticesClient(transport: transport, now: { Self.now }), now: { Self.now })
        await center.becameActive()
        #expect(center.notice("r1")?.current == true)

        let readNotCurrent = Data(#"{"notices":[{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":false,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":false,"toast":false,"claimed":false}],"unseen":1,"next":null}"#.utf8)
        let seenClaimed = Data(#"{"notices":[{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":true,"appeal_until":1804118400000,"seen":true,"toast":false,"claimed":true}]}"#.utf8)
        await transport.arm(list: readNotCurrent, seen: seenClaimed)

        let readTask = Task { await center.refresh(force: true) }
        await transport.waitForList()

        let claimTask = Task { await center.claimToast() }
        await transport.waitForSeen()

        await transport.releaseList()
        await readTask.value
        #expect(center.notice("r1")?.current == false)
        #expect(center.notice("r1")?.claimed == false)

        await transport.releaseSeen()
        let toast = await claimTask.value
        #expect(toast == nil, "a claim that lost currency delivers no toast")
        #expect(center.heldToast == nil, "dropped, not held")
        #expect(center.notice("r1")?.current == false)
        #expect(center.notice("r1")?.claimed == false)
        #expect(center.notice("r1")?.toast == false)

        // A later open still delivers no toast for the non-current entry.
        center.beginOpen()
        #expect(await center.claimToast() == nil)
        #expect(center.heldToast == nil)

        // A non-current entry is never a toast candidate, even if a server sent toast: true.
        let server2 = NoticesFixtureServer(now: { Self.now })
        let transport2 = CurrencyRaceTransport(server: server2)
        let center2 = NoticesCenter(client: NoticesClient(transport: transport2, now: { Self.now }), now: { Self.now })
        let badNonCurrent = Data(#"{"notices":[{"id":"r2","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":false,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":false,"toast":true,"claimed":false}],"unseen":1,"next":null}"#.utf8)
        await transport2.arm(list: badNonCurrent)
        await transport2.releaseList()
        await center2.becameActive()
        #expect(center2.notice("r2")?.current == false)
        #expect(await center2.claimToast() == nil)
        #expect(await server2.acknowledged.isEmpty)

        // A claimed toast already held is dropped (not delivered, not kept) once its ledger entry
        // reads current == false.
        let server3 = NoticesFixtureServer(now: { Self.now })
        await server3.add(Self.removed(id: "r3"), toast: true)
        let transport3 = CurrencyRaceTransport(server: server3)
        let center3 = NoticesCenter(client: NoticesClient(transport: transport3, now: { Self.now }), now: { Self.now })
        await center3.becameActive()
        let held = try #require(await center3.claimToast())
        center3.hold(held)
        #expect(center3.heldToast?.id == "r3")
        let lostCurrency = Data(#"{"notices":[{"id":"r3","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"active","restored":null,"current":false,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false}],"unseen":0,"next":null}"#.utf8)
        await transport3.arm(list: lostCurrency)
        await transport3.releaseList()
        await center3.becameActive()
        #expect(!center3.stillCurrent(held))
        #expect(await center3.claimToast() == nil)
        #expect(center3.heldToast == nil)
        center3.hold(held)
        #expect(center3.heldToast == nil)
    }

    /// A non-current active ban (a ban lifted and replaced during a deploy overlap before the
    /// backfill makes a new decision) never stands as the standing ban; the banned Passport uses
    /// its no-ban-entry path until a new current ban arrives (review 141-1).
    @Test func aReplacedBanIsNotTheStandingBan() async throws {
        let (server, center) = Self.make()
        let oldBan = ModerationNotice(
            id: "b1", rev: 1, kind: .ban, rule: 2, basis: .account, at: Self.now, current: false
        )
        await server.add(oldBan, seen: true)
        await center.becameActive()

        let replaced = try #require(center.notice("b1"))
        #expect(replaced.state == .active && !replaced.current && replaced.canAppeal)
        #expect(center.standingBan == nil)
        #expect(center.ban == nil)
        #expect(center.banShown == nil)
        #expect(center.others.map(\.id) == ["b1"])
        #expect(NoticeRules.standing(replaced) == .support)
        #expect(!NoticeRules.showsBanStopsLine(replaced))
        #expect(!NoticeRules.showsRuleLine(replaced))
        #expect(await center.acknowledgeBan(stillShown: { _ in true }))
        #expect(center.owedBan == nil)
        center.startAppeal("b1")
        #expect(center.appeals["b1"] == nil)

        // Once the backfill records the replacement ban, that current ban becomes the standing ban
        // even while the old non-current ban stays in the list.
        let replacement = ModerationNotice(
            id: "b2", rev: 1, kind: .ban, rule: 3, basis: .messages, at: Self.now.addingTimeInterval(60), current: true
        )
        await server.add(replacement, toast: true)
        await center.refresh(force: true)

        #expect(center.standingBan?.id == "b2")
        #expect(center.ban == nil, "not drawn until acknowledged")
        #expect(center.others.map(\.id) == ["b1"])
        #expect(await center.acknowledgeBan(stillShown: { _ in true }))
        #expect(center.ban?.id == "b2")
        #expect(center.banShown?.notice.id == "b2")
        if case .canAppeal = center.banShown?.standing {} else {
            Issue.record("expected the new current ban to offer an appeal")
        }
    }

    /// A held toast whose entry stays at the same id and revision, current and claimed by this
    /// session, stands even if its toast kind flips (`.restored` to `.reversed` when a reversed
    /// comment stops being readable, or the reverse) and regenerates its wording from the
    /// reconciled entry before delivery. It still ends if the entry loses its toast kind
    /// (review 140-1).
    @Test func aHeldToastTakesTheEntrysNewWording() async throws {
        // Restored -> reversed at the same revision.
        let server1 = NoticesFixtureServer(now: { Self.now })
        let restored = ModerationNotice(
            id: "r1", rev: 2, kind: .comment, phase: .removed, rule: 6, at: Self.now,
            host: "example.com", text: "Buy now", state: .reversed, restored: true
        )
        await server1.add(restored, toast: true)
        let transport1 = CurrencyRaceTransport(server: server1)
        let center1 = NoticesCenter(client: NoticesClient(transport: transport1, now: { Self.now }), now: { Self.now })
        await center1.becameActive()
        let first1 = try #require(await center1.claimToast())
        #expect(first1.id == "r1" && first1.rev == 2 && first1.kind == .restored && first1.host == "example.com")
        #expect(NoticeWording.toast(first1.kind, host: first1.host) == "Plain restored your comment on example.com")
        center1.hold(first1)
        let acks1 = await server1.acknowledged.count

        let unreadable = Data(#"{"notices":[{"id":"r1","rev":2,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"reversed","restored":false,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}],"unseen":0,"next":null}"#.utf8)
        await transport1.arm(list: unreadable)
        await transport1.releaseList()
        await center1.becameActive()

        let delivered1 = try #require(await center1.claimToast())
        #expect(delivered1.id == "r1" && delivered1.rev == 2 && delivered1.kind == .reversed && delivered1.host == "example.com")
        #expect(NoticeWording.toast(delivered1.kind, host: delivered1.host) == "Plain reversed its decision on your comment")
        #if os(iOS)
        #expect(delivered1.message == "Plain reversed its decision on your comment")
        #endif
        #expect(center1.stillCurrent(delivered1))
        #expect(!center1.stillCurrent(first1), "stale restored wording is not shown")
        #expect(await server1.acknowledged.count == acks1, "no second claim")
        center1.didShow(delivered1)
        #expect(center1.heldToast == nil)

        // Reverse: reversed -> restored at the same revision.
        let server2 = NoticesFixtureServer(now: { Self.now })
        let reversed = ModerationNotice(
            id: "r2", rev: 2, kind: .comment, phase: .removed, rule: 6, at: Self.now,
            host: "example.com", text: "Buy now", state: .reversed, restored: false
        )
        await server2.add(reversed, toast: true)
        let transport2 = CurrencyRaceTransport(server: server2)
        let center2 = NoticesCenter(client: NoticesClient(transport: transport2, now: { Self.now }), now: { Self.now })
        await center2.becameActive()
        let first2 = try #require(await center2.claimToast())
        #expect(first2.id == "r2" && first2.rev == 2 && first2.kind == .reversed)
        #expect(NoticeWording.toast(first2.kind, host: first2.host) == "Plain reversed its decision on your comment")
        center2.hold(first2)
        let acks2 = await server2.acknowledged.count

        let readable = Data(#"{"notices":[{"id":"r2","rev":2,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"reversed","restored":true,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}],"unseen":0,"next":null}"#.utf8)
        await transport2.arm(list: readable)
        await transport2.releaseList()
        await center2.becameActive()

        let delivered2 = try #require(await center2.claimToast())
        #expect(delivered2.id == "r2" && delivered2.rev == 2 && delivered2.kind == .restored && delivered2.host == "example.com")
        #expect(NoticeWording.toast(delivered2.kind, host: delivered2.host) == "Plain restored your comment on example.com")
        #if os(iOS)
        #expect(delivered2.message == "Plain restored your comment on example.com")
        #endif
        #expect(center2.stillCurrent(delivered2))
        #expect(await server2.acknowledged.count == acks2, "no second claim")
        center2.didShow(delivered2)
        #expect(center2.heldToast == nil)

        // Holding a toast after the entry already flipped at the same revision keeps it with the
        // new wording instead of losing it; losing its toast kind altogether still ends it.
        let server3 = NoticesFixtureServer(now: { Self.now })
        await server3.add(restored, toast: true)
        let transport3 = CurrencyRaceTransport(server: server3)
        let center3 = NoticesCenter(client: NoticesClient(transport: transport3, now: { Self.now }), now: { Self.now })
        await center3.becameActive()
        let first3 = try #require(await center3.claimToast())
        await transport3.arm(list: unreadable)
        await transport3.releaseList()
        await center3.refresh(force: true)
        #expect(!center3.stillCurrent(first3))
        center3.hold(first3)
        #expect(center3.heldToast?.kind == .reversed)

        let noToastKind = Data(#"{"notices":[{"id":"r1","rev":2,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":1796342400000,"changed_at":1796342400000,"host":"example.com","text":"Buy now","state":"closed","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":true}],"unseen":0,"next":null}"#.utf8)
        await transport3.arm(list: noToastKind)
        await transport3.releaseList()
        await center3.becameActive()
        #expect(await center3.claimToast() == nil)
        #expect(center3.heldToast == nil)
    }

    /// `409 moved` carries the obsolete ban with `current: false`: applying it through the ledger
    /// drops the standing ban from the banned Passport while keeping the draft and its original
    /// target so a later revision never spends the old words without `409 changed` (review 142-2).
    @Test func aMovedAnswerReplacesTheBanAndKeepsTheWords() async throws {
        let (defaults, name) = Self.scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let server = NoticesFixtureServer(now: { Self.now })
        let ban = ModerationNotice(
            id: "b1", rev: 1, kind: .ban, rule: 2, basis: .account, at: Self.now, current: true
        )
        await server.add(ban, seen: true)
        let movedBody = #"{"error":"moved","message":"moved","notice":{"id":"b1","rev":1,"kind":"ban","phase":null,"rule":2,"auto":false,"basis":"account","at":1796342400000,"changed_at":1796342400000,"host":null,"text":null,"state":"active","restored":null,"current":false,"outcome":null,"appeal":null,"can_appeal":true,"appeal_until":1804118400000,"seen":true,"toast":false,"claimed":false}}"#
        let center = NoticesCenter(
            client: NoticesClient(transport: OtherAppeal(server: server, status: 409, body: movedBody), now: { Self.now }),
            now: { Self.now }, defaults: defaults
        )
        await center.becameActive()
        #expect(center.standingBan?.id == "b1")
        #expect(center.ban?.id == "b1")
        #expect(center.banShown?.notice.id == "b1")

        center.rowAppeared("b1")
        center.startAppeal("b1")
        center.drafts["b1"] = "I never broke this rule."
        await center.sendAppeal("b1")

        let replaced = try #require(center.notice("b1"))
        #expect(!replaced.current)
        #expect(center.standingBan == nil)
        #expect(center.ban == nil)
        #expect(center.banShown == nil)
        #expect(center.others.map(\.id) == ["b1"])
        #expect(NoticeRules.standing(replaced) == .support)
        #expect(center.appeals["b1"] == nil)
        #expect(center.drafts["b1"] == "I never broke this rule.")

        // The saved draft keeps its original target `(ban, 1)`: if the decision later moves to rev 2
        // and becomes current again, sending meets `409 changed` instead of spending the words.
        let saved = try #require(defaults.array(forKey: NoticesCenter.draftsKey) as? [[String: Any]])
        let savedBan = try #require(saved.first { $0["id"] as? String == "b1" })
        #expect(savedBan["text"] as? String == "I never broke this rule.")
        #expect(savedBan["phase"] as? String == "ban")
        #expect(savedBan["rev"] as? Int == 1)

        await server.operatorChanges("b1") { $0.current = true }
        let after = Self.relaunch(server, defaults)
        await after.becameActive()
        await after.acknowledgeAll()
        after.rowAppeared("b1")
        after.startAppeal("b1")
        await after.sendAppeal("b1")
        #expect(after.notice("b1")?.rev == 2 && after.notice("b1")?.appeal == nil)
        #expect(after.drafts["b1"] == "I never broke this rule.")
        #expect(after.appeals["b1"] == .editing)
    }
}

/// A clock a test moves on.
private final class MovingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) { value = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

@MainActor
private final class CenterBox {
    var center: NoticesCenter?
    var release = false
    var defaults: UserDefaults?
    var keptAfterTold: Bool?
    var hooked = false
    var ones = 0
    var later: NoticesCenter.Toast?
    var opening: Task<NoticesCenter.NotificationOpen?, Never>?
    var waiters: [Task<Void, Never>] = []
    var started = 0
    var log: [String] = []
    var armed = false
}

/// The fixture server, with a hook on the main actor before each request (by its whole URL).
private actor Ordered: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private let before: @MainActor @Sendable (URL) async -> Void
    private let after: @MainActor @Sendable (URL) async -> Void

    init(server: NoticesFixtureServer, before: @escaping @MainActor @Sendable (URL) async -> Void = { _ in },
         after: @escaping @MainActor @Sendable (URL) async -> Void = { _ in }) {
        self.server = server
        self.before = before
        self.after = after
    }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let url = request.url { await before(url) }
        let answer = try await server.accountData(for: request)
        // The server has answered; the hook runs before the answer reaches the app.
        if let url = request.url { await after(url) }
        return answer
    }
}

/// The fixture server, whose first acknowledgment once armed answers with a stale body.
private actor Stale: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private let seen: Data
    private let box: CenterBox

    init(server: NoticesFixtureServer, seen: Data, box: CenterBox) {
        self.server = server
        self.seen = seen
        self.box = box
    }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let first = await MainActor.run { () -> Bool in
            guard box.armed, !box.hooked, request.url?.path.hasSuffix("/notices/seen") == true else { return false }
            box.hooked = true
            return true
        }
        if first, let url = request.url {
            return (seen, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        return try await server.accountData(for: request)
    }
}

/// The fixture server, with a hook on the main actor before each request (by path).
/// Answers a page with no rows and the cursor it is told, until told nothing (then the server).
private actor Stuck: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private var next: String??

    init(server: NoticesFixtureServer) { self.server = server }

    func answer(next: String?) { self.next = .some(next) }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.query?.contains("before") == true, case .some(let cursor) = next, let cursor else {
            if request.url?.query?.contains("before") == true { next = nil }
            return try await server.accountData(for: request)
        }
        let body = try JSONSerialization.data(withJSONObject: ["notices": [Any](), "unseen": 0, "next": cursor])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }
}

/// The fixture server until started; then every list page is empty and points at a new page
/// (`again`: always the same one, so the list stops at Try Again).
private actor Endless: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private let again: Bool
    private var on = false
    /// Later pages asked since started.
    private(set) var pages = 0

    init(server: NoticesFixtureServer, again: Bool = false) {
        self.server = server
        self.again = again
    }

    func start() { on = true }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard on, request.url?.path.hasSuffix("/notices") == true else { return try await server.accountData(for: request) }
        if request.url?.query?.contains("before") == true { pages += 1 }
        let body = try JSONSerialization.data(withJSONObject: ["notices": [Any](), "unseen": 0, "next": again ? "p" : "p\(pages)"])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }
}

/// The fixture server, with the appeal answered by a fixed status and body.
private actor OtherAppeal: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private let status: Int
    private let body: String

    init(server: NoticesFixtureServer, status: Int, body: String) {
        self.server = server
        self.status = status
        self.body = body
    }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.path.hasSuffix("/appeal") == true else { return try await server.accountData(for: request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

private actor Hooked: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private let before: @MainActor @Sendable (String) async -> Void

    init(server: NoticesFixtureServer, before: @escaping @MainActor @Sendable (String) async -> Void) {
        self.server = server
        self.before = before
    }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await before(request.url?.path ?? "")
        return try await server.accountData(for: request)
    }
}

/// The fixture server, noting the appeal field's state (and its arrow) as each list read starts.
private actor ListWatch: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }
    private let read: @MainActor @Sendable () -> (NoticesCenter.AppealState?, Bool)?
    private(set) var states: [(NoticesCenter.AppealState?, Bool)] = []

    init(server: NoticesFixtureServer, read: @escaping @MainActor @Sendable () -> (NoticesCenter.AppealState?, Bool)?) {
        self.server = server
        self.read = read
    }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url?.path.hasSuffix("/notices") == true, let state = await read() { states.append(state) }
        return try await server.accountData(for: request)
    }
}

/// Intercepts one list read and optionally one seen request so a test can hold both in flight and
/// release their responses in a chosen order.
private actor CurrencyRaceTransport: NoticesTransport {
    nonisolated let server: NoticesFixtureServer
    nonisolated var apiBaseURL: URL { server.apiBaseURL }
    nonisolated var clientHeader: String { server.clientHeader }

    private var listBody: Data?
    private var seenBody: Data?
    private var listArrived = false
    private var seenArrived = false
    private var listReleased = false
    private var seenReleased = false
    private var listArrivedWaiter: CheckedContinuation<Void, Never>?
    private var seenArrivedWaiter: CheckedContinuation<Void, Never>?
    private var listReleaseWaiter: CheckedContinuation<Void, Never>?
    private var seenReleaseWaiter: CheckedContinuation<Void, Never>?

    init(server: NoticesFixtureServer) { self.server = server }

    func arm(list: Data? = nil, seen: Data? = nil) {
        listBody = list
        seenBody = seen
        listArrived = false
        seenArrived = false
        listReleased = false
        seenReleased = false
    }

    func waitForList() async {
        if listArrived { return }
        await withCheckedContinuation { listArrivedWaiter = $0 }
    }

    func waitForSeen() async {
        if seenArrived { return }
        await withCheckedContinuation { seenArrivedWaiter = $0 }
    }

    func releaseList() {
        listReleased = true
        listReleaseWaiter?.resume()
        listReleaseWaiter = nil
    }

    func releaseSeen() {
        seenReleased = true
        seenReleaseWaiter?.resume()
        seenReleaseWaiter = nil
    }

    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/notices"), let body = listBody {
            listBody = nil
            listArrived = true
            listArrivedWaiter?.resume()
            listArrivedWaiter = nil
            if !listReleased {
                await withCheckedContinuation { listReleaseWaiter = $0 }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (body, response)
        }
        if path.hasSuffix("/notices/seen"), let body = seenBody {
            seenBody = nil
            seenArrived = true
            seenArrivedWaiter?.resume()
            seenArrivedWaiter = nil
            if !seenReleased {
                await withCheckedContinuation { seenReleaseWaiter = $0 }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (body, response)
        }
        return try await server.accountData(for: request)
    }
}

/// A switch a test flips on the main actor.
@MainActor private final class Flag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

/// Counts writes to `NoticesCenter.draftsKey` in `UserDefaults`.
private final class CountingDefaults: UserDefaults {
    private let watchedKey: String
    private let lock = NSLock()
    private var _draftWrites = 0

    init?(suiteName: String, watching key: String) {
        self.watchedKey = key
        super.init(suiteName: suiteName)
    }

    var draftWrites: Int {
        lock.lock()
        defer { lock.unlock() }
        return _draftWrites
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == watchedKey {
            lock.lock()
            _draftWrites += 1
            lock.unlock()
        }
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        if defaultName == watchedKey {
            lock.lock()
            _draftWrites += 1
            lock.unlock()
        }
        super.removeObject(forKey: defaultName)
    }
}

/// Deterministic virtual clock for draft-save timer tests: no real wall-clock waits.
@MainActor private final class VirtualDraftClock {
    private struct Waiter {
        let id: Int
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private(set) var now: Duration = .zero
    private var nextID = 0
    private var waiters: [Waiter] = []
    var activeWaiters: Int { waiters.count }

    func pause(for duration: Duration) async throws {
        let id = nextID
        nextID += 1
        let deadline = now + duration
        try await withTaskCancellationHandler(
            operation: { () async throws -> Void in
                try await self.enqueue(id, deadline)
            },
            onCancel: { @Sendable [weak self] () -> Void in
                _ = Task { @MainActor in
                    self?.cancel(id)
                }
            },
            isolation: #isolation
        )
    }

    private func enqueue(_ id: Int, _ deadline: Duration) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            waiters.append(Waiter(id: id, deadline: deadline, continuation: continuation))
        }
    }

    private func cancel(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    func settle() async {
        for _ in 0..<8 { await Task.yield() }
    }

    func advance(by delta: Duration) async {
        now += delta
        while true {
            let due = waiters.filter { $0.deadline <= now }
            guard !due.isEmpty else { break }
            waiters.removeAll { $0.deadline <= now }
            for waiter in due { waiter.continuation.resume() }
            await settle()
        }
        await settle()
    }
}

/// Holds the placeholder's gathering until the test opens it.
@MainActor
private final class GatherGate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        opened = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}
