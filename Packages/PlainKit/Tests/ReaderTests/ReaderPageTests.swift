// The reader page's template, escaping and content security policy: Foundation only, so these run
// in `swift test` on macOS as well as on the simulator. Loading the page is ReaderRendererTests.
import Foundation
@testable import Reader
import Testing

@Suite struct ReaderPageTests {
    @Test func escapesTextAndKeepsContent() async throws {
        let article = ReaderArticle(
            title: "Fish & <Chips> {{content}}",
            byline: "  By\n   Ana \"A\" Ruiz ",
            siteName: "The <Site>",
            contentHTML: "<p>Body {{title}}</p>",
            textLength: 9,
            lang: "en\" onload=\"x",
            dir: "RTL",
            url: URL(string: "https://www.example.com/a")
        )
        let page = try await ReaderRenderer().page(for: article)
        #expect(page.contains("<h1>Fish &amp; &lt;Chips&gt; {{content}}</h1>"))
        #expect(page.contains(#"<span class="site" translate="no">The &lt;Site&gt;</span> · By Ana &quot;A&quot; Ruiz"#))
        #expect(page.contains("<p>Body {{title}}</p>"))
        #expect(page.contains(#"<html lang="" dir="rtl" class="">"#))
        #expect(page.contains("Content-Security-Policy"))
    }

    @Test func fallsBackToTheHostAndDropsADuplicateByline() async throws {
        let article = ReaderArticle(
            title: "T", byline: "example.com", contentHTML: "<p>x</p>", textLength: 1,
            url: URL(string: "https://www.example.com/a"))
        let page = try await ReaderRenderer().page(for: article)
        #expect(page.contains(#"<p class="meta"><span class="site" translate="no">example.com</span></p>"#))
    }

    /// The eyebrow sits over the title and the dek under it, escaped like every text value.
    @Test func rendersTheEyebrowAndDekInTheHeader() async throws {
        let article = ReaderArticle(
            title: "T", contentHTML: "<p>x</p>", textLength: 1, eyebrow: "Biz & IT", dek: "A <short> summary.")
        let page = try await ReaderRenderer().page(for: article)
        #expect(page.contains(#"<p class="eyebrow">Biz &amp; IT</p>\#n<h1>T</h1>\#n<p class="dek">A &lt;short&gt; summary.</p>"#))
        let plain = try await ReaderRenderer().page(for: ReaderArticle(title: "T", contentHTML: "<p>x</p>", textLength: 1))
        #expect(!plain.contains("eyebrow") && !plain.contains(#"class="dek""#))
    }

    @Test func cspBlocksBaseFormsAndScripts() {
        let csp = ReaderRenderer.contentSecurityPolicy
        for directive in ["default-src 'none'", "base-uri 'none'", "form-action 'none'"] {
            #expect(csp.contains(directive))
        }
        #expect(!csp.contains("script-src"))
        #expect(ReaderRenderer.isReaderURL(URL(string: "plain-reader://article/x")))
        #expect(!ReaderRenderer.isReaderURL(URL(string: "https://example.com")))
    }
}
