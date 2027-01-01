#if canImport(UIKit)
@testable import DesignSystem
@testable import FeatureUI
import Foundation
import Testing
import UIKit

/// In a `CostTests` suite of its own: the footprint is the whole process's, so the memory other
/// suites take meanwhile would count as the ink's.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4))) struct InkFillCostTests {
    private final class Held {
        weak var view: InkFillView?
        weak var renderer: InkFillRenderer?
        weak var layer: CALayer?
        weak var picture: UIView?
        var isGone: Bool { view == nil && renderer == nil && layer == nil && picture == nil }
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    private static func fastAnimations(in layer: CALayer) -> Int {
        (layer.animationKeys() ?? []).count { (layer.animation(forKey: $0)?.preferredFrameRateRange.minimum ?? 0) >= 120 }
            + (layer.sublayers ?? []).reduce(0) { $0 + fastAnimations(in: $1) }
    }

    /// Some left alone, some turned back, some taken off midway: every view, renderer, layer and
    /// picture goes, and the memory comes back.
    @Test func aHundredChangesLeaveNothing() async throws {
        Motion.debugPlaysPaper = true
        defer { Motion.debugPlaysPaper = nil }
        InkFillView.warm(now: true)
        try await InkFillReleaseTests.wait { InkFillView.isReady }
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
            try await InkFillReleaseTests.wait { held.isGone }
            // Nothing in the window asks for 120 Hz any more.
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
}
#endif
