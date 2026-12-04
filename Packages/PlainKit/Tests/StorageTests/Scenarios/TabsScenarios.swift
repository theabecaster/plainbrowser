import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Fixed tab sessions for the tab scenarios.
struct TabFixtures {
    let i: ScenarioInputs
    let window = Fixed.id(0x100), window2 = Fixed.id(0x101)
    let work = Fixed.id(0x200)

    func tab(_ n: Int, _ title: String?, profile: ProfileID = Profile.defaultID, opener: TabID? = nil,
             pinned: Bool = false, thumbnail: TabThumbnail? = nil, active: TimeInterval = 0) -> TabEntry {
        TabEntry(
            id: Fixed.id(n), url: i.url("https://t\(n).example/page?n=\(n)"), title: title.map(i.text), openerID: opener,
            isPinned: i.value(pinned), profileID: profile, createdAt: i.date(Fixed.date(Double(n))),
            lastActiveAt: i.date(Fixed.date(Double(n) + active)), thumbnail: thumbnail)
    }

    /// The result of `loadTabSession`, with `tabs` sorted by id: the type says they are in no
    /// particular order, and their row order follows Dictionary iteration when written.
    static func stable(_ session: TabSession) -> TabSession {
        var copy = session
        copy.tabs.sort { $0.id.uuidString < $1.id.uuidString }
        return copy
    }
}

/// Open tabs, windows, splits, profiles and the archive through `TabSessionWriter`.
@Suite struct TabsScenarios {
    @Test func tabs() async throws {
        let run = try ScenarioRun("Tabs")
        let db = run.database, i = run.inputs, f = TabFixtures(i: run.inputs)
        let writer = db.tabSession
        func save(_ session: TabSession) async { writer.enqueue(.session(session)); await writer.flush() }

        let t1 = f.tab(1, "One"), t2 = f.tab(2, nil, opener: Fixed.id(1)), t3 = f.tab(3, "Three", pinned: true)
        let t4 = f.tab(4, "Four 🍕", thumbnail: TabThumbnail(fileName: i.text("t4.jpg"), revision: i.value(7)))
        let t5 = f.tab(5, "Work tab", profile: f.work)
        let split = TabSplit(id: Fixed.id(0x300), tabs: [t1.id, t2.id], focused: 1)
        let profiles = [Profile(id: Profile.defaultID, name: i.text("Personal")), Profile(id: f.work, name: i.text("Work"))]
        let first = TabSession(
            windows: [
                WindowSession(id: f.window, tabIDs: [t3.id, t1.id, t2.id, t4.id], panes: [t1.id, t2.id], focusedPane: 1, splits: [split]),
                WindowSession(id: f.window2, tabIDs: [t5.id], panes: [nil], focusedPane: 0, profileID: f.work),
            ],
            tabs: [t1, t2, t3, t4, t5], profiles: profiles)

        try await run.step("loadTabSession() empty") { TabFixtures.stable(try await db.loadTabSession()) }
        try await run.step("save first session", ordered: false) { await save(first) }
        try await run.step("loadTabSession()") { TabFixtures.stable(try await db.loadTabSession()) }

        var second = first
        second.tabs[0].title = i.text("One renamed")
        second.tabs[0].lastActiveAt = i.date(Fixed.date(500))
        second.windows[0].tabIDs = [t3.id, t2.id, t1.id, t4.id]
        try await run.step("save title, active date and order change", ordered: false) { await save(second) }

        var third = second
        third.tabs.removeAll { $0.id == t4.id }
        third.windows[0].tabIDs.removeAll { $0 == t4.id }
        try await run.step("save without t4", ordered: false) { await save(third) }

        let t6 = f.tab(6, "Six"), t7 = f.tab(7, "Seven recipes"), t8 = f.tab(8, "Work archived", profile: f.work)
        try await run.step("archive t6, t7, t8") {
            writer.enqueue(.archive([t6, t7], at: i.date(Fixed.date(1_000))))
            writer.enqueue(.archive([t8], at: i.date(Fixed.date(2_000))))
            await writer.flush()
        }
        try await run.step("archivedTabs()") { try await db.archivedTabs() }
        try await run.step("archivedTabs(work)") { try await db.archivedTabs(profile: f.work) }
        try await run.step("archivedTabs(limit 1, offset 1)") { try await db.archivedTabs(limit: i.value(1), offset: i.value(1)) }
        try await run.step("archivedTabCount()") { try await db.archivedTabCount() }
        try await run.step("archivedTabCount(personal)") { try await db.archivedTabCount(profile: Profile.defaultID) }
        try await run.step("searchArchivedTabs(recipes)") { try await db.searchArchivedTabs(i.text("recipes")) }
        try await run.step("searchArchivedTabs(t7.ex)") { try await db.searchArchivedTabs(i.text("t7.ex")) }
        try await run.step("searchArchivedTabs(\"quoted\" work)") { try await db.searchArchivedTabs(i.text("\"work"), profile: f.work) }
        try await run.step("searchArchivedTabs(empty)") { try await db.searchArchivedTabs(i.text("  ")) }
        try await run.step("unarchive t6") { writer.enqueue(.unarchive([t6.id])); await writer.flush() }
        try await run.step("pruneArchive(before 1500)") {
            writer.enqueue(.pruneArchive(archivedBefore: i.date(Fixed.date(1_500))))
            await writer.flush()
        }
        try await run.step("deleteProfile(work)") { writer.enqueue(.deleteProfile(f.work)); await writer.flush() }
        try await run.step("archive t6 again; deleteArchived([t6])") {
            writer.enqueue(.archive([t6], at: i.date(Fixed.date(3_000))))
            writer.enqueue(.deleteArchived([t6.id]))
            await writer.flush()
        }
        try await run.step("archive t6; deleteArchived(nil)") {
            writer.enqueue(.archive([t6], at: i.date(Fixed.date(3_000))))
            writer.enqueue(.deleteArchived(nil))
            await writer.flush()
        }
        try await run.step("referencedTabIDs()") { try await db.referencedTabIDs() }
        try await run.step("removeOrphanedTabStates(cutoff)") {
            try await db.tabStates.write(i.blob(Data([1, 2, 3])), for: t1.id)
            try await db.tabStates.write(i.blob(Data([4])), for: Fixed.id(0x999))
            try await db.removeOrphanedTabStates(writtenBefore: Date().addingTimeInterval(60))
            return (try await db.tabStates.read(for: t1.id), try await db.tabStates.read(for: Fixed.id(0x999)))
        }
        // Two tabs leave at once: the delete binds its ids in Set order, so the unordered step
        // sorts the IN list's literals (SQLGate.sortingINLists); count and values still compare.
        var last = third
        last.tabs.removeAll { $0.id == t3.id || $0.id == t2.id }
        last.windows[0].tabIDs.removeAll { $0 == t3.id || $0 == t2.id }
        last.windows[0].panes = [t1.id]
        last.windows[0].focusedPane = 0
        last.windows[0].splits = []
        last.profiles = [profiles[0]]
        try await run.step("save without t2, t3 and the work profile", ordered: false) { await save(last) }
        try await run.step("loadTabSession() last") { TabFixtures.stable(try await db.loadTabSession()) }
        try run.finish()
    }

