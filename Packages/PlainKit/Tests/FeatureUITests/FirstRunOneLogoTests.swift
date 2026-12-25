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

    @Test func theHoleComesOutAllRoundAtOnceAndClearsEveryScreen() {
        for layout in Self.screens {
            let opening = IntroSheetOpening(layout: layout), ring = StemGeometry.outer * layout.unit
            #expect(opening.start.width / 2 < ring, "it starts under the ring")
            #expect(opening.start.width / 2 > ring - 2, "and at its edge")
            let frames = FixedChoices.introSheetOpening * 60
            #expect(opening.radius(at: 2 / frames) > ring, "seen round the ring by the second frame")
            let radii = stride(from: 0.0, through: 1, by: 0.02).map { opening.radius(at: $0) }
            #expect(zip(radii, radii.dropFirst()).allSatisfy { $0 < $1 })
            let c = layout.center
            for corner in [CGPoint.zero, CGPoint(x: layout.size.width, y: 0), CGPoint(x: 0, y: layout.size.height),
                           CGPoint(x: layout.size.width, y: layout.size.height)] {
                #expect(hypot(corner.x - c.x, corner.y - c.y) < opening.radius(at: 1))
            }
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
        return (window, intro)
    }

    @MainActor private func take(_ handover: SplashHandover, _ intro: IntroViewController) async throws {
        // It takes the mark once its own first frame is out.
        for _ in 0..<200 {
            if intro.takeMark(handover) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the intro did not take the mark")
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
        try await take(handover(), intro)
        let mark = try #require(mark(of: intro))
        #expect(try !intro.takeMark(handover()), "it takes one mark, once")
        intro.launchSplashIsOpening()
        let end = ContinuousClock.now + .seconds(2)
        var arrived = false
        while ContinuousClock.now < end {
            #expect(!mark.isHidden && mark.alpha == 1 && mark.superview === intro.view, "no mark on the screen")
            #expect(mark.pending.isEmpty, "the mark is written a second time")
            #expect(marks(in: intro.view).count == 1, "a second mark")
            arrived = arrived || intro.model.step == .promise
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(arrived, "the first page did not come")
        #expect(!intro.view.subviews.contains { $0 is IntroSheetView }, "the icon's paper stayed")
    }

    /// The splash was missed or skipped: the mark is written on empty paper, once, as before.
    @Test @MainActor func withoutTheSplashesMarkItIsWritten() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        for _ in 0..<60 { try await Task.sleep(for: .milliseconds(10)) }
        intro.launchSplashIsOpening()
        let mark = try #require(mark(of: intro))
        #expect(!mark.isHidden && !mark.pending.isEmpty)
    }

    /// The window changed as the paper opened (the Duo folded): the mark is still there, whole.
    @Test @MainActor func aNewSizeKeepsTheMark() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        try await take(handover(), intro)
        intro.launchSplashIsOpening()
        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        window.layoutIfNeeded()
        let mark = try #require(mark(of: intro))
        #expect(!mark.isHidden && mark.pending.isEmpty)
        #expect(!intro.view.subviews.contains { $0 is IntroSheetView })
        for _ in 0..<200 where intro.model.step != .promise { try await Task.sleep(for: .milliseconds(10)) }
        #expect(intro.model.step == .promise)
    }

    /// The intro refuses a mark laid out for another window.
    @Test @MainActor func anotherSizeIsRefused() async throws {
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        for _ in 0..<60 { try await Task.sleep(for: .milliseconds(10)) }
        let art = try handover().art
        #expect(!intro.takeMark(SplashHandover(art: art, layout: SplashLayout(size: CGSize(width: 300, height: 600), scale: art.scale))))
    }

    /// The intro's picture as it takes the mark is the splash's: no jump in size, place, color or shadow.
    @Test(arguments: ["dawn", "paper", "night"]) @MainActor func theTwoPicturesAreTheSame(_ icon: String) async throws {
        let theme: SplashTheme = icon == "dawn" ? .dawn : icon == "paper" ? .paper : .night
        let (window, intro) = try await waiting()
        defer { window.isHidden = true }
        let handover = try handover(theme)
        try await take(handover, intro)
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
