#if canImport(ImageIO)
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
@testable import SystemSync
import Testing
import UniformTypeIdentifiers

/// The icon fetch for a favorite never visited (`LiveSiteIconFetcher`): where its redirects may
/// go, the size limit, and what it keeps of an image. A stub answers every request: no network.
@Suite struct SiteIconFetcherTests {
    // MARK: Redirects

    private let page = URL(string: "https://example.com/some/page")!

    private func allows(_ target: String, from page: URL? = nil) -> Bool {
        RedirectGuard.allows(URL(string: target)!, from: page ?? self.page)
    }

    @Test func aRedirectToAnotherPublicSiteOverHTTPSIsFollowed() {
        #expect(allows("https://cdn.example.net/icon.png"))
        #expect(allows("https://example.com/icons/apple-touch-icon.png"))
    }

    @Test func anHTTPSPageNeverRedirectsToPlainHTTP() {
        #expect(!allows("http://example.com/favicon.ico"))
        #expect(!allows("HTTP://cdn.example.net/favicon.ico"))
        // A page that is plain HTTP already may stay on it.
        #expect(allows("http://cdn.example.net/favicon.ico", from: URL(string: "http://example.com/")!))
    }

    @Test func aRedirectCarryingCredentialsIsRefused() {
        #expect(!allows("https://user@example.com/favicon.ico"))
        #expect(!allows("https://user:secret@cdn.example.net/favicon.ico"))
    }

    @Test func onlyWebAddressesAreFollowed() {
        #expect(!allows("file:///etc/passwd"))
        #expect(!allows("ftp://example.com/favicon.ico"))
        #expect(!allows("data:image/png;base64,AAAA"))
    }

    @Test(arguments: [
        "localhost", "LOCALHOST", "localhost.", "api.localhost", "printer.local", "nas.internal", "router",
        "127.0.0.1", "127.1", "10.0.0.1", "192.168.1.1", "169.254.169.254", "[::1]", "[fe80::1]",
    ])
    func noRedirectReachesThisDeviceOrTheLocalNetwork(host: String) {
        #expect(!allows("https://\(host)/favicon.ico"), "\(host)")
    }

    @Test func aFavoriteOnTheLocalNetworkMayRedirectWithinItsOwnHost() {
        let router = URL(string: "http://router/admin")!
        #expect(allows("http://router/favicon.ico", from: router))
        #expect(!allows("http://nas/favicon.ico", from: router), "another local host")
    }

    // MARK: Fetching

    @Test func theTouchIconComesFirstAsAStoredSizePNG() async throws {
        let site = StubSite()
        site.answer("/apple-touch-icon.png", body: try png(side: 180, color: .blue))
        site.answer("/favicon.ico", body: try png(side: 32, color: .red))
        let icon = try #require(await site.fetcher.icon(for: site.page))
        let image = try decoded(icon)
        #expect(max(image.width, image.height) == FixedChoices.faviconStoredPixelSize)
        #expect(try centerColor(of: icon) == .blue)
        #expect(site.requested == ["/apple-touch-icon.png"])
    }

    @Test func aMissingTouchIconFallsBackToTheFavicon() async throws {
        let site = StubSite()
        site.answer("/apple-touch-icon.png", status: 404, body: Data("<html>Not found</html>".utf8))
        site.answer("/favicon.ico", body: try png(side: 32, color: .red))
        let icon = try #require(await site.fetcher.icon(for: site.page))
        #expect(try centerColor(of: icon) == .red)
        #expect(site.requested == ["/apple-touch-icon.png", "/favicon.ico"])
    }

    @Test func aPageThatAnswersWithoutAnImageHasNoIcon() async throws {
        let site = StubSite()
        let html = Data("<!doctype html><title>Home</title>".utf8)
        site.answer("/apple-touch-icon.png", body: html)
        site.answer("/favicon.ico", body: html)
        #expect(await site.fetcher.icon(for: site.page) == nil)
    }

    @Test func onlyWebPagesAreAsked() async {
        let site = StubSite()
        #expect(await site.fetcher.icon(for: URL(string: "file:///tmp/page.html")!) == nil)
        #expect(await site.fetcher.icon(for: URL(string: "about:blank")!) == nil)
        #expect(site.requested.isEmpty)
    }

    @Test func anIconDeclaredLargerThanTheLimitIsNeverRead() async throws {
        let limit = FixedChoices.faviconMaxBytes
        let site = StubSite()
        // A real icon, declared over the limit.
        site.answer("/apple-touch-icon.png", body: try png(side: 64, color: .blue), length: .declared(limit + 1))
        #expect(await site.fetcher.icon(for: site.page) == nil)

        // The same icon declared honestly is kept.
        let honest = StubSite()
        honest.answer("/apple-touch-icon.png", body: try png(side: 64, color: .blue))
        #expect(await honest.fetcher.icon(for: honest.page) != nil)
    }

    @Test func aBodyThatStreamsPastTheLimitIsDropped() async throws {
        let limit = FixedChoices.faviconMaxBytes
        let icon = try png(side: 64, color: .blue)
        // No length declared: only the bytes read tell. Padding after the image's end keeps it an image.
        let atLimit = icon + Data(count: limit - icon.count)
        let site = StubSite()
        site.answer("/apple-touch-icon.png", body: atLimit, length: .none)
        #expect(await site.fetcher.icon(for: site.page) != nil, "exactly the limit is read")

        let over = StubSite()
        over.answer("/apple-touch-icon.png", body: atLimit + Data([0]), length: .none)
        #expect(await over.fetcher.icon(for: over.page) == nil)
    }

    // MARK: The stored image

