#if canImport(UIKit)
import Darwin
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// TEMPORARY: what gets a tab out of a load whose own process died before it began.
@Suite(.serialized) @MainActor
struct TmpStopProbeTests {
    @Test(arguments: ["nothing", "load+stop", "load,started,stop", "go to item", "reload", "load b", "link", "back", "close"])
    func out(_ way: String) async throws {
        let harness = try await StopTests.harness()
        defer { harness.cleanUp() }
        let (tab, webView) = try await StopTests.onItsWay(harness, otherSite: true)
        let coming = webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0
        guard coming > 0 else { return print("OUT \(way): no process of its own") }
        #expect(Darwin.kill(coming, SIGKILL) == 0)
        try await waitUntil("gone") { (webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0) == 0 }
        func wait(_ seconds: Double) async throws {
            let end = Date() + seconds
            try await waitUntil("time") { Date() > end }
        }
        func line(_ when: String) async {
            let page = try? await webView.evaluateJavaScript(
                "document.title + ' marker ' + window.marker + ' text ' + (document.getElementById('t') || {}).value + ' y ' + scrollY") as? String
            print("OUT \(way) \(when): tab \(tab.url?.path() ?? "nil") loading \(tab.isLoading), web \(webView.url?.path() ?? "nil") loading \(webView.isLoading), "
                + "provisional \(harness.pool.slot(for: tab)?.isNavigationProvisional == true), item \(webView.backForwardList.currentItem?.url.path() ?? "nil") "
                + "back \(webView.canGoBack), page [\(page ?? "no answer")], asked \(harness.server.requests.map(\.path))")
        }
        try await wait(1)
        await line("hung")
        let field = harness.server.url("/field")
        switch way {
        case "load+stop":
            webView.load(URLRequest(url: field))
            webView.stopLoading()
        case "load,started,stop":
            let before = harness.pool.slot(for: tab)?.provisionalNavigation
            webView.load(URLRequest(url: field))
            try? await waitUntil("started", timeout: .seconds(3)) { harness.pool.slot(for: tab)?.provisionalNavigation !== before }
            webView.stopLoading()
        case "go to item":
            if let item = webView.backForwardList.currentItem { webView.go(to: item) }
        case "reload": webView.reload()
        case "load b": tab.load(harness.server.url("/b"))
        case "link": _ = try await harness.evaluate("document.getElementById('l').click(); 0", in: tab)
        case "back": tab.goBack()
        case "close": harness.pool.close(tab)
        default: break
        }
        try await wait(0.5)
        await line("0.5 s")
        try await wait(4)
        await line("4.5 s")
        if way == "nothing" {
            tab.stopLoading()
            try await wait(2)
            await line("after Stop")
        }
        print("OUT \(way): live web views \(harness.pool.liveWebViewCount)")
    }
}
#endif
