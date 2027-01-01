#if canImport(UIKit)
import BrowserCore
import UIKit
import WebKit

/// What page appearance is doing on a tab's current document, toward `Tab.pageTheme`. The shell
/// offers the suggestion on `.available` (docs/state-rules.md).
public enum DarkPagesState: String, Sendable, Equatable {
    /// Not a web page, or still deciding.
    case inactive
    /// The page already shows that way by the site's own design (or asked to be left alone, or is
    /// dark for what it shows: a player, a map).
    case native
    /// Plain darkens a light page, or lightens a dark one.
    case converted
    /// The page could be converted, and the user chose Off for this site.
    case offForSite = "off"
    /// The page could be converted, and nothing is chosen (Off by default).
    case available

    public var page: DarkPagesPage {
        switch self {
        case .inactive, .native: .none
        case .converted: .converted
        case .offForSite: .off
        case .available: .available
        }
    }
}

/// The default page appearance and each site's own. The engine builds each page's script from
/// `choices`, so it must answer from memory, complete at launch, with writes behind it.
public protocol PageAppearanceStore: AnyObject {
    var choices: PageAppearanceChoices { get }
    /// Nil: the site follows the default.
    func setAppearance(_ appearance: PageAppearance?, forSite site: String)
}

/// For tests and previews.
public final class InMemoryPageAppearanceStore: PageAppearanceStore {
    public var choices: PageAppearanceChoices

    public init(defaultAppearance: PageAppearance? = FixedChoices.defaultPageAppearance) {
        choices = PageAppearanceChoices(defaultAppearance: defaultAppearance)
    }

    public func setAppearance(_ appearance: PageAppearance?, forSite site: String) {
        choices.sites[site] = appearance
    }
}

/// A private session's choices over the persistent ones: reads fall through, the session's own
/// choices stay in memory. It never changes the default.
final class LayeredPageAppearanceStore: PageAppearanceStore {
    private let base: any PageAppearanceStore
    private var own: [String: PageAppearance?] = [:]

    init(base: any PageAppearanceStore) {
        self.base = base
    }

    var choices: PageAppearanceChoices {
        var choices = base.choices
        for (site, appearance) in own { choices.sites[site] = appearance }
        return choices
    }

    func setAppearance(_ appearance: PageAppearance?, forSite site: String) {
        own[site] = .some(appearance)
    }
}

/// Page appearance's engine: where the user chose Dark, a page without a dark design of its own is
/// darkened; where they chose Light, a page made only in dark is lightened, mirrored. The text
/// below describes Dark.
///
/// One user script per page, main frame only, at document start, in the engine's content world (the
/// page can't see or undo it); same-origin frames get it on request (`frameScript`). A site with a
/// dark design is left alone: a `color-scheme` that includes dark (or `only light`, a site's way of
/// saying "never darken me"), `prefers-color-scheme: dark` rules in the style sheets it can read,
/// or a background that is not light.
///
/// While the page has not been judged yet, a guard keeps its background dark, so it never flashes
/// white. Where the choice doesn't apply nothing of Plain's touches the page: after load, one
/// sliced check says whether the page could use it. The script follows `prefers-color-scheme` live,
/// with no reload.
enum DarkPages {
    /// The script posts `DarkPagesState` raw values to it.
    static let handlerName = "plainDarkPages"

    /// The area past a converted page's edges when the page doesn't say its own: white as Dark
    /// turns it, black as Light turns it, so overscroll matches the page.
    static func overscrollColor(toward theme: PageAppearance) -> UIColor {
        theme == .light ? UIColor(white: 240 / 255, alpha: 1) : UIColor(white: 24 / 255, alpha: 1)
    }

    static func userScript(choices: PageAppearanceChoices) -> WKUserScript {
        WKUserScript(
            source: source(choices: choices), injectionTime: .atDocumentStart, forMainFrameOnly: true,
            in: UserScripts.world
        )
    }

    /// So the pool can tell the script from the others.
    private static let marker = "// Plain dark pages"

