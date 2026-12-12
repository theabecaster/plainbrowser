import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// The fixed schedules every run checks (random ones are added each run).
private let modelSeeds: [UInt64] = Array(1...32)

/// Notices against a server whose answers arrive in any order (the convergence analysis, class F):
/// seeded random schedules of the person's actions, the operator's changes and the order the
/// server's answers arrive in. After every step:
///
/// - L1: the list never shows an entry older than a newer fact the app has applied.
/// - L2: an entry is removed only on a per-entry absence or a complete first page newer than its
///   last presence.
/// - L3: no acknowledgment is sent for an entry not shown at send time.
/// - L4: a toast owed is told, still owed, or ended by the server's word, never lost.
/// - L5: a draft goes only with its entry's absence or a sent appeal.
///
/// A failure names its seed: `NoticesModel(seed:)` replays it.
@MainActor
@Suite(.serialized) struct NoticesLedgerModelTests {
    @Test(arguments: modelSeeds) func aSeededScheduleKeepsTheInvariants(seed: UInt64) async {
        await NoticesModel(seed: seed).run()
    }

    /// A seed is a schedule: run twice, it takes the same steps and the server sees the same
    /// requests in the same order (review 104-6), so a failure's seed replays it.
    @Test func aSeedReplaysTheSameSchedule() async {
        let first = NoticesModel(seed: 7)
        await first.run()
        let second = NoticesModel(seed: 7)
        await second.run()
        #expect(!first.trace.isEmpty && first.trace == second.trace)
        // And the same requests, in the same order, with the same answers.
        #expect(!first.requests.isEmpty && first.requests == second.requests, "\(Self.firstDifference(first.requests, second.requests))")
    }

    /// Where two runs' requests part, with the lines around it, so a failure says what moved.
    private static func firstDifference(_ first: [String], _ second: [String]) -> String {
        guard let at = zip(first, second).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset
            ?? (first.count == second.count ? nil : min(first.count, second.count)) else { return "same" }
        let around = max(0, at - 3)..<(at + 4)
        let side = { (lines: [String]) in lines.indices.filter(around.contains).map { "\($0): \(lines[$0])" }.joined(separator: "\n") }
        return "requests part at \(at) of \(first.count)/\(second.count)\nfirst:\n\(side(first))\nsecond:\n\(side(second))"
    }

    @Test func randomSchedulesKeepTheInvariants() async {
        for _ in 0..<4 { await NoticesModel(seed: UInt64.random(in: 1...UInt64.max)).run() }
    }

    // MARK: Schedules from the reviews

    private nonisolated static let base = Date(timeIntervalSince1970: 1_796_342_400)

    /// Seen entries, newest first by change: `e0` leads the list.
    private static func entries(_ count: Int) -> [ModerationNotice] {
        (0..<count).map { index in
            ModerationNotice(id: "e\(index)", rev: 1, kind: .comment, phase: .removed, rule: 6, at: base,
                             changedAt: base.addingTimeInterval(-Double(index) * 60), host: "example.com", text: "Buy now")
        }
    }

    /// Waits until the server holds what `condition` asks for (a test's gate), at most 10 s.
    private static func waitFor(
        _ server: NoticesFixtureServer, _ condition: @Sendable ([NoticesFixtureServer.HeldRequest]) -> Bool
    ) async throws -> [NoticesFixtureServer.HeldRequest] {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let held = await server.heldRequests
            if condition(held) { return held }
            // The poll's interval inside the 10 s bound: the server reports no event to wait on.
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the server never held what the test waits for")
        return await server.heldRequests
    }

