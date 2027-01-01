import BrowserCore
import Foundation
import os
import PerfSignposts
import WebKit

/// Read on every page's first message, so it answers from memory: load the stored list after launch
/// and write changes behind it.
public protocol SiteCookieBannersStore: AnyObject {
    var offSites: Set<String> { get }
    func setCookieBannersOff(_ off: Bool, forSite site: String)
}

/// The default until Storage provides a persistent store, and the store for private tabs.
public final class InMemorySiteCookieBannersStore: SiteCookieBannersStore {
    public private(set) var offSites: Set<String> = []
    private let base: (any SiteCookieBannersStore)?
    private var own: [String: Bool] = [:]

    /// `base` is read through, with this store's own choices on top (private tabs).
    public init(base: (any SiteCookieBannersStore)? = nil) {
        self.base = base
        offSites = base?.offSites ?? []
    }

    private func recompute() {
        var sites = base?.offSites ?? []
        for (site, off) in own {
            if off { sites.insert(site) } else { sites.remove(site) }
        }
        offSites = sites
    }

    public func setCookieBannersOff(_ off: Bool, forSite site: String) {
        own[site] = off
        recompute()
    }

    /// The base store changed (private tabs see regular choices they have not overridden).
    func baseDidChange() {
        recompute()
    }
}

/// Answers cookie consent banners, rejecting where the banner allows it (docs/decisions.md, "Cookie
/// banners"). The engine is DuckDuckGo's autoconsent (MPL-2.0), built by tools/autoconsent. It runs
/// in Plain's own content world, so pages can't see it:
/// - **Main frames** get a small probe at document start, not the 129 KB engine, whose parsing
///   would slow every page. Only a site with a rule of its own, or a sign of a consent manager,
///   brings the engine.
/// - **The engine** gets the generic rules plus the site-specific ones that match the page, matched
///   here off the main thread, so a page never parses rules it can't use.
/// - **Subframes** get a one-line script that reports the frame's address. Only a frame a rule
///   targets gets the engine.
/// - **Eval steps** (a few rules call a consent manager's own JavaScript API) run in the asking
///   frame's page world, wrapped so they only ever return a Boolean.
/// - **Loop guard:** a site whose banner comes back after every answer is left alone in that tab
///   for the rest of the launch (`FixedChoices.cookieBannerLoopLimit`).
///
/// The EasyList Cookie List hides banners this engine has no rule for. A banner it hides first is
/// left unanswered, which for consent means "no".
@MainActor
public final class CookieBanners {
    /// The message handler both scripts post to.
    static let handlerName = "plainCookieBanners"
    static let world = WKContentWorld.world(name: "PlainCookieBanners")

    /// True: rejected or dismissed by the rules; false: the engine gave up. For tests and logs.
    public var onAnswered: ((WKWebView, Bool) -> Void)?
    /// Every message the engine sends, by type, for tests.
    var onMessage: ((String, [String: Any]) -> Void)?

    private let store: any SiteCookieBannersStore
    private var privateStore: InMemorySiteCookieBannersStore?
    private let resourceDirectory: URL?
    private let logger = Logger(subsystem: Signposts.subsystem, category: "cookieBanners")
    private var resources: Resources?
    private var prepareTask: Task<Void, Never>?
    /// `prepare()` finished (with or without the resources).
    private var isPrepared = false
    /// Controllers made before the resources were read; they get the scripts when they are.
    private let waiting = NSHashTable<WKUserContentController>.weakObjects()
    /// A handler can be added to a controller only once.
    private let installed = NSHashTable<WKUserContentController>.weakObjects()
    /// For the loop guard; gone with the web view.
    private let loops = NSMapTable<WKWebView, LoopState>.weakToStrongObjects()

    private final class LoopState {
        var answers: [String: [ContinuousClock.Instant]] = [:]
        var looping: Set<String> = []
    }
    private lazy var handler = MessageHandler(owner: self)

    struct Resources: Sendable {
        let engine: String
        let rules: CookieBannerRules
    }

    /// The probe for main frames, made once the resources are read.
    private var probeScript: WKUserScript?

    /// `resourceDirectory` holds `autoconsent.js` and `rules.json`; the bundle by default.
    public init(store: any SiteCookieBannersStore = InMemorySiteCookieBannersStore(), resourceDirectory: URL? = nil) {
        self.store = store
        self.resourceDirectory = resourceDirectory
    }

