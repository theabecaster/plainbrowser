#if canImport(UIKit)
import BrowserCore
import Foundation
import PlainSQLite
@testable import ShellUI
@testable import Storage
import Testing
import WebEngine
import WebKit

/// Tabs opened before the saved session is read are written once it is in, and a save on leaving
/// waits for that read. After a failed read nothing is written over the saved session; it is read
/// again in the foreground or on leaving, and the tabs opened meanwhile join it. A save whose
/// background time ran out stops waiting.
///
/// No test here sleeps or polls: each wait is on the event itself, and ends at a 30 s guard
/// (`hangGuard`) that records the failure and lets the test open its gates. The suite's time limit
/// is the last guard, for a whole test of six guarded waits in a row.
@MainActor @Suite(.timeLimit(.minutes(5))) struct AppTabsLoadTests {
    @Test func tabsOpenedBeforeTheLoadAreWrittenWhenItEnds() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        // What leaving the app does (`BrowserSession.saveTabs`).
        await app.flush()
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, tab])
        #expect(Set(saved.windows.flatMap(\.tabIDs)) == [kept, tab])
    }

    @Test func leavingBeforeTheLoadStartedReadsAndWrites() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.flush()
        #expect(app.isLoaded)
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, tab])
    }

    @Test func aSaveOnLeavingWaitsForTheLoad() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let gate = Gate()
        let app = AppTabs(database: {
            await gate.hold()
            return database
        })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        let changes = Changes()
        app.onFlushWaitersChange = changes.fire
        let load = Task { await app.load() }
        await gate.waitForArrival()
        let saved = Flag()
        let save = Task {
            await app.flush()
            saved.isSet = true
            changes.fire()
        }
        // A save that returned at once ends the wait too, and fails the checks below.
        await changes.until { app.flushWaiters >= 1 || saved.isSet }
        #expect(app.flushWaiters == 1)
        let write = app.flushAfterLoad
        #expect(write != nil)
        #expect(!saved.isSet)
        // Its own background task holds until the write is done.
        let again = Flag()
        let second = Task {
            await app.flush()
            again.isSet = true
            changes.fire()
        }
        await changes.until { app.flushWaiters >= 2 || again.isSet }
        #expect(app.flushWaiters == 2)
        #expect(app.flushAfterLoad == write)
        #expect(!again.isSet)
        #expect(!saved.isSet)
        await gate.open()
        await changes.until { saved.isSet && again.isSet }
        #expect(saved.isSet && again.isSet)
        await load.value
        let session = try await database.loadTabSession()
        #expect(Set(session.tabs.map(\.id)) == [kept, tab])
    }

    @Test func aSaveWhoseTimeRanOutStopsWaitingAndTheWriteStillGoes() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let gate = Gate()
        let app = AppTabs(database: {
            await gate.hold()
            return database
        })
        let window = app.claim(saved: nil)
        let tab = app.store.open(URL(string: "https://example.com/launch"), in: window)
        let changes = Changes()
        app.onFlushWaitersChange = changes.fire
        let load = Task { await app.load() }
        await gate.waitForArrival()
        let ended = Flag()
        let save = Task {
            await app.flush()
            ended.isSet = true
            changes.fire()
        }
        await changes.until { app.flushWaiters >= 1 || ended.isSet }
        #expect(app.flushWaiters == 1)
        #expect(!ended.isSet)
        let write = app.flushAfterLoad
        // The system's background time ran out (`BrowserSession.saveTabs` cancels its save). A save
        // that kept waiting would hold here until the suite's time limit, since the gate opens only
        // below.
        save.cancel()
        await changes.until { ended.isSet }
        #expect(ended.isSet)
        #expect(app.flushWaiters == 0)
        await gate.open()
        await load.value
        await write?.value
        let session = try await database.loadTabSession()
        #expect(Set(session.tabs.map(\.id)) == [kept, tab])
    }

    @Test func aFailedReadWritesNothing() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        _ = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        #expect(!app.isLoaded)
        _ = app.store.open(URL(string: "https://example.com/after"), in: window)
        await app.flush()
        try await database.writer.write { db in
            try db.execute(sql: #"DELETE FROM "\#(Schema.profile)" WHERE id = 'unreadable'"#)
        }
        let session = try await database.loadTabSession()
        #expect(session.tabs.map(\.id) == [kept], "the saved session was not replaced")
    }

    @Test func privateTabsComeBackAfterAFailedRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        let kept = SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private")!, title: "Private",
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
        #expect(await database.privateTabs.write([SavedPrivateWindow(id: UUID(), tabs: [kept])]))
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        await app.privateTabs.reading?.value
        #expect(app.store.tabs(in: window, private: true).map(\.id) == [kept.id])
    }

    @Test func aFailedReadStillEndsTheRestore() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let engine = EngineTabs(
            pool: WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil }), app: app,
            database: { database }, tabStates: nil
        )
        // With the saved tabs or, the read failed, without them (`isRestoreDone`).
        #expect(await engine.restoreSession() == nil)
        #expect(engine.isRestoreDone)
        #expect(!engine.isSessionLoaded)
    }

    @Test func aFailedReadIsReadAgainInTheForegroundAndTheLaunchsTabsAreWritten() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        let early = app.store.open(URL(string: "https://example.com/launch"), in: window)
        await app.load()
        #expect(!app.isLoaded)
        let later = app.store.open(URL(string: "https://example.com/after"), in: window)
        let closed = app.store.open(URL(string: "https://example.com/closed"), in: window)
        app.store.close(closed)
        try await makeSessionReadable(database)
        // Back in the foreground (`BrowserSession.retrySessionRead`).
        #expect(await app.retryLoad(), "this read brought the session in")
        #expect(app.isLoaded)
        #expect(await app.retryLoad() == false, "once in, it is not read again")
        // The store's own flush only waits for what is queued.
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, early, later])
        #expect(Set(saved.windows.flatMap(\.tabIDs)) == [kept, early, later])
        #expect(saved.recentlyClosed.flatMap { $0.tabs.map(\.entry.id) } == [closed], "a tab closed meanwhile stays reopenable")
    }

    @Test func leavingAfterAFailedReadReadsAgainAndWrites() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        #expect(!app.isLoaded)
        let later = app.store.open(URL(string: "https://example.com/after"), in: window)
        try await makeSessionReadable(database)
        // What leaving the app does (`BrowserSession.saveTabs`).
        await app.flush()
        #expect(app.isLoaded)
        let saved = try await database.loadTabSession()
        #expect(Set(saved.tabs.map(\.id)) == [kept, later])
    }

    @Test func aSessionReadLateReachesTheWindowWhoseRestoreEnded() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let engine = EngineTabs(
            pool: WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil }), app: app,
            database: { database }, tabStates: nil
        )
        #expect(await engine.restoreSession() == nil)
        #expect(!engine.isSessionLoaded)
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(engine.isSessionLoaded)
        #expect(engine.store.tabs[kept] != nil)
    }

    @Test func aWindowsTabsInAnotherProfileJoinTheSavedWindow() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        let work = try #require(app.store.addProfile(named: "Work"))
        let tab = app.store.open(URL(string: "https://example.com/work"), in: window, profile: work)
        try await makeSessionReadable(database)
        await app.retryLoad()
        await app.store.flush()
        let saved = try await database.loadTabSession()
        let savedWindow = try #require(saved.windows.first { $0.tabIDs.contains(kept) })
        #expect(savedWindow.tabIDs == [kept, tab], "in the saved window, in order, not moved to the first window")
        #expect(saved.tabs.first { $0.id == tab }?.profileID == work)
        #expect(saved.windows.count == 1)
    }

    @Test func tabsClosedWhileUnreadAreWrittenWithNoTabOpen() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        let savedWindow = try #require(try await database.loadTabSession().windows.first?.id)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        let closed = app.store.open(URL(string: "https://example.com/closed"), in: window)
        app.store.close(closed)
        try await makeSessionReadable(database)
        await app.retryLoad()
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(saved.tabs.map(\.id) == [kept])
        let batch = try #require(saved.recentlyClosed.last)
        #expect(batch.tabs.map(\.entry.id) == [closed], "written though no tab was open")
        #expect(batch.tabs.map(\.windowID) == [window], "it reopens in the window it closed in")
        #expect(saved.windows.map(\.id) == [window], "the saved window \(savedWindow) took the scene's window id")
    }

    @Test func aProfileMadeWhileUnreadWithASavedNameIsNumbered() async throws {
        let database = try AppDatabase.inMemory()
        let earlier = AppTabs(database: { database })
        _ = earlier.claim(saved: nil)
        await earlier.load()
        let savedWork = try #require(earlier.store.addProfile(named: "Work"))
        await earlier.flush()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        let work = try #require(app.store.addProfile(named: "Work"))
        let tab = app.store.open(URL(string: "https://example.com/work"), in: window, profile: work)
        try await makeSessionReadable(database)
        await app.retryLoad()
        await app.store.flush()
        let saved = try await database.loadTabSession()
        let names = Dictionary(uniqueKeysWithValues: saved.profiles.map { ($0.id, $0.name) })
        #expect(Set([names[savedWork], names[work]]) == ["Work", "Work 2"], "two profiles, two names")
        #expect(saved.tabs.first { $0.id == tab }?.profileID == work)
    }

    @Test func aWindowDiscardedWhileUnreadClosesTheSavedWindowItTook() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        // X takes the saved window at load; Y is a new window.
        let x = app.claim(saved: nil)
        let y = app.claim(saved: nil, isNew: true)
        app.sessionWindowIDs = { [y] }
        await app.load()
        #expect(!app.isLoaded)
        app.release(x)
        app.discard([x])
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(!saved.windows.flatMap(\.tabIDs).contains(kept), "the saved window X took closed, its tab not moved to Y")
        #expect(saved.recentlyClosed.flatMap { $0.tabs.map(\.entry.id) }.contains(kept))
    }

    @Test func aDiscardedWindowsSavedWindowIsTakenOnceOnALateRead() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        // Two scenes with no saved window: the first takes the saved one at load.
        let x = app.claim(saved: nil)
        let y = app.claim(saved: nil)
        app.sessionWindowIDs = { [y] }
        await app.load()
        app.release(x)
        app.discard([x])
        try await makeSessionReadable(database)
        await app.retryLoad()
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(!saved.windows.flatMap(\.tabIDs).contains(kept), "Y did not take the window X took")
        #expect(saved.recentlyClosed.flatMap { $0.tabs.map(\.entry.id) }.contains(kept))
    }

    @Test func privateTabsOfADiscardedWindowStayClosedOnALateRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        let savedWindow = try #require(try await database.loadTabSession().windows.first?.id)
        let kept = SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private")!, title: "Private",
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
        #expect(await database.privateTabs.write([SavedPrivateWindow(id: savedWindow, tabs: [kept])]))
        try await makeSessionUnreadable(database)
        // The private file's read is the second ask for the database.
        let gate = Gate()
        let asks = Counter()
        let app = AppTabs(database: {
            if await asks.next() == 2 { await gate.hold() }
            return database
        })
        let x = app.claim(saved: nil)
        let y = app.claim(saved: nil)
        app.sessionWindowIDs = { [y] }
        await app.load()
        await gate.waitForArrival()
        app.release(x)
        app.discard([x])
        do {
            try await makeSessionReadable(database)
        } catch {
            await gate.open()
            throw error
        }
        await app.retryLoad()
        #expect(app.isLoaded)
        await gate.open()
        await app.privateTabs.reading?.value
        #expect(app.store.tabs(in: y, private: true).isEmpty, "the closed window's private tabs stay closed")
    }

    @Test func aWindowMadeWhileUnreadIsNotTakenByAnotherOnALateRead() async throws {
        // Each in-memory window is added to the session as it is.
        let database = try AppDatabase.inMemory()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let x = app.claim(saved: nil)
        let y = app.claim(saved: nil)
        app.sessionWindowIDs = { [y] }
        await app.load()
        let closing = app.store.open(URL(string: "https://example.com/x"), in: x)
        let staying = app.store.open(URL(string: "https://example.com/y"), in: y)
        app.release(x)
        app.discard([x])
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.tabs(in: y).map(\.id) == [staying], "Y did not take the window X was added as")
        #expect(app.store.recentlyClosed.flatMap { $0.tabs.map(\.entry.id) }.contains(closing))
    }

    @Test func privateTabsReadWhileUnreadGoToTheWindowThatTookTheirsOnALateRead() async throws {
        let database = try AppDatabase.inMemory()
        let (a, b) = try await twoSavedWindows(in: database)
        let inA = privateTab("a"), inB = privateTab("b")
        #expect(await database.privateTabs.write([
            SavedPrivateWindow(id: a, tabs: [inA]), SavedPrivateWindow(id: b, tabs: [inB]),
        ]))
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let x = app.claim(saved: nil)
        let y = app.claim(saved: nil)
        app.sessionWindowIDs = { [y] }
        await app.load()
        await app.privateTabs.reading?.value
        try #require(Set(app.store.tabs(in: x, private: true).map(\.id)) == [inA.id, inB.id])
        app.release(x)
        app.discard([x])
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.tabs(in: y, private: true).map(\.id) == [inB.id], "B's private tab is Y's, not closed with X")
        #expect(app.store.tabs[inA.id] == nil, "A's private tab closed with X, which took A")
        // By the windows' ids now, so a relaunch brings it back in Y. The late read asked for a
        // save, held a moment (`scheduleSave`): wait for it, then for the write it started.
        await app.privateTabs.pendingSave?.value
        await app.privateTabs.lastWrite?.value
        guard case .windows(let written) = await database.privateTabs.read() else {
            Issue.record("the private tabs file was not read back")
            return
        }
        #expect(written.map(\.id) == [y])
        #expect(written.first?.tabs.map(\.id) == [inB.id])
    }

    @Test func aPrivateTabShownWhileUnreadStaysInItsWindowOnALateRead() async throws {
        let database = try AppDatabase.inMemory()
        let (a, b) = try await twoSavedWindows(in: database)
        let inA = privateTab("a"), inB = privateTab("b")
        #expect(await database.privateTabs.write([
            SavedPrivateWindow(id: a, tabs: [inA]), SavedPrivateWindow(id: b, tabs: [inB]),
        ]))
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let x = app.claim(saved: nil)
        let y = app.claim(saved: nil)
        app.sessionWindowIDs = { [x, y] }
        await app.load()
        await app.privateTabs.reading?.value
        // As `EngineTabs.tab` does; the user moves on.
        _ = try #require(app.privateTabs.takeRestoration(for: inB.id))
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.windowID(of: inB.id) == x, "a tab with its engine in X stays in X")
        #expect(app.store.windowID(of: inA.id) == x)
    }

    @Test func privateTabsKeepTheirOpenerAfterALateRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        let opener = app.store.open(URL(string: "https://example.com/a"), in: window, isPrivate: true)
        let child = app.store.open(URL(string: "https://example.com/b"), in: window, opener: opener)
        _ = app.store.open(URL(string: "https://example.com/c"), in: window, isPrivate: true)
        app.store.select(child)
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.selectedTabID(in: window) == child)
        app.store.close(child)
        #expect(app.store.selectedTabID(in: window) == opener, "closing the child returns to its opener")
    }

    @Test func emptyHalvesStayAsTheyWereAfterALateRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        // The first empty half is Plain's, the second the user's.
        _ = app.store.open(URL(string: "https://example.com/a"), in: window)
        app.store.split(window, showing: nil)
        let empty = app.store.open(in: window, inBackground: true)
        let page = app.store.open(URL(string: "https://example.com/b"), in: window, inBackground: true)
        app.store.pair(page, empty, focused: 1, in: window, show: true)
        let halves = app.store.emptyHalfTabIDs
        try #require(halves.count == 1 && !halves.contains(empty))
        try #require(app.store.window(window)?.panes == [page, empty])
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.emptyHalfTabIDs == halves, "the user's empty tab is no empty half; Plain's stays one")
    }

    @Test func theSavedWindowTakesTheScenesWindowIDOnALateRead() async throws {
        let database = try AppDatabase.inMemory()
        let kept = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        // While the session is unread the scene saves this window's id with itself each time the
        // app leaves (`SceneDelegate`).
        let window = app.claim(saved: nil)
        await app.load()
        let tab = app.store.open(URL(string: "https://example.com/after"), in: window)
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.resolved(window) == window, "the scene's window keeps its id")
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(saved.windows.map(\.id) == [window])
        #expect(saved.windows.first?.tabIDs == [kept, tab])
    }

    @Test func aFallbackTabStaysOneAfterALateRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        let fallback = app.store.openFallback(in: window, private: false)
        let privateFallback = app.store.openFallback(in: window, private: true)
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.isFallback(fallback))
        #expect(app.store.isFallback(privateFallback))
    }

    @Test func aProfileRenamedWhileUnreadKeepsItsNewName() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        _ = app.claim(saved: nil)
        await app.load()
        #expect(app.store.renameProfile(Profile.defaultID, to: "Home"))
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.store.profiles.first { $0.id == Profile.defaultID }?.name == "Home")
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(saved.profiles.first { $0.id == Profile.defaultID }?.name == "Home")
    }

    @Test func aSavedProfileNamedWhileUnreadKeepsItsNewName() async throws {
        let database = try AppDatabase.inMemory()
        let earlier = AppTabs(database: { database })
        _ = earlier.claim(saved: nil)
        await earlier.load()
        let work = try #require(earlier.store.addProfile(named: "Work"))
        let school = try #require(earlier.store.addProfile(named: "School"))
        await earlier.flush()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        _ = app.claim(saved: nil)
        await app.load()
        app.applyRemoteProfiles([Profile(id: work, name: "Office"), Profile(id: school, name: "Class")])
        #expect(app.store.renameProfile(school, to: "Study"))
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        let names = Dictionary(uniqueKeysWithValues: app.store.profiles.map { ($0.id, $0.name) })
        #expect(names[work] == "Office", "the synced name stays")
        #expect(names[school] == "Study", "the user's rename stays")
        await app.store.flush()
        let saved = try await database.loadTabSession()
        let savedNames = Dictionary(uniqueKeysWithValues: saved.profiles.map { ($0.id, $0.name) })
        #expect(savedNames[work] == "Office")
        #expect(savedNames[school] == "Study")
    }

    @Test func aSavedProfileNamedPersonalAgainWhileUnreadKeepsThatName() async throws {
        let database = try AppDatabase.inMemory()
        let earlier = AppTabs(database: { database })
        _ = earlier.claim(saved: nil)
        await earlier.load()
        #expect(earlier.store.renameProfile(Profile.defaultID, to: "Home"))
        await earlier.flush()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        _ = app.claim(saved: nil)
        await app.load()
        // The name the unread store already shows.
        app.applyRemoteProfiles([Profile(id: Profile.defaultID, name: "Personal")])
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.store.profiles.first { $0.id == Profile.defaultID }?.name == "Personal")
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(saved.profiles.first { $0.id == Profile.defaultID }?.name == "Personal")
    }

    @Test func aSavedProfileDeletedWhileUnreadStaysDeleted() async throws {
        let database = try AppDatabase.inMemory()
        let earlier = AppTabs(database: { database })
        let first = earlier.claim(saved: nil)
        await earlier.load()
        let work = try #require(earlier.store.addProfile(named: "Work"))
        let kept = earlier.store.open(URL(string: "https://example.com/personal"), in: first)
        let workTab = earlier.store.open(URL(string: "https://example.com/work"), in: first, profile: work)
        await earlier.flush()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        _ = app.claim(saved: nil)
        await app.load()
        app.applyRemoteProfiles([Profile(id: work, name: "Work")])
        app.store.deleteProfile(work)
        // Its data is owed too.
        let made = try #require(app.store.addProfile(named: "Trip"))
        app.store.deleteProfile(made)
        #expect(app.takeProfileDeletionsToFinish().isEmpty, "nothing is finished before the deletion can be written")
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.takeProfileDeletionsToFinish() == [work, made], "their data is owed once the session is in")
        #expect(app.takeProfileDeletionsToFinish().isEmpty, "once")
        #expect(app.store.profile(work) == nil, "the deleted profile does not come back")
        #expect(app.store.tabs[workTab] == nil, "nor its saved tab")
        #expect(app.store.tabs[kept] != nil)
        await app.store.flush()
        let saved = try await database.loadTabSession()
        #expect(!saved.profiles.contains { $0.id == work })
        #expect(!saved.tabs.contains { $0.id == workTab })
        #expect(saved.tabs.contains { $0.id == kept })
    }

    @Test func aProfileWhoseLateDeletionIsNotWrittenKeepsItsData() async throws {
        let database = try AppDatabase.inMemory()
        let earlier = AppTabs(database: { database })
        _ = earlier.claim(saved: nil)
        await earlier.load()
        let work = try #require(earlier.store.addProfile(named: "Work"))
        await earlier.flush()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let engine = EngineTabs(
            pool: WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil }), app: app,
            database: { database }, tabStates: nil
        )
        #expect(await engine.restoreSession() == nil)
        app.applyRemoteProfiles([Profile(id: work, name: "Work")])
        app.store.deleteProfile(work)
        try await makeSessionReadable(database)
        // The disk refuses the deletion's write.
        try await database.writer.write { db in
            try db.execute(sql: #"CREATE TRIGGER keepProfiles BEFORE DELETE ON "\#(Schema.profile)" BEGIN SELECT RAISE(ABORT, 'refused'); END"#)
        }
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.profile(work) == nil)
        // The database still lists it.
        let saved = try #require(await engine.savedProfileIDs())
        #expect(saved.contains(work), "a relaunch brings it back, so its data stays")
        #expect(await engine.isProfileDeletionSaved(work) == false)
        // As at launch; it still removes a profile's data that no list names.
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let location = ProfileDataLocation(directory: folder)
        let gone = ProfileID()
        _ = try await location.open(work)
        _ = try await location.open(gone)
        var keptWebsiteData: [ProfileID] = []
        await BrowserSession.removeDeletedProfilesData(
            tabs: engine, profileData: ProfileDatabases(main: { database }, location: location),
            websiteData: { keptWebsiteData = $0 }
        )
        let stored = Set(await location.storedProfiles())
        #expect(stored.contains(work), "its history stays")
        #expect(!stored.contains(gone), "the sweep ran")
        #expect(keptWebsiteData.contains(work), "its website data stays")
    }

    @Test func aProfileDeletedWhileUnreadThenSyncedBackStays() async throws {
        let database = try AppDatabase.inMemory()
        let earlier = AppTabs(database: { database })
        _ = earlier.claim(saved: nil)
        await earlier.load()
        let work = try #require(earlier.store.addProfile(named: "Work"))
        await earlier.flush()
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        _ = app.claim(saved: nil)
        await app.load()
        app.applyRemoteProfiles([Profile(id: work, name: "Work")])
        app.store.deleteProfile(work)
        app.applyRemoteProfiles([Profile(id: work, name: "Work")])
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.store.profile(work) != nil)
    }

    @Test func aPrivateSplitKeepsItsIdentityOnALateRead() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await savedTab(in: database)
        try await makeSessionUnreadable(database)
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        let left = app.store.open(URL(string: "https://example.com/a"), in: window, isPrivate: true)
        let right = app.store.open(URL(string: "https://example.com/b"), in: window, isPrivate: true)
        #expect(app.store.pair(left, right, focused: 0, in: window, show: false))
        // The menu opened on the split holds its id (`separateSplit`, `swapSplit`).
        let split = try #require(app.store.window(window)?.split(of: left))
        try await makeSessionReadable(database)
        await app.retryLoad()
        #expect(app.isLoaded)
        #expect(app.store.window(window)?.split(of: left)?.id == split.id, "the menu's split is still this one")
        app.store.separate(split.id, in: window)
        #expect(app.store.window(window)?.split(of: left) == nil, "Separate Tabs from that menu works")
    }

    /// Before the save started (`cancelInTheWait` false) or once it waits for its write (true).
    @Test(arguments: [false, true])
    func aSaveWhoseTimeRanOutStopsWaitingForASlowWrite(cancelInTheWait: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let app = AppTabs(database: { database })
        let window = app.claim(saved: nil)
        await app.load()
        #expect(app.isLoaded)
        // As a slow disk.
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (arrived: CheckedContinuation<Void, Never>) in
            Task.detached {
                _ = try? await database.writer.write { _ in
                    arrived.resume()
                    release.wait()
                }
            }
        }
        let tab = app.store.open(URL(string: "https://example.com/slow"), in: window)
        let changes = Changes()
        app.onWriteStart = changes.fire
        let ended = Flag()
        let save = Task {
            await app.flush()
            ended.isSet = true
            changes.fire()
        }
        if cancelInTheWait {
            // One main actor: the test runs again only once the save is suspended in its wait.
            let started = await changes.until { app.lastWrite != nil || ended.isSet }
            #expect(started && app.lastWrite != nil && !ended.isSet, "the save waits for its write")
        }
        save.cancel()
        await changes.until { ended.isSet }
        #expect(ended.isSet, "the save stops waiting")
        release.signal()
        let write = try #require(app.lastWrite, "the save started a write")
        await write.value
        let session = try await database.loadTabSession()
        #expect(session.tabs.map(\.id) == [tab], "the write still lands")
    }

    @Test func aPrivateSaveWhoseTimeRanOutStopsWaitingForASlowWrite() async throws {
        let database = try AppDatabase.inMemory()
        // The first ask for the database is the read, the next the write.
        let gate = Gate()
        let asks = Counter()
        let keeper = PrivateTabsKeeper(database: {
            if await asks.next() > 1 { await gate.hold() }
            return database
        })
        let opened = SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private")!, title: "Private",
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
        keeper.snapshot = { _ in [SavedPrivateWindow(id: UUID(), tabs: [opened])] }
        keeper.load()
        await keeper.reading?.value
        let changes = Changes()
        let ended = Flag()
        let save = Task {
            await keeper.saveNow()
            ended.isSet = true
            changes.fire()
        }
        await gate.waitForArrival()
        save.cancel()
        await changes.until { ended.isSet }
        #expect(ended.isSet, "the save stops waiting for the write")
        await gate.open()
        await keeper.lastWrite?.value
        guard case .windows(let saved) = await database.privateTabs.read() else {
            Issue.record("the private tabs file was not read back")
            return
        }
        #expect(saved.flatMap(\.tabs).map(\.id) == [opened.id], "the write still went")
    }

    @Test func leavingWhileThePrivateReadIsGoingWritesOnceItIsIn() async throws {
        let database = try AppDatabase.inMemory()
        let gate = Gate()
        let keeper = PrivateTabsKeeper(database: {
            await gate.hold()
            return database
        })
        let opened = SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private")!, title: "Private",
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
        let window = SavedPrivateWindow(id: UUID(), tabs: [opened])
        keeper.snapshot = { _ in [window] }
        let changes = Changes()
        keeper.onReadWaitersChange = changes.fire
        keeper.load()
        await gate.waitForArrival()
        let ended = Flag()
        let save = Task {
            await keeper.saveNow()
            ended.isSet = true
            changes.fire()
        }
        await changes.until { keeper.isSaveWaitingForRead || ended.isSet }
        #expect(keeper.isSaveWaitingForRead)
        await gate.open()
        await changes.until { ended.isSet }
        #expect(ended.isSet, "the save returns once the read is in and its write done")
        guard case .windows(let saved) = await database.privateTabs.read() else {
            Issue.record("the private tabs file was not read back")
            return
        }
        #expect(saved.flatMap(\.tabs).map(\.id) == [opened.id])
    }

    @Test func aPrivateSaveWhoseTimeRanOutStopsWaitingForTheRead() async throws {
        let database = try AppDatabase.inMemory()
        let gate = Gate()
        let keeper = PrivateTabsKeeper(database: {
            await gate.hold()
            return database
        })
        let changes = Changes()
        keeper.onReadWaitersChange = changes.fire
        keeper.load()
        await gate.waitForArrival()
        // Each save stops when its time runs out. One that kept waiting would hold here until the
        // suite's time limit, since the gate opens only below.
        for _ in 0..<3 {
            let ended = Flag()
            let save = Task {
                await keeper.saveNow()
                ended.isSet = true
                changes.fire()
            }
            await changes.until { keeper.isSaveWaitingForRead || ended.isSet }
            #expect(keeper.isSaveWaitingForRead)
            save.cancel()
            await changes.until { ended.isSet }
            #expect(ended.isSet)
            #expect(!keeper.isSaveWaitingForRead)
        }
        await gate.open()
        await keeper.reading?.value
    }

    private func makeSessionUnreadable(_ database: AppDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(sql: #"INSERT INTO "\#(Schema.profile)" (id, name, position) VALUES ('unreadable', 'X', 99)"#)
        }
        await #expect(throws: (any Error).self) { try await database.loadTabSession() }
    }

    private func privateTab(_ name: String) -> SavedPrivateTab {
        SavedPrivateTab(
            id: UUID(), url: URL(string: "https://example.com/private-\(name)")!, title: name,
            createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2), interactionState: nil
        )
    }

    private func twoSavedWindows(in database: AppDatabase) async throws -> (WindowID, WindowID) {
        let earlier = AppTabs(database: { database })
        let first = earlier.claim(saved: nil)
        await earlier.load()
        let second = earlier.claim(saved: nil, isNew: true)
        earlier.store.open(URL(string: "https://example.com/first"), in: first)
        earlier.store.open(URL(string: "https://example.com/second"), in: second)
        await earlier.flush()
        let saved = try await database.loadTabSession()
        try #require(saved.windows.map(\.id) == [first, second] && saved.windows.allSatisfy { $0.tabIDs.count == 1 })
        return (first, second)
    }

    private func makeSessionReadable(_ database: AppDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(sql: #"DELETE FROM "\#(Schema.profile)" WHERE id = 'unreadable'"#)
        }
        _ = try await database.loadTabSession()
    }

    private func savedTab(in database: AppDatabase) async throws -> TabID {
        let earlier = AppTabs(database: { database })
        let window = earlier.claim(saved: nil)
        await earlier.load()
        let tab = earlier.store.open(URL(string: "https://example.com/saved"), in: window)
        await earlier.flush()
        let saved = try await database.loadTabSession()
        try #require(saved.tabs.map(\.id) == [tab])
        return tab
    }
}

