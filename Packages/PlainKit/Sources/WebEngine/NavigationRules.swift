import CoreGraphics
import Foundation

nonisolated public enum ContentMode: String, Sendable, Codable, Equatable {
    case mobile, desktop
}

/// Pure decisions the navigation handlers make, free of WebKit types.
nonisolated enum NavigationRules {
    enum SchemeKind: Equatable {
        /// http and https.
        case web
        /// Handled inside the web view: about, blob, data, javascript, and test schemes the pool
        /// registered.
        case inPage
        /// Another app's scheme (`mailto:`, `tel:`, `itms-apps:`, ...).
        case external
    }

    static let inPageSchemes: Set<String> = ["about", "blob", "data", "javascript", "file"]

    static func schemeKind(of url: URL, extraInPageSchemes: Set<String> = []) -> SchemeKind {
        guard let scheme = url.scheme?.lowercased() else { return .inPage }
        if scheme == "http" || scheme == "https" { return .web }
        if inPageSchemes.contains(scheme) || extraInPageSchemes.contains(scheme) { return .inPage }
        return .external
    }

    enum ExternalScheme: Equatable {
        /// Mail, Messages, phone, FaceTime: a real tap opens them at once.
        case direct
        /// Shortcuts.
        case alwaysAsk
        /// Any other app's scheme: asks.
        case generic
        /// Android's `intent:`: never handed to iOS; only its http(s) fallback loads.
        case intent
        /// Plain's own `plainbrowser:` links.
        case own
    }

    static func externalScheme(of url: URL) -> ExternalScheme {
        guard let scheme = url.scheme?.lowercased() else { return .generic }
        if scheme == "intent" { return .intent }
        if scheme == ownScheme || scheme.hasPrefix(ownScheme + ".") { return .own }
        if EngineChoices.directSchemes.contains(scheme) { return .direct }
        if EngineChoices.alwaysAskSchemes.contains(scheme) { return .alwaysAsk }
        return .generic
    }

    /// `plainbrowser`, and `plainbrowser.dev` in Plain Dev (`PlainLink.scheme`).
    static let ownScheme = "plainbrowser"

    /// `S.browser_fallback_url` in the `intent:` link's fragment, when that is an http or https
    /// address with a host.
    static func intentFallback(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "intent" else { return nil }
        let text = url.absoluteString
        guard let hash = text.firstIndex(of: "#") else { return nil }
        let key = "S.browser_fallback_url="
        for part in text[text.index(after: hash)...].split(separator: ";") where part.hasPrefix(key) {
            guard let address = String(part.dropFirst(key.count)).removingPercentEncoding,
                  let fallback = URL(string: address), let scheme = fallback.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", let host = fallback.host(), !host.isEmpty
            else { return nil }
            return fallback
        }
        return nil
    }

    enum ExternalAction: Equatable {
        /// With no question.
        case open
        /// "Open this link in another app?" (if the tab's gate and limit allow).
        case ask
        /// Load this web page in the tab instead (an `intent:` link's fallback).
        case load(URL)
        /// One of Plain's own links: the shell does what it says.
        case own
        case ignore
    }

    /// - Parameters:
    ///   - tapped: a real tap, or a link activation while an assistive technology runs
    ///     (`AppLinkRules.isTapped`).
    ///   - realTap: only this opens anything with no question: an assistive activation cannot be
    ///     told from a script's click, so it asks.
    static func externalAction(for url: URL, tapped: Bool, realTap: Bool, isMainFrame: Bool) -> ExternalAction {
        switch externalScheme(of: url) {
        case .intent:
            guard realTap, let fallback = intentFallback(url) else { return .ignore }
            return .load(fallback)
        case .own:
            return realTap ? .own : .ignore
        case .direct:
            if realTap { return .open }
            return tapped || isMainFrame ? .ask : .ignore
        case .alwaysAsk, .generic:
            // An iframe can't raise an app prompt without a tap.
            return tapped || isMainFrame ? .ask : .ignore
        }
    }

    /// An `http://` address WebKit's HTTPS-first try can't help: a local or private host, or an
    /// explicit port other than 80. None of these has a public certificate, and a server on an HTTP
    /// port that gets a TLS hello usually just waits, so the upgrade sits on a blank page for
    /// seconds. Every other `http://` address still tries HTTPS first
    /// (`FixedChoices.httpsUpgradeAlwaysOn`).
    static func keepsHTTPAsRequested(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host()?.lowercased(), !host.isEmpty else {
            return false
        }
        if let port = url.port, port != 80 { return true }
        let bare = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        if bare.contains(":") { return true }  // IPv6 literal
        if bare.split(separator: ".").count == 4, bare.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        if !bare.contains(".") { return true }  // localhost, an intranet name
        let localSuffixes = [".local", ".localhost", ".internal", ".home.arpa", ".lan"]
        return localSuffixes.contains { bare.hasSuffix($0) }
    }

    /// Desktop on a pane whose shorter side is at least `EngineChoices.desktopMinimumSide`, where
    /// wide panes get desktop sites at all.
    static func contentMode(forPaneSize size: CGSize, widePanesGetDesktop: Bool) -> ContentMode {
        widePanesGetDesktop && min(size.width, size.height) >= EngineChoices.desktopMinimumSide ? .desktop : .mobile
    }

    static func isAttachment(contentDisposition: String?) -> Bool {
        guard let value = contentDisposition?.trimmingCharacters(in: .whitespaces).lowercased() else {
            return false
        }
        return value == "attachment" || value.hasPrefix("attachment;") || value.hasPrefix("attachment ")
    }

    enum ResponseDecision: Equatable { case allow, download, cancel }

    /// Main frame: attachments, Wallet passes, system files and types WebKit can't show become
    /// downloads; anything WebKit renders shows inline. Subframes download only on an explicit
    /// attachment, so an ad iframe can't drop a file by serving an odd type. A pass or a system
    /// file (even as `text/plain`) downloads so it goes through the page's own session (cookies, a
    /// POST's answer).
    static func responseDecision(
        isMainFrame: Bool, canShowMIMEType: Bool, contentDisposition: String?, isWalletPass: Bool = false,
        isSystemFile: Bool = false
    ) -> ResponseDecision {
        if isAttachment(contentDisposition: contentDisposition) { return .download }
        if isMainFrame, isWalletPass || isSystemFile { return .download }
        if canShowMIMEType { return .allow }
        return isMainFrame ? .download : .cancel
    }

    /// WebKit shows these inline.
    static func isPDF(mimeType: String?) -> Bool {
        guard let mimeType = mimeType?.lowercased() else { return false }
        return mimeType == "application/pdf" || mimeType == "text/pdf" || mimeType == "application/x-pdf"
    }

    /// The host without a leading `www.`.
    static func siteKey(for url: URL?) -> String? {
        guard let host = url?.host()?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Universal links open only when a tapped link leaves the current site, as in Safari.
    static func isCrossSite(from current: URL?, to target: URL) -> Bool {
        guard let targetSite = siteKey(for: target) else { return false }
        return siteKey(for: current) != targetSite
    }

    static let certificateErrorCodes: Set<Int> = [
        NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid,
        NSURLErrorSecureConnectionFailed,
    ]

    static func isCertificateError(_ error: NSError) -> Bool {
        error.domain == NSURLErrorDomain && certificateErrorCodes.contains(error.code)
            && error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey] != nil
    }

    /// Not worth an error page: a cancelled load, and WebKit's "frame load interrupted" after a
    /// download decision.
    static func isSilentError(_ error: NSError) -> Bool {
        (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled)
            || (error.domain == "WebKitErrorDomain" && error.code == 102)
    }

    /// Safe to write: no path separators, no leading dots, not empty.
    static func sanitizedFilename(_ name: String) -> String {
        // One path component: no folder separator, and no control character (a line break or a
        // NUL).
        let cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? "_" : $0
        }))
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        guard !cleaned.isEmpty else { return "download" }
        // At most 200 bytes, cut between characters: a file name may be 255 bytes, and a kind's
        // extension may still be added.
        var short = ""
        for character in cleaned {
            guard short.utf8.count + character.utf8.count <= 200 else { break }
            short.append(character)
        }
        return short
    }
}

/// Counts events per key within a sliding window: popups, dialogs, external-app prompts and crash
/// reloads per tab.
nonisolated struct RateLimiter {
    let limit: Int
    let window: Duration
    private var events: [UUID: [ContinuousClock.Instant]] = [:]

    init(limit: Int, window: Duration) {
        self.limit = limit
        self.window = window
    }

    /// Records an event and returns whether it is within the limit.
    mutating func allow(_ key: UUID, at now: ContinuousClock.Instant = .now) -> Bool {
        var recent = events[key, default: []].filter { now - $0 < window }
        guard recent.count < limit else {
            events[key] = recent
            return false
        }
        recent.append(now)
        events[key] = recent
        return true
    }

    mutating func reset(_ key: UUID) {
        events[key] = nil
    }
}
