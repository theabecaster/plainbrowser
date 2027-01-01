import BrowserCore
import FeatureUI
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
@testable import WebEngine
import XCTest

/// A page's question that ends with no tap on it is a no for that once, and leaves nothing behind.
/// Hosted: UIKit finishes a presentation only in a running app's scene.
@MainActor
final class UnansweredQuestionTests: XCTestCase {
    private let site = "https://meet.example"
    private var browser: BrowserViewController!
    private var window: UIWindow!
    private var tab: Tab!

    private func open(isPrivate: Bool = false) async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = BrowserWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        // As the app's own: only the window holds the navigation controller.
        let navigation = UINavigationController(rootViewController: browser)
        navigation.setNavigationBarHidden(true, animated: false)
        window.rootViewController = navigation
        window.isHidden = false
        _ = await session.tabs.restoreSession()
        browser.tabsUI.isLaunchDone = true
        // Never locked: a private tab's question is what is checked.
        stores.privateLock.hasPrivatePages = { false }
        tab = session.tabs.newTab(url: try XCTUnwrap(URL(string: "https://meet.example.invalid/")), isPrivate: isPrivate)
        browser.show(tab)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        (browser, window, tab) = (nil, nil, nil)
    }

    private func ask() -> Task<Bool, Never> {
        let pool = browser.session.pool, site = site, tab = tab!
        return Task { await pool.decide([.motion], site: site, for: tab) }
    }

    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        let limit = ContinuousClock.now + .seconds(20)
        while !done(), ContinuousClock.now < limit {
            await withCheckedContinuation { next in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { next.resume() }
            }
        }
        XCTAssertTrue(done(), what, line: line)
    }

    private var question: UIAlertController? {
        let top = browser.navigationController?.presentedViewController as? UIAlertController
        return top.flatMap { $0.isBeingPresented || $0.isBeingDismissed ? nil : $0 }
    }

    private func tap(_ title: String) throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let alert = try XCTUnwrap(question)
        let action = try XCTUnwrap(alert.actions.first { $0.title == title })
        let handler = try XCTUnwrap(action.value(forKey: "handler"))
        unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
        alert.presentingViewController?.dismiss(animated: false)
    }

    /// What the store keeps.
    private func kept() async -> [SitePermission: Bool] {
        await browser.session.pool.siteChoices(for: tab).permissions.answers(forSite: site)
    }

    func testALinkThatArrivesOverTheQuestionAnswersNothing() async throws {
        try await checkALinkThatArrives(isPrivate: false)
    }

    func testALinkThatArrivesOverAPrivateQuestionAnswersNothing() async throws {
        try await checkALinkThatArrives(isPrivate: true)
    }

    private func checkALinkThatArrives(isPrivate: Bool) async throws {
        try await open(isPrivate: isPrivate)
        let asked = ask()
        await wait("the question") { question != nil }
        browser.open(externalURL: try XCTUnwrap(URL(string: "https://arrived.example.invalid/")), cause: .user)
        let allowed = await asked.value
        XCTAssertFalse(allowed, "the page gets its refusal")
        var answers = await kept()
        XCTAssertEqual(answers, [:])
        XCTAssertFalse(browser.currentTab === tab, "the link's page is in front")
        let fromBehind = await ask().value
        XCTAssertFalse(fromBehind, "a page out of sight does not ask")

        // Back on its page, the site may ask again.
        await wait("the question is gone") { browser.navigationController?.presentedViewController == nil }
        browser.show(tab)
        let again = ask()
        await wait("the question again") { question != nil }
        try tap("Allow")
        let allowedNow = await again.value
        XCTAssertTrue(allowedNow)
        answers = await kept()
        XCTAssertEqual(answers, [.motion: true])
    }

    /// Another site in the page asked too, and its question waited for the first.
    func testAQuestionInLineDoesNotOpenOverTheLinksPage() async throws {
        try await open()
        let first = ask()
        await wait("the question") { question != nil }
        let pool = browser.session.pool, tab = tab!
        let second = Task { await pool.decide([.motion], site: "https://frame.example", for: tab) }
        await wait("the second in line") { browser.engineUI.prompts.hasWaiting }
        browser.open(externalURL: try XCTUnwrap(URL(string: "https://arrived.example.invalid/")), cause: .user)
        let answers = await (first.value, second.value)
        XCTAssertFalse(answers.0)
        XCTAssertFalse(answers.1)
        await wait("nothing over the link's page") { browser.navigationController?.presentedViewController == nil }
        let kept = await pool.siteChoices(for: tab).permissions.answers(forSite: "https://frame.example")
        XCTAssertEqual(kept, [:])
    }

    func testATapOnDontAllowIsKept() async throws {
        try await open()
        let asked = ask()
        await wait("the question") { question != nil }
        try tap("Don't Allow")
        let allowed = await asked.value
        XCTAssertFalse(allowed)
        let answers = await kept()
        XCTAssertEqual(answers, [.motion: false])
    }

    func testTheWindowGoesWithTheQuestionUp() async throws {
        try await open()
        var allowed: Bool?
        let asked = ask()
        Task { allowed = await asked.value }
        await wait("the question") { question != nil }
        window.isHidden = true
        window.rootViewController = nil
        await wait("the page is not left waiting") { allowed != nil }
        XCTAssertEqual(allowed, false)
        let answers = await kept()
        XCTAssertEqual(answers, [:])
    }
}
