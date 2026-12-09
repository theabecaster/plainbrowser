import Foundation

/// The rest of an address drawn selected after what the user typed ("git" + "hub.com"), as
/// Safari, Chrome, Firefox, Edge and Brave do (docs/decisions.md, "Inline completion").
///
/// It comes from the address bar's own rows: the top page row (the top hit, `AddressBarSuggestions`),
/// or an open tab's row when no page row starts like the text. So the field and the row nearest
/// it always name the same page, and Return goes where the field says. Pure: the shell decides
/// when the field may show it (`InlineCompletionController`).
public struct InlineCompletion: Hashable, Sendable {
    /// The field's text it completes, exactly as typed.
    public let typed: String
    /// What is drawn after the caret.
    public let suffix: String
    /// The page Return opens: the row's own address.
    public let url: URL

    public init(typed: String, suffix: String, url: URL) {
        self.typed = typed
        self.suffix = suffix
        self.url = url
    }

    /// The field's text once the completion is taken.
    public var text: String { typed + suffix }

    /// The page's `AddressBarSuggestions.addressKey`, which the rows dedupe by.
    public var key: String { AddressBarSuggestions.addressKey(url) }

    /// The completion for `typed`, or nil.
    ///
    /// - `pages`: the page rows' addresses in row order (the top hit first).
    /// - `tabs`: the open tabs' rows ("Switch to Tab"), best first. The shell passes none in a
    ///   private field: a page seen only in a private tab is never completed.
    /// - `engines`: their results pages are never completed: a completion never shows a search.
    ///
    /// Rules, in order:
    /// - The text must be able to start an address: no spaces, no right-to-left letters, at least
    ///   `FixedChoices.inlineCompletionMinLength` characters once a scheme and `www.` are set aside.
    /// - A text that is already a row's whole address completes nothing.
    /// - The top page row decides when its address starts with the text; otherwise the first open
    ///   tab whose address does.
    /// - While the text is still a host ("git", "github.co"), only a site's root completes
    ///   (`github.com`, never `github.com/apple/swift`). Once it reaches a path, the row's page.
    /// - Never into a query string, and never to a search engine's results page.
    public static func make(
        typed: String, pages: [URL], tabs: [URL] = [], engines: [SearchEngine] = SearchEngine.catalog
    ) -> InlineCompletion? {
        guard !hasRightToLeftText(typed), let prefix = AddressBarSuggestions.normalizedPrefix(typed),
              prefix.count >= FixedChoices.inlineCompletionMinLength
        else { return nil }
        let startsLike = { (url: URL) in AddressBarSuggestions.addressKey(url).lowercased().hasPrefix(prefix) }
        // The text already names a page the rows show: Return goes there as typed.
        if (pages + tabs).contains(where: { AddressBarSuggestions.addressKey($0).lowercased() == prefix }) { return nil }
        let source: URL? = if let top = pages.first, startsLike(top) { top } else { tabs.first(where: startsLike) }
        guard let source else { return nil }
        return completion(of: typed, prefix: prefix, to: source, engines: engines)
    }

