import XCTest

/// A finger holds the search sheet part of the way down: the start screen above it looks finished,
/// with its colors and its words (owner, 2026-12-25: "it just seems like it's not loading properly").
@MainActor
final class StartPullTests: XCTestCase {
    private var shots: [UIImage] = []

    /// In the appearance the run gives (`scripts/matrix.sh`, the dark rows).
    func testAHeldSheetUncoversAWholeStartScreen() throws {
        continueAfterFailure = true
        executionTimeAllowance = 300
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        // Under a top bar (an iPad) the sheet hangs from the bar with Cancel: no handle, and no pull
        // that could uncover anything (docs/state-rules.md, "The way out").
        let handle = app.buttons["search.close"].firstMatch, cancel = app.buttons["search.cancel"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 5) { handle.exists || cancel.exists }, "search has a way out")
        try XCTSkipIf(cancel.exists && !handle.exists, "a top bar's sheet has no swipe")
        for kind in ["regular", "private"] {
            if kind == "private" {
                let toPrivate = app.buttons["start.privateTab"].firstMatch
                XCTAssertTrue(toPrivate.waitFor(timeout: 5))
                toPrivate.tap()
                XCTAssertTrue(field.waitFor(timeout: 5))
            }
            close(app)
            let search = app.buttons["emptyTabAction"].firstMatch
            XCTAssertTrue(search.waitFor(timeout: 5) && search.isHittable)
            // The pictures of the paper are made at idle.
            pause(3)
            let mark = app.descendants(matching: .any)["startMark"].firstMatch.frame, button = search.frame
            let rest = shot()
            keep(rest, "start-pull-\(kind)-rest")
            for (label, share) in [("quarter", 0.25), ("half", 0.5), ("three-quarters", 0.75)] {
                app.buttons["addressPill"].firstMatch.tap()
                XCTAssertTrue(field.waitFor(timeout: 5))
                pause(1.5)
                let handle = app.buttons["search.close"].firstMatch
                let top = handle.frame.midY, travel = mark.maxY - top + (app.frame.maxY - mark.maxY) * share
                let keys = app.keyboards.firstMatch.frame.minY
                // By the screen's top edge (a phone on its side) the drag would be the system's: from the field.
                let held = holding(app, from: top < 40 ? field : handle, by: travel)
                keep(held, "start-pull-\(kind)-\(label)")
                // Let go, the sheet goes to one of its two ends.
                pause(1.5)
                // What stands clear of the sheet, whose top is about under the finger, and of the keyboard.
                let line = min(top + travel - 30, keys)
                let due = [mark, button].filter { $0.maxY < line }.map { colored(in: $0, of: rest) }.reduce(0, +)
                let above = CGRect(x: mark.minX - 20, y: mark.minY, width: mark.width + 40, height: line - mark.minY)
                let seen = colored(in: above, of: held)
                print("STARTPULL \(kind) \(label) \(String(format: "%.2f", Double(seen) / Double(max(due, 1))))")
                XCTAssertGreaterThan(due, 0, "\(kind), \(label): nothing was uncovered")
                // The scrim dims what it covers; a blank imprint has next to none of its color.
                XCTAssertGreaterThan(Double(seen), Double(due) * 0.3, "\(kind), \(label): it has lost its color")
                close(app)
            }
        }
    }

    /// The screen while a finger that pulled `element` down by `distance` rests there.
    private func holding(_ app: XCUIApplication, from element: XCUIElement, by distance: CGFloat) -> UIImage {
        shots = []
        // The run loop turns while XCTest waits for the gesture's end.
        let timer = Timer(timeInterval: 0.3, target: self, selector: #selector(snap), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: .default, thenHoldForDuration: 3)
        timer.invalidate()
        print("STARTPULL shots \(shots.count)")
        // The middle of the hold: the drag is over and the finger still down.
        return shots.isEmpty ? shot() : shots[shots.count * 2 / 3]
    }

    @objc private func snap() { shots.append(XCUIScreen.main.screenshot().image) }

    private func shot() -> UIImage { XCUIScreen.main.screenshot().image }

    private func keep(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// How many points of `frame` have a strong color: the mark and the button do, the paper and a
    /// blank imprint do not.
    private func colored(in frame: CGRect, of image: UIImage) -> Int {
        let width = Int(frame.width), height = Int(frame.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Drawn, not cropped: the picture of a phone on its side is stored upright.
        let cut = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in
            image.draw(at: CGPoint(x: -frame.minX, y: -frame.minY))
        }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        guard let cut = cut.cgImage, let context = CGContext(
            data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(cut, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 0, to: data.count, by: 4).count { at in
            let point = data[at..<(at + 3)]
            return point.max()! - point.min()! > 45
        }
    }

    private func close(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        guard field.exists, field.hasKeyboardFocus else { return }
        app.buttons["search.close"].firstMatch.tap()
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 5), .completed)
        pause(1)
    }
}