    /// Review 102: the person reads an entry three pages down. A refresh reads the first page, and
    /// before the pages after it are read the entry moves up, above their cursor (its decision
    /// changed). No later page holds it and the list ends: it stays, as the server still has it.
    @Test func anEntryInViewThatMovesAboveTheCursorWhilePagesLoadStays() async throws {
        let server = NoticesFixtureServer(now: { Self.base })
        await server.setPageSize(3)
        for entry in Self.entries(9) { await server.add(entry, seen: true) }
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { Self.base }), now: { Self.base })
        await center.refresh(force: true)
        await center.loadMore()
        await center.loadMore()
        #expect(center.notices.count == 9)
        center.rowAppeared("e7")
        await server.hold("list", at: [.arrived])
        let refresh = Task { await center.refresh(force: true) }
        do {
            let first = try await Self.waitFor(server) { $0.contains { !$0.later } }
            if let request = first.first(where: { !$0.later }) { await server.release(request.id) }
            // The first page is answered; the page after it is asked: the entry moves up now.
            _ = try await Self.waitFor(server) { $0.contains { $0.later } }
            await server.operatorChanges("e7", toast: false) { $0.rule = 2 }
        } catch {
            await server.hold("list", at: [])
            await server.releaseSeen()
            throw error
        }
        await server.hold("list", at: [])
        await server.releaseSeen()
        await refresh.value
        #expect(center.notice("e7") != nil, "the entry being read was removed while the server still has it")
        #expect(center.notice("e7")?.rev == 2)
    }

    /// Rows being read past the first page, through a refresh: their pages are read again (one
    /// read a page), never one read of each row alone (the account's reads are 120 an hour).
    @Test func rowsInViewPastPageOneCostPageReadsNotOneReadEach() async throws {
        let server = NoticesFixtureServer(now: { Self.base })
        await server.setPageSize(3)
        for entry in Self.entries(12) { await server.add(entry, seen: true) }
        let center = NoticesCenter(client: NoticesClient(transport: server, now: { Self.base }), now: { Self.base })
        await center.refresh(force: true)
        for _ in 0..<3 { await center.loadMore() }
        #expect(center.notices.count == 12)
        let reading = ["e7", "e8", "e9", "e10"]
        for id in reading { center.rowAppeared(id) }
        // Two newer entries push every row down the list.
        for index in 0..<2 {
            await server.add(ModerationNotice(id: "n\(index)", rev: 1, kind: .comment, phase: .removed, rule: 6, at: Self.base,
                                              changedAt: Self.base.addingTimeInterval(Double(index + 1) * 60), host: "example.com",
                                              text: "Buy now"), seen: true)
        }
        let before = await server.calls.count
        await center.refresh(force: true)
        let all = await server.calls
        let calls = Array(all.dropFirst(before))
        #expect(calls.filter { $0 == "one" }.isEmpty, "a read of each row alone: \(calls)")
        // Fourteen entries, three a page: the rows sit on pages four and five.
        #expect(calls.filter { $0 == "list" }.count <= 5, "\(calls)")
        for id in reading { #expect(center.notice(id) != nil, "row \(id) left") }
    }
}

// MARK: The model

/// One seeded schedule: the person, the operator and the order of the server's answers.
@MainActor
private final class NoticesModel {
    private let seed: UInt64
    private var random: ModelRandom
    private let clock: ModelClock
    private let server: NoticesFixtureServer
    private var center: NoticesCenter!

    /// App calls under way, and those that ended.
    private var running = 0
    private var finished = 0
    /// What the person's screen shows: rows drawn in view, placeholders on screen.
    private var rows: Set<String> = []
    private var placeholders: Set<String> = []
    /// Nothing covers the page (a toast may show).
    private var free = true
    private var claims = 0
    /// Revisions told: by a toast, or by a row drawn.
    private var told: Set<ModerationNotice.Key> = []
    /// Toasts shown, each once.
    private var toasted: Set<ModerationNotice.Key> = []
    /// Whether a toast already showed in this open (at most one per open).
    private var showedThisOpen = false
    /// Entries the person wrote an appeal for, each with the number of answers delivered when
    /// the words were written.
    private var drafts: [String: Int] = [:]
    /// Answers the app has had a whole step to apply.
    private var applied = 0
    private var lastShown: Set<String> = []
    private var lastPinned: Set<String> = []
    private var notes: [String] = []
    /// Every step taken, for the replay test.
    private(set) var trace: [String] = []
    /// Every request the server answered (route, entries asked, answer), for the replay test.
    private(set) var requests: [String] = []
    private var failed = false
    private var nextID = 0
    private var stepNumber = 0

