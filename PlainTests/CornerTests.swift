@testable import ShellUI
import UIKit
import XCTest

/// Chrome near the screen's corners (docs/ui-reference.md, "Corners"): UIKit's
/// `.containerConcentric` resolves against the container's own corners, and the Duo's side bar
/// ground runs edge to edge, so the screen rounds it.
@MainActor
final class CornerTests: XCTestCase {
    /// The side bar's ground fills its column edge to edge, with square corners of its own (the
    /// display rounds them), a veil of the theme at partial alpha, and no panel inside it.
    func testSideBarGroundFillsItsColumn() throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let root = try XCTUnwrap(window.rootViewController?.view)
        let ground = VerticalBarGround()
        root.addSubview(ground)
        defer { ground.removeFromSuperview() }
        let column = CGRect(x: root.bounds.width - 84, y: 0, width: 84, height: root.bounds.height)
        ground.place(column: column, pageOnLeft: true)
        ground.setPageColor(.white)
        ground.layoutIfNeeded()
        XCTAssertEqual(ground.frame, column)
        XCTAssertEqual(ground.layer.cornerRadius, 0)
        XCTAssertFalse(ground.clipsToBounds)
        XCTAssertTrue(ground.subviews.allSatisfy { !($0 is UIVisualEffectView) }, "no glass panel in the column")
        let veil = try XCTUnwrap(ground.subviews.first)
        XCTAssertEqual(veil.frame, ground.bounds, "the veil covers the column")
        if ground.isSolid {
            XCTAssertEqual(veil.alpha, 1)
        } else {
            XCTAssertEqual(veil.alpha, ground.veilAlpha, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(ground.veilAlpha, 0.8, "the theme's hue holds over any page")
            XCTAssertLessThan(ground.veilAlpha, 1, "the page's color shows through")
        }
        ground.setPrivate(true)
        XCTAssertGreaterThanOrEqual(ground.veilAlpha, 0.8)
    }

    /// Concentric against a container with known corners, as the split panes use
    /// it: each corner is the container's less the distance, with the minimum away from it.
    /// UIKit resolves it only in a window (a detached view reads the minimum everywhere).
    func testConcentricInsideAConfiguredContainer() async throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let root = try XCTUnwrap(window.rootViewController?.view)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        container.cornerConfiguration = .corners(radius: .fixed(40))
        let child = UIView(frame: CGRect(x: 0, y: 100, width: 150, height: 300))
        child.cornerConfiguration = .corners(radius: .containerConcentric(minimum: 10))
        container.addSubview(child)
        root.addSubview(container)
        defer { container.removeFromSuperview() }
        try await Task.sleep(for: .milliseconds(300))
        container.layoutIfNeeded()
        XCTAssertEqual(child.effectiveRadius(corner: .bottomLeft), 40, accuracy: 0.5, "flush with the container's corner")
        XCTAssertEqual(child.effectiveRadius(corner: .topLeft), 10, accuracy: 0.5, "away from it: the minimum")
        XCTAssertEqual(child.effectiveRadius(corner: .bottomRight), 10, accuracy: 0.5)
    }
}
