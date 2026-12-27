import CoreGraphics
import Foundation
import Testing
@testable import BrowserCore
@testable import FeatureUI
@testable import Soundtrack
#if os(iOS)
import UIKit
#endif

private extension Collection where Element: Comparable {
    var isSorted: Bool { zip(self, dropFirst()).allSatisfy { $0 <= $1 } }
}

/// The first run has one logo from the launch screen to the first page (docs/decisions.md, "First run:
/// one logo"): how the icon's paper opens, what is felt with it, and that the mark is never drawn twice
/// nor gone.
@Suite struct FirstRunOneLogoTests {
    private static let phone = SplashLayout(size: CGSize(width: 402, height: 874), scale: 3)
    private static let screens = [phone, SplashLayout(size: CGSize(width: 375, height: 667), scale: 2),
                                  SplashLayout(size: CGSize(width: 951, height: 669), scale: 3),
                                  SplashLayout(size: CGSize(width: 1032, height: 1376), scale: 2)]

    /// A circle from the first frame to the last (owner, 2026-12-26: no shape may shift): hidden whole behind
    /// the mark, soon past the stem's foot, off every screen in the end.
    @Test func theHoleIsACircleFromBehindTheMarkThatClearsEveryScreen() {
        for layout in Self.screens {
            let opening = IntroSheetOpening(layout: layout), u = layout.unit, c = layout.center, n = SplashGeometry.normal
            let ring = StemGeometry.outer * u, crease = StemGeometry.creaseDistance * u
            /// How far the hole reaches from the ring's centre toward the crease (1) or the stem (-1).
            func reach(_ share: Double, _ way: CGFloat) -> CGFloat {
                let at = opening.center(at: share)
                return way * ((at.x - c.x) * n.x + (at.y - c.y) * n.y) + opening.radius(at: share)
            }
            #expect(reach(0, -1) < ring && reach(0, 1) < crease, "behind the ring, and behind the fold's crease")
            let foot = CGPoint(x: layout.markRect.minX, y: layout.markRect.maxY)
            let clear = opening.circle(at: FixedChoices.introSheetClearsMark / FixedChoices.introSheetOpening)
            #expect(hypot(foot.x - clear.midX, foot.y - clear.midY) < clear.width / 2, "past the stem's foot")
            let shares = Array(stride(from: 0.0, through: 1, by: 0.01))
            for way: CGFloat in [-1, 1] {
                #expect(zip(shares, shares.dropFirst()).allSatisfy { reach($0, way) < reach($1, way) }, "every side only opens")
            }
            for (a, b) in zip(shares, shares.dropFirst()) {
                let from = opening.center(at: a), to = opening.center(at: b)
                #expect(hypot(to.x - from.x, to.y - from.y) < 0.12 * (opening.radius(at: b) - opening.radius(at: a)), "the glide is not seen")
            }
            #expect(opening.center(at: 1) == c)
            for corner in [CGPoint.zero, CGPoint(x: layout.size.width, y: 0), CGPoint(x: 0, y: layout.size.height),
                           CGPoint(x: layout.size.width, y: layout.size.height)] {
                #expect(hypot(corner.x - c.x, corner.y - c.y) < opening.radius(at: 1))
            }
        }
    }

    /// The hole's shadow falls from the light at the top left, and never fills the new paper round the mark.
    @Test func theHolesShadowFollowsTheLight() {
        let opening = IntroSheetOpening(layout: Self.phone)
        #expect(opening.shade(at: 0).opacity == 0 && opening.shade(at: 0).width == 0)
        for share in stride(from: 0.02, through: 1, by: 0.02) {
            let shade = opening.shade(at: share), radius = opening.radius(at: share)
            #expect(shade.width <= 0.8 * max(radius - StemGeometry.outer * Self.phone.unit, 0) + 0.001 && shade.width <= 14)
            #expect(shade.center.x >= 0.5 && shade.center.y >= 0.5, "it is thrown down and right")
            #expect(shade.stops.isSorted && shade.stops.last == 1)
        }
    }

