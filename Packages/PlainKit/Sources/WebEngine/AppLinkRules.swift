import BrowserCore
import Foundation

/// Where a link Plain is asked to open came from (docs/research/app-links.md, 4.1). The source
/// decides whether Plain offers the link to the app that claims it before opening a tab.
nonisolated public enum LinkSource: Hashable, Sendable {
    /// Another app or a notification handed Plain a web link (Plain is the default browser).
    case otherApp
    /// Handoff, Spotlight, Siri, Shortcuts, a widget: the user asked for Plain. Never offered.
    case system
    /// A link in a Messages bubble. The ids name where Back returns to; the caller keeps them.
    case chat(conversation: String, message: String)
    /// A link in a Site Comments comment.
    case comments
    /// A saved package's carrier page, from Packages (Track).
    case packages
    /// Open in App, from a Messages post card's long press. The card's tap opens Plain's post
    /// frame and never comes here (owner, 2026-12-04).
    case card
    /// A tapped link leaving a post frame ("View more on Instagram"), in the frame's own tab.
    case frameExit(tab: UUID)

    /// The word in the `appLink.check` signpost.
    public var signpostName: String {
        switch self {
        case .otherApp: "otherApp"
        case .system: "system"
        case .chat: "chat"
        case .comments: "comments"
        case .packages: "packages"
        case .card: "card"
        case .frameExit: "frameExit"
        }
    }
}

/// Pure rules for links that belong to an app. No UIKit or WebKit types.
nonisolated public enum AppLinkRules {
    /// Whether Plain asks iOS to open `url` in the app that claims it before making a tab.
    /// Never for a link the system brought (the user asked for Plain), for anything but http and
    /// https, for Plain's own domain, or for the search engine's results and home pages (the
    /// Google app claims google.com search, and a search must stay in Plain: Chrome's rule).
    public static func shouldCheck(source: LinkSource, url: URL, searchEngine: SearchEngine?) -> Bool {
        if source == .system { return false }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        if isPlainHost(host) { return false }
        if let searchEngine, isSearchPage(url, of: searchEngine) { return false }
        return true
    }

    /// Whether a load Plain starts for this link offers its redirect hops to apps. Private tabs
    /// never do: nothing that loads in a private tab is handed to an app by Plain.
    public static func opensRedirectWindow(source: LinkSource, isPrivate: Bool) -> Bool {
        source != .system && source != .card && !isPrivate
    }

    /// `plainbrowser.com` and its subdomains, by exact suffix: `plainbrowser.com.evil.example`
    /// is not Plain's.
    public static func isPlainHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == EngineChoices.plainHost || host.hasSuffix("." + EngineChoices.plainHost)
    }

    /// The engine's results page, or its home page (the template's host, `www.` aside, with no
    /// path).
    public static func isSearchPage(_ url: URL, of engine: SearchEngine) -> Bool {
        if engine.query(inResults: url) != nil { return true }
        let placeholder = engine.template.replacingOccurrences(of: SearchEngine.queryPlaceholder, with: "q")
        guard let home = URLComponents(string: placeholder)?.host, let host = url.host() else { return false }
        return bare(host) == bare(home) && (url.path.isEmpty || url.path == "/")
    }

    private static func bare(_ host: String) -> String {
        let host = host.lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// What a link the user tapped outside a page (a chat bubble, a comment) is.
    public enum TappedLink: Equatable, Sendable {
        /// http or https: offered to its app, then a tab.
        case web
        /// Mail, Messages, phone, FaceTime: opens at once.
        case open
        /// Another app's scheme: "Open this link in another app?".
        case ask
        /// An `intent:` link's web fallback: treated as that web link.
        case fallback(URL)
        /// One of Plain's own links.
        case own
        /// Nothing Plain opens: an in-page scheme (`javascript:`, `data:`, `file:`...) or an
        /// `intent:` link with no web fallback.
        case refuse
    }

    public static func tappedLink(_ url: URL) -> TappedLink {
        switch NavigationRules.schemeKind(of: url) {
        case .web: return .web
        case .inPage: return .refuse
        case .external:
            switch NavigationRules.externalAction(for: url, tapped: true, realTap: true, isMainFrame: true) {
            case .open: return .open
            case .ask: return .ask
            case .load(let fallback): return .fallback(fallback)
            case .own: return .own
            case .ignore: return .refuse
            }
        }
    }

    /// Whether a custom-scheme navigation counts as tapped by the user. WebKit reports a link
    /// activation for a script's `click()` too, so the type is not proof: it also takes a real
    /// tap on that web view within `tapWindow`. While an assistive technology runs (VoiceOver's
    /// double tap reaches the page without a touch on the web view), a link activation counts
    /// as tapped for asking only: nothing opens without the question (`externalAction`).
    public static func isTapped(
        isLinkActivation: Bool, lastTap: ContinuousClock.Instant?, now: ContinuousClock.Instant,
        assistiveActivation: Bool = false
    ) -> Bool {
        guard isLinkActivation else { return false }
        if assistiveActivation { return true }
        guard let lastTap else { return false }
        let age = now - lastTap
        return age >= .zero && age <= EngineChoices.tapWindow
    }
}