    /// The engine and rules built by tools/autoconsent, in the package's resources.
    nonisolated static var bundledDirectory: URL? {
        Bundle.module.resourceURL?.appending(path: "CookieBanners")
    }

    /// Call once after the first frame. Controllers made meanwhile get the scripts then.
    public func prepare() async {
        if prepareTask == nil {
            let directory = resourceDirectory ?? Self.bundledDirectory
            prepareTask = Task { [weak self] in
                let interval = Signposts.signposter.beginInterval(Signposts.cookieBannersPrepare)
                let loaded = await Task.detached(priority: .utility) { () -> Resources? in
                    guard let directory, FixedChoices.cookieBannersHandled else { return nil }
                    return try? Resources(
                        engine: String(contentsOf: directory.appending(path: "autoconsent.js"), encoding: .utf8),
                        rules: CookieBannerRules(directory: directory)
                    )
                }.value
                Signposts.signposter.endInterval(Signposts.cookieBannersPrepare, interval)
                guard let self else { return }
                self.isPrepared = true
                if loaded == nil { self.logger.error("cookie banner resources missing") }
                self.resources = loaded
                self.probeScript = loaded.map { _ in Self.probe }
                for controller in self.waiting.allObjects { self.install(in: controller) }
                self.waiting.removeAllObjects()
            }
        }
        await prepareTask?.value
    }

    /// A controller made before `prepare()` finished gets the scripts when it does.
    public func install(in controller: WKUserContentController) {
        guard !installed.contains(controller) else { return }
        guard let probeScript else {
            if !isPrepared { waiting.add(controller) }
            return
        }
        installed.add(controller)
        controller.addScriptMessageHandler(handler, contentWorld: Self.world, name: Self.handlerName)
        controller.addUserScript(probeScript)
        controller.addUserScript(Self.frameScript)
    }

    /// A page's resource from one of these, or a subdomain, means a banner is likely.
    static let consentHosts = [
        "cookielaw.org", "onetrust.com", "cookiepro.com", "cookiebot.com", "privacy-center.org",
        "usercentrics.eu", "trustarc.com", "truste.com", "consensu.org", "quantcast.com",
        "privacy-mgmt.com", "sp-prod.net", "consentmanager.net", "fundingchoicesmessages.google.com",
        "iubenda.com", "termly.io", "osano.com", "cookieyes.com", "cdn-cookieyes.com", "axept.io",
        "civiccomputing.com", "cookiefirst.com", "consentframework.com", "commander1.com",
        "ketchcdn.com", "ketchjs.com", "evidon.com", "privacymanager.io", "cookieinformation.com",
        "cookiehub.net", "cookie-script.com", "clym-widget.net", "clym-sdk.net",
    ]

    /// Containers of consent managers the engine has rules for. The probe hides these from the
    /// first frame until the engine has answered (`prehideCSS`).
    static let managerSelectors = [
        "#onetrust-consent-sdk", "#onetrust-banner-sdk", "#CybotCookiebotDialog", "#didomi-host",
        "#usercentrics-root", "#usercentrics-cmp-ui", "#truste-consent-track", "#consent_blackbar",
        ".qc-cmp2-container", "[id^='sp_message_container']", "#cmpbox", "#cmpwrapper", ".fc-consent-root",
        "#iubenda-cs-banner", "#termly-code-snippet-support", ".osano-cm-window", ".cky-consent-container",
        "#axeptio_overlay", "#cookiefirst-root", "#cookiescript_injected",
        "#cookie-law-info-bar", "#cookie-notice", "#cmplz-cookiebanner-container", ".cmplz-cookiebanner",
        "#BorlabsCookieBox", "#moove_gdpr_cookie_info_bar", "#klaro", "#shopify-pc__banner",
    ]

    /// Also Civic's and CookieHub's short ids (too plain to hide ahead) and a few generic names
    /// (the engine may have no rule for them). Ids and classes only, so the check stays fast on a
    /// long page.
    static let bannerSelectors = managerSelectors + [
        "#ccc", "#ch2", "#cookie-banner", "#cookieBanner", "#cookie-consent", "#cookieConsent", "#cookiebanner",
        ".cookie-banner", ".cookie-consent", ".cookieconsent", ".cc-window", "#gdpr-cookie-message",
    ]