    /// The recently closed stack: pushes, drops from the bottom and the top, and a rewrite.
    @Test func closedTabs() async throws {
        let run = try ScenarioRun("ClosedTabs")
        let db = run.database, i = run.inputs, f = TabFixtures(i: run.inputs)
        let writer = db.tabSession
        func save(_ session: TabSession) async { writer.enqueue(.session(session)); await writer.flush() }
        func closed(_ entry: TabEntry, index: Int, previous: TabID?, pane: Int? = nil, focused: Bool = false,
                    split: UUID? = nil, side: Int? = nil, splitFocused: Bool = false) -> ClosedTab {
            ClosedTab(entry: entry, windowID: f.window, index: i.value(index), previousTabID: previous, pane: pane,
                      wasFocused: focused, splitID: split, splitSide: side, splitFocused: splitFocused)
        }
        let open = f.tab(1, "Open")
        let window = WindowSession(id: f.window, tabIDs: [open.id], panes: [open.id], focusedPane: 0)
        let b1 = ClosedTabBatch(id: Fixed.id(0x401), closedAt: i.date(Fixed.date(100)), tabs: [closed(f.tab(2, "Closed one"), index: 1, previous: open.id)])
        let b2 = ClosedTabBatch(id: Fixed.id(0x402), closedAt: i.date(Fixed.date(200.0004)), tabs: [
            closed(f.tab(3, "Left"), index: 0, previous: nil, pane: 0, focused: true, split: Fixed.id(0x301), side: 0),
            closed(f.tab(4, nil, thumbnail: TabThumbnail(fileName: "x", revision: 0)), index: 1, previous: Fixed.id(3), pane: 1,
                   split: Fixed.id(0x301), side: 1, splitFocused: true),
        ])
        let b3 = ClosedTabBatch(id: Fixed.id(0x403), closedAt: i.date(Fixed.date(300)), tabs: [closed(f.tab(5, "Third"), index: 0, previous: nil)])
        try await run.step("push b1") { await save(TabSession(windows: [window], tabs: [open], recentlyClosed: [b1])) }
        try await run.step("push b2") { await save(TabSession(windows: [window], tabs: [open], recentlyClosed: [b1, b2])) }
        try await run.step("push b3, drop b1 (bottom)") { await save(TabSession(windows: [window], tabs: [open], recentlyClosed: [b2, b3])) }
        try await run.step("loadTabSession()") { TabFixtures.stable(try await db.loadTabSession()) }
        try await run.step("drop b3 (reopen top)") { await save(TabSession(windows: [window], tabs: [open], recentlyClosed: [b2])) }
        try await run.step("rewrite: b3 under b2") { await save(TabSession(windows: [window], tabs: [open], recentlyClosed: [b3, b2])) }
        try await run.step("loadTabSession() after rewrite") { TabFixtures.stable(try await db.loadTabSession()) }
        // Both batches leave at once: deleted in Set order, so the step sorts the IN list.
        try await run.step("clear stack (b3 and b2)", ordered: false) { await save(TabSession(windows: [window], tabs: [open], recentlyClosed: [])) }
        try run.finish()
    }
}
