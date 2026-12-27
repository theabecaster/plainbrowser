#if os(iOS)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
import Messages
import Testing

/// The claim screen's rules (docs/research/site-claim-design.md §4.3): what each state says and
/// when Plain looks; and the owner's tools on the thread (§4.5), on the scripted client.
@MainActor @Suite struct SiteClaimModelTests {
    private static let host = "nytimes.com"

    /// Keeps the waits a watch asks for, and stops it after `limit` of them.
    private actor Sleeper {
        private(set) var waits: [Duration] = []
        private let limit: Int
        init(limit: Int) { self.limit = limit }
        func park(_ duration: Duration) throws {
            waits.append(duration)
            if waits.count >= limit { throw CancellationError() }
        }
    }

    private func model(_ state: SiteClaimFixtures.State?, now: Date = Date(), found: Bool = false, startsNew: Bool = false, sleeper: Sleeper)
        async -> SiteClaimModel {
        let claims = SiteClaimFixtures.claims(state.map { [SiteClaimFixtures.claim($0, host: Self.host, now: now)] } ?? [], found: found)
        await claims.refresh()
        return SiteClaimModel(host: Self.host, claims: claims, startsNew: startsNew, clock: { now }, sleep: { try await sleeper.park($0) })
    }

    @Test func eachStateSaysOneThing() {
        let now = Date()
        func status(_ state: SiteClaimFixtures.State) -> SiteClaimStatus { SiteClaimStatus(SiteClaimFixtures.claim(state, host: Self.host, now: now), now: now) }
        #expect(status(.pending) == .waiting && status(.still) == .stillWaiting && status(.active) == .yours)
        #expect(status(.wrong) == .wrongValue && status(.expired) == .expired && status(.ended) == .ended)
        #expect(SiteClaimWording.line(status(.pending), host: Self.host) == "Waiting for the record.")
        #expect(SiteClaimWording.line(status(.taken), host: Self.host)
            == "Someone else manages this site. Delete their record and keep yours. nytimes.com is yours a day later.")
        #expect(SiteClaimWording.line(status(.missing), host: Self.host).hasSuffix("to keep nytimes.com."))
        for state in SiteClaimFixtures.State.allCases { #expect(status(state).isLooking == ![.active, .expired, .ended].contains(state)) }
    }

    /// A new claim waits before its first look, then looks often, then less.
    @Test func aNewClaimWaitsThenLooks() async {
        let sleeper = Sleeper(limit: 13)
        await model(.pending, sleeper: sleeper).watch()
        let waits = await sleeper.waits
        #expect(waits.first == FixedChoices.siteClaimFirstLook)
        #expect(waits[1...9].allSatisfy { $0 == FixedChoices.siteClaimLookGap })
        #expect(waits[10...].allSatisfy { $0 == FixedChoices.siteClaimSlowLookGap })
        // Inside the server's 20 looks an hour.
        let hour = 3600.0, quick = Double(FixedChoices.siteClaimQuickLooks)
        #expect(quick + hour / Double(FixedChoices.siteClaimSlowLookGap.components.seconds) <= 20)
    }

    /// Back from the DNS page after Copy, or a claim made earlier: Plain looks at once.
    @Test func aRecordThatMayBeThereIsLookedForAtOnce() async {
        let copied = Sleeper(limit: 1), model = await model(.pending, found: true, sleeper: copied)
        model.didHandOver = true
        await model.watch()
        #expect(model.status == .yours)
        #expect(await copied.waits.isEmpty)

        let old = Sleeper(limit: 1), earlier = await self.model(.still, found: true, sleeper: old)
        await earlier.watch()
        #expect(earlier.status == .yours)
        #expect(await old.waits.isEmpty)
    }

    @Test func theScreenStartsAClaimOnlyWhereItShould() async {
        // From the thread: a claim that ended begins anew.
        let fresh = await model(.ended, startsNew: true, sleeper: Sleeper(limit: 1))
        #expect(fresh.claim == nil)
        await fresh.open()
        #expect(fresh.status == .waiting)
        #expect(fresh.claims.onScreen == Self.host)
        fresh.closed()
        #expect(fresh.claims.onScreen == nil)
        // From the Passport's Sites: it shows as it is.
        let kept = await model(.ended, sleeper: Sleeper(limit: 1))
        await kept.open()
        #expect(kept.status == .ended)
        #expect(await kept.stop())
        #expect(kept.claim == nil)
    }