    /// The engine's own prehide style (transparent, behind the page, no touches), so it still finds
    /// the banner and clicks through it.
    static let prehideCSS = managerSelectors.joined(separator: ",")
        + " { opacity: 0 !important; z-index: -1 !important; pointer-events: none !important; }"

    /// The main frame's probe: reports the page, then watches for a consent manager and asks for
    /// the engine when it sees one.
    ///
    /// It hides known managers' banners from document start (one constructed style sheet, never a
    /// DOM node), since the engine comes at DOMContentLoaded at the earliest. The sheet goes when
    /// the engine has answered (`__plainCookieUnhide`), `FixedChoices.cookieBannerPrehideTimeout`
    /// after it started, at once on a site turned off, and when the watch ends without a sign.
    static let probe = WKUserScript(
        source: """
            (() => {
              if (window !== window.top || !/^https?:$/.test(location.protocol)) return;
              const h = globalThis.webkit && webkit.messageHandlers && webkit.messageHandlers.\(handlerName);
              if (!h || globalThis.__plainCookieProbe) return;
              globalThis.__plainCookieProbe = true;
              const hosts = \(jsArray(consentHosts));
              const selector = \(jsString(bannerSelectors.joined(separator: ",")));
              const hide = new CSSStyleSheet();
              hide.replaceSync(\(jsString(prehideCSS)));
              document.adoptedStyleSheets = [...document.adoptedStyleSheets, hide];
              let hideTimer = 0;
              const unhide = () => {
                clearTimeout(hideTimer);
                const list = document.adoptedStyleSheets;
                if (list.includes(hide)) document.adoptedStyleSheets = list.filter((s) => s !== hide);
              };
              globalThis.__plainCookieUnhide = unhide;
              const started = () => { clearTimeout(hideTimer); hideTimer = setTimeout(unhide, \(FixedChoices.cookieBannerPrehideTimeout)); };
              // A deadline from the start: a page whose load never ends (a hanging request) is
              // never probed after DOMContentLoaded, and nothing may stay hidden for good.
              hideTimer = setTimeout(unhide, \(FixedChoices.cookieBannerWatchMilliseconds));
              // `answered`: the app replied to the page message, so the engine was not started
              // for a site rule; a sign seen before that waits for the reply (one start a page).
              let done = false, answered = false, seen = null, observer = null;
              const stop = () => { done = true; if (observer) observer.disconnect(); };
              const fire = (reason) => {
                if (done) return;
                if (!answered) { seen = seen || reason; return; }
                stop();
                started();
                h.postMessage({ type: 'probe', url: location.href, reason }).catch(() => {});
              };
              const known = (name) => {
                let host;
                try { host = new URL(name).hostname; } catch (e) { return false; }
                return hosts.some((s) => host === s || host.endsWith('.' + s));
              };
              const look = () => { if (!done && document.querySelector(selector)) fire('page'); };
              h.postMessage({ type: 'page', url: location.href }).then((reply) => {
                if (reply && reply.stop) {
                  if (reply.engine) started(); else unhide();
                  return stop();
                }
                answered = true;
                if (seen) fire(seen);
              }, () => { answered = true; if (seen) fire(seen); });
              try {
                observer = new PerformanceObserver((list) => {
                  if (list.getEntries().some((entry) => known(entry.name))) fire('host');
                });
                observer.observe({ type: 'resource', buffered: true });
              } catch (e) {}
              document.addEventListener('DOMContentLoaded', look, { once: true });
              addEventListener('load', () => {
                look();
                setTimeout(look, \(FixedChoices.cookieBannerWatchMilliseconds / 3));
                setTimeout(() => { look(); if (!done) { stop(); unhide(); } }, \(FixedChoices.cookieBannerWatchMilliseconds));
              }, { once: true });
            })();
            """,
        injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world
    )