@MainActor private final class Flag {
    var isSet = false
}

/// The code under test calls `fire` each time what a test waits on may have changed; `until` checks
/// its condition then, never on a timer. All on the main actor, so a change can't land between the
/// check and the wait. A condition that never comes ends the wait at `hangGuard`.
@MainActor private final class Changes {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// A guard left from an earlier wait finds a newer one and does nothing.
    private var wait = 0
    private var timedOutWait = -1

    func fire() {
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// False, with a recorded issue, when the guard ran out.
    @discardableResult
    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        wait += 1
        let this = wait
        var hangCheck: DispatchWorkItem?
        defer { hangCheck?.cancel() }
        while !condition(), timedOutWait != this {
            if hangCheck == nil {
                let check = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.wait == this else { return }
                        self.timedOutWait = this
                        self.fire()
                    }
                }
                hangCheck = check
                DispatchQueue.main.asyncAfter(deadline: .now() + hangGuard, execute: check)
            }
            await withCheckedContinuation { waiters.append($0) }
        }
        if condition() { return true }
        Issue.record("waited \(hangGuard) for a change that never came", sourceLocation: sourceLocation)
        return false
    }
}

/// A pass returns as soon as the event comes, so this costs nothing then (docs/testing.md, "Writing
/// tests that survive load").
private let hangGuard: DispatchTimeInterval = .seconds(30)


private actor Counter {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private actor Gate {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        if isOpen { return }
        for arrival in arrivals { arrival.resume() }
        arrivals = []
        await withCheckedContinuation { held.append($0) }
    }

    func waitForArrival() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in held { waiter.resume() }
        held = []
    }
}
#endif
