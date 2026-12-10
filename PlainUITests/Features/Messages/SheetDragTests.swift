#if DEBUG
import XCTest

/// The Passport's sheet dragged with the keyboard up moves as one picture (owner, 2026-12-09:
/// the signed-out sign-in "stutters a bunch as I drag the dialog up and down with the keyboard
/// out"). While the sheet moves its content keeps its height and no body of the page runs: the
/// sheet used to end at the keyboard's top, so every frame of the drag gave the page a new height
/// and the whole form laid out again (docs/decisions.md, "The keyboard sheet holds still while it
/// is dragged"). The app's trace (`-PlainSheetTrace`, Debug builds) counts both per drag; the
/// counts hold on any Mac, loaded or not, where frame times would not. Each scene's keyboard is
/// the software one (an isolated run never minimizes it, `Plain/TestKeyboard.swift`).
@MainActor
final class SheetDragTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// The signed-out sign-in with the email field open, the code's number pad, a new account's
    /// username, and Add Friends' search on the signed-in Passport. Not Edit Profile: on its pushed
    /// screen the sheet held still under the same drag (2026-12-09, before and after this change),
    /// so there is no drag to trace.
    func testSheetDragsWithTheKeyboardUpWithoutRelayout() throws {
        for scene in ["email", "email-code", "handle", "add"] {
            try dragScene(scene)
        }
    }

    private func dragScene(_ scene: String) throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene, "-PlainSheetTrace"]
        app.launch()
        defer { app.terminate() }
        let fieldID = switch scene {
        case "email": "passportEmailField"
        case "email-code": "passportCodeField"
        case "handle": "passportHandleField"
        default: "addFriends.field"
        }
        let field = app.descendants(matching: .any)[fieldID].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 20), "\(scene): no field")
        let keyboard = app.keyboards.firstMatch
        if !keyboard.waitFor(timeout: 3) {
            // Add Friends opens with no field focused: a tap takes the keyboard.
            field.tap()
        }
        XCTAssertTrue(keyboard.waitFor(timeout: 10), "\(scene): the keyboard is up")
        XCTAssertTrue(keyboard.waitForStableFrame(timeout: 5), "\(scene): the keyboard settled")
        // The header's row: the drag takes the sheet, not a field or the scroll.
        let done = app.buttons["Done"].firstMatch
        let trace = app.descendants(matching: .any)[Self.traceID].firstMatch
        let window = app.windows.firstMatch.frame
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: window.midX, dy: done.exists ? done.frame.midY : window.minY + 80))
        for (name, dy, speed) in [("slow", 220.0, 300.0), ("quick", 160.0, 900.0)] {
            // A drag that springs the sheet back can end the editing (it did before this lane's
            // change as well): each drag starts with the keyboard up.
            if !keyboard.exists {
                field.tap()
                XCTAssertTrue(keyboard.waitFor(timeout: 10), "\(scene) \(name): the keyboard is up again")
                XCTAssertTrue(keyboard.waitForStableFrame(timeout: 5), "\(scene) \(name): the keyboard settled again")
            }
            // The trace's last run so far: a form sheet that rose for the keyboard (a wide screen)
            // was a run of its own.
            let run = trace.exists ? Summary(line: (trace.value as? String) ?? "", text: "").value("run") : 0
            print("SHEETMARK \(scene)-\(name) \(Date().timeIntervalSince1970)")
            // Slow, and held still before the finger lifts, so the sheet springs back rather
            // than closing.
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                        withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: 0.1)
            let summary = traceRun(trace, number: Int(max(0, run)) + 1)
            XCTAssertNotNil(summary, "\(scene) \(name): no trace of the drag")
            guard let summary else { continue }
            print("SHEETTRACE \(scene)-\(name) \(summary.line)")
            let attachment = XCTAttachment(string: summary.text)
            attachment.name = "sheet-trace-\(scene)-\(name).csv"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertGreaterThanOrEqual(summary.value("frames"), 10, "\(scene) \(name): the drag was too short to tell: \(summary.line)")
            // The content's height is the sheet's own, not the room the keyboard leaves at each
            // frame of the drag. One change is allowed for the keyboard's own move.
            XCTAssertLessThanOrEqual(summary.value("heightChanges"), 1, "\(scene) \(name): the page relaid out while dragged: \(summary.line)")
            // A body or two may run as the finger lands or lifts; never one a frame.
            XCTAssertLessThanOrEqual(summary.value("bodies"), 4, "\(scene) \(name): the page's bodies ran while dragged: \(summary.line)")
        }
        XCTAssertTrue(field.exists, "\(scene): the sheet stayed")
    }

    private static let traceID = "plainSheetTrace"

    struct Summary {
        let line: String
        let text: String
        func value(_ key: String) -> Double {
            for part in line.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2, pair[0] == key { return Double(pair[1]) ?? -1 }
            }
            return -1
        }
    }

    /// The trace of drag `number`, once the sheet is back at rest.
    private func traceRun(_ trace: XCUIElement, number: Int) -> Summary? {
        let ended = NSPredicate { object, _ in
            ((object as? XCUIElement)?.value as? String)?.hasPrefix("run=\(number) ") == true
        }
        let wait = XCTNSPredicateExpectation(predicate: ended, object: trace)
        guard XCTWaiter().wait(for: [wait], timeout: 10) == .completed, let text = trace.value as? String else { return nil }
        let line = String(text.prefix { $0 != "\n" })
        return Summary(line: line, text: text)
    }
}
#endif