    private static func jsString(_ string: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [string])
        let array = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }

    private static func jsArray(_ strings: [String]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: strings)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// Reports a subframe's address, so the engine goes only into frames a rule targets.
    static let frameScript = WKUserScript(
        source: """
            (() => {
              if (window === window.top || !/^https?:$/.test(location.protocol)) return;
              const h = globalThis.webkit && webkit.messageHandlers && webkit.messageHandlers.\(handlerName);
              if (h) h.postMessage({ type: 'frame', url: location.href }).catch(() => {});
            })();
            """,
        injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world
    )

    // MARK: Per site

    /// Whether the user turned it off for `url`'s site (a private tab's own choice first).
    public func isOff(for url: URL?, isPrivate: Bool) -> Bool {
        let sites = isPrivate ? privateSites().offSites : store.offSites
        return SiteKey.host(url?.host(), isIn: sites)
    }

    /// Kept for the private session only in a private tab. Reload the page to apply it.
    public func setOff(_ off: Bool, for url: URL?, isPrivate: Bool) {
        guard let site = SiteKey.site(forHost: url?.host()) else { return }
        Signposts.signposter.emitEvent(Signposts.cookieBannersToggle, "\(off ? "off" : "on")")
        if isPrivate {
            privateSites().setCookieBannersOff(off, forSite: site)
        } else {
            store.setCookieBannersOff(off, forSite: site)
            privateStore?.baseDidChange()
            if !off {
                for case let webView as WKWebView in loops.keyEnumerator().allObjects {
                    loops.object(forKey: webView)?.looping.remove(site)
                }
            }
        }
    }

    /// The regular list arrived from Storage after launch: private tabs read through it.
    public func storedSitesDidLoad() {
        privateStore?.baseDidChange()
    }

    /// Private tabs' choices go with the private session.
    public func endPrivateSession() {
        privateStore = nil
    }

    private func privateSites() -> InMemorySiteCookieBannersStore {
        if let privateStore { return privateStore }
        let layered = InMemorySiteCookieBannersStore(base: store)
        privateStore = layered
        return layered
    }

    // MARK: Messages

    /// Known banners are hidden while they are judged, so they don't flash. No heuristic guessing:
    /// a wrong click is worse than a visible banner.
    private static func config(enabled: Bool) -> [String: Any] {
        [
            "enabled": enabled,
            "autoAction": "optOut",
            "disabledCmps": [String](),
            "enablePrehide": true,
            "enableCosmeticRules": true,
            "enableGeneratedRules": true,
            "enableHeuristicDetection": false,
            "heuristicMode": "off",
            "detectRetries": FixedChoices.cookieBannerDetectRetries,
            "detectionBatchSize": FixedChoices.cookieBannerDetectionBatchSize,
            "isMainWorld": false,
            "prehideTimeout": FixedChoices.cookieBannerPrehideTimeout,
            "logs": ["lifecycle": false, "rulesteps": false, "detectionsteps": false, "evals": false,
                     "errors": false, "messages": false, "waits": false],
        ]
    }

    /// For the signpost. Only the last message of a success says whether the rule clicked a
    /// rejection or just hid the banner.
    static func answer(type: String, body: [String: Any]) -> String? {
        switch type {
        case "optOutResult": body["result"] as? Bool == true ? nil : "failed"
        case "autoconsentDone": body["isCosmetic"] as? Bool == true ? "hidden" : "rejected"
        default: nil
        }
    }

    fileprivate func receive(_ message: WKScriptMessage) async -> Any? {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String,
              let webView = message.webView, let resources else { return nil }
        let frame = message.frameInfo
        onMessage?(type, body)
        if let answer = Self.answer(type: type, body: body) {
            Signposts.signposter.emitEvent(Signposts.cookieBannerAnswered, "\(answer)")
        }
        switch type {
        case "page":
            // A site turned off stops the probe; a site with its own rule gets the engine now, so
            // its banner is hidden before it shows.
            guard frame.isMainFrame else { return nil }
            let page = (body["url"] as? String).flatMap(URL.init(string:)) ?? webView.url
            let isPrivate = !webView.configuration.websiteDataStore.isPersistent
            let site = SiteKey.site(forHost: page?.host())
            let loop = site.map { loops.object(forKey: webView)?.looping.contains($0) ?? false } ?? false
            if isOff(for: page, isPrivate: isPrivate) || loop { return ["stop": true] }
            let address = page?.absoluteString ?? ""
            let rules = resources.rules
            let hasSiteRule = await Task.detached(priority: .userInitiated) {
                !rules.specificRules(for: address, mainFrame: true).isEmpty
            }.value
            guard hasSiteRule else { return nil }
            startEngine(in: webView, frame: frame, reason: "site rule")
            return ["stop": true, "engine": true]
        case "probe":
            guard frame.isMainFrame else { return nil }
            startEngine(in: webView, frame: frame, reason: (body["reason"] as? String) ?? "page")
            return nil
        case "init":
            let isMain = frame.isMainFrame
            // The page's site decides. A main frame reports its own address (read in Plain's world,
            // so the page can't fake it), which is right even before the web view's `url` catches
            // up.
            let page = isMain ? ((body["url"] as? String).flatMap(URL.init(string:)) ?? webView.url) : webView.url
            let isPrivate = !webView.configuration.websiteDataStore.isPersistent
            let site = SiteKey.site(forHost: page?.host())
            let loop = site.map { loops.object(forKey: webView)?.looping.contains($0) ?? false } ?? false
            let enabled = !isOff(for: page, isPrivate: isPrivate) && !loop
            var reply: [String: Any] = ["type": "initResp", "config": Self.config(enabled: enabled)]
            guard enabled else { return reply }
            let address = (body["url"] as? String) ?? frame.request.url?.absoluteString ?? ""
            let rules = resources.rules
            let (specific, generic) = await Task.detached(priority: .userInitiated) {
                (rules.specificRules(for: address, mainFrame: isMain), isMain ? rules.generic : nil)
            }.value
            if let generic { reply["generic"] = generic }
            reply["specific"] = specific
            return reply
        case "frame":
            guard let address = body["url"] as? String, !frame.isMainFrame,
                  !isOff(for: webView.url, isPrivate: !webView.configuration.websiteDataStore.isPersistent)
            else { return nil }
            let rules = resources.rules
            let targeted = await Task.detached(priority: .userInitiated) { rules.subframeNeedsEngine(address) }.value
            if targeted {
                _ = await Self.evaluate(resources.engine, in: webView, frame: frame, world: Self.world)
            }
            return nil
        case "eval":
            guard let id = body["id"] as? String, let code = body["code"] as? String else { return nil }
            let wrapped = "(() => { try { return !!(\(code)); } catch (e) { return false; } })()"
            let result = await Self.evaluate(wrapped, in: webView, frame: frame, world: .page)
            return ["type": "evalResp", "id": id, "result": result ?? false]
        case "optOutResult":
            unhide(in: webView, frame: frame)
            let succeeded = body["result"] as? Bool ?? false
            if succeeded { noteAnswer(on: webView.url, in: webView) }
            onAnswered?(webView, succeeded)
            return nil
        case "autoconsentDone", "autoconsentError":
            unhide(in: webView, frame: frame)
            guard type == "autoconsentDone" else { return nil }
            // A cosmetic rule only hid the banner; an opt-out already reported through optOutResult.
            if body["isCosmetic"] as? Bool == true { onAnswered?(webView, true) }
            return nil
        case "report":
            // The engine found no consent manager after all: its banner, if any, shows as made.
            if (body["state"] as? [String: Any])?["lifecycle"] as? String == "nothingDetected" {
                unhide(in: webView, frame: frame)
            }
            return nil
        default:
            return nil
        }
    }

    /// Takes the probe's early hiding off a main frame once the engine has answered there.
    private func unhide(in webView: WKWebView, frame: WKFrameInfo) {
        guard frame.isMainFrame else { return }
        webView.evaluateJavaScript("globalThis.__plainCookieUnhide && globalThis.__plainCookieUnhide(); 0", in: frame, in: Self.world) { _ in }
    }

    /// Puts the engine into the page's main frame, once the probe has seen a reason.
    private func startEngine(in webView: WKWebView, frame: WKFrameInfo, reason: String) {
        guard let resources else { return }
        Signposts.signposter.emitEvent(Signposts.cookieBannerEngine, "\(reason, privacy: .public)")
        onMessage?("engine", ["reason": reason])
        webView.evaluateJavaScript(resources.engine, in: frame, in: Self.world) { _ in }
    }

    /// Nil for anything but a Boolean, or an error.
    private static func evaluate(_ source: String, in webView: WKWebView, frame: WKFrameInfo, world: WKContentWorld) async -> Bool? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(source, in: frame, in: world) { result in
                continuation.resume(returning: (try? result.get()) as? Bool)
            }
        }
    }

    /// The loop guard: the same site answered again and again in one tab in a short time.
    private func noteAnswer(on url: URL?, in webView: WKWebView) {
        guard let site = SiteKey.site(forHost: url?.host()) else { return }
        let state = loops.object(forKey: webView) ?? LoopState()
        loops.setObject(state, forKey: webView)
        let now = ContinuousClock.now
        state.answers = state.answers.compactMapValues { times in
            let recent = times.filter { now - $0 < FixedChoices.cookieBannerLoopWindow }
            return recent.isEmpty ? nil : recent
        }
        var answers = state.answers[site] ?? []
        answers.append(now)
        state.answers[site] = answers
        if answers.count >= FixedChoices.cookieBannerLoopLimit {
            state.looping.insert(site)
            logger.notice("cookie banner keeps coming back; leaving the site alone this launch")
        }
    }

    /// The controller keeps its handler strongly; the handler holds its owner weakly.
    private final class MessageHandler: NSObject, WKScriptMessageHandlerWithReply {
        weak var owner: CookieBanners?

        init(owner: CookieBanners) {
            self.owner = owner
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) async -> (Any?, String?) {
            (await owner?.receive(message), nil)
        }
    }
}

