#if canImport(UIKit) && DEBUG
import BrowserCore
@testable import FeatureUI
import Foundation
import PlainSQLite
@testable import ShellUI
@testable import Storage
import Testing
import UIKit
@testable import WebEngine

/// An open More sheet copies and shares the page it names, whatever the tab under it has moved on to
/// (docs/state-rules.md §4).
@MainActor @Suite(.serialized, .ownMessages, .timeLimit(.minutes(2))) struct PageSheetPageTests {
    private let named = URL(string: "https://named.example/a")!
    private let after = URL(string: "https://after.example/b")!

    private func withPage(_ body: (BrowserViewController, Tab, AppDatabase) async throws -> Void) async throws {
        let model = MessagesEntry.debugModelOverride
        MessagesEntry.debugModelOverride = MessagesFixtureModel(.standard)
        defer { MessagesEntry.debugModelOverride = model }
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        await data.attach(database)
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        defer {
            browser.sheetUI.driver.stop()
            browser.pill.textField.resignFirstResponder()
            browser.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        _ = await session.tabs.restoreSession()
        // No load goes out: the test says what the tab shows.
        let tab = session.tabs.newTab()
        browser.show(tab)
        browser.endAddressEditing()
        tab.url = named
        tab.title = "Named"
        try await body(browser, tab, database)
    }

    private func redirect(_ tab: Tab) {
        tab.url = after
        tab.title = "After"
    }

    /// As a tap on More does.
    private func openSheet(_ browser: BrowserViewController) async -> PageSheetController? {
        browser.showPageSheet()
        while browser.pageSheet == nil { await turn() }
        browser.pageSheet?.loadViewIfNeeded()
        return browser.pageSheet
    }

    private func turn() async {
        await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { next.resume() }
        }
    }

    private func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        return view.subviews.lazy.compactMap { self.button(identifier, in: $0) }.first
    }

    /// A chip that is alone is a row.
    private func chip(_ identifier: String, in model: PageSheetModel) -> UIAction? {
        let actions = model.rows.flatMap { row -> [UIAction] in
            switch row {
            case .chips(let chips): chips.compactMap { $0 as? UIAction }
            case .action(let action, _): [action]
            case .menu: []
            }
        }
        return actions.first { $0.accessibilityIdentifier == identifier }
    }

    /// What the share sheet was given. The system puts its sheet up some turns after it is asked to.
    private func shared(_ browser: BrowserViewController) async throws -> (page: PageShareItem, homeScreen: HomeScreenItem?) {
        let end = ContinuousClock.now + .seconds(15)
        while browser.presentedViewController == nil, ContinuousClock.now < end { await turn() }
        let sheet = try #require(browser.presentedViewController as? UIActivityViewController)
        try #require(sheet.responds(to: Selector(("activityItems"))))
        let items = try #require(sheet.value(forKey: "activityItems") as? [Any])
        let page = try #require(items.lazy.compactMap { $0 as? PageShareItem }.first)
        return (page, items.lazy.compactMap { $0 as? HomeScreenItem }.first)
    }

    @Test func copyLinkCopiesThePageTheSheetNames() async throws {
        try await withPage { browser, tab, _ in
            let sheet = try #require(await openSheet(browser))
            redirect(tab)
            try #require(button("menu.copyLink", in: sheet.view)).sendActions(for: .primaryActionTriggered)
            #expect(browser.focusUI.copiedLink.offer(excluding: nil)?.url == named)

            sheet.reload()
            try #require(button("menu.copyLink", in: sheet.view)).sendActions(for: .primaryActionTriggered)
            #expect(browser.focusUI.copiedLink.offer(excluding: nil)?.url == after, "a rebuilt sheet names the page it was rebuilt for")
        }
    }

    @Test func shareSharesThePageTheSheetNames() async throws {
        try await withPage { browser, tab, _ in
            let share = try #require(browser.pageSheetModel(marks: nil).tiles.last)
            redirect(tab)
            share.performWithSender(nil, target: nil)
            let shared = try await shared(browser)
            #expect(shared.page.url == named)
            #expect(shared.page.title == "Named")
            #expect(shared.homeScreen?.url == named)
            #expect(shared.homeScreen?.title == "Named")
        }
    }

    /// The sheet may open before the page has said its title.
    @Test func aTitleThatCameInSinceGoesWithItsPage() async throws {
        try await withPage { browser, tab, _ in
            tab.title = ""
            let share = try #require(browser.pageSheetModel(marks: nil).tiles.last)
            tab.title = "Named"
            share.performWithSender(nil, target: nil)
            #expect(try await shared(browser).page.title == "Named")
        }
    }

    @Test func aFailedPageSharesTheAddressThatWasTried() async throws {
        try await withPage { browser, tab, _ in
            let tried = URL(string: "https://tried.example/")!
            tab.loadError = LoadError(NSError(
                domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [NSURLErrorFailingURLErrorKey: tried]
            ))
            let share = try #require(browser.pageSheetModel(marks: nil).tiles.last)
            tab.loadError = nil
            redirect(tab)
            share.performWithSender(nil, target: nil)
            let shared = try await shared(browser)
            #expect(shared.page.url == tried)
            #expect(shared.page.title == nil, "the title is the page's before")
        }
    }

    /// Until the load commits, the tab's title is the page's before.
    @Test func aPageStillOnItsWayIsNotSharedUnderAnotherPagesTitle() async throws {
        try await withPage { browser, tab, _ in
            tab.title = "Before"
            tab.uncommittedFrom = .some(URL(string: "https://before.example/")!)
            let share = try #require(browser.pageSheetModel(marks: nil).tiles.last)
            redirect(tab)
            share.performWithSender(nil, target: nil)
            let shared = try await shared(browser)
            #expect(shared.page.url == named)
            #expect(shared.page.title == nil)
        }
    }

    /// An icon is a lasting trace.
    @Test func aPrivatePageStaysPrivateOnceAnotherTabShows() async throws {
        try await withPage { browser, regular, _ in
            let tab = browser.session.tabs.newTab(isPrivate: true)
            browser.show(tab)
            browser.endAddressEditing()
            tab.url = after
            let share = try #require(browser.pageSheetModel(marks: nil).tiles.last)
            browser.show(regular)
            share.performWithSender(nil, target: nil)
            let shared = try await shared(browser)
            #expect(shared.page.url == after)
            #expect(shared.homeScreen == nil)
        }
    }

    @Test func readLaterKeepsThePageTheSheetNames() async throws {
        try await withPage { browser, tab, database in
            _ = await openSheet(browser)
            let save = try #require(chip("menu.readLater", in: browser.pageSheetModel(marks: browser.lastPageMarks)))
            redirect(tab)
            save.performWithSender(nil, target: nil)
            while try await database.readingList().isEmpty { await Task.yield() }
            let saved = try await database.readingList()
            #expect(saved.map(\.url) == [named])
            #expect(saved.first?.title == "Named")
        }
    }

    @Test func sendInPlainSendsThePageTheSheetNames() async throws {
        try await withPage { browser, tab, _ in
            let send = try #require(chip("menu.sendInPlain", in: browser.pageSheetModel(marks: nil)))
            redirect(tab)
            send.performWithSender(nil, target: nil)
            let host = try #require(browser.presentedViewController)
            let page = try #require(Self.find(SendPageView.self, in: host))
            #expect(page.url == named)
            #expect(page.title == "Named")
        }
    }

    private func trackers(_ name: String, on page: URL) -> PageTrackers {
        var trackers = PageTrackers()
        trackers.add([BlockedTracker(tracker: name, host: "cdn." + name)], onPageHost: page.host() ?? "")
        return trackers
    }

    private func privacyReport(in browser: BrowserViewController) -> UIAction? {
        func find(_ elements: [UIMenuElement]) -> UIAction? {
            elements.lazy.compactMap { element in
                if let menu = element as? UIMenu { return find(menu.children) }
                return (element as? UIAction).flatMap { $0.accessibilityIdentifier == "menu.privacyReport" ? $0 : nil }
            }.first
        }
        return find(browser.pageSheetModel(marks: nil).rows.flatMap { row -> [UIMenuElement] in
            if case .menu(let menu) = row { return [menu] }
            return []
        })
    }

    @Test func thePrivacyReportNamesThePageItsTrackersWereBlockedOn() async throws {
        try await withPage { browser, tab, _ in
            tab.blockedTrackers = trackers("first.example", on: named)
            let item = try #require(privacyReport(in: browser))
            redirect(tab)
            tab.blockedTrackers = trackers("second.example", on: after)
            item.performWithSender(nil, target: nil)
            let host = try #require(browser.presentedViewController)
            let report = try #require(Self.find(PageTrackersReport.self, in: host))
            #expect(report.site == "named.example")
            #expect(report.trackers.map(\.tracker) == ["first.example"])
        }
    }

    /// The tab holds the trackers of the page before: of another site, or another page of the same one.
    @Test(arguments: ["https://after.example/b", "https://named.example/b"])
    func thePrivacyReportIsNotOfferedForAPageThatHasNotCommitted(next: String) async throws {
        try await withPage { browser, tab, _ in
            let next = try #require(URL(string: next))
            tab.blockedTrackers = trackers("first.example", on: named)
            #expect(privacyReport(in: browser) != nil)
            tab.uncommittedFrom = .some(named)
            tab.url = next
            #expect(privacyReport(in: browser) == nil, "on its way")
            tab.uncommittedFrom = nil
            tab.loadError = LoadError(NSError(
                domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [NSURLErrorFailingURLErrorKey: next]
            ))
            #expect(privacyReport(in: browser) == nil, "failed")
            tab.loadError = nil
            tab.blockedTrackers = trackers("second.example", on: next)
            #expect(privacyReport(in: browser) != nil)
        }
    }

    @Test func aRebuiltSheetNeverTakesAnotherPagesMarks() async throws {
        try await withPage { browser, tab, database in
            try await database.addFavorite(url: named, title: "Named")
            let sheet = try #require(await openSheet(browser))
            #expect(button("menu.favorite", in: sheet.view)?.accessibilityTraits.contains(.selected) == true)
            redirect(tab)
            sheet.reload()
            #expect(button("menu.copyLink", in: sheet.view) != nil)
            #expect(button("menu.favorite", in: sheet.view) == nil, "not known for this address")
            #expect(button("menu.readLater", in: sheet.view) == nil)
        }
    }

    @Test func marksThatCannotBeReadOfferNothing() async throws {
        try await withPage { browser, _, database in
            try await database.writer.write { db in try db.execute(sql: "DROP TABLE \"\(Schema.readingListItem)\"") }
            let sheet = try #require(await openSheet(browser))
            #expect(button("menu.copyLink", in: sheet.view) != nil)
            #expect(button("menu.favorite", in: sheet.view) == nil)
            #expect(button("menu.readLater", in: sheet.view) == nil)
        }
    }

    /// A hosting controller doesn't give its root view without its full type.
    private static func find<T>(_ type: T.Type, in value: Any, depth: Int = 8) -> T? {
        if let found = value as? T { return found }
        guard depth > 0 else { return nil }
        var mirror: Mirror? = Mirror(reflecting: value)
        while let current = mirror {
            for child in current.children {
                if let found = find(type, in: child.value, depth: depth - 1) { return found }
            }
            mirror = current.superclassMirror
        }
        return nil
    }
}
#endif
