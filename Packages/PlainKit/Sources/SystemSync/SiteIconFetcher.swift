import BrowserCore
import Foundation
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

/// Fetches the icon of a favorite's site that Plain has none for (the seam tests replace).
public protocol SiteIconFetching: Sendable {
    /// The site's icon as a PNG no larger than `FixedChoices.faviconStoredPixelSize`, or nil.
    func icon(for page: URL) async -> Data?
}

/// A favorite saved but never visited has no icon from its pages (`FaviconService` asks a page
/// once it loads). This asks the site directly for the icons every site may serve at fixed
/// addresses, `/apple-touch-icon.png` then `/favicon.ico`, as `FaviconService` does for its last
/// resort: no cookies, no cache, no credentials, a size limit, and no redirect to plain HTTP from
/// HTTPS or to another host on this device or the local network.
public struct LiveSiteIconFetcher: SiteIconFetching {
    private let session: URLSession

    public init() {
        self.init(session: Self.liveSession)
    }

    /// Tests: a session whose requests a stub answers.
    init(session: URLSession) {
        self.session = session
    }

    public func icon(for page: URL) async -> Data? {
        guard let scheme = page.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = page.host(), !host.isEmpty else { return nil }
        var root = URLComponents()
        root.scheme = scheme
        root.host = host
        root.port = page.port
        let guardian = RedirectGuard(page: page)
        for path in ["/apple-touch-icon.png", "/favicon.ico"] {
            root.path = path
            guard let url = root.url else { continue }
            var request = URLRequest(url: url)
            request.setValue("image/png,image/*;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")
            guard let data = await Self.download(request, in: session, guardian: guardian), let png = Self.normalized(data)
            else { continue }
            return png
        }
        return nil
    }

    /// The body of a 2xx answer, read only up to `FixedChoices.faviconMaxBytes`.
    private static func download(_ request: URLRequest, in session: URLSession, guardian: RedirectGuard) async -> Data? {
        guard let (bytes, response) = try? await session.bytes(for: request, delegate: guardian),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        let limit = FixedChoices.faviconMaxBytes
        guard response.expectedContentLength <= Int64(limit) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { return nil }
            }
        } catch {
            return nil
        }
        return data
    }

    private static let liveSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = FixedChoices.faviconTimeout
        configuration.timeoutIntervalForResource = FixedChoices.faviconTimeout * 2
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

    /// The largest image in `data` (an .ico holds several), scaled down to the stored size, as
    /// PNG; nil for anything that is not an image or is too small to be an icon.
    static func normalized(_ data: Data) -> Data? {
        #if canImport(ImageIO)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        var best = (index: -1, side: 0)
        for index in 0..<CGImageSourceGetCount(source) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { continue }
            if min(width, height) > best.side { best = (index, min(width, height)) }
        }
        guard best.index >= 0, best.side >= 8 else { return nil }
        let thumbnail = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: FixedChoices.faviconStoredPixelSize,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, best.index, thumbnail) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
        #else
        return nil
        #endif
    }
}

/// Redirects keep to the favorite's own reach: no HTTPS to HTTP, no credentials, and no other
/// host that names this device or the local network.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    let page: URL

    init(page: URL) {
        self.page = page
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, Self.allows(url, from: page) else { return nil }
        return request
    }

    /// Whether a redirect of `page`'s icon request may go to `url`.
    static func allows(_ url: URL, from page: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host()?.lowercased(), !host.isEmpty, url.user() == nil, url.password() == nil
        else { return false }
        if scheme == "http", page.scheme?.lowercased() != "http" { return false }
        if host != page.host()?.lowercased(), looksLocal(host) { return false }
        return true
    }

    /// Names and literal addresses of this device or the local network: localhost, `.local` and
    /// `.internal` names, single-label names, and IP literals (a favorite's icon never needs one
    /// on another host).
    static func looksLocal(_ host: String) -> Bool {
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") || name.hasSuffix(".internal") {
            return true
        }
        if !name.contains(".") || name.contains(":") { return true }
        return name.allSatisfy { $0.isNumber || $0 == "." }
    }
}
