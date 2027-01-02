#if DEBUG
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Films and measurements of photos on their way over a slow link (`-PlainMessagesDesign slow-photos`), for
/// `scripts/matrix.sh --record`. Prints when each scene began, to cut the film. Skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner.
@MainActor
final class PhotoComingCaptureTests: XCTestCase {
    func testFilm() throws { try play("photo,long,stall,steps,album,video,now") }
    func testFilmShort() throws { try play("photo,album") }
    func testFilmWords() throws { try play("photo,long,stall") }
    func testFilmPile() throws {
        try play("pile") { app, elapsed in
            guard elapsed >= 8 else { return false }
            let card = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.62))
            card.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.62)))
            return true
        }
    }

    /// Ends on what is under the chat: the private tab.
    func testFilmPrivate() throws {
        try play("photo", ["-PlainPrivate"]) { app, elapsed in
            guard elapsed >= 10 else { return false }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.07, dy: 0.11)).tap()
            app.buttons["messages.done"].firstMatch.tap()
            pause(3)
            return true
        }
    }
    /// For every screen: taking shape, no signal, three more of an album; then what stays.
    func testLooks() throws {
        var left = [(12.0, "slow-photos-shape"), (25, "slow-photos-signal"), (47.5, "slow-photos-album")]
        try play("stall,album") { _, elapsed in
            guard let next = left.first, elapsed >= next.0 else { return left.isEmpty }
            left.removeFirst()
            self.shot(next.1)
            return left.isEmpty
        }
    }
    /// For every screen: a photo whose sender is not done, just before it starts to come, and then here.
    func testAwaited() throws {
        try play("awaited") { _, elapsed in
            guard elapsed >= 4 else { return false }
            self.shot("awaited-photo")
            return true
        }
    }
    func testCostOfNoneAndOne() throws { try play("cost0-120,cost1-300", limit: 460) }
    func testCostOfSix() throws { try play("cost6-300", limit: 340) }

    /// - Parameter act: called with the seconds since the first scene began, until it says it is done.
    private func play(_ scenes: String, _ arguments: [String] = [], limit: TimeInterval = 240, act: ((XCUIApplication, TimeInterval) -> Bool)? = nil) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = limit + 120
        let folder = FileManager.default.temporaryDirectory.appending(path: "slow-photos-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (index, aspect) in LakePicture.aspects.enumerated() { try LakePicture.write(index, aspect: aspect, to: folder) }
        try LakePicture.writeVideo(5, aspect: LakePicture.aspects[5], to: folder)

        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "slow-photos", "-PlainMessagesOpen", "conversation:0", "-PlainNoLaunchSearch",
            "-PlainSlowPhotos", folder.path, "-PlainSlowPhotosPlay", scenes,
        ] + arguments
        app.launch()
        // No query while it plays: each would cost the app time and frames.
        let log = folder.appending(path: "scenes.txt"), end = Date().addingTimeInterval(limit)
        func written() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
        var acted = act == nil
        while !acted || !written().hasSuffix("end\n"), Date() < end {
            if !acted, let act, let began = written().split(separator: " ").first.flatMap({ TimeInterval($0) }) {
                acted = act(app, Date().timeIntervalSince1970 - began)
            }
            pause(0.25)
        }
        print("[slow-photos] \(name)\n\(written())[slow-photos end]")
        XCTAssertTrue(written().hasSuffix("end\n"), "every scene played")
        // A film's last frame can be one of a fade: this is what stays.
        shot("slow-photos-end")
        app.terminate()
    }

    private func shot(_ name: String) { attachShowingScreen(name) }
}

/// A lake under hills, drawn: fine detail (firs, ripples, windows) and calm sky, so a blur and its clearing both show.
private enum LakePicture {
    /// As `MessagesFixtureModel.slowAspects`.
    static let aspects = [0.75, 1.5, 0.8, 1.3333, 1, 0.75]

    private struct Look { var sky: (UInt32, UInt32), hills: [UInt32], water: (UInt32, UInt32), sun: UInt32 }

