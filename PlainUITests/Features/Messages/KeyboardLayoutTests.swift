#if DEBUG
import XCTest

/// The sign-in with the keyboard up (docs/ui-reference.md, "Forms with the keyboard up"): the
/// open field stays above the keys, the Passport sheet's top stays under its header, and the
/// intro's Not Now is whole or wholly under the keys, never cut by their edge. Debug builds (the
/// scripted Passport scenes).
@MainActor
final class KeyboardLayoutTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = true
    }

    /// The sheet counted the keyboard twice and scrolled Continue with Apple half under its header
    /// (final batch, 2026-12-06, the iPhone 17).
    func testSignInSheetKeepsItsTopAndTheFieldInView() throws {
        for scene in ["email", "email-typo", "email-code", "email-wrong"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            let field = app.textFields[scene == "email" || scene == "email-typo" ? "passportEmailField" : "passportCodeField"].firstMatch
            XCTAssertTrue(field.waitFor(timeout: 15), scene)
            pause(4)
            let keyboard = app.keyboards.firstMatch
            let apple = app.descendants(matching: .any)["passportContinueWithApple"].firstMatch
            let done = app.buttons["Done"].firstMatch
            XCTAssertTrue(keyboard.exists, "\(scene): the keyboard is up")
            // Whole under the header, or (where the form scrolls the open field to the top) wholly
            // behind it: never cut by its edge, once the form has settled. Apple's button is a
            // UIKit view whose reported frame lags the scroll, so its place is read from the
            // address under it (16 pt under the button). The header's paper ends about 6 pt
            // under Done's frame.
            let address = app.descendants(matching: .any)["passportSentTo"].firstMatch
            let below = { address.exists ? address.frame.minY : app.textFields["passportEmailField"].firstMatch.frame.minY }
            let header = { done.frame.maxY + 6 }
            // On a tall phone the whole form fits over the keyboard: the button stays in view (it
            // went under the header on the iPhone 17, final batch 2026-12-06). On a short one the
            // open field may go to the top, the button wholly behind the header.
            // (At an accessibility text size the form may not fit; Done is wider there.)
            // An iPad on its side is as high as a tall phone, and its keys take half of that.
            let tall = app.windows.firstMatch.frame.height >= 800 && keyboard.frame.minY >= 460 && done.frame.width < 60
            // Where the form can't all be in view the button steps out of sight (out of the
            // accessibility tree) while the field is open; else whole, or wholly behind the header.
            let appleClear = {
                guard apple.exists else { return !tall }
                let bottom = below() - Spacing.apple
                // The address's frame is its tap area, a few points inside its card: 8 pt of slack.
                return bottom - 52 >= header() - 8 || (!tall && bottom <= header() + 8)
            }
            XCTAssertTrue(settle(appleClear), "\(scene): Continue with Apple cut by the header: field at \(below()), Done \(done.frame), button \(apple.frame)")
            XCTAssertLessThanOrEqual(field.frame.maxY, keyboard.frame.minY + 1, "\(scene): the field over the keys: \(field.frame), keys \(keyboard.frame)")
            if field.identifier == "passportCodeField" {
                // While the code is typed: the same, digit by digit.
                field.typeText("12")
                XCTAssertTrue(settle(appleClear), "\(scene), typing: Continue with Apple cut by the header: field at \(below()), button \(apple.frame)")
                field.typeText("3")
                XCTAssertTrue(settle(appleClear), "\(scene), typing: Continue with Apple cut by the header: field at \(below()), button \(apple.frame)")
            }
            app.terminate()
        }
    }

    /// Not Now peeked half over the number pad on the iPhone SE and the Duo's outer screen (final
    /// batch, 2026-12-06).
    func testIntroNotNowIsWholeOrUnderTheKeys() throws {
        for scene in ["email-code", "email-wrong", "email-late"] {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", scene]
            app.launch()
            let notNow = app.buttons["introNotNow"].firstMatch
            let field = app.textFields["passportCodeField"].firstMatch
            // The code, not Not Now: at the accessibility sizes Not Now is out of sight (and out of
            // the accessibility tree) while the keyboard is up.
            XCTAssertTrue(field.waitFor(timeout: 20), scene)
            pause(4)
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.exists, "\(scene): the keyboard is up")
            let keys = keyboard.frame
            XCTAssertLessThanOrEqual(field.frame.maxY, keys.minY + 1, "\(scene): the code over the keys: \(field.frame), keys \(keys)")
            // The button's frame may meet the keys' rounded top by a few points; its label can't.
            // At the accessibility sizes it steps out of sight while it can't be whole.
            let settled = settle {
                !notNow.exists || !notNow.isHittable || notNow.frame.maxY <= keys.minY + 4 || notNow.frame.minY >= keys.minY - 4
            }
            XCTAssertTrue(settled, "\(scene): Not Now cut by the keys: \(notNow.exists ? notNow.frame : .zero), keys \(keys)")
            app.terminate()
        }
    }

    /// True once `condition` holds, within a few seconds: the form scrolls after the keyboard
    /// settles, and a frame read mid-scroll is not the layout.
    private func settle(_ condition: @escaping () -> Bool) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return fastWait(for: [expectation], timeout: 6) == .completed
    }

    private enum Spacing {
        /// The form's spacing between Apple's button and the email under it.
        static let apple: CGFloat = 16
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