    init(seed: UInt64) {
        self.seed = seed
        random = ModelRandom(seed)
        let clock = ModelClock()
        self.clock = clock
        server = NoticesFixtureServer(now: { clock.now })
    }

    func run() async {
        await server.setPageSize(3)
        for _ in 0..<(6 + random.below(5)) { await addEntry(initial: true) }
        let clock = self.clock
        center = NoticesCenter(client: NoticesClient(transport: server, now: { clock.now }), now: { clock.now })
        center.askDelay = .zero
        center.willAcknowledge = { [weak self] purpose, keys in self?.deciding(purpose, keys) }
        for route in ["list", "seen", "one", "appeal"] { await server.hold(route, at: [.arrived, .answered]) }
        launch("open") { center in await center.becameActive() }
        await settle()
        for _ in 0..<160 where !failed { await step() }
        if !failed { await drain() }
        if !failed { await finish() }
        // A schedule that stopped early leaves nothing waiting at the server.
        for route in ["list", "seen", "one", "appeal"] { await server.hold(route, at: []) }
        await server.releaseSeen()
        requests = await server.exchanges.map { "\($0.id) \($0.route) \($0.asked) \($0.status) \($0.present.map { "\($0.id)@\($0.rev)" })" }
    }

    // MARK: Steps

    private func step() async {
        stepNumber += 1
        applied = await server.exchanges.count
        let held = await server.heldRequests
        if !held.isEmpty, random.below(100) < 45 {
            let request = held[random.below(held.count)]
            note("release \(request.route)\(request.later ? " (later page)" : "") #\(request.id) \(request.stage)")
            await server.release(request.id)
        } else {
            await act(random.below(17))
        }
        await settle()
        await check()
        syncView()
        await settle()
        // Again after the view caught up: a placeholder handing its entry to its row must not
        // drop it (review 114-2).
        await check()
        remember()
    }