/// autoconsent's rules, split by tools/autoconsent. The site-specific rulesets stay in their mapped
/// file (`rulesets.txt`), and one is read as a string only for a frame that gets it, to save
/// memory.
///
/// A frame's address is checked against a host index (`HostKeys`): only rules keyed by one of its
/// host suffixes, plus the few patterns the index can't read, run their regular expression.
struct CookieBannerRules: Sendable {
    struct Specific: Sendable {
        let pattern: String
        let main: Bool
        let frame: Bool
        /// Where its ruleset lies in `texts`.
        fileprivate let place: Range<Int>
    }

    let version: String
    /// The generic main-frame ruleset as JSON, sent as is. Read off the main thread: 0.4 MB.
    var generic: String { text(genericPlace) }
    let specific: [Specific]
    /// By the literal host they need: a matching address's host is that host or ends with `.` and
    /// it.
    private let byHost: [String: [Int]]
    /// Rules whose pattern the index can't read: checked for every address.
    private let unindexed: [Int]
    private let compiled: CompiledPatterns
    /// Every ruleset's text, one after the other.
    private let texts: Data
    private let genericPlace: Range<Int>

    init(directory: URL) throws {
        try self.init(
            data: Data(contentsOf: directory.appending(path: "rules.json")),
            texts: Data(contentsOf: directory.appending(path: "rulesets.txt"), options: .alwaysMapped)
        )
    }