    private static let looks = [
        Look(sky: (0x2F5D8C, 0xF6C79A), hills: [0x8A9BB0, 0x55708A, 0x2C4A52], water: (0xD9A98A, 0x27485C), sun: 0xFFF3DC),
        Look(sky: (0x6FA7D6, 0xE9F2F5), hills: [0x9DB4BF, 0x5E8572, 0x2F5540], water: (0xBFD9E2, 0x2E6677), sun: 0xFFFFFF),
        Look(sky: (0x23264A, 0xD9797A), hills: [0x6E5B7E, 0x3E3A5E, 0x1B1F38], water: (0xC27C80, 0x1D2140), sun: 0xFFD9B0),
        Look(sky: (0x88B4C9, 0xF7E6C4), hills: [0xB9B7A0, 0x7C8C5C, 0x40562F], water: (0xE4DCBC, 0x3F6B70), sun: 0xFFF7E0),
        Look(sky: (0x4C6A86, 0xDDE3E6), hills: [0x97A5B0, 0x5F7078, 0x2A3A3E], water: (0xC9D2D6, 0x30444C), sun: 0xF7F7F2),
        Look(sky: (0x1E3F66, 0xF2A65E), hills: [0x7B7A90, 0x414A66, 0x172236], water: (0xE0935A, 0x18283F), sun: 0xFFE6B8),
    ]