    private func act(_ choice: Int) async {
        let shown = center.notices
        switch choice {
        case 0:
            note("refresh (forced)")
            launch("refresh") { center in await center.refresh(force: true) }
        case 1:
            note("refresh")
            launch("refresh") { center in await center.refresh() }
        case 2:
            note("load more")
            launch("load more") { center in await center.loadMore() }
        case 3, 4:
            let candidates = shown.filter { center.isDrawable($0) && !rows.contains($0.id) }
            guard let entry = pick(candidates) else { return }
            note("row \(entry.id)@\(entry.rev) comes into view")
            rows.insert(entry.id)
            center.rowAppeared(entry.id)
            center.told([entry.key])
            told.insert(entry.key)
        case 5:
            guard let id = pick(rows.sorted()) else { return }
            note("row \(id) leaves the view")
            rows.remove(id)
            center.rowDisappeared(id)
        case 6:
            let candidates = shown.filter { !center.isDrawable($0) && !placeholders.contains($0.id) }
            guard let entry = pick(candidates) else { return }
            note("placeholder \(entry.id)@\(entry.rev) comes on screen")
            placeholders.insert(entry.id)
            center.entryAppeared(entry)
        case 7:
            guard let id = pick(placeholders.sorted()) else { return }
            note("placeholder \(id) leaves the screen")
            placeholders.remove(id)
            center.entryDisappeared(id)
        case 8:
            note("claim a toast")
            claims += 1
            launch("claim") { [weak self] center in
                let toast = await center.claimToast(eligible: { self?.free ?? false })
                self?.claimed(toast)
            }
        case 9:
            free.toggle()
            note(free ? "the page is free" : "a sheet covers the page")
            if random.below(3) == 0 {
                note("a new open")
                center.beginOpen()
                showedThisOpen = false
            }
        case 10:
            let candidates = shown.filter { rows.contains($0.id) && $0.canAppeal && center.appeals[$0.id] == nil }
            guard let entry = pick(candidates) else { return }
            note("appeal \(entry.id)@\(entry.rev) opens")
            center.startAppeal(entry.id)
            if (center.drafts[entry.id] ?? "").isEmpty {
                // Words that went since the last check are checked before new ones take their place.
                if let since = drafts[entry.id] {
                    let exchanges = await server.exchanges
                    wordsWent(entry.id, since: since, exchanges)
                }
                center.drafts[entry.id] = "My words about \(entry.id), long enough."
                drafts[entry.id] = await server.exchanges.count
            }
        case 11:
            let candidates = shown.filter { center.canSend($0.id) }
            guard let entry = pick(candidates) else { return }
            note("send the appeal of \(entry.id)")
            launch("send") { center in await center.sendAppeal(entry.id) }
        case 12:
            guard let id = pick(center.appeals.keys.sorted()) else { return }
            note("cancel the appeal of \(id)")
            center.cancelAppeal(id)
        case 13:
            guard let id = await pickStanding() else { return }
            note("the operator retracts \(id)")
            await server.retract(id)
        case 14, 15:
            guard let id = await pickStanding() else { return }
            clock.advance()
            let toast = random.below(2) == 0
            let rule = 1 + random.below(9)
            switch random.below(3) {
            case 0:
                note("the operator changes \(id)'s rule (toast \(toast))")
                await server.operatorChanges(id, toast: toast) { $0.rule = rule }
            case 1:
                note("the operator reverses \(id) (toast \(toast))")
                await server.operatorChanges(id, toast: toast) {
                    $0.state = .reversed
                    $0.restored = true
                }
            default:
                note("the operator removes \(id) (toast \(toast))")
                await server.operatorChanges(id, toast: toast) {
                    $0.phase = .removed
                    $0.rule = rule
                    $0.auto = false
                }
            }
        default:
            await addEntry(initial: false)
        }
    }

    private func claimed(_ toast: NoticesCenter.Toast?, mayCover: Bool = true) {
        claims -= 1
        guard let toast else { return }
        // Mirror the shell (review 132-4): if the page is covered when the claim returns or the
        // toast is no longer current, hold it without showing.
        let covered = !free || (mayCover && random.below(4) == 0)
        guard !covered, center.stillCurrent(toast) else {
            note("toast \(toast.id)@\(toast.rev) held")
            center.hold(toast)
            return
        }
        center.didShow(toast)
        if showedThisOpen {
            fail("L4: a second toast showed in the same open (\(toast.id)@\(toast.rev))")
        }
        showedThisOpen = true
        note("toast \(toast.id)@\(toast.rev) shows")
        // L4: a toast shows once (review 110-4).
        if !toasted.insert(.init(id: toast.id, rev: toast.rev)).inserted {
            fail("L4: the toast for \(toast.id)@\(toast.rev) showed twice")
        }
        told.insert(.init(id: toast.id, rev: toast.rev))
    }

    private func addEntry(initial: Bool) async {
        nextID += 1
        clock.advance()
        let id = "e\(nextID)"
        let now = clock.now
        var entry = ModerationNotice(id: id, rev: 1, kind: .comment, phase: .removed, rule: 6, at: now, host: "example.com", text: "Buy now")
        switch random.below(4) {
        case 0:
            entry.phase = .hidden
            entry.rule = nil
            entry.auto = true
        case 1:
            entry.state = .reversed
            entry.restored = true
        default: break
        }
        let seen = initial && random.below(2) == 0
        let toast = random.below(2) == 0
        if !initial { note("the server adds \(id) (toast \(toast))") }
        await server.add(entry, seen: seen, toast: toast)
    }