    init(data: Data, texts: Data) throws {
        struct File: Decodable {
            struct Entry: Decodable {
                let p: String
                let m: Bool
                let f: Bool
                /// The start and the length of its text.
                let r: [Int]
            }

            let version: String
            let generic: [Int]
            let specific: [Entry]
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        version = file.version
        func place(_ r: [Int]) throws -> Range<Int> {
            guard r.count == 2, r[0] >= 0, r[1] >= 0, r[0] <= texts.count, r[1] <= texts.count - r[0] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return r[0]..<(r[0] + r[1])
        }
        self.texts = texts
        genericPlace = try place(file.generic)
        specific = try file.specific.map { Specific(pattern: $0.p, main: $0.m, frame: $0.f, place: try place($0.r)) }
        var byHost: [String: [Int]] = [:]
        var unindexed: [Int] = []
        for (index, rule) in specific.enumerated() {
            guard let keys = HostKeys.keys(for: rule.pattern) else {
                unindexed.append(index)
                continue
            }
            for key in keys { byHost[key, default: []].append(index) }
        }
        self.byHost = byHost
        self.unindexed = unindexed
        compiled = CompiledPatterns(count: specific.count)
    }

    private func text(_ place: Range<Int>) -> String {
        let start = texts.startIndex
        return String(decoding: texts[(start + place.lowerBound)..<(start + place.upperBound)], as: UTF8.self)
    }

    func specificRules(for url: String, mainFrame: Bool) -> [String] {
        // ICU's `$` also matches before a final line break, which the host suffixes don't model:
        // such an address (never a real page's) takes the full check.
        if url.contains(where: \.isNewline) { return scannedRules(for: url, mainFrame: mainFrame) }
        var candidates = Set(unindexed)
        for suffix in HostKeys.hostSuffixes(of: url) {
            if let rules = byHost[String(suffix)] { candidates.formUnion(rules) }
        }
        return matches(url, among: candidates.sorted(), mainFrame: mainFrame)
    }

    /// Without the index: the reference `specificRules` must equal.
    func scannedRules(for url: String, mainFrame: Bool) -> [String] {
        matches(url, among: Array(specific.indices), mainFrame: mainFrame)
    }

    /// For the tests; the rest are checked for every address.
    var indexedCount: Int { specific.count - unindexed.count }

    private func matches(_ url: String, among indexes: [Int], mainFrame: Bool) -> [String] {
        let range = NSRange(url.startIndex..., in: url)
        return indexes.compactMap { index in
            let rule = specific[index]
            guard mainFrame ? rule.main : rule.frame,
                  let regex = compiled.regex(index, pattern: rule.pattern),
                  regex.firstMatch(in: url, range: range) != nil
            else { return nil }
            return text(rule.place)
        }
    }

    /// When a rule targets it, or it is a Sourcepoint consent dialog (the engine's built-in
    /// `Sourcepoint-frame`, which matches by path and query).
    func subframeNeedsEngine(_ url: String) -> Bool {
        if !specificRules(for: url, mainFrame: false).isEmpty { return true }
        guard let components = URLComponents(string: url) else { return false }
        let query = Set((components.queryItems ?? []).map(\.name))
        if components.host == "ccpa-notice.sp-prod.net" || components.host == "ccpa-pm.sp-prod.net" { return true }
        let paths: Set<String> = ["/index.html", "/privacy-manager/index.html", "/ccpa_pm/index.html", "/us_pm/index.html"]
        return paths.contains(components.path) && !query.isDisjoint(with: ["message_id", "requestUUID", "consentUUID"])
    }
}

/// Built the first time an address reaches a pattern. autoconsent's patterns are JavaScript regular
/// expressions; the few ICU can't read never match.
///
/// `@unchecked Sendable`: every access to the arrays is under the lock. `NSRegularExpression` is
/// immutable and documented thread-safe, so a built one is used outside it.
private final class CompiledPatterns: @unchecked Sendable {
    private let lock = NSLock()
    private var regexes: [NSRegularExpression?]
    private var tried: [Bool]

