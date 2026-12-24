#if os(iOS)
import CryptoKit
import DesignSystem
import Foundation
import Metal
import PlainTestSupport
import QuartzCore
import SwiftUI
import Testing
@testable import FeatureUI
import simd

/// The splash's renderer is shared with the Passport card (docs/decisions.md, "Passport: the card
/// turns as paper"): the splash's shader sources are pinned, so its archive, look and cost move only
/// on purpose. Last moved 2026-12-23, when the dive took the paper's grain; the card has its own source.
@Suite struct PaperMetalTests {
    private static func sha(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func theSplashShadersAreUnchanged() {
        #expect(Self.sha(splashShaderSource) == "10caf6a72c050d4a0ae5404d5f9c800da571376141aad389a49b499bcdcf98e3")
        #expect(Self.sha(splashFoldShaderSource) == "2b3ef96ea0a58b0b6d243da561ff9ddb99b13ab4fd5e6cb743013caae7c9ddb5")
    }

    @Test func theCardIsLitByTheSplashsLight() {
        #expect(splashShaderSource.contains(PaperMetal.lightSource))
        #expect(paperCardShaderSource.contains(PaperMetal.lightSource))
    }

    @Test func theGridIsTheFoldsGrid() {
        let n = SplashFold.grid
        let idx = PaperMetal.gridIndices(columns: n, rows: n)
        #expect(idx.count == (n - 1) * (n - 1) * 6)
        #expect(Array(idx.prefix(6)) == [0, 1, UInt16(n), 1, UInt16(n + 1), UInt16(n)])
    }
}

/// The turn's numbers: a drag 1:1, caught in the middle and turned around, the release, the spring.
@Suite @MainActor struct PaperCardMotionTests {
    private let width = 354.0

    @Test func aDragTracksTheFinger() {
        // The card's width is half a turn, from the first point.
        #expect(PaperCardMotion.dragged(from: 0, translation: 0, width: width) == 0)
        #expect(abs(PaperCardMotion.dragged(from: 0, translation: width / 2, width: width) - 90) < 1e-9)
        #expect(abs(PaperCardMotion.dragged(from: 0, translation: -width / 4, width: width) + 45) < 1e-9)
        // Never past the other face.
        #expect(PaperCardMotion.dragged(from: 0, translation: width * 3, width: width) == 180)
    }

    @Test func aDragThatChangesItsMindPassesThroughRestWithoutAJump() {
        var last = PaperCardMotion.dragged(from: 0, translation: 0, width: width)
        // Right, then back left past where it began.
        for t in Array(stride(from: 0.0, through: 120, by: 2)) + Array(stride(from: 120.0, through: -120, by: -2)) {
            let a = PaperCardMotion.dragged(from: 0, translation: t, width: width)
            #expect(abs(a - last) <= 2 / width * 180 + 1e-9)
            last = a
        }
        // Whichever way it turned, half a turn shows the back.
        #expect(!PaperCardMotion.frontIsUp(PaperCardMotion.dragged(from: 0, translation: width, width: width)))
        #expect(!PaperCardMotion.frontIsUp(PaperCardMotion.dragged(from: 0, translation: -width, width: width)))
    }

    @Test func theBackTurnsTheFingersWayToTheFront() {
        let right = PaperCardMotion.dragStart(atRest: 180, translation: 10)
        let left = PaperCardMotion.dragStart(atRest: 180, translation: -10)
        #expect(right == -180 && left == 180)
        #expect(PaperCardMotion.frontIsUp(PaperCardMotion.dragged(from: right, translation: width, width: width)))
        #expect(PaperCardMotion.frontIsUp(PaperCardMotion.dragged(from: left, translation: -width, width: width)))
        // And back through the back's rest without a jump.
        let a = PaperCardMotion.dragged(from: right, translation: -20, width: width)
        #expect(a < -180 && a > -200)
    }

    @Test func aTurnCaughtInTheMiddleStaysBetweenItsFaces() {
        #expect(PaperCardMotion.range(from: 100) == 0...180)
        #expect(PaperCardMotion.range(from: -60) == -180...0)
        // Caught at 100 and pushed back past the front: it stops at the front.
        #expect(PaperCardMotion.dragged(from: 100, translation: -width, width: width) == 0)
        // Caught and turned on: it reaches the back.
        #expect(PaperCardMotion.dragged(from: 100, translation: width, width: width) == 180)
    }