    private func pickStanding() async -> String? {
        var ids: [String] = []
        for index in 1...max(1, nextID) {
            if await server.stands("e\(index)") { ids.append("e\(index)") }
        }
        return pick(ids)
    }

    private func pick<T>(_ items: [T]) -> T? {
        items.isEmpty ? nil : items[random.below(items.count)]
    }

    /// The Notices screen follows the list, as NoticesView does: a row whose entry left goes, a
    /// row whose newer revision is not acknowledged turns into a placeholder, a placeholder whose
    /// entry may be drawn turns into its row, and each row drawn tells its revision.
    private func syncView() {
        var byID: [String: ModerationNotice] = [:]
        for entry in center.notices where byID[entry.id] == nil { byID[entry.id] = entry }
        for id in rows.sorted() {
            guard let entry = byID[id] else {
                rows.remove(id)
                center.rowDisappeared(id)
                continue
            }
            if !center.isDrawable(entry) {
                rows.remove(id)
                center.rowDisappeared(id)
                placeholders.insert(id)
                center.entryAppeared(entry)
            } else if !told.contains(entry.key) {
                center.told([entry.key])
                told.insert(entry.key)
            }
        }
        for id in placeholders.sorted() {
            guard let entry = byID[id] else {
                placeholders.remove(id)
                center.entryDisappeared(id)
                continue
            }
            if center.isDrawable(entry) {
                placeholders.remove(id)
                center.entryDisappeared(id)
                rows.insert(id)
                center.rowAppeared(id)
                center.told([entry.key])
                told.insert(entry.key)
            }
        }
    }

    private func remember() {
        lastShown = Set(center.notices.map(\.id))
        lastPinned = rows.union(placeholders).union(center.appeals.keys)
    }

    // MARK: Invariants

    /// L3, at the moment the app decides each acknowledgment (`willAcknowledge`, review 104-5,
    /// 134-6): every entry a screen acknowledges is on screen now; an off-screen key is accepted
    /// only for a toast claim while a claim runs and nothing covers the page, and only when the
    /// exact key matches a present entry eligible for a toast (`toast`, not `seen`, toast kind).
    private func deciding(_ purpose: NoticesCenter.AcknowledgePurpose, _ keys: [ModerationNotice.Key]) {
        let shown = rows.union(placeholders)
        for key in keys {
            switch purpose {
            case .shown:
                if !shown.contains(key.id) {
                    fail("L3: a screen acknowledgment names \(key.id)@\(key.rev), which nobody can see")
                }
            case .toastClaim:
                guard claims > 0, free,
                      let entry = center.notice(key.id),
                      entry.rev == key.rev,
                      entry.toast,
                      !entry.seen,
                      NoticeRules.toastKind(entry) != nil else {
                    fail("L3: a toast claim names \(key.id)@\(key.rev), which is not an eligible toast candidate")
                    continue
                }
            }
        }
    }

