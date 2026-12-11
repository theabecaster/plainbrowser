#if canImport(UIKit)
import BrowserCore
import Foundation
import Storage
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Logins survive the end of WebKit's network process (docs/decisions.md, "Logins survive the app
/// being ended"). WebKit keeps session cookies (no expiry, as most sign-ins use) in that process's
/// memory only, so each path below signed the user out before `SessionCookieKeeper`: the app ended
/// and launched again, the processes ended while the app was in the background, a discarded tab
/// restored after them, and a saved (archived) tab reopened in a new launch.
///
/// `/set` sets the session cookie `sid=abc`; `/who` (never cached) shows the cookies it got as its
/// title, "none" without any. Each store is a persistent one of its own, as the app's is.
@Suite(.serialized) @MainActor
struct SessionCookieTests {
    @MainActor final class Setup {
        let server: TestServer
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-cookies-\(UUID().uuidString)")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 780))
        let host = FakeHost()
        private var storeIDs: [UUID] = []

        init() async throws {
            server = try await TestServer { request in
                switch request.path {
                case "/set":
                    return .html("<title>Set</title><h1>Set</h1>", headers: ["Set-Cookie": "sid=abc; Path=/", "Cache-Control": "no-store"])
                case "/who":
                    let cookie = request.headers["cookie"] ?? "none"
                    return .html("<title>\(cookie)</title><h1>Who</h1>", headers: ["Cache-Control": "no-store"])
                default:
                    return .notFound
                }
            }
            window.isHidden = false
            window.addSubview(container)
        }

        var vaultFile: URL { directory.appending(path: "SessionCookies/default.cookies") }

        /// A persistent store no other test or launch uses: a network process session of its own,
        /// so it starts with no session cookies, as after a relaunch.
        func makeStore() -> WKWebsiteDataStore {
            let id = UUID()
            storeIDs.append(id)
            return WKWebsiteDataStore(forIdentifier: id)
        }

        /// `saveDelay`: long by default, so only the test that wants a save after a change gets one.
        func makeKeeper(for store: WKWebsiteDataStore, saveDelay: Duration = .seconds(60)) -> SessionCookieKeeper {
            SessionCookieKeeper(
                store: store, vault: SessionCookieVault(fileURL: vaultFile), observesApp: false,
                saveDelay: saveDelay, isProtectedDataAvailable: { true }
            )
        }

        func makePool(store: WKWebsiteDataStore, keeper: SessionCookieKeeper?, tabStates: Bool = false) -> WebViewPool {
            let pool = WebViewPool(
                dataStore: store,
                tabStates: tabStates ? TabStateStore(directory: directory.appending(path: "TabStates")) : nil,
                thumbnailDirectory: directory.appending(path: "Thumbnails-\(UUID().uuidString)"),
                downloadDirectory: directory.appending(path: "Downloads"),
                sessionCookies: { $0 === store ? keeper : nil }
            )
            pool.host = host
            host.pool = pool
            return pool
        }

        /// Signs in: `/set`, then `/who` shows the cookie.
        func signIn(_ tab: Tab) async throws {
            tab.load(server.url("/set"))
            try await waitUntil("set") { tab.title == "Set" && !tab.isLoading }
            tab.load(server.url("/who"))
            try await waitUntil("signed in") { tab.title == "sid=abc" && !tab.isLoading }
        }

        func cleanUp() async {
            server.stop()
            window.isHidden = true
            try? FileManager.default.removeItem(at: directory)
            for id in storeIDs { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
        }
    }

    /// Leaves the store as iOS ending WebKit's network process does: no session cookie (the marker
    /// included) and no sessionStorage, both of which live only in that process's memory
    /// (measured in the simulator: a SIGKILL of the Networking process lost exactly these). Not a
    /// real kill: one network process serves every store of the test process, so ending it would
    /// break the other suites' pages; and after WebKit's own `_terminateNetworkProcess` the
    /// session cookies were still there (measured), which a kill never leaves.
    private func endNetworkProcess(of store: WKWebsiteDataStore) async throws {
        for cookie in await store.httpCookieStore.allCookies() where cookie.isSessionOnly {
            await store.httpCookieStore.deleteCookie(cookie)
        }
        await store.removeData(ofTypes: [WKWebsiteDataTypeSessionStorage], modifiedSince: .distantPast)
    }

    /// Ends the page's WebContent process (WebKit SPI, tests only) and waits until the pool has
    /// seen it.
    private func endWebContentProcess(of tab: Tab, in pool: WebViewPool) async throws {
        let webView = try #require(pool.existingWebView(for: tab))
        let selector = NSSelectorFromString("_killWebContentProcessAndResetState")
        try #require(webView.responds(to: selector), "WebKit has no _killWebContentProcessAndResetState")
        webView.perform(selector)
        try await waitUntil("crash seen") { pool.slot(for: tab)?.needsReload == true }
    }

