#if canImport(UIKit)
import BrowserCore
import Foundation
import ImageIO
import Storage
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Site icons end to end against the local server: asked once per site, stored per profile,
/// private ones in memory only, decoded at the size asked for.
@Suite(.serialized) @MainActor
struct FaviconServiceTests {
    static let site = "127.0.0.1"
    static let personal = SiteIconScope.profile(Profile.defaultID)

    /// A colored square with a clear border, a black mark on a clear ground, or an opaque square.
    enum Art: Sendable { case color, darkMark, opaque }

    nonisolated static func png(_ art: Art, side: Int = 128) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            let bounds = CGRect(origin: .zero, size: size)
            switch art {
            case .opaque:
                context.cgContext.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.7, alpha: 1))
                context.cgContext.fill(bounds)
            case .color:
                context.cgContext.setFillColor(CGColor(red: 1, green: 0.55, blue: 0.1, alpha: 1))
                context.cgContext.fillEllipse(in: bounds.insetBy(dx: 16, dy: 16))
            case .darkMark:
                context.cgContext.setFillColor(CGColor(gray: 0, alpha: 1))
                context.cgContext.fillEllipse(in: bounds.insetBy(dx: 20, dy: 20))
            }
        }
    }

    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        switch path {
        case "/linked", "/linked2":
            return .html("""
                <!doctype html><html><head><title>Linked</title>
                <link rel="icon" sizes="16x16" href="/small.png">
                <link rel="shortcut icon" sizes="128x128" href="/icon.png">
                <link rel="icon" type="image/svg+xml" href="/icon.svg">
                </head><body>linked</body></html>
                """)
        case "/bare":
            return .html("<!doctype html><html><head><title>Bare</title></head><body>bare</body></html>")
        case "/icon.png": return .data(png(.color), type: "image/png")
        case "/small.png": return .data(png(.opaque, side: 16), type: "image/png")
        case "/favicon.ico": return .data(png(.darkMark, side: 48), type: "image/x-icon")
        default: return .notFound
        }
    }

    func requests(_ harness: Harness, for path: String) -> Int {
        harness.server.requests.filter { $0.path == path }.count
    }

    @Test func thePagesIconIsFetchedOncePerSite() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let favicons = harness.pool.favicons
        var changes: [String?] = []
        favicons.onChange = { changes.append($0) }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        #expect(favicons.cachedIcon(site: Self.site, scope: Self.personal, pixelSize: 60) == nil)

        try await harness.load("/linked", in: tab)
        try await waitUntil("icon stored") { favicons.revision(site: Self.site, scope: Self.personal) > 0 }
        #expect(changes == [Self.site])
        // The 128 px icon (the smallest at least 60 px), not the 16 px one or the vector.
        #expect(requests(harness, for: "/icon.png") == 1)
        #expect(requests(harness, for: "/small.png") == 0)
        #expect(requests(harness, for: "/icon.svg") == 0)
        #expect(requests(harness, for: "/favicon.ico") == 0)

        let icon = try #require(await favicons.icon(site: Self.site, scope: Self.personal, pixelSize: 60))
        #expect(icon.image.cgImage?.width == 60 && icon.image.cgImage?.height == 60, "decoded at the size asked for")
        #expect(icon.style == .glyph)
        #expect(favicons.cachedIcon(site: Self.site, scope: Self.personal, pixelSize: 60) != nil, "in memory for the next row")

        // More pages of the site ask for nothing.
        try await harness.load("/linked2", in: tab)
        try await harness.load("/bare", in: tab)
        try await Task.sleep(for: .milliseconds(300))
        #expect(requests(harness, for: "/icon.png") == 1)
        #expect(requests(harness, for: "/favicon.ico") == 0)
        #expect(changes == [Self.site])
    }

    @Test func aPageWithoutLinksUsesFaviconIco() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let favicons = harness.pool.favicons
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/bare", in: tab)
        try await waitUntil("icon stored") { favicons.revision(site: Self.site, scope: Self.personal) > 0 }
        #expect(requests(harness, for: "/favicon.ico") == 1)
        let icon = try #require(await favicons.icon(site: Self.site, scope: Self.personal, pixelSize: 48))
        #expect(icon.style == .darkGlyph, "a black mark on a clear ground asks for a light plate at night")
    }

    /// A valid PNG whose size is padded past `minBytes` via an RFC 2083 `tEXt` chunk before `IEND`.
    nonisolated static func paddedPNG(_ art: Art, minBytes: Int) -> Data {
        let base = Self.png(art)
        guard base.count < minBytes, base.count >= 12 else { return base }
        let payloadLength = (minBytes - base.count) + 16
        var chunkBody = Data("tEXtpad\0".utf8)
        chunkBody.append(Data(repeating: UInt8(ascii: "a"), count: payloadLength))
        let dataLength = UInt32(chunkBody.count - 4).bigEndian
        let table: [UInt32] = (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xEDB8_8320 : (c >> 1) }
            return c
        }
        var crc: UInt32 = 0xFFFF_FFFF
        for b in chunkBody { crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        let crcBE = (crc ^ 0xFFFF_FFFF).bigEndian
        var out = Data()
        out.reserveCapacity(base.count + chunkBody.count + 8)
        out.append(base.prefix(base.count - 12))
        withUnsafeBytes(of: dataLength) { out.append(contentsOf: $0) }
        out.append(chunkBody)
        withUnsafeBytes(of: crcBE) { out.append(contentsOf: $0) }
        out.append(base.suffix(12))
        return out
    }

    @Test func anOversizedIconIsSkippedForTheNextCandidate() async throws {
        // A valid, decodable PNG padded past `faviconMaxBytes` and served without Content-Length
        // (-1) so only the incremental chunk byte cap rejects `/huge.png` in favor of `/favicon.ico`.
        let oversized = Self.paddedPNG(.opaque, minBytes: FixedChoices.faviconMaxBytes + 1)
        #expect(oversized.count > FixedChoices.faviconMaxBytes)
        #expect(FaviconService.normalized(oversized) != nil, "padded PNG must decode so only the byte cap rejects it")
        let fallback = Self.png(.color)
        let harness = try await Harness(route: { request in
            switch request.path {
            case "/huge-page":
                return .html("""
                    <!doctype html><html><head><title>Huge</title>
                    <link rel="icon" sizes="128x128" href="/huge.png">
                    </head><body>huge</body></html>
                    """)
            case "/huge.png":
                return .data(oversized, type: "image/png", headers: ["X-Omit-Length": "1"])
            case "/favicon.ico":
                return .data(fallback, type: "image/png")
            default:
                return .notFound
            }
        })
        defer { harness.cleanUp() }
        let favicons = harness.pool.favicons
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/huge-page", in: tab)
        try await waitUntil("fallback icon stored") { favicons.revision(site: Self.site, scope: Self.personal) > 0 }
        #expect(requests(harness, for: "/huge.png") == 1)
        #expect(requests(harness, for: "/favicon.ico") == 1)
        let icon = try #require(await favicons.icon(site: Self.site, scope: Self.personal, pixelSize: 48))
        #expect(icon.style == .glyph)
    }

    @Test func aSiteWithNoIconIsAskedOnceAndShowsNone() async throws {
        let harness = try await Harness(route: { request in
            if request.path == "/favicon.ico" { return TestServer.Response.notFound }
            return TestServer.Response.html("<!doctype html><title>None</title><body>none</body>")
        })
        defer { harness.cleanUp() }
        let favicons = harness.pool.favicons
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/one", in: tab)
        try await waitUntil("asked") { requests(harness, for: "/favicon.ico") == 1 }
        try await harness.load("/two", in: tab)
        try await Task.sleep(for: .milliseconds(300))
        #expect(requests(harness, for: "/favicon.ico") == 1)
        #expect(await favicons.icon(site: Self.site, scope: Self.personal, pixelSize: 60) == nil)
        #expect(favicons.revision(site: Self.site, scope: Self.personal) == 0)
    }

    @Test func privateIconsStayInMemoryAndGoWithTheSession() async throws {
        let database = try AppDatabase.inMemory()
        let server = try await TestServer(route: Self.route)
        defer { server.stop() }
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-icons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // Its own center: the clear below reaches this test's icon service only.
        let notices = NotificationCenter()
        let pool = WebViewPool(
            dataStore: .nonPersistent(), thumbnailDirectory: directory.appending(path: "Thumbnails"),
            downloadDirectory: directory.appending(path: "Downloads"), iconDatabases: { _ in database },
            iconNotices: notices
        )
        let host = FakeHost()
        pool.host = host
        host.pool = pool
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.isHidden = false
        defer { window.isHidden = true }
        let favicons = pool.favicons

        let secret = pool.makeTab(isPrivate: true)
        pool.attach(secret, to: window)
        secret.load(server.url("/linked"))
        try await waitUntil("private icon") { favicons.revision(site: Self.site, scope: .privateTabs) > 0 }
        #expect(await favicons.icon(site: Self.site, scope: .privateTabs, pixelSize: 60) != nil)
        #expect(try await database.favicon(forHost: Self.site) == nil, "nothing of a private tab reaches the database")
        #expect(await favicons.icon(site: Self.site, scope: Self.personal, pixelSize: 60) == nil, "nor a regular tab's row")

        // A decode still running when the session ends gives nothing and leaves nothing behind.
        async let late = favicons.icon(site: Self.site, scope: .privateTabs, pixelSize: 44)
        async let joined = favicons.icon(site: Self.site, scope: .privateTabs, pixelSize: 44)
        pool.close(secret)
        pool.endPrivateSession()
        #expect(await late == nil)
        #expect(await joined == nil, "a row that joined the decode gets nothing either")
        #expect(favicons.cachedIcon(site: Self.site, scope: .privateTabs, pixelSize: 44) == nil)
        #expect(await favicons.icon(site: Self.site, scope: .privateTabs, pixelSize: 60) == nil)
        #expect(favicons.cachedIcon(site: Self.site, scope: .privateTabs, pixelSize: 60) == nil)

        // A regular tab's icon is stored in its profile's database, as a small PNG.
        let tab = pool.makeTab()
        pool.attach(tab, to: window)
        tab.load(server.url("/linked"))
        try await waitUntil("stored icon") { favicons.revision(site: Self.site, scope: Self.personal) > 0 }
        let stored = try #require(try await database.favicon(forHost: Self.site))
        let source = try #require(CGImageSourceCreateWithData(stored.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == FixedChoices.faviconStoredPixelSize, "scaled down before it is stored")
        #expect(stored.data.count < 20_000)

        // Clear History and Data: memory follows the database.
        notices.post(name: FaviconService.storedIconsWillClear, object: nil)
        // While the clear runs no icon is fetched, so none can be written after it.
        tab.load(server.url("/linked2"))
        try await Task.sleep(for: .milliseconds(600))
        try await database.clearFavicons()
        #expect(try await database.favicon(forHost: Self.site) == nil)
        notices.post(name: FaviconService.storedIconsCleared, object: nil)
        #expect(favicons.cachedIcon(site: Self.site, scope: Self.personal, pixelSize: 60) == nil)
        #expect(await favicons.icon(site: Self.site, scope: Self.personal, pixelSize: 60) == nil)
    }

    @Test func decodingReadsTheStyleFromThePixels() throws {
        let opaque = try #require(FaviconService.normalized(Self.png(.opaque)))
        #expect(FaviconService.decodeNow(opaque, pixelSize: 60)?.style == .tile)
        let dark = try #require(FaviconService.normalized(Self.png(.darkMark)))
        #expect(FaviconService.decodeNow(dark, pixelSize: 60)?.style == .darkGlyph)
        let color = try #require(FaviconService.normalized(Self.png(.color)))
        #expect(FaviconService.decodeNow(color, pixelSize: 60)?.style == .glyph)
        // A tracking pixel, or anything that is no image, is no icon.
        #expect(FaviconService.normalized(Self.png(.opaque, side: 1)) == nil)
        #expect(FaviconService.normalized(Data("<html>".utf8)) == nil)
    }
}
#endif