    private func check() async {
        let exchanges = await server.exchanges
        let facts = Array(exchanges.prefix(applied))
        // One row per entry: the list is derived from the ledger, which holds each entry once
        // (review 120-3: a direct write that appends an entry again shows here).
        let ids = center.notices.map(\.id)
        if Set(ids).count != ids.count { fail("L1: an entry shows twice: \(ids)") }
        // L1. A newer fact is one the app had a whole step to apply (`facts`). A presence the
        // server sent this step counts too: the app may show an entry the answer it just took
        // presents, and that presence is newer than an older absence (an entry added after a
        // complete first page shows first through this step's own answer).
        for entry in center.notices {
            let known = ModelFacts(entry.id, facts)
            let told = ModelFacts(entry.id, exchanges)
            if entry.rev < known.newestRev {
                fail("L1: \(entry.id) shows revision \(entry.rev) after revision \(known.newestRev) arrived")
            }
            if known.absentAt > told.presentAt {
                fail("L1: \(entry.id) shows after the server's newer word that it is gone")
            }
            // At the same revision the facts only add (review 110-4): what an answer said is
            // seen, appealed or windowed is never shown without it.
            if entry.rev == known.newestRev {
                if known.seenAtNewest && !entry.seen { fail("L1: \(entry.id)@\(entry.rev) lost its seen") }
                if known.appealAtNewest && entry.appeal == nil { fail("L1: \(entry.id)@\(entry.rev) lost its appeal") }
                if known.windowAtNewest && entry.appealUntil == nil { fail("L1: \(entry.id)@\(entry.rev) lost its window") }
            }
        }
        // L2: an entry someone still sees (in view, on screen, or under its open field) leaves only
        // on the server's word.
        let shown = Set(center.notices.map(\.id))
        let pinned = rows.union(placeholders).union(center.appeals.keys)
        for id in lastShown.subtracting(shown).sorted() where lastPinned.contains(id) && pinned.contains(id) {
            let known = ModelFacts(id, exchanges)
            if known.absentAt <= known.presentAt {
                fail("L2: \(id) was removed with no per-entry absence and no newer complete first page")
            }
        }
        // L5: words go only on an answer the app had: an appeal of the entry, sent after they
        // were written, that the server took (its answer holds the entry with an appeal), or the
        // entry's absence newer than its presence (review 112-2: not the server's state, which
        // the app may not have heard, nor an appeal of an earlier decision).
        for (id, since) in drafts.sorted(by: { $0.key < $1.key }) where (center.drafts[id] ?? "").isEmpty {
            wordsWent(id, since: since, exchanges)
        }
    }

    /// L5 for words that went: written after `since` answers, they went on an answer the app had.
    private func wordsWent(_ id: String, since: Int, _ exchanges: [NoticesFixtureServer.Exchange]) {
        drafts[id] = nil
        let sent = exchanges.dropFirst(since).contains { $0.route == "appeal" && $0.asked == [id] && $0.appealed.contains(id) }
        let known = ModelFacts(id, exchanges)
        if !sent, known.absentAt <= known.presentAt {
            fail("L5: the draft for \(id) went with no appeal taken and no absence the app heard")
        }
    }

    /// Every answer arrives; the app's calls end.
    private func drain() async {
        note("every answer arrives")
        for route in ["list", "seen", "one", "appeal"] { await server.hold(route, at: []) }
        // One at a time, the first held first: answers let go together reach the app in any
        // order, and a seed would not replay (requests #29 and #30 of seed 7 swapped in 7 of 20
        // runs, u29).
        for _ in 0..<400 {
            guard let first = await server.heldRequests.first else {
                if running == 0 { break }
                await settle()
                if await server.heldRequests.isEmpty, running > 0 { break }
                continue
            }
            await server.release(first.id)
            await settle()
        }
        if running > 0 { fail("app calls still waiting after every answer arrived") }
        await check()
    }

    /// L4: later opens, with nothing covering the page, tell every toast still owed; a toast the
    /// server counted for this phone is told, or ended by the server (the entry moved on or went).
    private func finish() async {
        for id in rows.sorted() { center.rowDisappeared(id) }
        for id in placeholders.sorted() { center.entryDisappeared(id) }
        rows = []
        placeholders = []
        center.screenClosed()
        free = true
        for _ in 0..<32 {
            center.beginOpen()
            showedThisOpen = false
            await center.refresh(force: true)
            claims += 1
            let toast = await center.claimToast()
            claimed(toast, mayCover: false)
            if toast == nil, center.heldToast == nil { break }
        }
        // The list is the server's, positively: read to its end with nothing in flight, it holds
        // every standing entry at its revision and nothing else (review 126-3: a list that
        // showed nothing would pass every check above).
        await center.refresh(force: true)
        for _ in 0..<40 where center.next != nil { await center.loadMore() }
        var standing: Set<ModerationNotice.Key> = []
        for index in 1...max(1, nextID) {
            if await server.stands("e\(index)"), let entry = await server.entry("e\(index)") { standing.insert(entry.key) }
        }
        let listed = Set(center.notices.map(\.key))
        if listed != standing || center.notices.count != listed.count {
            fail("the list read to its end is not the server's: listed \(listed.map { "\($0.id)@\($0.rev)" }.sorted()), server \(standing.map { "\($0.id)@\($0.rev)" }.sorted())")
        }
        for key in await server.toastsOwed where !told.contains(key) {
            let entry = await server.entry(key.id)
            if await server.stands(key.id), entry?.rev == key.rev {
                fail("L4: the toast owed for \(key.id)@\(key.rev) was lost (kept: \(center.keptToasts.map { "\($0.id)@\($0.rev)" }))")
            }
        }
    }

