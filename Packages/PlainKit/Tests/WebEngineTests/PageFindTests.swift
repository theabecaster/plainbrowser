#if canImport(UIKit)
import Foundation
import Testing
import WebKit
@testable import WebEngine

/// Find on Page's list of results (`PageFind`): the words around each match.
@Suite(.serialized) @MainActor
struct PageFindTests {
    @Test func contextDropsTheBlocksOwnNumberOrBullet() async throws {
        let harness = try await Harness(route: FindPages.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/numbered", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))

        let result = await PageFind.find("paper", in: webView)
        #expect(result.matches.map(\.before) == [
            "", // 3 Papermaking (a list item's number)
            "", // 2.1 Paper mills (a heading's number)
            "", // 1. Paper pulp
            "", // • Paper rags
            "2024 was a year of ", // a paragraph's leading number is a word
            "", // "1. " with its dot is a list number anywhere
            "Costs 3 ", // a number inside the text stays
        ])
        #expect(result.matches.first?.after == "making")
    }
}

/// Pages for these tests; the rest come from `Pages`.
enum FindPages {
    @Sendable static func route(_ request: TestServer.Request) -> TestServer.Response {
        switch request.path {
        case "/numbered":
            return .html(Pages.page(title: "Numbered", body: """
                <ul><li><span class=num>3</span> <span>Papermaking</span></li></ul>
                <h2>2.1 Paper mills</h2>
                <ol><li>1. Paper pulp</li><li>\u{2022} Paper rags</li></ol>
                <p>2024 was a year of paper.</p>
                <p>1. Paper in a numbered paragraph.</p>
                <p>Costs 3 paper cranes.</p>
                """))
        default:
            return Pages.route(request)
        }
    }
}
#endif
