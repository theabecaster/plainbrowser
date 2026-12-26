import Foundation

/// Why a page couldn't load, in the user's terms, and Plain's one sentence for it
/// (docs/ui-reference.md, "Wording": Plain writes error messages from known cases, never WebKit's
/// or the server's text). The error page shows the sentence and one button, Try Again (for
/// `blockedByPlain`, Go Back and Open Anyway).
public enum LoadFailure: Equatable, Sendable {
    /// No network: Wi-Fi and cellular are off, or the connection dropped.
    case offline
    /// The name doesn't resolve: a typo, or the site is gone.
    case notFound
    /// The host refused the connection: it is there, but nothing is serving on that port.
    case refused
    /// The host couldn't be reached at all (no route, or no answer to the connection).
    case notAnswering
    /// The host took too long.
    case timedOut
    /// The secure connection failed: a bad or untrusted certificate, or a TLS failure.
    case notPrivate
    /// The address itself can't be loaded.
    case badAddress
    /// The site sends the page round in circles.
    case redirectLoop
    /// The server answered with something that isn't a page.
    case badResponse
    /// A port the engine never opens (WebKit's restricted ports: 9, 25 and the like), so the
    /// request never leaves the device.
    case blockedPort
    /// Screen Time or a content filter blocked the site (WebKit's FrameLoadBlockedByContentFilter,
    /// 105, and FrameLoadBlockedByRestrictions, 106). Where the filter has a page of its own,
    /// WebKit loads it next, which clears this one.
    case restricted
    /// Plain's own content blocking blocked the page (WebKit's FrameLoadBlockedByContentBlocker,
    /// 104): a rule meant for this page (`$document`), since the lists never block the page the
    /// user opened otherwise (docs/decisions.md, "Content blocking lists").
    case blockedByPlain
    /// Anything else.
    case other

    /// The page could not be reached: only waiting or trying again helps, so its error page has the
    /// lost page to fly meanwhile. Not where there is a choice to make, a warning to read, or
    /// something of the page's own to fix.
    public var isUnreachable: Bool {
        switch self {
        case .offline, .notFound, .refused, .notAnswering, .timedOut: true
        case .notPrivate, .badAddress, .redirectLoop, .badResponse, .blockedPort, .restricted, .blockedByPlain, .other: false
        }
    }

    /// Classifies an error by its domain and code. CFNetwork's codes are the same numbers as
    /// `NSURLError`'s; `underlying` is the error's `NSUnderlyingErrorKey`, checked when the outer
    /// one is not a known network error (WebKit wraps some). "Can't connect to host" is a refused
    /// connection, as browsers name it (Chrome's ERR_CONNECTION_REFUSED), unless CFNetwork's
    /// POSIX code under it (`_kCFStreamErrorCodeKey`, `streamCode`) names another cause, such as
    /// no route to the host: then the site isn't answering. WebKit's network process does not
    /// pass that key on (measured: a refused port reached Plain without it), so it is usually nil.
    public init(domain: String, code: Int, underlying: (domain: String, code: Int)? = nil, streamCode: Int? = nil) {
        let networkDomains: Set<String> = [NSURLErrorDomain, "kCFErrorDomainCFNetwork"]
        if domain == Self.webKitDomain, code == Self.webKitRestrictedPort {
            self = .blockedPort
            return
        }
        if domain == Self.webKitDomain, code == Self.webKitContentBlocker {
            self = .blockedByPlain
            return
        }
        if domain == Self.webKitDomain, Self.webKitContentFilter.contains(code) {
            self = .restricted
            return
        }
        guard networkDomains.contains(domain), let failure = Self.network(code) else {
            if let underlying, networkDomains.contains(underlying.domain), let failure = Self.network(underlying.code) {
                self = Self.refined(failure, streamCode: streamCode)
            } else {
                self = .other
            }
            return
        }
        self = Self.refined(failure, streamCode: streamCode)
    }

    /// Darwin's `ECONNREFUSED`: the host answered the connection with a reset.
    static let connectionRefused = 61

    private static func refined(_ failure: LoadFailure, streamCode: Int?) -> LoadFailure {
        guard failure == .notAnswering else { return failure }
        return streamCode == nil || streamCode == connectionRefused ? .refused : .notAnswering
    }

    /// WebKit's error domain and its "cannot use restricted port" code
    /// (`WebKitErrorCannotUseRestrictedPort`).
    static let webKitDomain = "WebKitErrorDomain"
    static let webKitRestrictedPort = 103
    /// WebKit's content blocker code: a `WKContentRuleList` (Plain's own lists) blocked the page.
    /// WebKit's `WKErrorRef.h`: 104 FrameLoadBlockedByContentBlocker, 105
    /// FrameLoadBlockedByContentFilter, 106 FrameLoadBlockedByRestrictions.
    static let webKitContentBlocker = 104
    /// WebKit's content filter and restrictions codes (Screen Time, parental controls).
    static let webKitContentFilter: Set<Int> = [105, 106]

    private static func network(_ code: Int) -> LoadFailure? {
        switch code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive:
            .offline
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            .notFound
        case NSURLErrorCannotConnectToHost:
            .notAnswering
        case NSURLErrorTimedOut:
            .timedOut
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorSecureConnectionFailed, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired:
            .notPrivate
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
            .badAddress
        case NSURLErrorHTTPTooManyRedirects, NSURLErrorRedirectToNonExistentLocation:
            .redirectLoop
        case NSURLErrorBadServerResponse, NSURLErrorZeroByteResource, NSURLErrorCannotDecodeContentData,
             NSURLErrorCannotDecodeRawData, NSURLErrorCannotParseResponse:
            .badResponse
        default:
            nil
        }
    }

    /// One plain sentence, sentence case, no jargon.
    public var message: String {
        switch self {
        case .offline: String(localized: "You're offline.")
        case .notFound: String(localized: "Plain can't find this site.")
        case .refused: String(localized: "The site refused the connection.")
        case .notAnswering: String(localized: "The site isn't answering.")
        case .timedOut: String(localized: "The site took too long to answer.")
        case .notPrivate: String(localized: "This site's connection isn't private.")
        case .badAddress: String(localized: "This address doesn't work.")
        case .redirectLoop: String(localized: "This site keeps redirecting.")
        case .badResponse: String(localized: "The site sent something Plain can't show.")
        case .blockedPort: String(localized: "Plain doesn't open pages on this port.")
        case .restricted: String(localized: "This site is restricted on this device.")
        case .blockedByPlain: String(localized: "Plain's ad and tracker blocking stopped this page.")
        case .other: String(localized: "Plain couldn't open this page.")
        }
    }
}
