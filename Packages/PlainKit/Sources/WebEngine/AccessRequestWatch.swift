#if canImport(UIKit)
import BrowserCore
import WebKit

/// Hears a page ask for the camera, microphone or location while iOS has that feature off for
/// Plain, so the shell can say why.
///
/// WebKit denies such a request before it reaches Plain's `WKUIDelegate`, so the only way to know a
/// site asked is to wrap the calls. The script has to run in the page's own world to see them, so
/// it is installed only while a feature is off. A page that posts on its own can only make Plain
/// say once what is already true (`SystemAccessNoticeMemory`).
enum AccessRequestWatch {
    static let handlerName = "plainAccess"
    /// Finds the script among a controller's scripts.
    static let marker = "/* plain-access-watch */"

    /// The features a page's request can need that are off now.
    @MainActor
    static func watched(by monitor: SystemAccessMonitor) -> Set<SystemFeature> {
        Set([SystemFeature.camera, .microphone, .location].filter { monitor.access($0).isBlocked })
    }

    static func isWatchScript(_ script: WKUserScript) -> Bool {
        script.source.hasPrefix(marker)
    }

    /// Posts every feature the call needs; the pool keeps those that are off
    /// (`pageAskedForSwitchedOff`).
    static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    /// Idempotent, so it can also run in the documents already open when a feature goes off. The
    /// handler is looked up at each call, so a wrapper outliving it posts nothing.
    static let source = """
        \(marker)
        (() => {
          const mark = Symbol.for('plainAccessWatch');
          const post = (features) => {
            if (!features.length) return;
            try { window.webkit.messageHandlers.\(handlerName).postMessage(features); } catch (e) {}
          };
          const wrap = (target, name, needs) => {
            const original = target && target[name];
            if (typeof original !== 'function' || original[mark]) return;
            const wrapped = { [name](...args) { post(needs(args)); return original.apply(this, args); } }[name];
            wrapped[mark] = true;
            try { Object.defineProperty(target, name, { value: wrapped, writable: true, configurable: true }); } catch (e) {}
          };
          // The prototypes, never the instances: a property set on a DOM wrapper is lost when
          // JavaScriptCore remakes the wrapper (docs/research/notes.md, WebKit).
          if (window.MediaDevices) {
            wrap(MediaDevices.prototype, 'getUserMedia', (args) => {
              const wants = args[0] || {};
              return [].concat(wants.video ? ['camera'] : [], wants.audio ? ['microphone'] : []);
            });
          }
          if (window.Geolocation) {
            for (const name of ['getCurrentPosition', 'watchPosition']) wrap(Geolocation.prototype, name, () => ['location']);
          }
        })();
        """

    final class Handler: NSObject, WKScriptMessageHandler {
        private weak var tab: Tab?

        init(tab: Tab) {
            self.tab = tab
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let names = message.body as? [String], let tab, let pool = tab.pool else { return }
            // Only what a page can ask for: a post of "photos" must not reach Save Image's line.
            let askable: Set<SystemFeature> = [.camera, .microphone, .location]
            let features = names.prefix(4).compactMap(SystemFeature.init(rawValue:)).filter(askable.contains)
            pool.pageAskedForSwitchedOff(features, in: tab)
        }
    }
}
#endif