    // MARK: Pieces

    private func launch(_ name: String, _ work: @escaping @MainActor @Sendable (NoticesCenter) async -> Void) {
        let center = self.center!
        running += 1
        Task { @MainActor [weak self] in
            await work(center)
            self?.running -= 1
            self?.finished += 1
        }
    }

    /// Waits until every app call has ended or waits at the server, and nothing is on its way.
    private func settle() async {
        var last: [Int] = []
        var stable = 0
        for _ in 0..<4000 {
            for _ in 0..<8 { await Task.yield() }
            let held = await server.heldRequests.map(\.id)
            let underWay = await server.underWay
            let answered = await server.exchanges.count
            let arrived = await server.arrived.count
            let now = [finished, running, underWay, answered, arrived] + held
            // Every call the app has under way is held at the server: none is between the app
            // and the server (review 104-6).
            if now == last, underWay == held.count, center == nil || center.callsUnderWay == underWay {
                stable += 1
                if stable >= 4 { return }
            } else {
                stable = 0
            }
            last = now
            // The poll's interval inside a bounded wait (4,000 turns): nothing reports that every
            // task launched has reached the transport.
            try? await Task.sleep(for: .microseconds(300))
        }
        fail("the app never settled")
    }

    private func note(_ line: String) {
        trace.append("\(stepNumber): \(line)")
        notes.append("\(stepNumber): \(line)")
        if notes.count > 24 { notes.removeFirst() }
    }

    private func fail(_ message: String) {
        guard !failed else { return }
        failed = true
        Issue.record("seed \(seed), step \(stepNumber): \(message)\n\(notes.joined(separator: "\n"))")
    }
}

/// What the server's answers said of one entry, by the order the requests arrived in.
private struct ModelFacts {
    /// The newest revision any answer held.
    var newestRev = 0
    /// At that revision, whether any answer said it was seen, had its appeal, or its window.
    var seenAtNewest = false
    var appealAtNewest = false
    var windowAtNewest = false
    var presentAt = -1
    var absentAt = -1

    init(_ id: String, _ exchanges: [NoticesFixtureServer.Exchange]) {
        for exchange in exchanges {
            if let key = exchange.present.first(where: { $0.id == id }) {
                presentAt = max(presentAt, exchange.id)
                // A later page's revision is a fact as well (review 104-5): a stale first page
                // never takes the list back below it.
                if key.rev > newestRev {
                    newestRev = key.rev
                    (seenAtNewest, appealAtNewest, windowAtNewest) = (false, false, false)
                }
                if key.rev == newestRev {
                    seenAtNewest = seenAtNewest || exchange.seen.contains(id)
                    appealAtNewest = appealAtNewest || exchange.appealed.contains(id)
                    windowAtNewest = windowAtNewest || exchange.windowed.contains(id)
                }
            } else if exchange.route == "seen", exchange.status == 200, exchange.asked.contains(id) {
                absentAt = max(absentAt, exchange.id)
            } else if exchange.route == "one" || exchange.route == "appeal", exchange.status == 404, exchange.asked == [id] {
                absentAt = max(absentAt, exchange.id)
            } else if exchange.route == "list", !exchange.later, exchange.complete {
                absentAt = max(absentAt, exchange.id)
            }
        }
    }
}