    private func savedCookies(_ setup: Setup) async -> [SavedCookie] {
        guard case .cookies(let cookies) = await SessionCookieVault(fileURL: setup.vaultFile).read() else { return [] }
        return cookies
    }

    @Test func aLaunchAfterTheAppEndedComesBackSignedIn() async throws {
        let setup = try await Setup()
        let first = setup.makeStore()
        let keeper = setup.makeKeeper(for: first)
        let pool = setup.makePool(store: first, keeper: keeper)
        let tab = pool.makeTab()
        pool.attach(tab, to: setup.container)
        try await setup.signIn(tab)
        await keeper.save()
        #expect(await savedCookies(setup).map(\.name).contains("sid"))

        // The next launch: a new network process, whose store has no session cookies. Its first
        // load goes out at once; it must wait for the saved cookies.
        let second = setup.makeStore()
        let relaunched = setup.makePool(store: second, keeper: setup.makeKeeper(for: second))
        let again = relaunched.makeTab()
        relaunched.attach(again, to: setup.container)
        again.load(setup.server.url("/who"))
        try await waitUntil("signed in after the relaunch") { again.title == "sid=abc" && !again.isLoading }
        await setup.cleanUp()
    }

    @Test func processesEndedInTheBackgroundComeBackSignedIn() async throws {
        let setup = try await Setup()
        let store = setup.makeStore()
        let keeper = setup.makeKeeper(for: store)
        // Tab states on, as in the app: the save as the app leaves keeps the page's sessionStorage.
        let pool = setup.makePool(store: store, keeper: keeper, tabStates: true)
        let tab = pool.makeTab()
        pool.attach(tab, to: setup.container)
        try await setup.signIn(tab)

        let webView = try #require(pool.existingWebView(for: tab))
        _ = try await webView.evaluateJavaScript("sessionStorage.setItem('k', 'kept'); 0")

        // The app leaves (the saves), then iOS ends the page's and the network process, whose
        // memory held the session cookie and the page's sessionStorage.
        pool.applicationWillResignActive()
        await pool.saveAllTabs()
        await keeper.save()
        try await endNetworkProcess(of: store)
        try await endWebContentProcess(of: tab, in: pool)

        // The return: the keeper checks, the pool reloads the page once the cookies are back.
        let before = setup.server.requests.count
        keeper.check()
        pool.applicationDidBecomeActive()
        try await waitUntil("reloaded") { setup.server.requests.dropFirst(before).contains { $0.path == "/who" } }
        let reload = try #require(setup.server.requests.dropFirst(before).first { $0.path == "/who" })
        #expect(reload.headers["cookie"] == "sid=abc", "the reload went out signed in")
        try await waitUntil("reloaded page") { tab.title == "sid=abc" && !tab.isLoading }
        #expect(keeper.restores == 1)
        #expect(keeper.lastCheckFoundLoss)
        let kept = try await pool.existingWebView(for: tab)?.evaluateJavaScript("sessionStorage.getItem('k') || 'none'") as? String
        #expect(kept == "kept", "the page's sessionStorage came back with it")
        await setup.cleanUp()
    }

    @Test func aDiscardedTabRestoresSignedInAfterTheNetworkProcessEnded() async throws {
        let setup = try await Setup()
        let store = setup.makeStore()
        let keeper = setup.makeKeeper(for: store)
        let pool = setup.makePool(store: store, keeper: keeper)
        let tab = pool.makeTab()
        pool.attach(tab, to: setup.container)
        try await setup.signIn(tab)

        // Memory pressure: the tab is discarded and the network process ended with it.
        pool.detach(tab)
        await keeper.save()
        pool.handleMemoryWarning()
        try await waitUntil("discarded") { tab.tier == .discarded }
        try await endNetworkProcess(of: store)

        keeper.check()
        pool.attach(tab, to: setup.container)
        try await waitUntil("restored signed in") { tab.title == "sid=abc" && !tab.isLoading && tab.tier == .live }
        await setup.cleanUp()
    }

    @Test func anArchivedTabReopensSignedInInANewLaunch() async throws {
        let setup = try await Setup()
        let first = setup.makeStore()
        let keeper = setup.makeKeeper(for: first)
        let pool = setup.makePool(store: first, keeper: keeper, tabStates: true)
        let tab = pool.makeTab()
        pool.attach(tab, to: setup.container)
        try await setup.signIn(tab)
        await pool.saveAllTabs()
        await keeper.save()

        // A later launch reopens it from its saved state (the archive, Reopen Closed Tab).
        let second = setup.makeStore()
        let relaunched = setup.makePool(store: second, keeper: setup.makeKeeper(for: second), tabStates: true)
        // Saved under another title, so the wait sees the page's own once it has loaded.
        let reopened = relaunched.makeSavedTab(id: tab.id, url: tab.url, title: "Saved")
        relaunched.attach(reopened, to: setup.container)
        try await waitUntil("reopened signed in") { reopened.title == "sid=abc" && !reopened.isLoading }
        let webView = try #require(relaunched.existingWebView(for: reopened))
        #expect(webView.backForwardList.backList.count == 1, "the history came back with it")
        await setup.cleanUp()
    }