    /// What Send to Someone shares names no account.
    @Test func theMessageHoldsTheRecordAlone() {
        let claim = SiteClaimFixtures.claim(.pending, host: Self.host)
        let text = SiteClaimWording.message(host: Self.host, record: claim.record!, by: nil, language: "en")
        #expect(text.contains("Name: _plain (full name: _plain.nytimes.com)") && text.contains(claim.record!.value))
        #expect(text.hasSuffix("https://plainbrowser.com/site"))
    }

    /// Its last line opens the page in the app's language, where the page has it.
    @Test(arguments: [("es", "/site?lang=es"), ("es-MX", "/site?lang=es"), ("en", "/site"), ("fr", "/site"), (nil, "/site")])
    func theMessagesLinkFollowsTheAppsLanguage(language: String?, page: String) {
        let claim = SiteClaimFixtures.claim(.pending, host: Self.host)
        for end in [nil, Date(timeIntervalSince1970: 1_796_385_600)] {
            let text = SiteClaimWording.message(host: Self.host, record: claim.record!, by: end, language: language)
            #expect(text.components(separatedBy: "\n").last == "https://plainbrowser.com" + page)
        }
    }

    /// A row of Sites says the name once: its second line never repeats it, while the claim's own
    /// screen keeps the whole sentence.
    @Test func aRowOfSitesSaysTheNameOnce() {
        let until = Date(timeIntervalSince1970: 1_796_385_600)
        let all: [SiteClaimStatus] = [
            .waiting, .stillWaiting, .yours, .wrongValue, .alias, .unreadable, .taken(value: "x"), .missing(until: until), .missing(until: nil),
            .expired, .ended,
        ]
        for status in all { #expect(!SiteClaimWording.rowLine(status, host: Self.host).contains(Self.host), "\(status)") }
        #expect(SiteClaimWording.rowLine(.yours, host: Self.host) == "Yours to manage.")
        #expect(SiteClaimWording.line(.yours, host: Self.host) == "nytimes.com is yours to manage.")
    }

    // MARK: The thread

    private func thread(_ fixture: SiteCommentsFixture) async -> SiteCommentsModel {
        let model = SiteCommentsFixtures.model(for: fixture)
        model.onFirstShown = nil
        await model.claims?.refresh()
        await model.load()
        return model
    }

    /// Waits for `until`; the 30 s only stop a hang, and the check after it says what was missing.
    private func settle(_ until: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !until(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// A server from before site claims: the thread is as it was, and nothing offers a claim,
    /// signed in or out. Its list of claims fails, as an unknown route does.
    @Test func aServerWithoutClaimsShowsNoneOfIt() async {
        final class Account: SiteClaimsAccount { let sessionAccountID: String? = "a" }
        struct NoRoute: SiteClaimsCalls {
            func list() async throws(SiteClaimError) -> [SiteClaim] { throw .gone }
            func start(host: String) async throws(SiteClaimError) -> SiteClaim { throw .gone }
            func look(_ id: UUID) async throws(SiteClaimError) -> SiteClaim { throw .gone }
            func release(_ id: UUID) async throws(SiteClaimError) { throw .gone }
            func setMode(_ mode: SiteClaim.Mode, claim id: UUID) async throws(SiteClaimError) -> SiteClaim { throw .gone }
        }
        let claims = SiteClaims(account: Account(), calls: NoRoute())
        await claims.fetchIfUnknown()
        for account in [SiteCommentsAccount.signedIn(handle: "robin", hasConversations: true), .signedOut] {
            let page = SiteCommentsPage(comments: [SiteComment(id: UUID(), handle: "ana", body: "Hello", created: Date())])
            let model = SiteCommentsModel(
                host: Self.host, account: account, client: ScriptedSiteComments(script: .init(page: page, replies: [:]))
            )
            model.claims = claims
            #expect(model.siteMenu == .none)
            await model.load()
            #expect(model.siteMenu == .none && !model.canManage && !model.isClaimed && model.hiddenCount == 0)
            let first = model.threads[0].root
            #expect(!first.isPinned && !model.canHide(first) && !model.canUnhide(first) && !model.canPin(first))
            #expect(model.canReply(first) && model.showsHeart(first))
        }
        #expect(claims.list.isEmpty && !claims.hasAnswer)
        #if canImport(UIKit)
        #expect(MessagesSafety.sitesEntry(claims: claims).isShown?() == false)
        #endif
    }

    @Test func onlyTheOwnerHasTheTools() async {
        let reader = await thread(.claimed), owner = await thread(.owner)
        #expect(reader.isClaimed && reader.hiddenCount == 3 && reader.siteMenu == .claim)
        #expect(owner.siteMenu == .own(manages: true))
        let first = reader.threads[0].root
        #expect(first.isPinned && !reader.canHide(first) && !reader.canPin(first))
        #expect(owner.canHide(owner.threads[0].root) && owner.canPin(owner.threads[0].root))
        // Signed out: the tap leads to the sign-in, and goes on from there.
        reader.accountChanged(.signedOut)
        var asked: SiteCommentsIntent?
        reader.onNeedsPassport = { asked = $0 }
        reader.openClaim()
        #expect(asked == .claim && reader.claimSheet == nil && reader.siteMenu == .claim)
        reader.signedIn(as: .signedIn(handle: "robin", hasConversations: false), resuming: asked)
        #expect(reader.claimSheet != nil)
        // Off everywhere, or a closed account: no menu.
        #expect(await thread(.globalOff).siteMenu == .none)
        #expect(await thread(.banned).siteMenu == .none)
    }

    @Test func hideTakesTheCommentOutAndUnhideBringsItBack() async throws {
        let model = await thread(.owner)
        let comment = try #require(model.threads.last?.root)
        model.setHidden(true, comment)
        #expect(!model.threads.contains { $0.id == comment.id } && model.hiddenCount == 4)
        model.openHidden()
        let list = try #require(model.hiddenList?.model)
        // The hide's answer is in before the list is read.
        await settle { model.isIdleForTesting }
        await list.load()
        #expect(list.threads.contains { $0.id == comment.id })
        let entry = try #require(list.threads.first { $0.id == comment.id }).root
        #expect(list.canUnhide(entry) && !list.canPin(entry))
        list.setHidden(false, entry)
        #expect(!list.threads.contains { $0.id == comment.id })
        await settle { model.hiddenCount == 3 }
        #expect(model.hiddenCount == 3)
        list.close()
        await settle { model.threads.contains { $0.id == comment.id } }
        #expect(model.threads.contains { $0.id == comment.id })
    }

    /// A read that began before Hide never brings the comment back, not even for a moment.
    @Test func aReadUnderWayNeverUndoesAHide() async throws {
        let model = await thread(.owner)
        let comment = try #require(model.threads.last?.root)
        model.refreshWindow()
        model.setHidden(true, comment)
        await settle {
            #expect(!model.threads.contains { $0.id == comment.id })
            return model.isIdleForTesting
        }
        #expect(!model.threads.contains { $0.id == comment.id } && model.hiddenCount == 4)
    }

    /// The comment a link opened the thread at, hidden: no read of it by itself brings it back.
    @Test func aHiddenCardTargetStaysOut() async throws {
        let id = UUID()
        let model = SiteCommentsFixtures.model(for: .owner, openAt: id)
        model.onFirstShown = nil
        await model.claims?.refresh()
        await model.load()
        model.setHidden(true, try #require(model.threads.first { $0.id == id }?.root))
        await settle { model.isIdleForTesting }
        model.refreshWindow()
        await settle { model.isIdleForTesting }
        #expect(!model.threads.contains { $0.id == id } && model.hiddenList == nil && !model.showsGoneNotice)
    }

    /// A link to a comment its site's owner hid opens the list it is in.
    @Test func aLinkToAHiddenCommentOpensTheHiddenList() async throws {
        let id = UUID()
        let model = SiteCommentsFixtures.model(for: .claimed, openAt: id) { script, data in
            guard let index = script.page.comments.firstIndex(where: { $0.id == data.jules }) else { return }
            var comment = script.page.comments.remove(at: index)
            comment.isHidden = true
            script.hidden.append((comment, nil))
        }
        model.onFirstShown = nil
        await model.load()
        #expect(!model.threads.contains { $0.id == id } && !model.showsGoneNotice)
        let list = try #require(model.hiddenList?.model)
        await list.load()
        #expect(list.openedAt == id && list.threads.contains { $0.id == id })
    }

    /// The list stays until the server has the last comment back, and the thread is read after.
    @Test func theLastUnhideReachesTheThread() async throws {
        let model = SiteCommentsFixtures.model(for: .owner) { script, _ in script.hidden.removeAll { $0.parent != nil || $0.comment.handle == "nadia" } }
        model.onFirstShown = nil
        await model.claims?.refresh()
        await model.load()
        model.openHidden()
        let list = try #require(model.hiddenList?.model)
        await list.load()
        let entry = try #require(list.threads.first?.root)
        list.setHidden(false, entry)
        #expect(list.threads.isEmpty && !list.didEmpty && list.emptyFoot == .loading)
        // Closed by hand before the answer.
        list.close()
        model.hiddenList = nil
        await settle { model.isIdleForTesting }
        #expect(model.threads.contains { $0.id == entry.id } && model.hiddenCount == 0)
    }

    /// A refused hide puts the comment back with its open replies.
    @Test func aRefusedHideChangesNothing() async throws {
        let model = SiteCommentsFixtures.model(for: .owner) { script, _ in script.ownerActFails = true }
        model.onFirstShown = nil
        await model.claims?.refresh()
        await model.load()
        let thread = try #require(model.threads.first { $0.root.replyCount > 0 && $0.root.state == .visible })
        model.toggleReplies(of: thread.id)
        await settle { model.isIdleForTesting }
        let replies = model.threads.first { $0.id == thread.id }?.replies.map(\.id)
        model.setHidden(true, thread.root)
        #expect(!model.threads.contains { $0.id == thread.id })
        await settle { model.isIdleForTesting }
        let back = try #require(model.threads.first { $0.id == thread.id })
        #expect(back.isExpanded && back.replies.map(\.id) == replies && model.hiddenCount == 3)
        #expect(model.toast == Toast.line(SiteCommentsWording.couldNotHide))
    }

    /// Two pins at once: the server hears them in order.
    @Test func theLastPinWins() async throws {
        let model = await thread(.owner)
        let (one, two) = (model.threads[1].root, try #require(model.threads.last?.root))
        model.setPinned(true, one)
        model.setPinned(true, two)
        await settle { model.isIdleForTesting }
        model.refreshWindow()
        await settle { model.isIdleForTesting }
        #expect(model.threads.filter(\.root.isPinned).map(\.id) == [two.id])
    }

    /// A row of Sites opens its own claim, also an ended one beside a newer.
    @Test func aRowOpensItsOwnClaim() async {
        let ended = SiteClaimFixtures.claim(.ended, host: Self.host), active = SiteClaimFixtures.claim(.active, host: Self.host)
        let claims = SiteClaimFixtures.claims([ended, active])
        await claims.refresh()
        #expect(SiteClaimModel(host: Self.host, claims: claims, startsNew: false, row: ended.id).status == .ended)
        #expect(SiteClaimModel(host: Self.host, claims: claims, startsNew: false, row: active.id).status == .yours)
    }

    /// A hidden reply shows under the comment it answers, which is not hidden itself.
    @Test func hiddenRepliesShowUnderTheirComment() async throws {
        let model = await thread(.claimed)
        model.openHidden()
        let list = try #require(model.hiddenList?.model)
        await list.load()
        let group = try #require(list.threads.first { $0.onlyHidden })
        #expect(!group.root.isHidden && group.isExpanded && group.replies.count == 1 && group.replies[0].isHidden)
        #expect(group.root.replyCount == 1 && !group.hasMoreReplies)
        #expect(!list.canUnhide(group.replies[0]))
        // A read again keeps it so.
        list.refreshWindow()
        await settle { list.isIdleForTesting }
        #expect(list.threads.first { $0.onlyHidden }?.replies.count == 1)
    }

    @Test func aPinGoesFirstAndThereIsOne() async throws {
        let model = await thread(.owner)
        let last = try #require(model.threads.last?.root)
        model.setPinned(true, last)
        #expect(model.threads[0].id == last.id && model.threads.filter(\.root.isPinned).count == 1)
        await settle { model.isIdleForTesting }
        model.setPinned(false, model.threads[0].root)
        #expect(!model.threads.contains { $0.root.isPinned })
    }

    @Test func theOwnerTurnsCommentsOffAndOn() async {
        let model = await thread(.owner)
        model.setMode(.off)
        await settle { model.phase == .off(.optedOut) }
        #expect(model.phase == .off(.optedOut) && model.canTurnOn)
        model.setMode(.open)
        await settle { model.phase == .thread }
        #expect(model.phase == .thread && !model.canTurnOn)
    }
}
#endif
