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

    @Test func theRiseIsTheStartScreensOwn() {
        #expect(SplashRise.duration <= 0.25)
        let blank = SplashRise.pose(at: 0), flat = SplashRise.pose(at: SplashRise.duration)
        #expect(blank.cover == 0 && blank.relief > 0.75)
        #expect(flat.cover == 1 && flat.relief == 0)
        // The light, and the fibres it shows on the mark, leave little by little: nothing is left to
        // go in the landing's own frame, and no frame before it takes more than a third.
        #expect(SplashRise.pose(at: SplashRise.duration - 1.0 / 60).relief < 0.05)
        for frame in 1 ... 12 {
            let t = Double(frame) / 60
            #expect(SplashRise.pose(at: t - 1.0 / 60).relief - SplashRise.pose(at: t).relief < 0.34)
        }
        #expect(StartReliefMotion.through(SplashRise.pose(at: SplashRise.crest).cover, rank: SplashRise.ring) > 0.3)
        // The dawn, which goes on under the ring, starts once the ring all but covers it.
        let first = stride(from: 0, through: 1, by: 0.001).first { StartReliefMotion.through($0, rank: SplashRise.dawn) > 0.02 } ?? 1
        #expect(StartReliefMotion.through(first, rank: SplashRise.ring) > 0.9)
        for rank in [SplashRise.ring, SplashRise.dawn] {
            #expect(StartReliefMotion.through(0, rank: rank) == 0 && StartReliefMotion.through(1, rank: rank) == 1)
        }
    }

    /// The dive comes at most this much later than without the imprint, and not a moment later when
    /// there is none.
    @Test func whatTheRiseAdds() {
        for elapsed in [0.0, 0.1, 0.32, 0.8, 2.0] {
            let today = SplashPlan.stillHold(elapsed: elapsed, folds: true)
            #expect(SplashPlan.stillHold(elapsed: elapsed, folds: true, rises: false) == today)
            let rise = SplashPlan.stillHold(elapsed: elapsed, folds: true, rises: true)
            #expect(rise >= FixedChoices.splashRiseHandoff)
            // Never sooner than today, nor more than 0.1 s later; the fold itself starts 0.3 s after the first frame.
            let added = rise + SplashRise.duration - today
            #expect(added > -0.001 && added < 0.101, "\(elapsed): \(added)")
        }
        #expect(!SplashPlan(firstRun: true, reduceMotion: true).presses)
        #expect(!SplashPlan(firstRun: false, reduceMotion: false, spares: true).presses)
        #expect(SplashPlan(firstRun: false, reduceMotion: false, spares: true).folds)
        #expect(SplashPlan(firstRun: true, reduceMotion: false).presses && SplashPlan(firstRun: false, reduceMotion: false).presses)
    }

    // MARK: Felt

    /// The new tab's two taps on the rise's own moments, then today's, in today's order and gaps.
    @Test func theTapsOfTheRiseComeBeforeTodays() throws {
        let rise = SplashHaptics.rise()
        #expect(rise.taps.map(\.intensity) == [FixedChoices.imprintHapticSoft, FixedChoices.imprintHapticLight])
        #expect(rise.taps.map(\.time) == [SplashRise.crest, SplashRise.duration])
        func moved(_ cue: HapticCue, by time: Double) -> [HapticCue.Tap] { cue.taps.map { var tap = $0; tap.time += time; return tap } }
        let today = SplashHaptics.fold().taps + moved(SplashHaptics.dive(), by: SplashFold.added)
        let all = HapticCue("all", taps: rise.taps + today.map { var tap = $0; tap.time += SplashRise.duration; return tap })
        #expect(all.keepsLimits())
        // The two patterns are apart: a breath between them longer than any gap within one.
        #expect(all.taps[2].time - all.taps[1].time > 0.25)
        #expect(SplashHaptics.rise(slow: 6).taps.last?.time == SplashRise.duration * 6)
    }

    // MARK: To look at

    /// `PLAIN_IMPRINT_SHEETS=<folder>`: the splash's frames of every icon, as its layers compose them,
    /// side by side at full size around the mark.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAIN_IMPRINT_SHEETS"] != nil)) func sheets() throws {
        let folder = URL(filePath: ProcessInfo.processInfo.environment["PLAIN_IMPRINT_SHEETS"]!)
        let layout = Self.phone, crop = CGRect(x: 60, y: 280, width: 282, height: 314)
        for (name, time) in [("1-imprint", 0.0), ("2-coming-free", SplashRise.crest), ("3-half-risen", 0.1), ("4-landed", SplashRise.duration)] {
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
        let pose = SplashRise.pose(at: time)
        func through(_ rank: Double) -> Double { StartReliefMotion.through(pose.cover, rank: rank) }
        let from = layout.markRect.origin
        lay(art.view.image, layout.viewRect, through(SplashRise.dawn))
        lay(fold.base.image, layout.tileRect, through(SplashRise.ring))
        lay(fold.front.image, SplashFoldArt.capFrame(scale: k).offsetBy(dx: from.x, dy: from.y), through(SplashRise.ring))
        let frame = imprint.pictures.frame.offsetBy(dx: from.x, dy: from.y)
        lay(imprint.pictures.shade, frame, pose.relief)
        lay(imprint.pictures.sheen, frame, pose.relief * (1 - SplashImprintArt.sheenLeaves(theme) * pose.cover))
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
