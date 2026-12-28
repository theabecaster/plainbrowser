import XCTest

/// Unfolding the Duo with the address field open: the typed text stays in the middle of the field. It
/// stood 11 pt low until the app was closed (owner's screen, 2026-12-27; docs/decisions.md, "The
/// address field keeps one height"). A fold does not bring the
/// fault every time (its two changes must come in one layout pass), so `AddressFieldHeightTests` is the
/// one that always sees it; this one looks at the real thing.
///
/// The Duo turns and folds only with Device Hub: with `TEST_RUNNER_PLAIN_DUO_STEPS=1` the test
/// prints `DUOSTEP <n> <steps>` (R: Rotate Right, O: Open, C: Closed) and waits while the job
/// presses them (`scripts/duo-fold.sh`); elsewhere it skips.
@MainActor
final class AddressFieldFoldTests: XCTestCase {
    func testTheTextStaysInTheMiddleWhenTheDuoUnfolds() throws {
        try XCTSkipUnless(
            isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1", "the Duo, folded by the job through Device Hub"
        )
        continueAfterFailure = true
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        let field = app.textFields["searchField"].firstMatch
        if !(field.waitFor(timeout: 5) && field.isHittable) { app.buttons["addressPill"].firstMatch.tap() }
        XCTAssertTrue(field.waitFor(timeout: 5))
        let window = app.windows.firstMatch
        func fold(_ step: Int, _ steps: String, _ there: (CGSize) -> Bool) {
            print("DUOSTEP \(step) \(steps)")
            XCTAssertTrue(waitUntil(timeout: 60) { there(window.frame.size) }, "step \(step): \(steps)")
            pause(3)
        }

        field.typeText("dnj")
        check(app, field, "closed, before")
        fold(1, "O") { $0.width > 900 }
        check(app, field, "unfolded with the field open")
        fold(2, "R") { $0.width > 600 && $0.width < 700 }
        check(app, field, "turned upright")
        field.typeText("d")
        check(app, field, "typed on")
        fold(3, "R,R,R") { $0.width > 900 }
        fold(4, "C") { $0.width < 600 }
        check(app, field, "folded shut again")
        app.terminate()
    }

    /// The text's ink stands around the field's middle: 1 pt off for the letters' own shape, 11 more
    /// with the fault.
    private func check(_ app: XCUIApplication, _ field: XCUIElement, _ when: String) {
        pause(1)
        attachEveryScreen("field-fold-\(when.replacingOccurrences(of: " ", with: "-"))")
        guard let off = inkOffset(app, field) else { return XCTFail("no text drawn in the field, \(when)") }
        print("FIELDINK \(when): \(off)")
        XCTAssertLessThan(abs(off), 4, "the text's middle against the field's, \(when)")
    }

    /// How far the middle of what is drawn at the field's start lies from the field's middle, in points.
    private func inkOffset(_ app: XCUIApplication, _ field: XCUIElement) -> CGFloat? {
        let window = app.windows.firstMatch.frame
        // One of the Duo's two screens is off. Its pictures carry their turn: drawn again, they stand upright.
        let lit = XCUIScreen.screens.map { $0.screenshot().image }.filter { $0.size.width > 0 }.first {
            abs($0.size.width - window.width) < 2 && abs($0.size.height - window.height) < 2
        }
        guard let lit else { return nil }
        guard let image = UIGraphicsImageRenderer(size: lit.size).image(actions: { _ in lit.draw(at: .zero) }).cgImage else { return nil }
        let scale = CGFloat(image.width) / window.width
        // Inside the glass's border, whatever the field's own height.
        let place = CGRect(x: field.frame.minX + 4, y: field.frame.midY - 19, width: 40, height: 38)
            .offsetBy(dx: -window.minX, dy: -window.minY).applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        if let off = inkOffset(in: image, at: place) { return off / scale }
        // The inner screen held upright by Device Hub gives its picture upside down, with no turn marked.
        let turned = CGRect(
            x: CGFloat(image.width) - place.maxX, y: CGFloat(image.height) - place.maxY, width: place.width, height: place.height
        )
        return inkOffset(in: image, at: turned).map { -$0 / scale }
    }

    /// The same in the picture's pixels; nil where only paper is.
    private func inkOffset(in image: CGImage, at place: CGRect) -> CGFloat? {
        guard let cut = image.cropping(to: place) else { return nil }
        let bytes = SideCapsuleColorTests.pixels(of: cut)
        let light = stride(from: 0, to: bytes.count, by: 4).map { Int(bytes[$0]) + Int(bytes[$0 + 1]) + Int(bytes[$0 + 2]) }
        guard !light.isEmpty else { return nil }
        let ground = light.sorted()[light.count / 2]
        let rows = (0..<cut.height).filter { row in
            light[(row * cut.width)..<((row + 1) * cut.width)].contains { abs($0 - ground) > 300 }
        }
        guard let top = rows.first, let bottom = rows.last else { return nil }
        return (CGFloat(top + bottom + 1) - CGFloat(cut.height)) / 2
    }
}