    @Test func aReleaseGoesToTheNearerFaceOrWhereItIsFlicked() {
        #expect(PaperCardMotion.releaseTarget(angle: 80, start: 0, translation: 157, velocity: 0) == 0)
        #expect(PaperCardMotion.releaseTarget(angle: 100, start: 0, translation: 197, velocity: 0) == 180)
        // A flick commits even short of the quarter turn, and turns around a turn heading back.
        #expect(PaperCardMotion.releaseTarget(angle: 30, start: 0, translation: 59, velocity: 900) == 180)
        #expect(PaperCardMotion.releaseTarget(angle: 120, start: 100, translation: 40, velocity: -900) == 0)
        // Too short to be a flick: the nearer face.
        #expect(PaperCardMotion.releaseTarget(angle: 3, start: 0, translation: 6, velocity: 900) == 0)
    }

    @Test func aTapAlwaysTurnsTheSameWay() {
        #expect(PaperCardMotion.tapTarget(angle: 0, heading: nil) == 180)
        #expect(PaperCardMotion.tapTarget(angle: 180, heading: nil) == 360)
        #expect(PaperCardMotion.frontIsUp(360))
        // Mid-turn, the other face, the nearer way round: it turns around.
        #expect(PaperCardMotion.tapTarget(angle: 60, heading: 180) == 0)
    }

    @Test func theSettleIsTheSidePanesSpring() {
        for flicked in [false, true] {
            let s = PaperCardSpring(from: 0, target: 180, velocity: 0, flicked: flicked, start: 0)
            #expect(s.spring == Motion.sidePaneSettle(flicked: flicked))
        }
        let s = PaperCardSpring(from: 20, target: 180, velocity: 300, flicked: false, start: 10)
        #expect(abs(s.value(at: 10) - 20) < 1e-9)
        #expect(s.value(at: 10.05) > 20)
        #expect(s.isSettled(at: 10 + s.spring.settlingDuration))
        #expect(!s.isSettled(at: 10.05))
        // The debug clock slows it.
        var slow = s
        slow.timeScale = 0.1
        #expect(slow.value(at: 10.05) < s.value(at: 10.05))
    }
}

/// What the card's renderer draws and when: a phone lying still draws nothing; a moving one draws
/// at the display's rate from interpolated samples; the turn lands on the face.
@Suite(.serialized) @MainActor struct PaperCardRendererTests {
    /// Small made-up pictures: enough for the renderer, no person in them.
    static func pictures(key: Int = 1, sheen: Bool = true) -> PaperCardPictures {
        func bitmap(_ w: Int, _ h: Int, _ format: MTLPixelFormat, fill: UInt8) -> PaperBitmap {
            let bpp = format == .r8Unorm ? 1 : 4
            return PaperBitmap(bytes: Data(repeating: fill, count: w * h * bpp), width: w, height: h, bytesPerRow: w * bpp, format: format)
        }
        let w = 60, h = 38, m = 12
        return PaperCardPictures(
            key: key, width: 30, height: 19, scale: 2, radius: 4, shadowMargin: 6,
            front: bitmap(w, h, .bgra8Unorm, fill: 255), ink: bitmap(w, h, .r8Unorm, fill: 0), sheen: bitmap(16, 1, .bgra8Unorm, fill: 60), glint: bitmap(8, 1, .bgra8Unorm, fill: 40),
            back: bitmap(w, h, .bgra8Unorm, fill: 200), shadowFront: bitmap(w + 2 * m, h + 2 * m, .r8Unorm, fill: 20),
            shadowBack: bitmap(w + 2 * m, h + 2 * m, .r8Unorm, fill: 20), ground: SIMD3(1, 1, 1), edge: SIMD3(0.8, 0.8, 0.8),
            shadowFrontColor: .zero, shadowBackColor: .zero, sheenMode: 0, showsSheen: sheen
        )
    }

    private func renderer(_ p: PaperCardPictures = pictures()) async throws -> PaperCardRenderer {
        let kit = try #require(await PaperCardKit.load(), "a Metal device")
        let r = PaperCardRenderer(kit: kit)
        r.setArt(try PaperCardArt(p, kit: kit))
        return r
    }

    @Test func aPhoneLyingStillDrawsNothing() async throws {
        let r = try await renderer()
        #expect(r.frame(at: 1) != nil)       // the first frame
        #expect(r.frame(at: 1.01) == nil)    // nothing changed
        // Sensor noise: well under a quarter pixel of sheen.
        r.tilt(SIMD2(0.0001, -0.0001), at: 1.02)
        r.tilt(SIMD2(-0.0001, 0.0002), at: 1.05)
        #expect(r.frame(at: 1.1) == nil)
        // The hand moves: it draws.
        r.tilt(SIMD2(0.2, 0), at: 1.1)
        #expect(r.frame(at: 1.2) != nil)
    }

