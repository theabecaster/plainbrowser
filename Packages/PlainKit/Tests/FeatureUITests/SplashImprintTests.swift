import CoreGraphics
import DesignSystem
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import BrowserCore
@testable import FeatureUI
@testable import Soundtrack

/// The opening's imprint (docs/decisions.md, "Launch splash: out of the paper"): the shipped maps,
/// the light on every icon's field, the grain, the rise's times and what is felt with it.
@Suite struct SplashImprintTests {
    private static let phone = SplashLayout(size: CGSize(width: 402, height: 874), scale: 3)

    // MARK: The shipped maps

    /// Fails when the code and the files have drifted apart. scripts/make-splash-imprint.sh makes
    /// them again.
    @Test(arguments: SplashImprintMap.files.indices) func theShippedMapIsWhatTheCodeMakes(_ index: Int) throws {
        let (sheet, scale) = SplashImprintMap.files[index]
        let made = try #require(SplashImprintMap.make(sheet, scale: CGFloat(scale)))
        if let folder = ProcessInfo.processInfo.environment["PLAIN_WRITE_IMPRINT"] {
            let url = URL(filePath: folder).appending(path: SplashImprintMap.fileName(sheet, scale: scale) + ".bin")
            try #require(made.file).write(to: url)
            print("[imprint] \(url.lastPathComponent) \(made.width)x\(made.height) \(try #require(made.file).count) bytes")
            return
        }
        let shipped = try #require(SplashImprintMap.shipped(sheet, scale: CGFloat(scale)))
        #expect(shipped.width == made.width && shipped.height == made.height)
        // Core Graphics may round an edge's pixel its own way on another system.
        var far = 0, sum = 0
        for (a, b) in zip(shipped.bytes, made.bytes) {
            let d = abs(Int(a) - Int(b))
            sum += d
            if d > 8 { far += 1 }
        }
        #expect(far < made.bytes.count / 1000, "\(far) of \(made.bytes.count) bytes are off")
        #expect(Double(sum) / Double(made.bytes.count) < 0.25)
    }

    @Test func aBrokenFileIsNoMap() throws {
        let map = SplashImprintMap(width: 40, height: 30, bytes: (0 ..< 3600).map { UInt8($0 % 251) })
        let file = try #require(map.file)
        #expect(SplashImprintMap(file: file) == map)
        #expect(SplashImprintMap(file: file.dropLast(20)) == nil)
        #expect(SplashImprintMap(file: Data()) == nil)
        #expect(SplashImprintMap.shipped(.day, scale: 7) == nil)
        #expect(SplashImprintMap.shipped(.day, scale: 2.6) == nil, "a scale between two maps has none")
    }