    init(count: Int) {
        regexes = Array(repeating: nil, count: count)
        tried = Array(repeating: false, count: count)
    }

    func regex(_ index: Int, pattern: String) -> NSRegularExpression? {
        lock.withLock {
            if !tried[index] {
                tried[index] = true
                regexes[index] = try? NSRegularExpression(pattern: pattern)
            }
            return regexes[index]
        }
    }
}

/// The literal hosts a pattern needs, for `CookieBannerRules`' index.
///
/// Indexed only in this shape: a scheme (`^https?://`, `^https://`, `^http://`), at most one
/// optional subdomain group from `subdomainGroups`, a host of literal characters, `\.` and groups
/// of literal alternatives (`(nfl|49ers)`), then an unquantified `/`, `(/|$)` or `$`; no inline
/// flags or lookarounds anywhere. The host is then the text from `://` to the first `/`, or a
/// suffix of it after a `.`: exactly what `hostSuffixes(of:)` lists. Any other pattern is checked
/// against every address.
enum HostKeys {
    static let schemes = ["^https?://", "^https://", "^http://"]
    /// The optional subdomain groups in autoconsent's rules, with their quantifiers.
    static let subdomainGroups: [String] = [
        "(www\\.)?", "(?:www\\.)?", "(www\\.|)?", "(www\\.|m\\.)?",
        "(\\w+\\.)?", "(\\w+\\.)*", "(\\w+\\.)+",
        "([\\w-]+\\.)?", "([\\w-]+\\.)*",
        "([a-z0-9-]+\\.)?", "(?:[a-z0-9-]+\\.)?", "([a-z0-9-]+\\.)*",
        "([a-z]*\\.)?", "([a-z]+\\.)?", "([a-z0-9.-]*\\.)?", "([.a-zA-Z0-9-]+\\.)?",
        "(?:[^/]+\\.)?",
    ]
    /// A host with more spellings than this is left to the full check.
    static let maxKeys = 64

    /// Nil when the pattern is not in the indexed shape. One with several alternatives at its top
    /// level (`^…\.de/|^…\.fr/`) is indexed only when every one is, under all of their hosts.
    static func keys(for pattern: String) -> [String]? {
        guard !hasSpecialGroups(pattern) else { return nil }
        let alternatives = topLevelAlternatives(of: pattern)
        var keys: [String] = []
        for alternative in alternatives {
            guard let some = branchKeys(alternative) else { return nil }
            keys += some
        }
        return keys
    }