    @Test func tiltIsInterpolatedBetweenSamples() {
        let samples = (previous: (1.0, SIMD2<Float>(0, 0)), latest: (1.0 + 1.0 / 30, SIMD2<Float>(0.3, -0.3)))
        let mid = PaperCardRenderer.interpolated(samples, at: 1.0 + 1.0 / 60)
        #expect(abs(mid.x - 0.15) < 1e-4 && abs(mid.y + 0.15) < 1e-4)
        #expect(PaperCardRenderer.interpolated(samples, at: 0.5) == SIMD2(0, 0))
        #expect(PaperCardRenderer.interpolated(samples, at: 2) == SIMD2(0.3, -0.3))
    }

    @Test func theBackDoesNotRedrawForTilt() async throws {
        let r = try await renderer()
        r.update { $0.drive = .rest(180) }
        _ = r.frame(at: 1)
        r.tilt(SIMD2(0.5, 0.5), at: 1.0)
        r.tilt(SIMD2(0.9, 0.9), at: 1.1)
        #expect(r.frame(at: 1.2) == nil)
    }

    @Test func aSpringLandsOnTheFaceAndSaysSo() async throws {
        let r = try await renderer()
        let spring = PaperCardSpring(from: 0, target: 180, velocity: 0, flicked: false, start: 0)
        r.update { $0.drive = .spring(spring) }
        let mid = try #require(r.frame(at: 0.1))
        #expect(mid.angle > 0 && mid.angle < 180 && mid.landed == nil)
        #expect(r.read { $0.shown.angle } == mid.angle)
        let end = try #require(r.frame(at: spring.spring.settlingDuration + 0.01))
        #expect(end.landed == 180 && end.angle == 180)
        #expect(r.read { $0.drive } == .rest(180))
    }

    /// A turn toward the back with its code on the way waits just short of edge-on, either way.
    @Test func aTurnWaitingForTheCodeHoldsShortOfTheBack() async throws {
        #expect(PaperCardRenderer.held(95, from: 80) == 88)
        #expect(PaperCardRenderer.held(-95, from: -80) == -88)
        #expect(PaperCardRenderer.held(275, from: 260) == 268)
        let r = try await renderer()
        let spring = PaperCardSpring(from: 0, target: 180, velocity: 0, flicked: false, start: 0)
        r.update { $0.drive = .spring(spring); $0.codeAwaited = 10 }
        var last = 0.0
        for i in 0...40 {
            if let f = r.frame(at: Double(i) * 0.02) {
                #expect(PaperCardMotion.frontIsUp(f.angle))
                last = f.angle
            }
        }
        #expect(last > 80)
        // The code arrives: the turn goes on to the back.
        r.update { $0.codeAwaited = nil }
        let end = try #require(r.frame(at: 10 + spring.spring.settlingDuration))
        #expect(end.angle > 90)
    }

    @Test func atRestTheFrameIsThePicture() {
        // 0 and 180 degrees: no turn, no push back, no bow, the eye's scale 1.
        let p = Self.pictures()
        for angle in [0.0, 180, 360] {
            let u = PaperCardRenderer.uniforms(p, layerSize: CGSize(width: 60, height: 40), angle: angle, tilt: .zero, quiet: false)
            #expect(abs(abs(u.turn.x) - 1) < 1e-6 && abs(u.turn.y) < 1e-6)
            #expect(abs(u.card.w) < 1e-6)
            #expect(abs(u.turn.z - 0.5 * u.card.z) < 1e-6)
        }
        // Mid-turn the shadows cross over, the sheen stays the same light.
        let mid = PaperCardRenderer.uniforms(p, layerSize: CGSize(width: 60, height: 40), angle: 90, tilt: SIMD2(0.3, 0), quiet: false)
        let rest = PaperCardRenderer.uniforms(p, layerSize: CGSize(width: 60, height: 40), angle: 0, tilt: SIMD2(0.3, 0), quiet: false)
        #expect(mid.sheen0 == rest.sheen0 && mid.sheen1 == rest.sheen1)
        #expect(mid.shadowBack.w > 0.2 && mid.shadowBack.w < 0.8 && rest.shadowBack.w == 0)
    }