    private struct Chance {
        var state: UInt64
        mutating func next(_ range: ClosedRange<Double>) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Double(state >> 33) / Double(1 << 31) * (range.upperBound - range.lowerBound)
        }
    }

    private static func color(_ rgb: UInt32, _ alpha: Double = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }

    private static func context(_ w: Int, _ h: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
    }

    static func image(_ index: Int, aspect: Double) throws -> CGImage {
        let w = aspect >= 1 ? 2048 : Int(2048 * aspect), h = aspect >= 1 ? Int(2048 / aspect) : 2048
        let c = try context(w, h), look = looks[index], W = Double(w), H = Double(h), shore = H * 0.4
        var chance = Chance(state: UInt64(index * 77 + 5))
        func wash(_ colors: (UInt32, UInt32), from: Double, to: Double) throws {
            let gradient = try XCTUnwrap(CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(colors.0), color(colors.1)] as CFArray, locations: [0, 1]))
            c.saveGState()
            c.clip(to: CGRect(x: 0, y: min(from, to), width: W, height: abs(from - to)))
            c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: from), end: CGPoint(x: 0, y: to), options: [])
            c.restoreGState()
        }
        try wash(look.sky, from: H, to: shore)
        c.setFillColor(color(look.sun))
        let sun = CGPoint(x: W * chance.next(0.25...0.75), y: H * 0.72)
        for ring in 0..<14 {
            c.setAlpha(ring == 13 ? 0.95 : 0.035)
            let r = min(W, H) * (0.05 + 0.016 * Double(13 - ring))
            c.fillEllipse(in: CGRect(x: sun.x - r, y: sun.y - r, width: 2 * r, height: 2 * r))
        }
        c.setAlpha(1)
        for _ in 0..<140 {
            let x = W * chance.next(-0.1...1.1), y = H * chance.next(0.78...0.95), long = W * chance.next(0.05...0.22)
            c.setFillColor(color(0xFFFFFF, chance.next(0.02...0.07)))
            c.fillEllipse(in: CGRect(x: x, y: y, width: long, height: long * chance.next(0.08...0.16)))
        }
        // Hills, each with its firs.
        for (layer, hill) in look.hills.enumerated() {
            let base = shore + H * (0.2 - 0.085 * Double(layer)), rough = H * (0.07 - 0.015 * Double(layer))
            let waves = (0..<6).map { _ in (chance.next(1...9), chance.next(0...6.28), chance.next(0.3...1)) }
            func top(_ x: Double) -> Double {
                var sum = 0.0
                for (often, shift, size) in waves { sum += sin(x / W * often * 3.14 + shift) * size / often * 1.6 }
                return base + rough * sum
            }
            c.setFillColor(color(hill))
            c.move(to: CGPoint(x: 0, y: shore))
            for x in stride(from: 0, through: W, by: 6) { c.addLine(to: CGPoint(x: x, y: top(x) + (layer == 0 ? chance.next(0...6) : 0))) }
            c.addLine(to: CGPoint(x: W, y: shore))
            c.closePath()
            c.fillPath()
            guard layer > 0 else { continue }
            for _ in 0..<(layer == 1 ? 900 : 420) {
                let x = W * chance.next(0...1), tall = H * (layer == 1 ? 0.016 : 0.055) * chance.next(0.5...1.2), foot = shore + (top(x) - shore) * chance.next(0...1)
                c.setFillColor(color(hill, 1))
                c.setAlpha(chance.next(0.75...1))
                for tier in 0..<4 {
                    let y = foot + tall * Double(tier) * 0.22, half = tall * 0.2 * (1 - Double(tier) * 0.2)
                    c.move(to: CGPoint(x: x - half, y: y))
                    c.addLine(to: CGPoint(x: x + half, y: y))
                    c.addLine(to: CGPoint(x: x, y: y + tall * 0.42))
                    c.closePath()
                }
                c.fillPath()
                c.setFillColor(color(0xFFFFFF, 0.05))
                c.fill(CGRect(x: x, y: foot, width: 2, height: tall * 0.9))
            }
            c.setAlpha(1)
        }
        try wash(look.water, from: shore, to: 0)
        for _ in 0..<2600 {
            let depth = chance.next(0...1), y = shore * (1 - depth * depth), long = W * (0.01 + 0.07 * depth) * chance.next(0.4...1.2)
            let bright = abs(chance.next(-1...1)) > 0.45
            c.setFillColor(color(bright ? look.sun : look.hills[2], chance.next(0.05...0.3)))
            c.fillEllipse(in: CGRect(x: W * chance.next(-0.05...1), y: y, width: long, height: 1.5 + 5 * depth))
        }
        // A cabin and its pier.
        let side = min(W, H) * 0.13, at = CGPoint(x: W * chance.next(0.12...0.6), y: shore - side * 0.12)
        c.setFillColor(color(0x6B3E2E))
        c.fill(CGRect(x: at.x, y: at.y, width: side * 1.5, height: side * 0.7))
        c.setFillColor(color(0x33231F))
        for plank in 0..<9 { c.fill(CGRect(x: at.x, y: at.y + side * 0.078 * Double(plank), width: side * 1.5, height: 2)) }
        c.move(to: CGPoint(x: at.x - side * 0.15, y: at.y + side * 0.7))
        c.addLine(to: CGPoint(x: at.x + side * 0.75, y: at.y + side * 1.25))
        c.addLine(to: CGPoint(x: at.x + side * 1.65, y: at.y + side * 0.7))
        c.closePath()
        c.fillPath()
        c.setFillColor(color(0xFFD98A))
        for window in 0..<3 { c.fill(CGRect(x: at.x + side * (0.2 + 0.42 * Double(window)), y: at.y + side * 0.24, width: side * 0.2, height: side * 0.24)) }
        c.setFillColor(color(0x2A2320))
        for post in 0..<12 { c.fill(CGRect(x: at.x + side * (1.6 + 0.12 * Double(post)), y: at.y - side * 0.2, width: 5, height: side * 0.24)) }
        c.fill(CGRect(x: at.x + side * 1.5, y: at.y, width: side * 1.5, height: 9))
        return try XCTUnwrap(c.makeImage())
    }

    private static func jpeg(_ image: CGImage, side: Int, quality: Double) throws -> Data {
        let scale = min(1, Double(side) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        let small = try context(w, h)
        small.interpolationQuality = .medium
        small.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let out = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(small.makeImage()), [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    /// The preview as `MediaPreparer.thumb` makes it: 32 pixels, quality 0.5.
    static func write(_ index: Int, aspect: Double, to folder: URL) throws {
        let whole = try image(index, aspect: aspect)
        for (name, side, quality) in [("full", 2048, 0.8), ("middle", 1024, 0.6), ("preview", 32, 0.5)] {
            let data = try jpeg(whole, side: side, quality: quality)
            if name == "preview" { XCTAssertLessThanOrEqual(data.count, 2048) }
            try data.write(to: folder.appending(path: "\(index)-\(name).jpg"))
        }
    }

    /// The same picture for three seconds: its first frame is what a bubble shows.
    static func writeVideo(_ index: Int, aspect: Double, to folder: URL) throws {
        let whole = try image(index, aspect: aspect), w = 720, h = 960
        let writer = try AVAssetWriter(outputURL: folder.appending(path: "\(index)-video.mp4"), fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        let c = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        c.draw(whole, in: CGRect(x: 0, y: 0, width: w, height: h))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let fed = XCTestExpectation(description: "every frame taken")
        nonisolated(unsafe) var frame = 0
        nonisolated(unsafe) let (feed, frames, still) = (input, adaptor, buffer)
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "lake-video")) {
            while feed.isReadyForMoreMediaData, frame < 30 {
                frames.append(still, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
                frame += 1
            }
            guard frame == 30 else { return }
            frame += 1
            feed.markAsFinished()
            fed.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [fed], timeout: 20), .completed)
        let done = XCTestExpectation(description: "written")
        writer.finishWriting { done.fulfill() }
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 20), .completed)
    }
}
#endif