    /// A build-up: closer and stronger, the last as the hole passes the farthest edge, none after it.
    @Test func theOpeningIsFeltUntilTheHolePassesTheEdge() throws {
        for layout in Self.screens {
            let opening = IntroSheetOpening(layout: layout)
            let taps = opening.haptics().taps
            #expect(taps.count == FixedChoices.introSheetHapticTaps && taps.first?.time ?? 1 < 0.001)
            #expect(zip(taps, taps.dropFirst()).allSatisfy { $0.intensity < $1.intensity && $1.time - $0.time >= FixedChoices.hapticMinimumGap })
            let last = try #require(taps.last)
            let c = layout.center
            let edge = max(c.x, layout.size.width - c.x, c.y, layout.size.height - c.y)
            #expect(abs(opening.radius(at: last.time / FixedChoices.introSheetOpening) - edge) < 1)
            #expect(zip(taps, taps.dropFirst()).map { $1.time - $0.time }.reversed().isSorted, "closer and closer")
            #expect(last.intensity == 1 && last.time < FixedChoices.introSheetOpening)
        }
    }

    #if os(iOS)
    /// The dawn comes out as a band all round the mark's window, stays round it while it is small, and
    /// shows no second sun until it is clearly larger than the mark.
    @Test @MainActor func theDawnComesOutOfTheMarksWindow() {
        // The areas inside the safe area of an iPhone 17, an SE, a phone on its side and the closed Duo; and a wide iPad.
        let phones = [CGRect(x: 0, y: 62, width: 402, height: 778), CGRect(x: 0, y: 20, width: 375, height: 647),
                      CGRect(x: 62, y: 0, width: 750, height: 382), CGRect(x: 0, y: 30, width: 466, height: 600)]
        let windows: [(CGRect, IntroLayout.Mode)] = phones.map { ($0, .phone) }
            + [(CGRect(x: 0, y: 24, width: 1194, height: 800), .wide(words: 640...1130, picture: 60...560))]
        for (safe, mode) in windows {
            let target = IntroLayout.scene(.promise, safe: safe, mode: mode)
            let from = (center: CGPoint(x: safe.midX, y: safe.midY), radius: CGFloat(76))
            let to = StemMarkView.ring(in: IntroLayout.promiseMark(safe: safe, mode: mode))
            let opening = DawnOpening(from: from, to: to, target: target)
            for step in 0...100 {
                let s = CGFloat(step) / 100, (scene, sun) = opening.moment(at: s), f = scene.frame
                let x = from.center.x + (to.center.x - from.center.x) * s, y = from.center.y + (to.center.y - from.center.y) * s
                let radius = from.radius + (to.radius - from.radius) * s
                let left = x - radius - f.minX, right = f.maxX - x - radius, top = y - radius - f.minY, bottom = f.maxY - y - radius
                if s <= 0.22 { #expect(abs(left - right) < 0.01 && abs(top - bottom) < 0.01, "centred on the window at \(s) in \(safe)") }
                if s <= 0.5 { #expect(min(left, right, top, bottom) > 0, "all round the ring at \(s) in \(safe)") }
                if sun > 0 { #expect(min(f.width, f.height) / 2 > 1.45 * radius, "a second sun in a small picture at \(s) in \(safe)") }
            }
            let moments = opening.moments()
            #expect(moments.last?.scene == target && moments.last?.sun == 1)
        }
    }

    private static let size = CGSize(width: 402, height: 874)

    @MainActor private func handover(_ theme: SplashTheme = .dawn) throws -> SplashHandover {
        let scale = UITraitCollection.current.displayScale
        let art = try #require(SplashArt.draw(theme: theme, scale: scale))
        return SplashHandover(art: art, layout: SplashLayout(size: Self.size, scale: scale))
    }

    /// An intro in a window, its first frame out, waiting under the splash.
    @MainActor private func waiting() async throws -> (UIWindow, IntroViewController) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        let intro = IntroViewController()
        intro.waitsForLaunchSplash = true
        window.rootViewController = intro
        window.isHidden = false
        window.layoutIfNeeded()
        await until("the intro's first frame") { intro.firstFrameCommitted }
        return (window, intro)
    }

    /// Back as soon as `condition` holds; the deadline only guards against a hang.
    @MainActor private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("never came: \(what)")
                return
            }
            // A poll's interval (scripts/lib/test-sleeps.txt).
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    @MainActor private func marks(in view: UIView) -> [StemMarkView] {
        (view as? StemMarkView).map { [$0] } ?? view.subviews.flatMap { marks(in: $0) }
    }

    @MainActor private func mark(of intro: IntroViewController) -> StemMarkView? {
        intro.view.subviews.compactMap { $0 as? StemMarkView }.first
    }

    /// From the splash's last frame to the first page: the same mark, there all the time, never written.
    @Test @MainActor func theMarkStaysAndIsNeverDrawnAgain() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        try #require(intro.takeMark(handover()))
        let mark = try #require(mark(of: intro))
        #expect(try !intro.takeMark(handover()), "it takes one mark, once")
        intro.launchSplashIsOpening()
        await until("the first page, the icon's paper gone") {
            #expect(!mark.isHidden && mark.alpha == 1 && mark.superview === intro.view, "no mark on the screen")
            #expect(mark.pending.isEmpty, "the mark is written a second time")
            #expect(marks(in: intro.view).count == 1, "a second mark")
            return intro.model.step == .promise && !intro.view.subviews.contains { $0 is IntroSheetView }
        }
    }