    /// Made once for an icon on a screen, then read back the same.
    @Test func thePaperIsKeptForTheNextStart() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "splash-paper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func bytes(_ image: CGImage) -> Data { image.dataProvider!.data! as Data }
        let made = try #require(SplashImprintArt.draw(theme: .dawn, layout: Self.phone, in: folder, writeSynchronously: true))
        let grain = try #require(SplashGrain.tile(theme: .dawn, layout: Self.phone, in: folder, writeSynchronously: true))
        try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        let clock = ContinuousClock()
        var read: SplashImprintArt?
        let reading = clock.measure { read = SplashImprintArt.draw(theme: .dawn, layout: Self.phone, in: folder) }
        let making = clock.measure { _ = SplashImprintArt.draw(theme: .dawn, layout: Self.phone) }
        print("[imprint] read \(reading), made \(making)")
        #expect(bytes(try #require(read).pictures.shade) == bytes(made.pictures.shade))
        #expect(bytes(try #require(read).pictures.sheen) == bytes(made.pictures.sheen))
        #expect(bytes(try #require(SplashGrain.tile(theme: .dawn, layout: Self.phone, in: folder)).image) == bytes(grain.image))
        // It is the file that is read: another icon's pictures under this one's name come back.
        func kept(_ prefix: String) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(prefix + "-") }
        }
        let mine = try #require(try kept("imprint").first)
        let coral = try #require(SplashImprintArt.draw(theme: .coral, layout: Self.phone, in: folder, writeSynchronously: true))
        let theirs = try #require(try kept("imprint").first { $0 != mine })
        #expect(bytes(coral.pictures.shade) != bytes(made.pictures.shade))
        let whole = try Data(contentsOf: mine)
        try Data(contentsOf: theirs).write(to: mine)
        #expect(bytes(try #require(SplashImprintArt.draw(theme: .dawn, layout: Self.phone, in: folder)).pictures.shade) == bytes(coral.pictures.shade))
        // One byte off, or cut short: made again, and kept whole again.
        var off = whole
        off[off.count - 1] ^= 0xFF
        for broken in [off, whole.dropLast(100)] {
            try broken.write(to: mine)
            let again = try #require(SplashImprintArt.draw(theme: .dawn, layout: Self.phone, in: folder, writeSynchronously: true))
            #expect(bytes(again.pictures.shade) == bytes(made.pictures.shade))
            #expect(try Data(contentsOf: mine) == whole)
        }
        // Another screen's is another picture: the field is stretched another way.
        let open = SplashLayout(size: CGSize(width: 950, height: 668), scale: 3)
        #expect(bytes(try #require(SplashImprintArt.draw(theme: .dawn, layout: open, in: folder, writeSynchronously: true)).pictures.shade) != bytes(made.pictures.shade))
        // Two screens of the icon worn and the one before are kept, no more.
        for theme in [SplashTheme.night, .paper] { _ = SplashImprintArt.draw(theme: theme, layout: open, in: folder, writeSynchronously: true) }
        #expect(try kept("imprint").count == 4)
    }

    // MARK: The light on each field

    /// The step from the shaded edge of the ring to the lit one, as seen (CIE L*).
    private func depth(_ theme: SplashTheme) throws -> Float {
        let art = try #require(SplashImprintArt.draw(theme: theme, layout: Self.phone)), field = try #require(SplashField(theme: theme))
        let shade = Pixels(art.pictures.shade), sheen = Pixels(art.pictures.sheen)
        let color = field.color(at: Self.phone.center, in: Self.phone.size)
        // Straight up and to the left of the ring's centre, and down and to the right, across its outer edge.
        let c = SplashLayout.point(StemGeometry.center), outer = StemGeometry.outer * SplashLayout.unit
        func edge(_ sign: CGFloat, _ strongest: ([Float]) -> Float) -> Float {
            strongest(stride(from: outer - 3, through: outer + 3, by: 1.0 / 3).map { r in
                let around = stride(from: CGFloat(-12), through: 12, by: 1).map { degrees -> Float in
                    let a = (57 + degrees) * .pi / 180
                    let x = Int((c.x + sign * cos(a) * r - art.pictures.frame.minX) * 3), y = Int((c.y + sign * sin(a) * r - art.pictures.frame.minY) * 3)
                    return SplashImprintLook.lightness(sheen.over(shade.over(color, x, y), x, y))
                }
                return around.reduce(0, +) / Float(around.count)
            })
        }
        return edge(-1) { $0.max()! } - edge(1) { $0.min()! }
    }

    /// The imprint reads as deep on one icon's paper as on another's.
    @Test func theReliefIsAsDeepOnEveryField() throws {
        var depths: [AppIconChoice: Float] = [:]
        for icon in AppIconChoice.allCases {
            let theme = SplashTheme.theme(for: icon)
            depths[icon] = try depth(theme)
            let field = try #require(SplashField(theme: theme)).color(at: Self.phone.center, in: Self.phone.size)
            print("[imprint] \(icon.rawValue): depth \(depths[icon]!), field \(field), \(SplashImprintLook(field: field))")
        }
        let least = depths.values.min()!, most = depths.values.max()!
        #expect(least > 20 && most - least < 6, "\(depths)")
    }

    /// The grain is as strong as the start screen's, and leaves the field's color where it is.
    @Test func theGrainKeepsTheFieldsColor() throws {
        for icon in AppIconChoice.allCases {
            let theme = SplashTheme.theme(for: icon)
            let color = try #require(SplashField(theme: theme)).color(at: Self.phone.center, in: Self.phone.size)
            let tile = Pixels(try #require(SplashGrain.tile(SplashGrain.sheet(for: theme), over: color)).image)
            var sum = SIMD3<Float>.zero, squares: Float = 0
            for y in 0 ..< SplashGrain.side { for x in 0 ..< SplashGrain.side {
                let d = (tile.over(color, x, y) - color) * 255
                sum += d
                squares += d.y * d.y
            } }
            let count = Float(SplashGrain.side * SplashGrain.side), mean = sum / count, spread = (squares / count).squareRoot()
            print("[imprint] \(icon.rawValue): grain mean \(mean), spread \(spread)")
            #expect(max(abs(mean.x), abs(mean.y), abs(mean.z)) < 1, "\(icon) \(mean)")
            #expect(spread > 0.5 && spread < 3.5, "\(icon) \(spread)")
            // No patch of the tile is darker than another by half a step of the screen, or the eye finds
            // the tile's repeats.
            var patches: [Float] = []
            for y in stride(from: 0, to: SplashGrain.side, by: 32) { for x in stride(from: 0, to: SplashGrain.side, by: 32) {
                var patch: Float = 0
                for j in 0 ..< 32 { for i in 0 ..< 32 { patch += (tile.over(color, x + i, y + j) - color).y * 255 } }
                patches.append(patch / 1024)
            } }
            print("[imprint] \(icon.rawValue): patches \(patches.min()!) to \(patches.max()!)")
            #expect(patches.max()! - patches.min()! < 0.5, "\(icon)")
        }
    }

    // MARK: Times

    private static let frames = stride(from: 0.0, through: 0.65, by: 1.0 / 60).map { $0 }

    // MARK: iOS's launch screen

    private static let catalog = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../Plain/Assets.xcassets/LaunchMark.imageset").standardized

    /// The launch screen's picture is what the code draws. scripts/make-splash-imprint.sh makes it again.
    @Test(arguments: SplashLaunchImage.files.indices) func theLaunchScreensMarkIsTheImprint(_ index: Int) throws {
        let (sheet, scale) = SplashLaunchImage.files[index]
        let made = try #require(SplashLaunchImage.draw(sheet, scale: scale))
        let url = Self.catalog.appending(path: SplashLaunchImage.fileName(sheet, scale: scale))
        if ProcessInfo.processInfo.environment["PLAIN_WRITE_IMPRINT"] != nil {
            let out = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(out, made.image, nil)
            try #require(CGImageDestinationFinalize(out))
            return
        }
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil)), file = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(file.width == made.width && file.height == made.height)
        // As seen over the launch screen's color: a file keeps color without its opacity.
        func seen(_ image: CGImage) throws -> Pixels {
            try Pixels(#require(SplashBitmap(width: made.width, height: made.height) { ctx in
                let c = SplashLaunchImage.paper(sheet), all = CGRect(x: 0, y: 0, width: made.width, height: made.height)
                ctx.setFillColor(CGColor(colorSpace: SplashColor.space, components: [CGFloat(c.x), CGFloat(c.y), CGFloat(c.z), 1])!)
                ctx.fill(all)
                ctx.draw(image, in: all)
            }).image)
        }
        let a = try seen(file), b = try seen(made.image)
        var far = 0
        for y in 0 ..< made.height { for x in 0 ..< made.width {
            let p = a.raw(x, y), q = b.raw(x, y)
            if max(abs(p.0 - q.0), abs(p.1 - q.1), abs(p.2 - q.2)) > 3 { far += 1 }
        } }
        #expect(far < made.width * made.height / 1000, "\(far) pixels are off")
    }

    /// iOS centers the picture on the screen; the splash centers the mark and puts it on a pixel. Both
    /// come out in one place on every screen we have, but where the pixels are odd: half a pixel there.
    @Test func theLaunchScreensMarkIsWhereTheSplashHasIt() {
        let screens: [(String, CGFloat, CGFloat, CGFloat)] = [
            ("SE", 375, 667, 2), ("17", 402, 874, 3), ("Max", 440, 956, 3), ("Duo closed", 466, 678, 3), ("Duo closed, turned", 678, 466, 3),
            ("Duo open", 950, 668, 3), ("Duo open, turned", 668, 950, 3), ("iPad mini", 744, 1133, 2), ("iPad mini, turned", 1133, 744, 2),
            ("iPad Pro", 1032, 1376, 2), ("iPad Pro, turned", 1376, 1032, 2),
        ]
        for (name, width, height, scale) in screens {
            let splash = SplashLayout(size: CGSize(width: width, height: height), scale: scale).markRect.origin
            let side = SplashLaunchImage.side, inside = SplashLayout(size: CGSize(width: side, height: side), scale: scale).markRect.origin
            let launch = CGPoint(x: (width - side) / 2 + inside.x, y: (height - side) / 2 + inside.y)
            let off = CGPoint(x: (launch.x - splash.x) * scale, y: (launch.y - splash.y) * scale)
            print("[imprint] launch screen, \(name): off by \(off.x), \(off.y) px")
            #expect(abs(off.x) <= 0.51 && abs(off.y) <= 0.51, "\(name) \(off)")
        }
    }

    /// One table: the paper gives when a grain is felt, and only then, a stronger grain further.
    @Test func thePaperGivesWithEveryGrain() {
        let grains = SplashPress.grains
        #expect((8 ... 14).contains(grains.count) && grains[0].time == 0)
        for (a, b) in zip(grains, grains.dropFirst()) { #expect((0.0119 ... 0.0451).contains(b.time - a.time)) }
        #expect(grains.allSatisfy { (0.15 ... 0.45).contains($0.intensity) && (0.6 ... 1).contains($0.sharpness) })
        #expect((0.25 ... 0.35).contains(grains.last!.time))
        // Uneven, and closer and stronger toward the end.
        let half = grains.count / 2
        func mean(_ part: ArraySlice<SplashPress.Grain>) -> Double { part.reduce(0) { $0 + $1.intensity } / Double(part.count) }
        #expect(mean(grains[half...]) > mean(grains[..<half]) + 0.08)
        #expect((grains.last!.time - grains[half].time) / Double(grains.count - 1 - half) < grains[half].time / Double(half))
        // The steps up start on the grains' own times, and nowhere else.
        let tick = 0.0005
        var ups: [Double] = [], climbing = false
        for i in 0 ..< Int(SplashPress.length / tick) {
            let t = Double(i) * tick, climbs = SplashPress.strain(at: t + tick) > SplashPress.strain(at: t) + 1e-9
            if climbs, !climbing { ups.append(t) }
            climbing = climbs
        }
        #expect(ups.count == grains.count && zip(ups, grains).allSatisfy { abs($0 - $1.time) <= tick }, "\(ups)")
        #expect(SplashHaptics.press().taps.map(\.time) == grains.map(\.time))
        // The hand's scale is its own: the picture's curves are what they were before it had one.
        let curves: [(t: Double, strain: Double, flinch: Double)] = [
            (0.02, 0.038852, 0.251852), (0.1, 0.133289, 0.136508), (0.15, 0.264315, 0.385185), (0.2, 0.408501, 0.446984),
            (0.25, 0.570147, 0.432593), (0.35, 0.958333, 0),
        ]
        for at in curves {
            #expect(abs(SplashPress.strain(at: at.t) - at.strain) < 1e-6 && abs(SplashPress.flinch(at: at.t) - at.flinch) < 1e-6, "\(at.t)")
        }
        #expect(grains.map(\.intensity).min() == SplashPress.weakest && grains.map(\.intensity).max() == SplashPress.strongest)
        #expect(SplashPress.strain(at: 0) == 0 && (0.9 ... 1).contains(SplashPress.strain(at: SplashPress.length)))
    }

    /// The mark strains, then comes up as an object, nearer and over a wider shadow, once, and lies down exactly.
    @Test func theMarkRisesOffThePaperOnce() {
        #expect(SplashRise.duration <= 0.61)
        let start = SplashRise.height(at: SplashRise.burst)
        #expect(start < 0.45 && abs(SplashRise.height(at: SplashRise.burst - 1e-6) - start) < 0.001, "from where it strained to")
        let fine = stride(from: SplashRise.burst, through: SplashRise.duration + 0.05, by: 0.001).map { SplashRise.height(at: $0) }
        #expect(SplashRise.height(at: 0) == 0 && fine.last == 0 && SplashRise.height(at: SplashRise.duration) == 0)
        #expect(abs(fine.max()! - 1) < 0.001 && (1.06 ... 1.08).contains(SplashRise.scale))
        let top = fine.firstIndex(of: fine.max()!)!
        #expect(zip(fine[..<top], fine[1 ... top]).allSatisfy { $0 <= $1 }, "one way up")
        #expect(zip(fine[top...], fine[(top + 1)...]).allSatisfy { $0 >= $1 }, "and one way down, no second bounce")
        // The shadow goes with it, and leaves nothing to the renderer's first frame.
        let up = SplashRise.shadow(at: SplashRise.top), down = SplashRise.shadow(at: SplashRise.duration)
        #expect(up.offset.height > 8 && up.radius > 8 && down.opacity == 0 && SplashRise.shadow(at: 0).opacity == 0)
    }

    @Test func theColorComesWithTheWayUp() {
        #expect(SplashRise.ring(at: SplashRise.burst) == 0 && SplashRise.dawn(at: SplashRise.burst) == 0)
        #expect(SplashRise.ring(at: SplashRise.duration) == 1 && SplashRise.dawn(at: SplashRise.duration) == 1)
        for t in Self.frames where SplashRise.ring(at: t) > 0 && SplashRise.ring(at: t) < 1 {
            // Half clear only while it moves.
            #expect(t < SplashRise.top && SplashRise.height(at: t + 1.0 / 60) > SplashRise.height(at: t), "\(t)")
        }
        // The dawn, which goes on under the ring, starts once the ring all but covers it.
        let first = stride(from: 0, through: 1, by: 0.001).first { SplashRise.dawn(at: $0) > 0.02 } ?? 0
        #expect(SplashRise.ring(at: first) > 0.9)
    }

    /// The light, and the fibres it shows on the mark, leave little by little: nothing is left to go in
    /// the landing's own frame.
    @Test func theLightLeavesLittleByLittle() {
        // The light flinches with every grain, clearly, and is gone before the mark is.
        for grain in SplashPress.grains {
            #expect(SplashRise.pull(at: grain.time + 1.0 / 120) - SplashRise.pull(at: grain.time) > 0.03)
        }
        #expect(SplashRise.pull(at: 0) == 0 && SplashRise.pull(at: SplashRise.burst) > 0.5 && SplashRise.pull(at: SplashRise.burst + 0.05) == 0)
        // The shadow goes on from where the strain left it: no jump at the break or at the top.
        for t in [SplashRise.burst, SplashRise.top] {
            let a = SplashRise.shadow(at: t - 1e-6), b = SplashRise.shadow(at: t + 1e-6)
            #expect(abs(a.opacity - b.opacity) < 1e-3 && abs(a.radius - b.radius) < 1e-2 && abs(a.offset.height - b.offset.height) < 1e-2)
        }
        #expect(SplashRise.relief(at: 0) > 0.75 && SplashRise.relief(at: SplashRise.duration) == 0)
        #expect(SplashRise.relief(at: SplashRise.burst) > SplashRise.relief(at: 0))
        #expect(SplashRise.relief(at: SplashRise.duration - 1.0 / 60) < 0.05)
        for t in Self.frames { #expect(SplashRise.relief(at: t) - SplashRise.relief(at: t + 1.0 / 60) < 0.2) }
    }

    /// The rise is a piece in front. From the moment the mark lies flat, everything keeps the times it has
    /// without it: the still mark, the fold, the beat, the dive.
    @Test func afterTheSettleEverythingIsAsItWas() throws {
        for elapsed in [0.1, 0.32, 0.8, 2.0] { for slow in [1.0, 6.0] {
            let before = SplashPlan.starts(elapsed: elapsed, folds: true, rises: false, slow: slow)
            let now = SplashPlan.starts(elapsed: elapsed, folds: true, rises: true, slow: slow)
            let flat = try #require(now.rise) + SplashRise.duration * slow
            #expect(before.rise == nil && now.rise == FixedChoices.splashRiseHandoff)
            let was = try #require(before.fold), fold = try #require(now.fold)
            #expect(abs(was - SplashPlan.stillHold(elapsed: elapsed, folds: true)) < 1e-9)
            #expect(abs((fold - flat) - was) < 1e-9, "the same rest")
            #expect(abs((now.dive - fold) - (before.dive - was)) < 1e-9, "the same fold and beat")
        } }
        // The values the 1.0 opening has.
        #expect(FixedChoices.splashFoldHandoff == 0.2 && SplashFold.duration == 0.36 && SplashFold.settle == 0.1 && SplashTimeline.duration == 0.66)
        let added = SplashPlan.starts(elapsed: 0.5, folds: true, rises: true).dive - SplashPlan.starts(elapsed: 0.5, folds: true, rises: false).dive
        #expect(abs(added - 0.8) < 1e-9)
        #expect(!SplashPlan(firstRun: true, reduceMotion: true).presses)
        #expect(!SplashPlan(firstRun: false, reduceMotion: false, spares: true).presses)
        #expect(SplashPlan(firstRun: false, reduceMotion: false, spares: true).folds)
        #expect(SplashPlan(firstRun: true, reduceMotion: false).presses && SplashPlan(firstRun: false, reduceMotion: false).presses)
    }

    // MARK: Felt

    /// The crackle, silence, the burst, the settle; then today's taps, in today's order and gaps.
    @Test func theCrackleThenTheBurstThenTodays() throws {
        let press = SplashHaptics.press().taps, burst = SplashHaptics.burst().taps
        #expect(burst.count == 2 && SplashHaptics.press().whole)
        #expect((0.04 ... 0.06).contains(burst[0].time - press.last!.time), "the hand hears the crackle stop")
        #expect(burst[0].time == SplashRise.burst && burst[1].time == SplashRise.duration, "on the picture's own times")
        // Strong enough for a hand that holds a phone, in the grains' own order, and under the burst,
        // which alone has a body.
        #expect(press.allSatisfy { (0.549 ... 0.801).contains($0.intensity) && $0.body == 0 })
        for (a, b) in zip(zip(press, press.dropFirst()), zip(SplashPress.grains, SplashPress.grains.dropFirst())) {
            #expect((a.0.intensity < a.1.intensity) == (b.0.intensity < b.1.intensity))
        }
        #expect(burst[0].intensity == 1 && burst[0].intensity > press.map(\.intensity).max()! * 1.2)
        #expect((0.04 ... 0.07).contains(burst[0].body) && burst[1].body == 0)
        #expect(burst[1].intensity > 0.5 && burst[0].intensity > burst[1].intensity * 1.5)
        #expect(burst[0].sharpness < press.map(\.sharpness).min()!)
        // The rest keeps the music's limits; the crackle alone is let off them.
        func moved(_ cue: HapticCue, by time: Double) -> [HapticCue.Tap] { cue.taps.map { var tap = $0; tap.time += time; return tap } }
        let starts = SplashPlan.starts(elapsed: 0.5, folds: true, rises: true), rise = try #require(starts.rise), fold = try #require(starts.fold)
        let after = HapticCue("after", taps: moved(SplashHaptics.burst(), by: rise) + moved(SplashHaptics.fold(), by: fold) + moved(SplashHaptics.dive(), by: starts.dive))
        #expect(after.taps.map(\.time) == after.taps.map(\.time).sorted() && after.keepsLimits())
        // The old taps at 1.0's times, stronger since: the fold's one, and the dive's seven from its own start.
        let old = SplashHaptics.dive().taps
        #expect(SplashHaptics.fold().taps.count == 1 && abs(SplashHaptics.fold().taps[0].time - SplashFold.landTime) < 1e-9)
        let gaps = (0 ... 6).map { i in SplashTimeline.diveStart + (0.66 - SplashTimeline.diveStart) * pow(Double(i) / 6, 0.75) }
        #expect(old.count == 7 && zip(old, gaps).allSatisfy { abs($0.time - $1) < 1e-9 } && old[0].intensity == 0.5 && old[6].intensity == 1)
        #expect(SplashHaptics.press(slow: 6).taps.last!.time == press.last!.time * 6)
        #expect(SplashHaptics.burst(slow: 6).taps[0].time == SplashRise.burst * 6)
    }

    // MARK: To look at

    /// `PLAIN_IMPRINT_SHEETS=<folder>`: the splash's frames of every icon, as its layers compose them,
    /// side by side at full size around the mark.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAIN_IMPRINT_SHEETS"] != nil)) func sheets() throws {
        let folder = URL(filePath: ProcessInfo.processInfo.environment["PLAIN_IMPRINT_SHEETS"]!)
        let layout = Self.phone, crop = CGRect(x: 60, y: 280, width: 282, height: 314)
        for (name, time) in [("1-imprint", 0.0), ("1b-strained", SplashRise.burst), ("2-coming-free", SplashRise.burst + 1.0 / 60), ("3-top", SplashRise.top), ("4-landed", SplashRise.duration)] {
            let width = Int(crop.width * 3), height = Int(crop.height * 3)
            let sheet = try #require(SplashBitmap(width: width * 4, height: height) { ctx in
                for (i, icon) in AppIconChoice.allCases.enumerated() {
                    ctx.saveGState()
                    ctx.clip(to: CGRect(x: i * width, y: 0, width: width, height: height))
                    ctx.translateBy(x: CGFloat(i * width) - crop.minX * 3, y: -crop.minY * 3)
                    Self.compose(ctx, theme: SplashTheme.theme(for: icon), layout: layout, at: time)
                    ctx.restoreGState()
                }
            })
            let out = try #require(CGImageDestinationCreateWithURL(folder.appending(path: "\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(out, sheet.image, nil)
            #expect(CGImageDestinationFinalize(out))
        }
    }

    /// `PLAIN_IMPRINT_SHEETS`: the first frame on a whole large screen, as it is and with the grain
    /// eight times as strong, to find a tile that shows.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAIN_IMPRINT_SHEETS"] != nil)) func wholeScreens() throws {
        let folder = URL(filePath: ProcessInfo.processInfo.environment["PLAIN_IMPRINT_SHEETS"]!)
        for (name, size, scale) in [("ipad", CGSize(width: 1032, height: 1376), CGFloat(2)), ("duo-open", CGSize(width: 950, height: 668), CGFloat(3))] {
            let layout = SplashLayout(size: size, scale: scale)
            for (icon, theme) in [("paper", SplashTheme.paper), ("night", .night), ("coral", .coral)] {
                for strong in [false, true] {
                    let sheet = try #require(SplashBitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
                        Self.compose(ctx, theme: theme, layout: layout, at: 0, grains: strong ? 8 : 1)
                    })
                    let out = try #require(CGImageDestinationCreateWithURL(folder.appending(path: "screen-\(name)-\(icon)\(strong ? "-strong" : "").png") as CFURL, UTType.png.identifier as CFString, 1, nil))
                    CGImageDestinationAddImage(out, sheet.image, nil)
                    #expect(CGImageDestinationFinalize(out))
                }
            }
        }
    }

    /// The layers of `LaunchSplashView`, in pixels, y down. The grain's adding tile is laid with the
    /// same sum Core Animation makes.
    private static func compose(_ ctx: CGContext, theme: SplashTheme, layout: SplashLayout, at time: Double, grains: CGFloat = 1) {
        let k = layout.scale
        guard let art = SplashArt.draw(theme: theme, scale: k), let fold = SplashFoldArt.draw(theme: theme, scale: k),
              let imprint = SplashImprintArt.draw(theme: theme, layout: layout), let field = SplashField(theme: theme),
              let tile = SplashGrain.tile(SplashGrain.sheet(for: theme), over: field.color(at: layout.center, in: layout.size)) else { return }
        func lay(_ image: CGImage, _ frame: CGRect, _ opacity: Double = 1) {
            ctx.saveGState()
            ctx.setAlpha(opacity)
            ctx.translateBy(x: frame.minX * k, y: frame.maxY * k)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: frame.width * k, height: frame.height * k))
            ctx.restoreGState()
        }
        ctx.interpolationQuality = .high
        lay(art.field.image, CGRect(origin: .zero, size: layout.size))
        ctx.interpolationQuality = .none
        let side = CGFloat(SplashGrain.side) / k, o = layout.markRect.origin
        // Core Graphics clamps color to opacity: the light half is added, the dark half laid over.
        let grain = Pixels(tile.image)
        for adds in [true, false] {
            guard let half = SplashBitmap(width: 256, height: 256, draw: { c in
                for y in 0 ..< 256 { for x in 0 ..< 256 {
                    let p = grain.raw(x, y)
                    c.setFillColor(CGColor(colorSpace: SplashColor.space, components: adds
                        ? [min(CGFloat(p.0) / 255 * grains, 1), min(CGFloat(p.1) / 255 * grains, 1), min(CGFloat(p.2) / 255 * grains, 1), 1] : [0, 0, 0, min(CGFloat(p.3) / 255 * grains, 1)])!)
                    c.fill(CGRect(x: x, y: y, width: 1, height: 1))
                } }
            }) else { return }
            ctx.saveGState()
            if adds { ctx.setBlendMode(.plusLighter) }
            for j in -9 ... 9 { for i in -7 ... 7 { lay(half.image, CGRect(x: o.x + CGFloat(i) * side, y: o.y + CGFloat(j) * side, width: side, height: side)) } }
            ctx.restoreGState()
        }
        let from = layout.markRect.origin, ring = SplashRise.ring(at: time), light = SplashRise.relief(at: time)
        let scale = 1 + (SplashRise.scale - 1) * SplashRise.height(at: time), c = layout.center
        ctx.translateBy(x: c.x * k, y: c.y * k)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -c.x * k, y: -c.y * k)
        ctx.interpolationQuality = .high
        lay(art.view.image, layout.viewRect, SplashRise.dawn(at: time))
        lay(fold.base.image, layout.tileRect, ring)
        lay(fold.front.image, SplashFoldArt.capFrame(scale: k).offsetBy(dx: from.x, dy: from.y), ring)
        let frame = imprint.pictures.frame.offsetBy(dx: from.x, dy: from.y)
        lay(imprint.pictures.shade, frame, light)
        lay(imprint.pictures.sheen, frame, light * (1 - SplashImprintArt.sheenLeaves(theme) * ring))
    }

    /// A picture's premultiplied pixels, blue first, as Core Animation lays them over a color.
    private struct Pixels {
        let data: Data, row: Int
        init(_ image: CGImage) {
            data = image.dataProvider!.data! as Data
            row = image.bytesPerRow
        }

        func raw(_ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
            let i = y * row + x * 4
            return (Int(data[i + 2]), Int(data[i + 1]), Int(data[i]), Int(data[i + 3]))
        }

        func over(_ color: SIMD3<Float>, _ x: Int, _ y: Int) -> SIMD3<Float> {
            let p = raw(x, y)
            return SIMD3(Float(p.0), Float(p.1), Float(p.2)) / 255 + color * (1 - Float(p.3) / 255)
        }
    }
}