    @Test func aSignOutOrAClearIsNeverUndone() async throws {
        let setup = try await Setup()
        let store = setup.makeStore()
        let keeper = setup.makeKeeper(for: store, saveDelay: .milliseconds(200))
        let pool = setup.makePool(store: store, keeper: keeper)
        let tab = pool.makeTab()
        pool.attach(tab, to: setup.container)
        try await setup.signIn(tab)
        await keeper.save()

        // The site signs out (deletes its cookie) while WebKit's process lives: the marker is still
        // there, so nothing is put back.
        for cookie in await store.httpCookieStore.allCookies() where cookie.name == "sid" {
            await store.httpCookieStore.deleteCookie(cookie)
        }
        await keeper.check().value
        tab.load(setup.server.url("/who"))
        try await waitUntil("signed out") { tab.title == "none" && !tab.isLoading }
        #expect(keeper.restores == 0)

        // The change reaches the file by itself (`saveDelay`), so when the network process then
        // ends, before the app ever left, the sign-out still stands.
        var saved = await savedCookies(setup).map(\.name)
        for _ in 0..<50 where saved.contains("sid") {
            try await Task.sleep(for: .milliseconds(100))
            saved = await savedCookies(setup).map(\.name)
        }
        #expect(!saved.contains("sid"))
        try await endNetworkProcess(of: store)
        await keeper.check().value
        tab.load(setup.server.url("/who"))
        try await waitUntil("still signed out") { tab.title == "none" && !tab.isLoading }

        // Clear History and Data: the saved cookies go while the store's are removed.
        try await setup.signIn(tab)
        await keeper.save()
        await keeper.forget {
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
        try await endNetworkProcess(of: store)
        await keeper.check().value
        tab.load(setup.server.url("/who"))
        try await waitUntil("cleared") { tab.title == "none" && !tab.isLoading }
        #expect(await savedCookies(setup).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: setup.vaultFile.path))
        await setup.cleanUp()
    }

    @Test func privateTabsAreNeverSaved() async throws {
        let setup = try await Setup()
        let store = setup.makeStore()
        let keeper = setup.makeKeeper(for: store)
        let pool = setup.makePool(store: store, keeper: keeper)
        #expect(pool.cookieKeeper(isPrivate: true, profile: Profile.defaultID) == nil)
        let tab = pool.makeTab(isPrivate: true)
        pool.attach(tab, to: setup.container)
        try await setup.signIn(tab)
        await keeper.save()
        #expect(await savedCookies(setup).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: setup.vaultFile.path))
        await setup.cleanUp()
    }

    @Test func theVaultKeepsOnlySessionCookiesAndDropsALateSave() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "plain-vault-\(UUID().uuidString)/v.cookies")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let session = try #require(HTTPCookie(properties: [
            .name: "sid", .value: "abc", .domain: ".example.com", .path: "/", .secure: "TRUE",
            HTTPCookiePropertyKey("HttpOnly"): "TRUE", .sameSitePolicy: "lax",
        ]))
        let persistent = try #require(HTTPCookie(properties: [
            .name: "p", .value: "1", .domain: "example.com", .path: "/", .maximumAge: "3600",
        ]))
        // A cookie with an expiry is kept too (WebKit writes those to disk only now and then),
        // with its expiry; an expired one is not.
        let kept = try #require(SavedCookie(persistent))
        #expect(kept.expires != nil && kept.cookie?.isSessionOnly == false)
        let expired = try #require(HTTPCookie(properties: [
            .name: "old", .value: "1", .domain: "example.com", .path: "/", .expires: Date(timeIntervalSinceNow: -60),
        ]))
        #expect(SavedCookie(expired) == nil)
        let saved = try #require(SavedCookie(session))
        let back = try #require(saved.cookie)
        #expect(back.name == "sid" && back.value == "abc" && back.domain == ".example.com" && back.path == "/")
        #expect(back.isSecure && back.isHTTPOnly && back.isSessionOnly && back.sameSitePolicy == .sameSiteLax)

        let vault = SessionCookieVault(fileURL: file)
        let epoch = await vault.epoch
        #expect(await vault.write([saved], epoch: epoch))
        #expect(await vault.read() == .cookies([saved]))
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // A save that read the cookies before a clear never writes them back.
        await vault.remove()
        #expect(await vault.write([saved], epoch: epoch) == false)
        #expect(await vault.read() == .cookies([]))
    }
}
#endif
