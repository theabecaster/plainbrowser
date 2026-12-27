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
        let said = AsyncStream<String>.makeStream()
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let word = message.body as? String { said.continuation.yield(word) }
        }
    }

    @Test(arguments: [
        ("<input>", true), ("<textarea></textarea>", true), ("<div contenteditable>a</div>", true),
        ("<div tabindex=0 data-closed></div>", true), ("<x-box data-closed></x-box>", true), ("<section data-closed></section>", true),
        ("<input type=date>", true), ("<select><option>a</select>", false), ("<input type=checkbox>", false), ("<a href=#a>a</a>", false), ("<button>a</button>", false),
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
        configuration.userContentController.addUserScript(WKUserScript(source: """
            (() => {
              let target = document.body.firstElementChild || document.body;
              if (target.hasAttribute('data-closed')) {
                const inside = document.createElement('input');
                target.attachShadow({ mode: 'closed' }).append(inside);
                target = inside;
              }
              target.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true }));
              webkit.messageHandlers.\(UserScripts.subframePressHandlerName).postMessage('end');
            })();
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 300), configuration: configuration)
        webView.loadHTMLString("<!doctype html><body>" + html, baseURL: nil)
        var said: [String] = []
        for await word in words.said.stream {
            if word == "end" { break }
            said.append(word)
        }
        #expect(said == (isField ? ["field"] : []))
        withExtendedLifetime(webView) {}
    }

    /// Asked, not told: a field that left the page without a word has no keys, and a frame's are not known.
    @Test func whetherAFieldHasTheKeysNow() async throws {
        let configuration = WKWebViewConfiguration(), words = Words()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(words, name: UserScripts.subframePressHandlerName)
        configuration.userContentController.addUserScript(WKUserScript(
            source: UserScripts.subframePressSource(allowsSynthetic: true), injectionTime: .atDocumentStart, forMainFrameOnly: false
        ))
        configuration.userContentController.addUserScript(WKUserScript(
            source: "webkit.messageHandlers.\(UserScripts.subframePressHandlerName).postMessage('end')",
            injectionTime: .atDocumentEnd, forMainFrameOnly: true
        ))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 300), configuration: configuration)
        webView.loadHTMLString("<!doctype html><body><input><button>a</button><iframe srcdoc='a'></iframe>", baseURL: nil)
        for await word in words.said.stream where word == "end" { break }
        func says(after change: String) async throws -> String? {
            try await webView.callAsyncJavaScript(change + "; return String(plainFieldHasKeys())", contentWorld: .page) as? String
        }
        #expect(try await says(after: "") == "false")
        #expect(try await says(after: "document.querySelector('button').focus()") == "false")
        #expect(try await says(after: "document.querySelector('iframe').focus()") == "null")
        #expect(try await says(after: "document.querySelector('input').focus()") == "true")
        #expect(try await says(after: "document.querySelector('input').remove()") == "false")
    }
}
#endif
