#if canImport(UIKit)
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// What the page script calls a field (frameless mode shows the site's address before anything is
/// typed). The events are the page's own: a web view in a test host never has the keys.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct FieldFocusTests {
    private final class Words: NSObject, WKScriptMessageHandler {
        var said: [String] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let word = message.body as? String { said.append(word) }
        }
    }

    @Test(arguments: [
        ("<input>", true), ("<textarea></textarea>", true), ("<div contenteditable>a</div>", true),
        ("<div tabindex=0 data-closed></div>", true), ("<x-box data-closed></x-box>", true), ("<section data-closed></section>", true),
        ("<input type=checkbox>", false), ("<a href=#a>a</a>", false), ("<button>a</button>", false),
        ("<div tabindex=0 role=button>a</div>", false), ("<x-button role=button>a</x-button>", false),
        ("<main tabindex=-1>a</main>", false), ("<pre tabindex=0>a</pre>", false), ("", false),
    ])
    func whatCountsAsAField(html: String, isField: Bool) async throws {
        let configuration = WKWebViewConfiguration(), words = Words()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(words, name: UserScripts.subframePressHandlerName)
        configuration.userContentController.addUserScript(WKUserScript(
            source: UserScripts.subframePressSource(allowsSynthetic: true), injectionTime: .atDocumentStart, forMainFrameOnly: false
        ))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 300), configuration: configuration)
        webView.loadHTMLString("<!doctype html><body>" + html, baseURL: nil)
        while webView.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await webView.callAsyncJavaScript("""
            let target = document.body.firstElementChild || document.body;
            if (target.hasAttribute('data-closed')) {
              const inside = document.createElement('input');
              target.attachShadow({ mode: 'closed' }).append(inside);
              target = inside;
            }
            target.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true }));
            """, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(50))
        #expect(words.said == (isField ? ["field"] : []))
    }
}
#endif