/// The redirect hops of one load Plain started from outside (4.2). Each new GET hop of that
/// navigation is offered to apps once, at most `appLinkRedirectChecks` times, until the window
/// ends: a commit, a failure, a stop, a user action, another load, or a hop that is not GET.
nonisolated public struct AppLinkRedirectWindow: Sendable {
    public enum Hop: Equatable, Sendable {
        /// Offer this URL to apps; hold the navigation until the answer.
        case check
        /// Nothing to ask (already asked for this URL); the load goes on and the window stays.
        case pass
        /// The window is over; the load goes on unchecked from here.
        case end
    }

    private var checked: Set<URL>
    public private(set) var checks = 0
    public private(set) var isOpen = true
    /// The tab was made for this link, so it closes when an app takes a hop. False for a link
    /// leaving a post frame: that tab stays on its frame.
    public let closesTab: Bool

    /// - Parameter first: the address the load starts with, already offered before the tab was made.
    public init(first: URL, closesTab: Bool) {
        checked = [first]
        self.closesTab = closesTab
    }

    /// - Parameter isSameNavigation: the hop belongs to the navigation the window was opened
    ///   for (a replacement load or a page's script is another navigation).
    public mutating func hop(url: URL, method: String?, isSameNavigation: Bool) -> Hop {
        guard isOpen else { return .end }
        // A POST is never replayed as a URL, and whatever follows it is not checked either.
        guard isSameNavigation, (method ?? "GET").uppercased() == "GET" else {
            isOpen = false
            return .end
        }
        if checked.contains(url) { return .pass }
        guard checks < EngineChoices.appLinkRedirectChecks else {
            isOpen = false
            return .end
        }
        checked.insert(url)
        checks += 1
        return .check
    }

    public mutating func end() {
        isOpen = false
    }
}

/// The hosts Plain handed to an app in the last `appLinkReturnWindow`, in memory only (4.5). A
/// link from another app to one of them loads in Plain without a check: the user chose "open in
/// browser" there. The host, not the URL: apps add or drop tracking parameters on the way back.
nonisolated public struct AppLinkReturnList: Sendable {
    private var hosts: [String: ContinuousClock.Instant] = [:]

    public init() {}

    public mutating func note(_ url: URL, at now: ContinuousClock.Instant = .now) {
        guard let host = url.host()?.lowercased(), !host.isEmpty else { return }
        hosts = hosts.filter { now - $0.value < EngineChoices.appLinkReturnWindow }
        hosts[host] = now
    }

    public func contains(_ url: URL, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let host = url.host()?.lowercased(), let handedOff = hosts[host] else { return false }
        return now - handedOff < EngineChoices.appLinkReturnWindow
    }
}

/// After a Cancel on "Open this link in another app?", the page may ask again only from a real
/// tap, until the user starts a navigation (a tap or a load from Plain; never a script or a
/// reload) (4.7).
nonisolated public struct ExternalPromptGate: Sendable {
    public private(set) var isCancelled = false

    public init() {}

    public func mayAsk(tapped: Bool) -> Bool { tapped || !isCancelled }
    public mutating func didCancel() { isCancelled = true }
    public mutating func userNavigated() { isCancelled = false }
}

/// Links from other apps, in arrival order (4.1, "Arrivals in order"). Each waits for iOS to say
/// whether an app took it; tabs appear in the order the links came, and one that gets no answer
/// by `appLinkArrivalWait` shows its tab unloaded and leaves the queue, so a silent check never
/// holds the links after it.
nonisolated public struct ArrivalQueue<ID: Hashable & Sendable>: Sendable {
    public enum Action: Equatable, Sendable {
        /// No app took it: make its tab and load it.
        case show(ID)
        /// No answer in time: make its tab with the address, loading nothing yet.
        case showUnloaded(ID)
        /// The late answer was "no app": the unloaded tab loads.
        case load(ID)
        /// The late answer was "an app took it": the unloaded tab closes.
        case close(ID)
    }

    private enum State { case pending, web, app, timedOut }
    private var waiting: [(id: ID, state: State)] = []
    /// Shown unloaded, still owed an answer.
    private var late: Set<ID> = []

    public init() {}

    public var isEmpty: Bool { waiting.isEmpty && late.isEmpty }

    public mutating func add(_ id: ID) {
        waiting.append((id, .pending))
    }

    /// iOS answered: `opened` when an app took the link.
    public mutating func answer(_ id: ID, opened: Bool) -> [Action] {
        if late.remove(id) != nil { return [opened ? .close(id) : .load(id)] }
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return [] }
        waiting[index].state = opened ? .app : .web
        return release()
    }

    /// `appLinkArrivalWait` passed for `id` with no answer.
    public mutating func timeOut(_ id: ID) -> [Action] {
        guard let index = waiting.firstIndex(where: { $0.id == id }), waiting[index].state == .pending else { return [] }
        waiting[index].state = .timedOut
        return release()
    }

    private mutating func release() -> [Action] {
        var actions: [Action] = []
        while let first = waiting.first, first.state != .pending {
            waiting.removeFirst()
            switch first.state {
            case .web: actions.append(.show(first.id))
            case .timedOut:
                late.insert(first.id)
                actions.append(.showUnloaded(first.id))
            case .app, .pending: break
            }
        }
        return actions
    }
}
