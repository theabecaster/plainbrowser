#if canImport(UIKit)
import DesignSystem
import Testing
import UIKit
@testable import TabGalleryUI

/// The relief on the real start screen: its pictures, and the live views left exactly as they were.
@MainActor @Suite(.serialized) struct StartReliefViewTests {
    static let phone = CGSize(width: 402, height: 874)

    static func start(_ size: CGSize = phone, dark: Bool = false) -> (window: UIWindow, view: EmptyTabView) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let view = EmptyTabView(resting: true)
        view.frame = window.bounds
        view.restingInsets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        view.bottomReserve = Metrics.favoriteTile + Metrics.rowHeight * 2
        view.buttonTitle = "Search"
        view.setShortcuts([
            .init(id: "start.privateTab", title: "Private Tab", symbol: "hand.raised", action: {}),
            .init(id: "start.import", title: "Import", symbol: "square.and.arrow.down", action: {}),
        ])
        window.addSubview(view)
        window.isHidden = false
        window.layoutIfNeeded()
        view.layoutIfNeeded()
        return (window, view)
    }

    static func ready(_ view: EmptyTabView) async throws -> StartRelief {
        let relief = StartRelief(host: view, content: view.mark.superview!)
        let scene = try #require(view.reliefScene())
        await withCheckedContinuation { done in relief.prepare(scene) { done.resume() } }
        #expect(relief.isReady(for: scene.key))
        return relief
    }

    /// Every opacity under the start screen, in order.
    private func values(_ layer: CALayer) -> [Float] {
        [layer.opacity, layer.shadowOpacity] + (layer.sublayers ?? []).flatMap(values)
    }

    @Test func afterAWayInAndBackEveryLayerIsAsItWas() async throws {
        let (window, view) = Self.start()
        defer { window.isHidden = true }
        let content = view.mark.superview!
        let before = values(content.layer)
        let relief = try await Self.ready(view)
        #expect(values(content.layer) == before)
        relief.settle(up: false)
        #expect(values(content.layer) != before)
        relief.settle(up: true)
        #expect(values(content.layer) == before)
        relief.play(up: false, from: CACurrentMediaTime())
        relief.play(up: true, from: CACurrentMediaTime())
        #expect(values(content.layer) == before)
        #expect(relief.isPlaying)
        relief.drop()
        #expect(values(content.layer) == before)
        #expect(relief.bytes == 0)
    }

    @Test func thePicturesStaySmall() async throws {
        let (window, view) = Self.start()
        defer { window.isHidden = true }
        let relief = try await Self.ready(view)
        #expect(relief.bytes > 500_000)
        #expect(relief.bytes < 3_000_000)
    }

    /// The pictures belong to one look: another appearance or another place is another key.
    @Test func theKeySaysWhatThePicturesShow() throws {
        let (a, light) = Self.start(), (b, dark) = Self.start(dark: true), (c, small) = Self.start(CGSize(width: 375, height: 667))
        defer { for w in [a, b, c] { w.isHidden = true } }
        let keys = try [light, dark, small].map { try #require($0.reliefScene()).key }
        #expect(Set(keys).count == 3)
        #expect(try #require(light.reliefScene()).key == keys[0])
    }

    @Test func anOfferKeepsThePlainMotion() {
        let (window, view) = Self.start()
        defer { window.isHidden = true }
        view.setOffer(.init(message: "m", buttonTitle: "b", buttonID: "b", closeID: "c", action: {}, close: {}), animated: false)
        #expect(view.reliefScene() == nil)
    }

    /// Stills at one share for every shape, for the eye: attached to the run.
    @Test(arguments: [("phone", CGSize(width: 402, height: 874)), ("duo-inner", CGSize(width: 960, height: 690)), ("ipad", CGSize(width: 1210, height: 834))])
    func stills(_ screen: (name: String, size: CGSize)) async throws {
        for dark in [false, true] {
            let (window, view) = Self.start(screen.size, dark: dark)
            defer { window.isHidden = true }
            let relief = try await Self.ready(view)
            for (name, uncovered) in [("imprint", 1.0)] { relief.hold(uncovered: uncovered); try record(view, "\(screen.name)-\(dark ? "dark" : "light")-\(name)") }
            for (name, share) in [("half", 0.43), ("nearly", 0.7), ("rest", 1.0)] {
                relief.debugPlace(share)
                try record(view, "\(screen.name)-\(dark ? "dark" : "light")-\(name)")
            }
        }
    }

    private func record(_ view: UIView, _ name: String) throws {
        CATransaction.flush()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        Attachment.record(try #require(image.pngData()), named: "relief-\(name).png")
    }
}
#endif