    @Test func theLargestFrameOfAnIcoIsKept() throws {
        let ico = try icoFile([png(side: 16, color: .red), png(side: 64, color: .blue), png(side: 32, color: .green)])
        let icon = try #require(LiveSiteIconFetcher.normalized(ico))
        #expect(try centerColor(of: icon) == .blue)
    }

    @Test func anImageTooSmallToBeAnIconIsDropped() throws {
        #expect(LiveSiteIconFetcher.normalized(try png(side: 7, color: .blue)) == nil)
        #expect(LiveSiteIconFetcher.normalized(try png(side: 8, color: .blue)) != nil)
        // A strip is as small as its short side.
        #expect(LiveSiteIconFetcher.normalized(try png(width: 200, height: 6, color: .blue)) == nil)
    }

    @Test func aLargeImageIsScaledDownToTheStoredSize() throws {
        let icon = try #require(LiveSiteIconFetcher.normalized(try png(side: 512, color: .green)))
        let image = try decoded(icon)
        #expect(max(image.width, image.height) == FixedChoices.faviconStoredPixelSize)
        #expect(try centerColor(of: icon) == .green)
    }

    @Test func dataThatIsNoImageIsDropped() {
        #expect(LiveSiteIconFetcher.normalized(Data()) == nil)
        #expect(LiveSiteIconFetcher.normalized(Data("GIF89a, but not really".utf8)) == nil)
    }
}

// MARK: - Images

private enum Ink: Equatable {
    case red, green, blue, other

    var rgb: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .red: (1, 0, 0)
        case .green: (0, 1, 0)
        case .blue: (0, 0, 1)
        case .other: (0.5, 0.5, 0.5)
        }
    }
}

private struct ImageError: Error {}

private func png(side: Int, color: Ink) throws -> Data {
    try png(width: side, height: side, color: color)
}

private func png(width: Int, height: Int, color: Ink) throws -> Data {
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { throw ImageError() }
    let (r, g, b) = color.rgb
    context.setFillColor(red: r, green: g, blue: b, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else { throw ImageError() }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
        throw ImageError()
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw ImageError() }
    return output as Data
}

/// An .ico file whose frames are PNGs (the format allows it since Windows Vista).
private func icoFile(_ frames: [Data]) throws -> Data {
    var data = Data()
    func le16(_ value: Int) { data.append(contentsOf: [UInt8(value & 0xff), UInt8(value >> 8 & 0xff)]) }
    func le32(_ value: Int) { le16(value & 0xffff); le16(value >> 16 & 0xffff) }
    le16(0)
    le16(1)
    le16(frames.count)
    var offset = 6 + 16 * frames.count
    for frame in frames {
        let side = try decoded(frame).width
        data.append(contentsOf: [UInt8(side >= 256 ? 0 : side), UInt8(side >= 256 ? 0 : side), 0, 0])
        le16(1)
        le16(32)
        le32(frame.count)
        le32(offset)
        offset += frame.count
    }
    for frame in frames { data.append(frame) }
    return data
}

private func decoded(_ data: Data) throws -> CGImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ImageError() }
    return image
}

/// The color at the image's center, as one of the test inks.
private func centerColor(of data: Data) throws -> Ink {
    let image = try decoded(data)
    var pixel = [UInt8](repeating: 0, count: 4)
    let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        // The image's center pixel lands on the one-pixel canvas.
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return true
    }
    guard drawn else { throw ImageError() }
    switch (pixel[0] > 200, pixel[1] > 200, pixel[2] > 200) {
    case (true, false, false): return .red
    case (false, true, false): return .green
    case (false, false, true): return .blue
    default: return .other
    }
}

// MARK: - The stub site

/// One site's answers, under a host no other test uses, served by `StubProtocol`. Its answers,
/// its request log and its session go with it.
private final class StubSite: Sendable {
    let host = "icons-\(UUID().uuidString.lowercased()).example"
    var page: URL { URL(string: "https://\(host)/a/page")! }
    let fetcher: LiveSiteIconFetcher
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: configuration)
        fetcher = LiveSiteIconFetcher(session: session)
    }

    deinit {
        session.invalidateAndCancel()
        let host = host
        StubProtocol.routes.withLock { $0 = $0.filter { !$0.key.hasPrefix(host) } }
        StubProtocol.requests.withLock { $0[host] = nil }
    }

    enum Length {
        /// The body's own length.
        case actual
        case declared(Int)
        /// No Content-Length: only the bytes read tell.
        case none
    }

    func answer(_ path: String, status: Int = 200, body: Data, length: Length = .actual) {
        let length: Int? = switch length {
        case .actual: body.count
        case .declared(let declared): declared
        case .none: nil
        }
        StubProtocol.routes.withLock { $0["\(host)\(path)"] = StubProtocol.Answer(status: status, body: body, length: length) }
    }

    var requested: [String] {
        StubProtocol.requests.withLock { $0[host] ?? [] }
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable {
        var status: Int
        var body: Data
        var length: Int?
    }

    static let routes = Mutex<[String: Answer]>([:])
    static let requests = Mutex<[String: [String]]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requests.withLock { $0[host, default: []].append(url.path()) }
        let answer = Self.routes.withLock { $0["\(host)\(url.path())"] }
            ?? Answer(status: 404, body: Data(), length: 0)
        var headers = ["Content-Type": "application/octet-stream"]
        if let length = answer.length { headers["Content-Length"] = String(length) }
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // In pieces, as a body arrives from the network.
        var start = 0
        while start < answer.body.count {
            let end = min(start + 64 * 1024, answer.body.count)
            client?.urlProtocol(self, didLoad: answer.body.subdata(in: start ..< end))
            start = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