    static func isDarkPagesScript(_ script: WKUserScript) -> Bool {
        script.source.hasPrefix(marker)
    }

    /// Tells the page's script its site's choice now, then waits two animation frames so the change
    /// is on screen, and answers with the document's token (nil without an engine). For
    /// `callAsyncJavaScript`.
    static func setChoiceBody(_ appearance: PageAppearance, isOwn: Bool) -> String {
        """
        const engine = globalThis.__plainDarkPages;
        if (!engine) return null;
        engine.setChoice('\(appearance.rawValue)', \(isOwn));
        await new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)));
        return engine.doc;
        """
    }

    /// The same without waiting, for pages off screen.
    static func setChoiceSource(_ appearance: PageAppearance, isOwn: Bool) -> String {
        "globalThis.__plainDarkPages && globalThis.__plainDarkPages.setChoice('\(appearance.rawValue)', \(isOwn));"
    }

    /// Asks a page shown as made to check itself again: its address changed without a new document.
    static let recheckSource = "globalThis.__plainDarkPages && globalThis.__plainDarkPages.recheck();"

    static func source(choices: PageAppearanceChoices) -> String {
        let sites = choices.sites.sorted { $0.key < $1.key }
            .map { "[\(jsString($0.key)),'\($0.value.rawValue)']" }.joined(separator: ",")
        // In a frame the engine runs only when the top page's engine is reachable: same origin,
        // same world. It follows the top page's choice (TOP). Only HTML documents: an image or a
        // PDF shows in WebKit's own viewer.
        return """
            \(marker)
            (() => {
              if (!/^https?:$/.test(location.protocol) || globalThis.__plainDarkPages) return;
              if (document.contentType && !/html/i.test(document.contentType)) return;
              let TOP = null;
              if (window !== window.top) {
                try { TOP = window.top.__plainDarkPages || null; } catch (e) {}
                if (!TOP) return;
              }
              const DEFAULT = '\((choices.defaultAppearance ?? .off).rawValue)';
              const SITES = new Map([\(sites)]);
              \(engineConstants)
              \(engineBody)
            })();
            """
    }

    /// Every frame gets this one-line check at document start, not the engine: a frame of another
    /// origin can't reach the top page and stops at once, so ad and video frames cost nothing. A
    /// same-origin frame asks the app for the engine (`frameRequest`), and holds its background in
    /// the converted color meanwhile. The top page asks again for frames that were there before it
    /// was converted.
    static let frameScript = WKUserScript(
        source: """
            // Plain dark frames
            (() => {
              if (window === window.top || !/^https?:$/.test(location.protocol)) return;
              let top = null;
              try { top = window.top.__plainDarkPages || null; } catch (e) {}
              if (!top) return;
              let asked = false;
              const ask = () => {
                if (asked || globalThis.__plainDarkPages) return;
                asked = true;
                try { webkit.messageHandlers.\(handlerName).postMessage({ \(frameRequest): true }); } catch (e) {}
              };
              globalThis.__plainDarkFrame = ask;
              if (!top.framesWanted) return;
              const guard = new CSSStyleSheet();
              guard.replaceSync('html, body { background-color: ' + top.guardColor + ' !important; }');
              document.adoptedStyleSheets = [...document.adoptedStyleSheets, guard];
              globalThis.__plainDarkFrameGuard = guard;
              ask();
            })();
            """,
        injectionTime: .atDocumentStart, forMainFrameOnly: false, in: UserScripts.world
    )

    static let frameRequest = "frame"

    private static func jsString(_ text: String) -> String {
        let escaped = text.unicodeScalars.map { scalar -> String in
            switch scalar {
            case "\\": return "\\\\"
            case "\"": return "\\\""
            default:
                return scalar.isASCII && scalar.value >= 0x20 ? String(scalar) : String(format: "\\u%04x", scalar.value)
            }
        }.joined()
        return "\"\(escaped)\""
    }
}
#endif