    /// `typed` completed to `url`'s address, or nil when the rules above refuse it. The drawn text
    /// and the page must agree: a scheme or `www.` the user typed must be the page's, and a path
    /// matches letter for letter (only the host ignores case), so Return, Right Arrow then Return,
    /// and the row all open the same page.
    private static func completion(of typed: String, prefix: String, to url: URL, engines: [SearchEngine]) -> InlineCompletion? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let bare = Bare(typed), bare.text.lowercased() == prefix
        else { return nil }
        if let typedScheme = bare.scheme, typedScheme != scheme { return nil }
        if bare.hasWWW, URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.lowercased().hasPrefix("www.") != true {
            return nil
        }
        let key = AddressBarSuggestions.addressKey(url)
        let lower = key.lowercased()
        // Characters line up one for one (an ASCII address), so the suffix is cut where the text ends.
        guard lower.count == key.count, lower.hasPrefix(prefix), lower != prefix else { return nil }
        let isHost = !prefix.contains("/") && !prefix.contains("?")
        if isHost, AddressBarSuggestions.siteKey(key) != key { return nil }
        if !isHost {
            // Past the host the typed letters must be the page's own.
            let host = AddressBarSuggestions.siteKey(bare.text).count
            guard key.dropFirst(host).hasPrefix(bare.text.dropFirst(host)) else { return nil }
        }
        let suffix = String(key.dropFirst(prefix.count))
        guard !suffix.contains("?"), !prefix.contains("?") else { return nil }
        guard !engines.contains(where: { isResultsPage(url, of: $0) }) else { return nil }
        // The page itself, not a place on it: the field shows no fragment, so Return opens none.
        var page = URLComponents(url: url, resolvingAgainstBaseURL: false)
        page?.fragment = nil
        return InlineCompletion(typed: typed, suffix: suffix, url: page?.url ?? url)
    }

    /// Typed text with the scheme and `www.` set aside, as typed (case kept).
    struct Bare {
        /// "http" or "https" when typed.
        var scheme: String?
        var hasWWW = false
        var text: String

        init?(_ typed: String) {
            var text = Substring(typed)
            for scheme in ["https", "http"] {
                if let range = text.range(of: scheme + "://", options: [.anchored, .caseInsensitive]) {
                    self.scheme = scheme
                    text = text[range.upperBound...]
                    break
                }
            }
            if let range = text.range(of: "www.", options: [.anchored, .caseInsensitive]) {
                hasWWW = true
                text = text[range.upperBound...]
            }
            guard !text.isEmpty else { return nil }
            self.text = String(text)
        }
    }

    /// `url` starts like `engine`'s results page up to where the query goes, whether the query is
    /// a parameter ("google.com/search?q=") or part of the path ("search.example/find/").
    static func isResultsPage(_ url: URL, of engine: SearchEngine) -> Bool {
        // The template as a URL encodes it (a path in Japanese, an international host), so its
        // part before the query is read the way a visited page's address reads.
        let marker = "plainqueryplaceholder"
        let marked = engine.template.replacingOccurrences(of: SearchEngine.queryPlaceholder, with: marker)
        guard let template = URL(string: marked),
              let range = template.absoluteString.range(of: marker)
        else { return false }
        // The query in the host (`https://%s.find.example/`): every host made from the
        // template's fixed parts around it is a results page.
        if let host = template.host?.lowercased(), host.contains(marker), let pageHost = url.host?.lowercased() {
            let parts = host.components(separatedBy: marker)
            let fixed = parts.reduce(0) { $0 + $1.count }
            return pageHost.count > fixed && pageHost.hasPrefix(parts[0]) && pageHost.hasSuffix(parts[parts.count - 1])
        }
        let head = String(template.absoluteString[..<range.lowerBound])
        let stem = bareAddress(head)
        let page = bareAddress(url.absoluteString)
        // Something must follow where the query goes: a template's bare host is not a search.
        return !stem.isEmpty && page.count > stem.count && page.hasPrefix(stem)
    }

    /// Lowercased, without the scheme and `www.`.
    private static func bareAddress(_ text: String) -> String {
        var text = text.lowercased()
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text.removeFirst(scheme.count)
        }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        return text
    }

    /// This completion after one more character typed into it: the rest of the same address when
    /// the text still runs along it ("git" + "h" keeps "ub.com"), else nil. Keeps the drawn text
    /// steady between a keystroke and its rows.
    public func narrowed(to text: String) -> InlineCompletion? {
        guard text.count > typed.count, text.hasPrefix(typed) else { return nil }
        let added = Array(text.dropFirst(typed.count))
        let rest = Array(suffix)
        guard added.count < rest.count else { return nil }
        // Where the host ends in the whole text: letters before it match in any case, the path's
        // letter for letter (as `make` matches them).
        let whole = Array(self.text)
        let start = whole.count - (Bare(self.text)?.text.count ?? whole.count)
        let hostEnd = whole[start...].firstIndex(where: { $0 == "/" || $0 == "?" }) ?? whole.count
        for (offset, (typedCharacter, suffixCharacter)) in zip(added, rest).enumerated() {
            let same = typed.count + offset < hostEnd
                ? typedCharacter.lowercased() == suffixCharacter.lowercased()
                : typedCharacter == suffixCharacter
            if !same { return nil }
        }
        return InlineCompletion(typed: text, suffix: String(rest.dropFirst(added.count)), url: url)
    }

    /// Hebrew, Arabic and the other right-to-left scripts, or a right-to-left mark: the field lays
    /// such text out from the other end, so nothing is drawn after it.
    public static func hasRightToLeftText(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF,
                 0x200F, 0x202B, 0x202E, 0x2067: true
            default: false
            }
        }
    }
}