    /// The cost of a turn on the main thread: a drag's change is a lock and a store, no view body;
    /// the frame is the render thread's. Instructions, not time, so a loaded Mac does not move it.
    @Test func theTurnCostsTheMainThreadNextToNothing() async throws {
        let r = try await renderer()
        let samples = (0..<120).map { i -> Double in
            let start = (ThreadInstructions.now() ?? 0)
            r.update { $0.drive = .drag(Double(i)); $0.shown = (Double(i), 0) }
            return (ThreadInstructions.now() ?? 0) - start
        }
        let median = samples.sorted()[samples.count / 2]
        print("COST passport.turn.dragChange instructionsM=\(String(format: "%.4f", median))")
        // Under 20 thousand instructions: a few microseconds on any phone.
        #expect(median < 0.02)
        // A frame's work, wherever it runs: working it out and encoding it.
        let kit = try #require(await PaperCardKit.load())
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 120, height: 80, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .private
        _ = try #require(kit.device.makeTexture(descriptor: d))
        var encode: [Double] = []
        for i in 0..<60 {
            r.update { $0.drive = .rest(Double(i) * 3) }
            let start = (ThreadInstructions.now() ?? 0)
            _ = r.frame(at: Double(i))
            encode.append((ThreadInstructions.now() ?? 0) - start)
        }
        print("COST passport.turn.frameDecision instructionsM=\(String(format: "%.4f", encode.sorted()[30]))")
    }
}

/// The card's pictures, made as a Passport makes them: every part is there (faces, ink, the mark
/// with its folded corner on both faces, the shadows, the sheen) and the code's texture. Fast: no
/// UI run needs to find out that a part is missing.
@Suite(.serialized) @MainActor struct PassportCardPicturesTests {
    static func key(width: CGFloat = 354, scale: CGFloat = 3, scheme: ColorScheme = .light) -> PassportCardArtKey {
        PassportCardArtKey(
            face: PassportCardFace(handle: "ivy", memberSince: "Member since December 2026", number: "No. 004213", stamp: 1),
            icon: .dawn, colorScheme: scheme, contrast: .standard, typeSize: .large, width: width, scale: scale, showsSheen: true
        )
    }

