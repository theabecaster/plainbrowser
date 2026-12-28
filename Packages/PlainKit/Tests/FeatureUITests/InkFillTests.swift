import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
import Testing
#if canImport(UIKit)
import UIKit
#endif

/// Private's ink (docs/decisions.md, "Private pours in as ink"): one number moves it, and the picture, the
/// surface, the clock and the haptics all read it. The look is checked in films.
@MainActor @Suite struct InkFillTests {
    nonisolated static let heights: [CGFloat] = [375, 667, 874, 956, 1376]

    private func move(_ toPrivate: Bool, in height: CGFloat) -> InkFill.Move {
        let path = InkFill.Path(height: height)
        return .init(from: toPrivate ? path.pours : path.drains, toPrivate: toPrivate,
                     velocity: toPrivate ? FixedChoices.inkPourSpeeds.starts : -FixedChoices.inkDrainSpeeds.starts, start: 100)
    }

    @Test(arguments: heights, [true, false]) func theSurfaceGoesOneWayAndEndsOutOfTheWindow(height: CGFloat, toPrivate: Bool) {
        let move = move(toPrivate, in: height), path = InkFill.Path(height: height)
        let shares = (0...240).map { move.share(at: move.start + move.duration * Double($0) / 240) }
        #expect(zip(shares, shares.dropFirst()).allSatisfy { toPrivate ? $1 >= $0 - 1e-9 : $1 <= $0 + 1e-9 })
        // The band is out of the window, and nothing of the ink is left in it.
        let end = toPrivate ? InkFill.Path.isFull : path.isEmpty
        let level = path.level(end)
        #expect(toPrivate ? level + InkFill.Band.height - InkFill.Band.above < 0 : level - InkFill.Band.above >= height)
        // It has cleared over a third of `clearing` by the window's top.
        if toPrivate { #expect(path.body(end) * 0.7 < 1.0 / 255) }
        #expect(move.time(passing: end) != nil)
    }

    /// The old picture ends in ink that is whole, however high the waves and however far it leans.
    @Test(arguments: [320, 402, 744, 1100, 1376] as [CGFloat], [true, false]) func theSeamNeverShows(width: CGFloat, toPrivate: Bool) {
        let height: CGFloat = 900, move = move(toPrivate, in: height), path = InkFill.Path(height: height)
        let ink = SIMD3<Float>(repeating: 0)
        for step in 0...200 {
            let time = move.start + move.duration * Double(step) / 200
            let u = InkFill.uniforms(move, at: time, look: .init(), size: CGSize(width: width, height: height), scale: 3, mirrored: false,
                                     colors: .init(ink: ink, light: ink))
            let level = path.level(CGFloat(move.share(at: time)))
            // Only where it is in the window.
            guard level + 60 > 0, level - 60 < height else { continue }
            for x in stride(from: CGFloat(0), through: width, by: 8) {
                let surface = InkFill.height(at: x, u)
                #expect(-surface < InkFill.Band.seam - InkFill.Band.above, "the lowest trough is over the seam")
                #expect(surface < InkFill.Band.above, "the highest crest is in the band")
            }
        }
    }

    /// Over a page the ink fills the window and still has time to thin before the pour is over.
    @Test(arguments: heights) func aPageHasTimeToComeUp(height: CGFloat) throws {
        let move = move(true, in: height), full = try #require(move.time(passing: InkFill.Path(height: height).fills))
        #expect(full + FixedChoices.inkThins <= move.duration + 0.05, "\(full)")
    }

    /// Turned back anywhere, the surface goes on from where it stands, at the speed it has.
    @Test(arguments: [true, false], [0.1, 0.25, 0.4]) func aChangeTurnedBackHasNoJump(toPrivate: Bool, after: Double) {
        let there = move(toPrivate, in: 874), turn = there.start + after
        let back = InkFill.Move(from: there.share(at: turn), toPrivate: !toPrivate, velocity: there.speed(at: turn), start: turn, rocked: there.start)
        #expect(abs(back.share(at: turn) - there.share(at: turn)) < 1e-9)
        #expect(abs(back.speed(at: turn) - there.speed(at: turn)) < 1e-6)
        #expect(abs(back.rock(at: turn) - there.rock(at: turn)) < 1e-9, "nor does the lean")
        #expect(back.duration <= (toPrivate ? FixedChoices.inkDrain : FixedChoices.inkPour))
    }

    /// Quick, then a clear ease in; and the other way a hang, then faster and faster.
    @Test func aPourEasesInAndADrainRunsOut() throws {
        let path = InkFill.Path(height: 874), pour = move(true, in: 874), drain = move(false, in: 874)
        let top = try #require(pour.time(passing: path.share(at: 0))), late = try #require(pour.time(passing: path.share(at: 175)))
        #expect((top - late) / top > 0.28 && (top - late) / top < 0.5, "the last fifth takes about a third of the time")
        #expect(top < 0.45)
        let speeds = [0.05, 0.15, 0.25, 0.35].map { -drain.speed(at: drain.start + $0) }
        #expect(speeds == speeds.sorted())
    }

    @Test func rightToLeftMirrorsTheLeanOnly() {
        let move = move(true, in: 874), size = CGSize(width: 402, height: 874), ink = SIMD3<Float>(repeating: 0)
        func uniforms(_ mirrored: Bool) -> InkFillUniforms {
            InkFill.uniforms(move, at: move.start + 0.15, look: .init(), size: size, scale: 3, mirrored: mirrored, colors: .init(ink: ink, light: ink))
        }
        var left = uniforms(true), right = uniforms(false)
        #expect(left.wave.w == -right.wave.w && right.wave.w != 0)
        (left.wave.w, right.wave.w) = (0, 0)
        #expect(left == right)
    }

    /// A wide window shows more waves, not bigger ones.
    @Test func aWideWindowHasMoreWaves() {
        let phone = 402 / InkFill.length(in: 402), wide = 1376 / InkFill.length(in: 1376)
        #expect(wide > phone * 2 && InkFill.lean(in: 1376) <= FixedChoices.inkLean.upperBound)
    }
}

#if canImport(UIKit)
/// What the ink holds, and that it lets go of it.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4))) struct InkFillReleaseTests {
    private final class Held {
        weak var view: InkFillView?
        weak var renderer: InkFillRenderer?
        weak var layer: CALayer?
        weak var picture: UIView?
        var isGone: Bool { view == nil && renderer == nil && layer == nil && picture == nil }
    }