    /// `pattern` split at each `|` outside parentheses and character classes.
    static func topLevelAlternatives(of pattern: String) -> [Substring] {
        var alternatives: [Substring] = []
        var depth = 0, inClass = false, escaped = false
        var start = pattern.startIndex
        for index in pattern.indices {
            let c = pattern[index]
            if escaped {
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if inClass {
                inClass = c != "]"
            } else if c == "[" {
                inClass = true
            } else if c == "(" {
                depth += 1
            } else if c == ")" {
                depth -= 1
            } else if c == "|", depth == 0 {
                alternatives.append(pattern[start..<index])
                start = pattern.index(after: index)
            }
        }
        return alternatives + [pattern[start...]]
    }

    private static func branchKeys(_ pattern: Substring) -> [String]? {
        var rest = pattern
        guard let scheme = schemes.first(where: { rest.hasPrefix($0) }) else { return nil }
        rest = rest.dropFirst(scheme.count)
        if let group = subdomainGroups.first(where: { rest.hasPrefix($0) }) { rest = rest.dropFirst(group.count) }
        var keys = [""]
        while !isHostEnd(rest) {
            if rest.hasPrefix("\\.") {
                keys = keys.map { $0 + "." }
                rest = rest.dropFirst(2)
            } else if let c = rest.first, isHostCharacter(c) {
                keys = keys.map { $0 + String(c) }
                rest = rest.dropFirst()
            } else if rest.first == "(" {
                var body = rest.dropFirst()
                if body.hasPrefix("?:") { body = body.dropFirst(2) }
                guard let close = body.firstIndex(of: ")") else { return nil }
                let after = body[body.index(after: close)...]
                // A quantified group is optional or repeated: not a literal part of the host.
                if let next = after.first, "?*+{".contains(next) { return nil }
                var spellings: [String] = []
                for alternative in body[..<close].split(separator: "|", omittingEmptySubsequences: false) {
                    guard let literal = literal(alternative), !literal.isEmpty else { return nil }
                    spellings.append(literal)
                }
                keys = keys.flatMap { key in spellings.map { key + $0 } }
                guard keys.count <= maxKeys else { return nil }
                rest = after
            } else {
                return nil
            }
        }
        // The host must end there for certain: a `/` or `(/|$)` that is itself optional or repeated
        // (`\.com/?`) lets the host go on (`example.com.evil/`).
        let terminator = rest.hasPrefix("(/|$)") ? rest.dropFirst(5) : rest.dropFirst()
        if let next = terminator.first, "?*+{".contains(next) { return nil }
        guard keys.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") }) else { return nil }
        return keys
    }

    /// Inline flags (`(?i)`, which also reach later alternatives), lookarounds, named groups: such
    /// a pattern is not indexed.
    static func hasSpecialGroups(_ pattern: String) -> Bool {
        var rest = Substring(pattern)
        while let open = rest.range(of: "(?") {
            rest = rest[open.upperBound...]
            if rest.first != ":" { return true }
        }
        return false
    }

    /// The text from `://` to the first `/` (or the end), and each of its suffixes after a `.`.
    static func hostSuffixes(of url: String) -> [Substring] {
        let utf8 = url.utf8
        guard let scheme = url.range(of: "://") else { return [] }
        let start = scheme.upperBound
        let end = utf8[start...].firstIndex(of: UInt8(ascii: "/")) ?? url.endIndex
        var suffixes = [url[start..<end]]
        var index = start
        while let dot = utf8[index..<end].firstIndex(of: UInt8(ascii: ".")) {
            index = utf8.index(after: dot)
            suffixes.append(url[index..<end])
        }
        return suffixes
    }

    private static func isHostEnd(_ rest: Substring) -> Bool {
        rest.first == "/" || rest == "$" || rest.hasPrefix("(/|$)")
    }

    private static func isHostCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "-")
    }

    /// `alternative` as plain text (`\.` read as `.`), or nil when it holds anything else.
    private static func literal(_ alternative: Substring) -> String? {
        var text = ""
        var rest = alternative
        while let c = rest.first {
            if rest.hasPrefix("\\.") {
                text += "."
                rest = rest.dropFirst(2)
            } else if isHostCharacter(c) {
                text.append(c)
                rest = rest.dropFirst()
            } else {
                return nil
            }
        }
        return text
    }
}