    private func pixel(_ b: PaperBitmap, _ x: Int, _ y: Int) -> [UInt8] {
        b.bytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            let i = y * b.bytesPerRow + x * (b.format == .r8Unorm ? 1 : 4)
            return b.format == .r8Unorm ? [p[i]] : [p[i], p[i + 1], p[i + 2], p[i + 3]]
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func everyPartIsThere(_ scheme: ColorScheme) async throws {
        let kit = try #require(await PaperCardKit.load(), "a Metal device")
        let key = Self.key(scheme: scheme)
        let start = ContinuousClock.now
        let made = await PassportCardPictures.make(key: key, environment: EnvironmentValues(),
                                                   passport: PassportEnvironment(webHost: "plain.example", scheme: "plainbrowser"), kit: kit)
        let art = try #require(made, "no pictures: \(PassportCardPictures.lastFailure)")
        print("COST passport.pictures ms=\(String(format: "%.1f", Double((ContinuousClock.now - start).components.attoseconds) / 1e15 + Double((ContinuousClock.now - start).components.seconds) * 1000)) bytes=\(art.byteCount)")
        let p = art.pictures
        let size = PassportCardMetrics.size(width: 354)
        #expect(p.front.width == Int((size.width * 3).rounded()) && p.front.height == Int((size.height * 3).rounded()))
        #expect(p.back.width == p.front.width && p.ink.width == p.front.width)
        // The paper, opaque, in the middle of each face.
        #expect(pixel(p.front, p.front.width / 2, p.front.height / 2)[3] == 255)
        #expect(pixel(p.back, p.back.width / 2, p.back.height / 2)[3] == 255)
        // The mark on each face: its window's dawn is not the paper around it.
        let unit = 354.0 / 354
        let front = (x: Int((18 * unit + 17 * unit * MarkGeometry.aspect) * 3), y: Int((18 * unit + 17 * unit) * 3))
        #expect(pixel(p.front, front.x, front.y) != pixel(p.front, front.x, Int(Double(p.front.height) * 0.6)), "no mark on the front")
        let back = (x: Int((Spacing.m + 12 * MarkGeometry.aspect) * 3), y: Int((Spacing.m + 12) * 3))
        #expect(pixel(p.back, back.x, back.y) != pixel(p.back, back.x, Int(Double(p.back.height) * 0.6)), "no mark on the back")
        // The mark's folded corner: some pixel of its top right is the fold's color, not paper or sky.
        // (Checked by eye in the strips; here: the mark is more than a disc.)
        // The ink: the handle and the stamp are there.
        let inked = p.ink.bytes.reduce(0) { $0 + ($1 > 128 ? 1 : 0) }
        #expect(inked > p.ink.width * p.ink.height / 200, "no ink")
        // The shadows: soft below the card, none far out.
        let m = Int(PassportCardPictureLayout.shadowMargin * 3)
        #expect(pixel(p.shadowFront, p.shadowFront.width / 2, p.shadowFront.height - m + 12)[0] > 0, "no shadow under the front")
        #expect(pixel(p.shadowBack, p.shadowBack.width / 2, p.shadowBack.height - m + 12)[0] > 0, "no shadow under the back")
        #expect(pixel(p.shadowFront, 0, 0)[0] == 0)
        // The sheen's row has its colors.
        #expect((0..<p.sheen.width).contains { pixel(p.sheen, $0, 0)[3] > 0 }, "no sheen")
        // The code's own picture, centred on the back.
        let code = try #require(PassportCardPictures.codeTexture("https://plain.example/@ivy#k=abc&n=def", width: 354, scale: 3, kit: kit))
        #expect(abs(code.rect.midX - size.width / 2) <= 1 && abs(code.rect.midY - size.height / 2) <= 1)
    }

    @Test func theMarkHasItsFoldedCorner() throws {
        // The flap's underside is the fold's coral on Dawn: strongly red pixels in the mark's right half.
        let image = try #require(PassportCardPictures.markImage(icon: .dawn, size: CGSize(width: 40 * MarkGeometry.aspect, height: 40), scale: 3))
        let bitmap = try #require(SplashBitmap(width: image.width, height: image.height) { $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) })
        var coral = 0
        // The whole mark (the copy is drawn into a y-down bitmap, so its rows are flipped).
        for y in 0..<image.height {
            for x in (image.width / 2)..<image.width {
                let p = bitmap.pixel(x: x, y: y)
                if p.a > 200, p.r > 200, p.g < 150, p.b < 150 { coral += 1 }
            }
        }
        #expect(coral > 20, "no folded corner")
    }
}

/// The renderer draws the card only with this card's pictures, and never switches in a live turn.
@Suite @MainActor struct PassportCardArtKeyTests {
    private func key(_ change: @MainActor (inout PassportCardArtKey) -> Void = { _ in }) -> PassportCardArtKey {
        var k = PassportCardArtKey(
            face: PassportCardFace(handle: "ivy", memberSince: "Member since December 2026", number: "No. 004213", stamp: 1),
            icon: .dawn, colorScheme: .light, contrast: .standard,
            typeSize: .large, width: 354, scale: 3, showsSheen: true
        )
        change(&k)
        return k
    }

    @Test func everythingThePicturesShowIsInTheKey() {
        let base = key()
        let changes: [@MainActor (inout PassportCardArtKey) -> Void] = [
            { $0.face.handle = "ivy2" }, { $0.face.number = "No. 004214" }, { $0.face.memberSince = "Member since May 2027" },
            { $0.icon = .night },
            { $0.colorScheme = .dark }, { $0.contrast = .increased }, { $0.typeSize = .accessibility3 },
            { $0.width = 400 }, { $0.scale = 2 },
        ]
        for change in changes { #expect(key(change).id != base.id) }
        #expect(key().id == base.id)
    }

    @Test func theRendererDrawsOnlyThisCardsPicturesAndNeverMidLiveTurn() {
        let k = key().id
        #expect(PassportCard.usesRenderer(reduceMotion: false, liveTurning: false, artKey: k, key: k))
        // Pictures of an older handle: the live card shows.
        #expect(!PassportCard.usesRenderer(reduceMotion: false, liveTurning: false, artKey: key { $0.face.handle = "old" }.id, key: k))
        // Not ready yet (the fallback).
        #expect(!PassportCard.usesRenderer(reduceMotion: false, liveTurning: false, artKey: nil, key: k))
        // A live turn ends live.
        #expect(!PassportCard.usesRenderer(reduceMotion: false, liveTurning: true, artKey: k, key: k))
        // Reduce Motion: the live faces' crossfade.
        #expect(!PassportCard.usesRenderer(reduceMotion: true, liveTurning: false, artKey: k, key: k))
    }
}

#endif
