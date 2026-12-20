import Foundation

/// Something the system asks Plain to do: from an App Intent (Shortcuts, Siri, Spotlight, a
/// Control Center control), a widget tap or a Handoff. The app turns each into
/// one browser action (`BrowserViewController.perform`).
public enum PlainCommand: Hashable, Sendable {
    /// The search field, focused, in a new tab (the widget, the "Search in Plain" control).
    case focusSearch
    /// Search for the text with the engine chosen in Settings, in a new tab.
    case search(String)
    /// Open a web page in a new tab. `from` says who asked: a link another app handed Plain is
    /// offered to the app that claims it first (docs/research/app-links.md); one the user asked
    /// Plain for (a widget, Siri, Shortcuts, Spotlight, Handoff) never is.
    case open(URL, from: LinkOrigin = .system)
    case newTab
    case newPrivateTab
    /// The tab switcher.
    case showTabs
    /// Messages on a conversation, scrolled to `messageID` when given (a countdown Live Activity tap).
    /// `accountTag`, from a countdown card: the chat opens only under that account (two accounts
    /// can share a chat); the list otherwise.
    case openChat(conversationID: String, messageID: String?, accountTag: String? = nil)
    /// The Messages list.
    case openMessages
}

/// Who asked Plain to open a web page.
public enum LinkOrigin: Hashable, Sendable {
    /// Another app or a notification opened a web link, and Plain is the default browser.
    case otherApp
    /// The user asked for Plain: a widget, an App Intent, Handoff.
    case system
}

/// The `plainbrowser:` links widgets use to reach the app (`widgetURL`, `Link`), and the reverse:
/// a link the app receives turned back into a command. A plain `http` or `https` link is an open.
///
/// The scheme is registered in the app's Info.plist, so any app can use these links. Each one does
/// only what a tap in Plain does (open a page, a tab, the search field, Messages or a chat), so
/// that is safe.
public enum PlainLink {
    /// `plainbrowser`, or `plainbrowser.dev` in Plain Dev (the `PlainLinkScheme` key both
    /// Info.plists carry), so a Plain Dev widget never opens the TestFlight app, or the reverse.
    public static let scheme: String = {
        let value = (Bundle.main.object(forInfoDictionaryKey: "PlainLinkScheme") as? String)?.lowercased()
        guard let value, value.hasPrefix(defaultScheme) else { return defaultScheme }
        return value
    }()
    static let defaultScheme = "plainbrowser"

    public static func url(for command: PlainCommand) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        switch command {
        case .focusSearch: components.host = "search"
        case .search(let query):
            components.host = "search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .open(let url, _):
            components.host = "open"
            components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        case .newTab: components.host = "new-tab"
        case .newPrivateTab: components.host = "private-tab"
        case .showTabs: components.host = "tabs"
        case .openChat(let conversationID, let messageID, let accountTag):
            components.host = "chat"
            var items = [URLQueryItem(name: "c", value: conversationID)]
            if let messageID { items.append(URLQueryItem(name: "m", value: messageID)) }
            if let accountTag { items.append(URLQueryItem(name: "a", value: accountTag)) }
            components.queryItems = items
        case .openMessages: components.host = "messages"
        }
        // Every part above is valid, so this never fails.
        return components.url!
    }

    /// The command `url` stands for, or nil when it is neither a Plain link nor a web page.
    public static func command(from url: URL) -> PlainCommand? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        // A plain web link comes from another app (Plain is the default browser). One with no host
        // (`https:///x`) is no page: it would skip the intro for a tab that never loads.
        if scheme == "http" || scheme == "https" { return hasHost(url) ? .open(url, from: .otherApp) : nil }
        guard scheme == Self.scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let value = { (name: String) in components.queryItems?.first { $0.name == name }?.value }
        switch components.host?.lowercased() {
        case "search":
            guard let query = value("q")?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
                return .focusSearch
            }
            return .search(query)
        case "open":
            // Only web pages: a Plain link never opens another scheme.
            guard let address = value("url"), let page = URL(string: address),
                  let pageScheme = page.scheme?.lowercased(), pageScheme == "http" || pageScheme == "https",
                  hasHost(page)
            else { return nil }
            #if DEBUG
            // UI tests reach the other-app path this way: the simulator's default browser is
            // Safari, so a web link opened there never comes to Plain.
            if value("from") == "app" { return .open(page, from: .otherApp) }
            #endif
            return .open(page)
        case "new-tab": return .newTab
        case "private-tab": return .newPrivateTab
        case "tabs": return .showTabs
        case "chat":
            guard let conversationID = value("c"), UUID(uuidString: conversationID) != nil else { return nil }
            // A card's account tag (base64url); one of any other shape is no tag, so the chat
            // never opens on an account it was not checked against.
            let tag = value("a").flatMap { $0.isEmpty || $0.count > 64 || !$0.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) ? nil : $0 }
            if value("a") != nil, tag == nil { return .openMessages }
            if let messageItem = components.queryItems?.first(where: { $0.name == "m" }) {
                guard let messageID = messageItem.value, UUID(uuidString: messageID) != nil else { return nil }
                return .openChat(conversationID: conversationID, messageID: messageID, accountTag: tag)
            }
            return .openChat(conversationID: conversationID, messageID: nil, accountTag: tag)
        case "messages": return .openMessages
        default: return nil
        }
    }

    private static func hasHost(_ url: URL) -> Bool {
        !(url.host(percentEncoded: false) ?? "").isEmpty
    }
}