    /// The splash was missed or skipped: the mark is written on empty paper, once, as before.
    @Test @MainActor func withoutTheSplashesMarkItIsWritten() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        intro.launchSplashIsOpening()
        let mark = try #require(mark(of: intro))
        #expect(!mark.isHidden && !mark.pending.isEmpty)
    }

    /// The window changed as the paper opened (the Duo folded): the mark is still there, whole.
    @Test @MainActor func aNewSizeKeepsTheMark() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        try #require(intro.takeMark(handover()))
        intro.launchSplashIsOpening()
        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        window.layoutIfNeeded()
        let mark = try #require(mark(of: intro))
        #expect(!mark.isHidden && mark.pending.isEmpty)
        #expect(!intro.view.subviews.contains { $0 is IntroSheetView })
        await until("the first page") { intro.model.step == .promise }
    }

    /// The intro refuses a mark laid out for another window.
    @Test @MainActor func anotherSizeIsRefused() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        let art = try handover().art
        #expect(!intro.takeMark(SplashHandover(art: art, layout: SplashLayout(size: CGSize(width: 300, height: 600), scale: art.scale))))
    }

    /// The intro's picture as it takes the mark is the splash's: no jump in size, place, color or shadow.
    @Test(arguments: ["dawn", "paper", "night"]) @MainActor func theTwoPicturesAreTheSame(_ icon: String) async throws {
        let theme: SplashTheme = icon == "dawn" ? .dawn : icon == "paper" ? .paper : .night
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        let handover = try handover(theme)
        try #require(intro.takeMark(handover))
        window.layoutIfNeeded()
        let splash = LaunchSplashView(art: handover.art, fold: nil)
        splash.frame = CGRect(origin: .zero, size: Self.size)
        splash.layoutIfNeeded()
        let a = try pixels(splash), b = try pixels(intro.view)
        var far = 0, sum = 0
        for (x, y) in zip(a, b) {
            let d = abs(Int(x) - Int(y))
            sum += d
            if d > 16 { far += 1 }
        }
        #expect(far < a.count / 2000, "\(far) of \(a.count) bytes are off")
        #expect(Double(sum) / Double(a.count) < 0.5)
    }

    @MainActor private func pixels(_ view: UIView) throws -> [UInt8] {
        let width = Int(Self.size.width), height = Int(Self.size.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: SplashColor.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        view.layer.render(in: context)
        return bytes
    }
    #endif
}
