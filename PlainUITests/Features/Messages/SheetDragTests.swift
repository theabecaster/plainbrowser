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
            // Add Friends opens with no field focused: a tap takes the keyboard, once the sheet's
            // presentation has ended (UIKit drops a touch that lands while it runs).
            XCTAssertTrue(waitForPassportPresented(app), "\(scene): the sheet is up")
            XCTAssertTrue(field.tapToFocus(), "\(scene): the field has the keyboard focus")
        }
        XCTAssertTrue(keyboard.waitFor(timeout: 10), "\(scene): the keyboard is up")
        XCTAssertTrue(keyboard.waitForStableFrame(timeout: 5), "\(scene): the keyboard settled")
        // The header's row: the drag takes the sheet, not a field or the scroll.
        let done = app.buttons["Done"].firstMatch
        let trace = app.descendants(matching: .any)[Self.traceID].firstMatch
        let state = app.descendants(matching: .any)[Self.stateID].firstMatch
        let window = app.windows.firstMatch
        for (name, dy, speed) in [("slow", 220.0, 300.0), ("quick", 160.0, 900.0)] {
            // On a short screen (the Duo's outer one) the page stands scrolled to keep the field
            // above the keyboard, and the first drag down takes the page back to its top while the
            // sheet stays (UIKit's sheet and scroll view). That drag is checked as well, and the
            // same drag again then moves the sheet.
            var label = name
            var scrolls = 0
            var undersampled = false
            var traced = false
            // At most two scroll-only drags and one undersampled drag before the sheet's own.
            for attempt in 0..<4 {
                if attempt > 0 { label = "\(name)-again\(attempt)" }
                // A drag that springs the sheet back can end the editing (it did before this lane's
                // change as well): each drag starts with the keyboard up.
                if !keyboard.exists {
                    field.tap()
                    XCTAssertTrue(keyboard.waitFor(timeout: 10), "\(scene) \(label): the keyboard is up again")
                    XCTAssertTrue(keyboard.waitForStableFrame(timeout: 5), "\(scene) \(label): the keyboard settled again")
                }
                guard keyboard.exists else { break }
                // A scroll that keeps the field in view as the keyboard rises is a run of its own:
                // it starts within a moment of the keyboard's rest, and the wait for idle below
                // lets it end before the drag's run is counted.
                _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: 0.6)
                // No run under way (the keyboard's own scroll or a form sheet's rise), so the
                // last one is final: a form sheet that rose for the keyboard (a wide screen) was a
                // run of its own.
                XCTAssertTrue(waitForIdle(state), "\(scene) \(label): the trace never came to rest before the drag")
                let run = trace.exists ? Summary(line: (trace.value as? String) ?? "", text: "").value("run") : 0
                // From the window, not the app: on the Duo's inner screen (a second display in the
                // simulator) a point of the app's own coordinate reached no view, not even as a tap,
                // while one of the window or of an element did (2026-12-10). Where the header is
                // now: a form sheet stands lower once the keyboard has gone (a wide screen).
                let frame = window.frame
                let start = window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: frame.width / 2, dy: (done.exists ? done.frame.midY : frame.minY + 80) - frame.minY))
                print("SHEETMARK \(scene)-\(label) \(Date().timeIntervalSince1970)")
                // Slow, and held still before the finger lifts, so the sheet springs back rather
                // than closing.
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                            withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: 0.1)
                let summary = traceRun(trace, number: Int(max(0, run)) + 1)
                XCTAssertNotNil(summary, "\(scene) \(label): no trace of the drag")
                guard let summary else { break }
                // Checked first, so a run that the keyboard cut short is never only retried.
                XCTAssertLessThanOrEqual(summary.value("keyboardMoved"), 1, "\(scene) \(label): the keyboard moved during the drag: \(summary.line)")
                // Too few frames to tell (a starved Mac delivered under 3 while it moved): the
                // same drag again, once. Never a pass on its own.
                if summary.value("frames") < 3 {
                    print("SHEETTRACE \(scene)-\(label) undersampled \(summary.line)")
                    XCTAssertFalse(undersampled, "\(scene) \(label): too few frames to tell, twice: \(summary.line)")
                    if undersampled { break }
                    undersampled = true
                    continue
                }
                check(summary, scene: scene, label: label)
                // The sheet went down with the finger: its own drag is traced.
                if summary.value("sheetTravel") >= 20 {
                    traced = true
                    break
                }
                XCTAssertGreaterThan(summary.value("scrollTravel"), 0, "\(scene) \(label): neither the sheet nor the page moved: \(summary.line)")
                // Only a page that stood scrolled takes a drag before the sheet: from its top, the
                // sheet moves. A drag that a starved Mac cut short can leave the page part way
                // (2026-12-10, the closed Duo: 103 to 42 pt, then the next drag took it to its top
                // and past, as UIKit's scroll view keeps a drag it began), so a second one may too.
                // Where the page stood as the drag began (the trace's last still frame before it).
                let began = summary.value("scrollFrom")
                XCTAssertGreaterThan(began, 0.5, "\(scene) \(label): the sheet stayed under a drag from the page's top: \(summary.line)")
                XCTAssertLessThan(scrolls, 2, "\(scene) \(label): the sheet stayed under a third drag: \(summary.line)")
                if began <= 0.5 || scrolls >= 2 { break }
                scrolls += 1
            }
            XCTAssertTrue(traced, "\(scene) \(name): the sheet's own drag was never traced")
        }
        XCTAssertTrue(field.exists, "\(scene): the sheet stayed")
    }

    private static let traceID = "plainSheetTrace"
    private static let stateID = "plainSheetTraceState"

    private func waitForIdle(_ state: XCUIElement) -> Bool {
        let idle = NSPredicate { object, _ in ((object as? XCUIElement)?.value as? String) == "idle" }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: idle, object: state)], timeout: 10) == .completed
    }

    private func check(_ summary: Summary, scene: String, label: String) {
        print("SHEETTRACE \(scene)-\(label) \(summary.line)")
        let attachment = XCTAttachment(string: summary.text)
        attachment.name = "sheet-trace-\(scene)-\(label).csv"
        attachment.lifetime = .keepAlways
        add(attachment)
        // The content's height is the sheet's own, not the room the keyboard leaves at each frame
        // of the drag. One change is allowed for the keyboard's own move.
        XCTAssertLessThanOrEqual(summary.value("heightChanges"), 1, "\(scene) \(label): the page relaid out while dragged: \(summary.line)")
        // A body or two may run as the finger lands or lifts; never one a frame.
        XCTAssertLessThanOrEqual(summary.value("bodies"), 4, "\(scene) \(label): the page's bodies ran while dragged: \(summary.line)")
    }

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
