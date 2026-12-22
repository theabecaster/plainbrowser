#if DEBUG
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import Testing
import UniformTypeIdentifiers

/// The card builder's offline parts (docs/research/messages-proofs.md): no request leaves here.
@Suite struct CardBuilderTests {
    @Test func refusedHostsAreNeverFetched() async {
        let build = await CardBuilder().build(URL(string: "http://www.instagram.com/p/CUyGAcRJBLx/")!)
        // Recognized, so the card keeps the canonical https address, but the http page is refused.
        #expect(build.card.platform == .instagram)
        let local = await CardBuilder().build(URL(string: "https://192.168.0.10/p/x")!)
        #expect(local.failure == "refusedHost")
        #expect(local.card.isFallback)
        // Its text was never read: no text time, no picture, and nothing told as ready.
        #expect(local.textMs == nil && local.pictureMs == nil && local.card.imageAspect == nil)
    }

    @Test func imagesAreThumbnailedAndReencoded() throws {
        let data = try Self.png(width: 4000, height: 2000)
        let (jpeg, aspect) = try #require(CardBuilder.thumbnail(data))
        #expect(abs(aspect - 2) < 0.01)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        // Decoded at the card's size, never the picture's own.
        #expect((properties[kCGImagePropertyPixelWidth] as? Int) == LinkFetchRules.cardPixels)
        #expect(CardBuilder.thumbnail(Data("not an image".utf8)) == nil)
    }

    @Test func chunkedHeadStopWorksAcrossChunkBoundaries() async {
        let id = UUID().uuidString
        let stopped = Signal()
        SplitHeadPages.register(id: id, stopped: stopped)
        defer { SplitHeadPages.unregister(id: id) }
        // The stub deliberately withholds EOF after `</HEAD>`; without early termination this
        // build would wait out the deadline and fail with `timedOut`.
        let build = await CardBuilder(protocols: [SplitHeadPages.self]).build(
            URL(string: "https://example.com/post/split/\(id)")!, within: 2.0
        )
        #expect(build.source == "opengraph" && build.failure == nil)
        #expect(build.card.title == "Split Head Title")
        #expect(build.card.caption == "Found before split marker")
        await stopped.wait()
    }

    @Test func cancellationWhileAwaitingHeadersDoesNotStrandContinuation() async {
        let builder = CardBuilder(protocols: [StalledPages.self])
        let id = UUID().uuidString
        let started = Signal()
        let stopped = Signal()
        StalledPages.register(id: id, started: started, stopped: stopped)
        defer { StalledPages.unregister(id: id) }
        let url = URL(string: "https://example.com/post/stall/\(id)")!
        let task = Task { await builder.build(url, within: 10.0) }
        await started.wait()
        task.cancel()
        let build = await task.value
        #expect(build.source == "none")
        await stopped.wait()

        // Exercise the cancellation-around-registration race window across rapid cancels.
        for i in 0..<20 {
            let raceURL = URL(string: "https://example.com/post/race/\(id)/\(i)")!
            let raceTask = Task { await builder.build(raceURL, within: 10.0) }
            raceTask.cancel()
            _ = await raceTask.value
        }
    }

    private final class Signal: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func fire() {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                guard !fired else { return [] }
                fired = true
                let w = waiters
                waiters = []
                return w
            }
            for c in pending { c.resume() }
        }

        func wait() async {
            await withCheckedContinuation { c in
                let resumeNow = lock.withLock { () -> Bool in
                    if fired { return true }
                    waiters.append(c)
                    return false
                }
                if resumeNow { c.resume() }
            }
        }
    }

    private final class SplitHeadPages: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var hooks: [String: Signal] = [:]

        static func register(id: String, stopped: Signal) {
            lock.withLock { hooks[id] = stopped }
        }

        static func unregister(id: String) {
            lock.withLock { _ = hooks.removeValue(forKey: id) }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else { return }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Split `</HEAD>` across chunks and intentionally withhold EOF so only early stop completes.
            client?.urlProtocol(self, didLoad: Data("<html><head><meta property=\"og:title\" content=\"Split Head Title\"><meta property=\"og:description\" content=\"Found before split marker\"></HE".utf8))
            client?.urlProtocol(self, didLoad: Data("AD><body><meta property=\"og:title\" content=\"Ignored Body\">".utf8))
        }

        override func stopLoading() {
            guard let id = request.url?.lastPathComponent else { return }
            Self.lock.withLock { Self.hooks[id] }?.fire()
        }
    }

    private final class StalledPages: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var hooks: [String: (started: Signal, stopped: Signal)] = [:]

        static func register(id: String, started: Signal, stopped: Signal) {
            lock.withLock { hooks[id] = (started, stopped) }
        }

        static func unregister(id: String) {
            lock.withLock { _ = hooks.removeValue(forKey: id) }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let id = request.url?.lastPathComponent else { return }
            Self.lock.withLock { Self.hooks[id] }?.started.fire()
        }

        override func stopLoading() {
            guard let id = request.url?.lastPathComponent else { return }
            Self.lock.withLock { Self.hooks[id] }?.stopped.fire()
        }
    }

    private static func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }
}
#endif