/// A clock the operator's changes move on, so each change is the newest.
private final class ModelClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_796_342_400)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance() {
        lock.lock()
        value = value.addingTimeInterval(60)
        lock.unlock()
    }
}

/// A small seeded generator (SplitMix64): the same seed, the same schedule.
private struct ModelRandom {
    private var state: UInt64

    init(_ seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
}

/// The ledger's ordering rule on its own, for schedules the model reaches only by chance.
@MainActor
@Suite struct NoticeLedgerTests {
    private static func entry(_ id: String, rev: Int = 1) -> ModerationNotice {
        ModerationNotice(id: id, rev: rev, kind: .comment, phase: .removed, rule: 6, at: Date(timeIntervalSince1970: 0), host: "example.com")
    }

    /// A later page asked before a complete first page that left its entry out, answered after
    /// it: the entry, first heard of then, stays gone (review 104-1).
    @Test func aLatePageNeverBringsBackAnEntryACompletePageLeftOut() {
        var ledger = NoticeLedger()
        let first = ledger.start()
        ledger.apply(.firstPage(NoticesPage(notices: [Self.entry("a")], unseen: 0, next: "c1"), ordered: true), startedAt: first)
        let later = ledger.start()
        let complete = ledger.start()
        ledger.apply(.firstPage(NoticesPage(notices: [], unseen: 0, next: nil), ordered: false), startedAt: complete)
        ledger.apply(.page(NoticesPage(notices: [Self.entry("b")], unseen: 0, next: nil), cursor: "c1", list: first), startedAt: later)
        #expect(ledger.entry("b") == nil && ledger.isGone("b"))
        #expect(ledger.placed.isEmpty)
        // An entry's own word after that page still stands.
        let own = ledger.start()
        ledger.apply(.entry(Self.entry("b", rev: 2)), startedAt: own)
        #expect(ledger.entry("b")?.rev == 2)
    }

    /// The same when the entry's first fact is its own older 404: the complete page's absence is
    /// the newer word, so the late page's presence, older than it, never stands.
    @Test func anOlderGoneDoesNotHideACompletePagesAbsence() {
        var ledger = NoticeLedger()
        let list = ledger.start()
        ledger.apply(.firstPage(NoticesPage(notices: [Self.entry("a")], unseen: 0, next: "c1"), ordered: true), startedAt: list)
        let gone = ledger.start()
        let page = ledger.start()
        let complete = ledger.start()
        ledger.apply(.firstPage(NoticesPage(notices: [], unseen: 0, next: nil), ordered: false), startedAt: complete)
        ledger.apply(.gone("b"), startedAt: gone)
        ledger.apply(.page(NoticesPage(notices: [Self.entry("b")], unseen: 0, next: nil), cursor: "c1", list: list), startedAt: page)
        #expect(ledger.entry("b") == nil)
    }

    /// Of two answers about the same revision the later request's word stands, even when an
    /// older revision's answer started between them (review 116-1).
    @Test func anOlderRevisionsAnswerDoesNotReorderTheSameRevision() {
        var ledger = NoticeLedger()
        let first = ledger.start()
        let second = ledger.start()
        let stale = ledger.start()
        var claimed = Self.entry("a", rev: 2)
        claimed.seen = true
        claimed.claimed = true
        var unclaimed = claimed
        unclaimed.claimed = false
        ledger.apply(.entry(claimed), startedAt: first)
        ledger.apply(.entry(Self.entry("a", rev: 1)), startedAt: stale)
        ledger.apply(.entry(unclaimed), startedAt: second)
        #expect(ledger.entry("a")?.rev == 2)
        #expect(ledger.entry("a")?.claimed == false, "the later request's word on revision 2")
    }
}
