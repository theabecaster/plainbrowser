#if canImport(UIKit)
import Darwin
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// TEMPORARY: the picture after Stop, and a first page whose process dies.
@Suite(.serialized) @MainActor
struct TmpStopProbeTests {
    @Test func picture() async throws {
        let harness = try await StopTests.harness()
        defer { harness.cleanUp() }
        let (tab, webView) = try await StopTests.onItsWay(harness, otherSite: true)
        _ = try await harness.evaluate("scrollTo(0, 0); 0", in: tab)
        let pid = webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0
        guard pid > 0 else { return print("OUT no process") }
        _ = Darwin.kill(pid, SIGKILL)
        try await waitUntil("gone") { (webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0) == 0 }
        tab.stopLoading()
        try await waitUntil("free") { !webView.isLoading }
        let image = try await webView.takeSnapshot(configuration: nil)
        print("OUT size \(image.size) requests \(harness.server.requests.map(\.path))")
        print("PNG " + (image.jpegData(compressionQuality: 0.6)?.base64EncodedString() ?? ""))
    }

    @Test func firstPage() async throws {
        let harness = try await StopTests.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        tab.load(harness.server.url("/slow"))
        try await waitUntil("asked") { StopTests.count("/slow", harness) == 1 }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let own = webView.value(forKey: "_webProcessIdentifier") as? Int32 ?? 0
        let coming = webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0
        print("OUT first: own \(own > 0), provisional \(coming > 0)")
        _ = Darwin.kill(coming > 0 ? coming : own, SIGKILL)
        tab.stopLoading()
        let end = Date() + 4
        try await waitUntil("time") { Date() > end }
        print("OUT first after Stop: url \(tab.url?.path() ?? "nil") loading \(tab.isLoading) web loading \(webView.isLoading) error \(tab.loadError != nil) asked \(harness.server.requests.map(\.path))")
    }
}
#endif