    private static func wait(until condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        // The interval of a bounded poll: the render thread and server report no end of their own.
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), "the wait ran out", sourceLocation: sourceLocation)
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// A hundred pours and drains, some left alone, some turned back, some taken off midway: every view,
    /// renderer, layer and picture goes, and the memory comes back.
    private static func fastAnimations(in layer: CALayer) -> Int {
        (layer.animationKeys() ?? []).count { (layer.animation(forKey: $0)?.preferredFrameRateRange.minimum ?? 0) >= 120 }
            + (layer.sublayers ?? []).reduce(0) { $0 + fastAnimations(in: $1) }
    }

    /// Started before the new mode is under it: a pour rises with nothing seen below its surface, a drain's
    /// surface waits over the window's top. The screen's coming starts nothing anew.
    @Test(arguments: [true, false]) func nothingShowsUnderItUntilTheScreenIsThere(toPrivate: Bool) async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let ink = try #require(InkFillView(frame: window.bounds, toPrivate: toPrivate, scale: 3, mirrored: false))
        window.addSubview(ink)
        var starts = 0
        ink.play(toPrivate: toPrivate, picture: UIView(), holds: true, started: { starts += 1 }, finished: {})
        window.layoutIfNeeded()
        CATransaction.flush()
        #expect(starts == (toPrivate ? 1 : 0))
        // A pour's is whole ink; a drain's picture dims and stays so, however long the screen takes.
        try await Self.wait { ink.veilForTests > (toPrivate ? 0.99 : 0.49) }
        if !toPrivate {
            let dimmed = CACurrentMediaTime()
            try await Self.wait { CACurrentMediaTime() - dimmed > 0.2 }
            #expect(ink.veilForTests < 0.51, "never a black screen that waits")
        }
        let start = ink.start, share = ink.shareOnScreen
        if !toPrivate { #expect(try #require(ink.time(passing: 100)) > CACurrentMediaTime() + 10, "its surface stands") }
        ink.screenIsReady()
        try await Self.wait {
            window.layoutIfNeeded()
            return starts == 1
        }
        if toPrivate { #expect(ink.start == start && ink.shareOnScreen >= share) } else { #expect(abs(ink.start - CACurrentMediaTime()) < 0.1) }
        // It goes on from there, to its own end.
        let there = CACurrentMediaTime()
        try await Self.wait { ink.superview == nil || CACurrentMediaTime() - there > 0.1 }
        #expect(ink.superview === window)
        try await Self.wait { ink.superview == nil }
        #expect(CACurrentMediaTime() - (toPrivate ? start : ink.start) > 0.3)
    }

    /// The new screen there at once, as in the switcher: a drain's surface still waits for whole ink, or the
    /// band at the window's top is a black bar over a light page.
    @Test func aDrainStartsOverWholeInk() async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let ink = try #require(InkFillView(frame: window.bounds, toPrivate: false, scale: 3, mirrored: false))
        window.addSubview(ink)
        var starts = 0
        let picture = UIView()
        ink.play(toPrivate: false, picture: picture, started: { starts += 1 }, finished: {})
        window.layoutIfNeeded()
        CATransaction.flush()
        // All of it is in this one commit: nothing after it waits for the main thread.
        #expect(starts == 1 && ink.start > CACurrentMediaTime() + 0.04, "its surface stands")
        let band = try #require(ink.rendererForTests).layer
        let clip = try #require(picture.superview).layer
        var seen: [(top: CGFloat, veil: Float, band: Float)] = []
        try await Self.wait {
            seen.append((clip.presentation()?.position.y ?? 0, ink.veilForTests, band.presentation()?.opacity ?? 1))
            return CACurrentMediaTime() > ink.start + 0.05
        }
        #expect(seen.allSatisfy { $0.band == 0 || $0.veil > 0.95 }, "\(seen)")
        #expect(seen.allSatisfy { $0.band > 0 || $0.top <= 0 }, "the picture reaches the window's top until the band is there: \(seen)")
        #expect(seen.contains { $0.band == 0 } && seen.last?.band == 1 && (seen.last?.veil ?? 0) > 0.99)
        try await Self.wait { ink.superview == nil }
    }

    /// The same at exact times around the surface's start, by a stopped clock: a frame may fall anywhere, and none
    /// may leave a strip at the window's top to the new screen, nor show the band before the picture is ink.
    /// This is what the layers say in the app; what the render server draws is seen in films only.
    @Test(arguments: [false, true]) func theBandIsThereAsThePictureMoves(holds: Bool) async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let ink = try #require(InkFillView(frame: window.bounds, toPrivate: false, scale: 3, mirrored: false))
        window.addSubview(ink)
        defer { ink.removeFromSuperview() }
        let picture = UIView()
        ink.play(toPrivate: false, picture: picture, holds: holds, finished: {})
        window.layoutIfNeeded()
        if holds {
            CATransaction.flush()
            try await Self.wait { ink.veilForTests > 0.49 }
            ink.screenIsReady()
            window.layoutIfNeeded()
        }
        // Stopped in the commit that starts it: no animation ends, or is taken off, while it is looked at.
        ink.layer.speed = 0
        let band = try #require(ink.rendererForTests).layer
        let clip = try #require(picture.superview).layer
        var seen: [(ms: Double, top: CGFloat, still: CGFloat, veil: Float, ink: CGFloat, band: Float)] = []
        for ms in [-20, -1, -0.1, 0, 0.001, 0.1, 0.5, 1, 1.9, 2.1, 5, 20] {
            ink.layer.timeOffset = ink.start + ms / 1000
            CATransaction.flush()
            let top = try #require(clip.presentation()).position.y
            seen.append((ms, top, top + (try #require(picture.layer.presentation()).position.y), ink.veilForTests, try #require(ink.veilTopForTests), try #require(band.presentation()).opacity))
        }
        #expect(seen.allSatisfy { $0.band > 0 || $0.top <= 0 || ($0.ink <= 0 && $0.veil > 0.9999) }, "a strip with no picture, ink or band: \(seen)")
        #expect(seen.allSatisfy { $0.ms < 0 ? $0.band == 0 : $0.veil > 0.9999 }, "the band over a picture still light: \(seen)")
        #expect(seen.allSatisfy { $0.ms <= 0 || $0.band == 1 }, "the band later than the picture's end: \(seen)")
        #expect(seen.allSatisfy { abs($0.still) < 0.01 }, "the picture stands still in its window: \(seen)")
        #expect(seen.first?.band == 0 && seen.first?.top == 0 && seen.last?.band == 1 && (seen.last?.top ?? 0) > 0, "\(seen)")
    }

    /// A memory warning takes it, and it comes back by itself: a key or a shortcut does not announce itself.
    @Test func theInkComesBackAfterAMemoryWarning() async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        InkFillKit.drop(returnsAfter: 0.05)
        #expect(!InkFillView.isReady)
        try await Self.wait { InkFillView.isReady }
        // Told that the app left and never that it came back: a press in front still gets it.
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(!InkFillView.isReady)
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
    }

    @Test func aHundredChangesLeaveNothing() async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIViewController()
        window.rootViewController?.view.backgroundColor = .white
        window.isHidden = false
        defer { window.isHidden = true }
        func change(_ turn: Int) async throws -> Held {
            let held = Held(), toPrivate = turn % 2 == 0
            func picture() -> UIView? { window.rootViewController?.view.snapshotView(afterScreenUpdates: turn < 1) }
            try autoreleasepool {
                let ink = try #require(InkFillView(frame: window.bounds, toPrivate: toPrivate, scale: 3, mirrored: false))
                window.addSubview(ink)
                let first = picture()
                let ground = toPrivate ? UIView(frame: window.bounds) : nil
                if let ground { window.rootViewController?.view.addSubview(ground) }
                ink.play(toPrivate: toPrivate, picture: first, ground: ground, finished: {})
                (held.view, held.picture, held.renderer) = (ink, first, ink.rendererForTests)
                held.layer = ink.rendererForTests?.layer
            }
            switch turn % 5 {
            case 0: break
            case 1:
                try await Task.sleep(for: .milliseconds(120)) // on its way, to be turned back
                autoreleasepool { _ = held.view?.play(toPrivate: !toPrivate, picture: picture(), finished: {}) }
            default:
                try await Task.sleep(for: .milliseconds(20 * (turn % 5))) // on its way, to be taken off
                held.view?.removeFromSuperview()
            }
            try await Self.wait { held.isGone }
            // The link went with the renderer's thread; nothing in the window asks for 120 Hz any more.
            #expect(Self.fastAnimations(in: window.layer) == 0 && window.rootViewController?.view.subviews.isEmpty == true, "change \(turn)")
            return held
        }
        for turn in 0..<20 { #expect(try await change(turn).isGone, "change \(turn)") }
        let before = Self.footprint()
        for turn in 20..<120 { #expect(try await change(turn).isGone, "change \(turn)") }
        #expect(!window.subviews.contains { $0 is InkFillView })
        let grown = Self.footprint() - before
        #expect(grown < 6_000_000, "memory grew by \(grown) bytes over a hundred changes")
    }

    /// The screen left is whole over the live one until the ink reaches it: nothing of the new mode shows
    /// above the surface, nor of the old one below it.
    @Test(arguments: [true, false]) func thePictureReachesFromTheSurfaceToTheWindowsEnd(toPrivate: Bool) async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let ink = try #require(InkFillView(frame: window.bounds, toPrivate: toPrivate, scale: 3, mirrored: false))
        window.addSubview(ink)
        var ended = false
        ink.play(toPrivate: toPrivate, picture: UIView(), finished: { ended = true })
        window.layoutIfNeeded()
        var looks = 0
        try await Self.wait {
            if !ended, ink.superview != nil {
                let cover = ink.coverForTests
                #expect(toPrivate ? cover.minY <= 0 : cover.maxY >= 874, "\(cover)")
                looks += 1
            }
            return ended
        }
        #expect(ended && looks > 3)
    }

    @Test(arguments: [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification])
    func theKitGoesAndComesBack(as name: Notification.Name) async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await Self.wait { InkFillView.isReady }
        NotificationCenter.default.post(name: name, object: nil)
        #expect(!InkFillView.isReady && InkFillView(frame: CGRect(x: 0, y: 0, width: 400, height: 800), toPrivate: true, scale: 3, mirrored: false) == nil)
        // Back at the front it comes by itself; after a warning, with the next press.
        if name == UIApplication.didEnterBackgroundNotification {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        } else {
            InkFillView.warm(now: true)
        }
        try await Self.wait { InkFillView.isReady }
        #expect(InkFillView.isReady)
    }
}
#endif
