import XCTest

/// The Keychain's guard on a real phone (docs/research/autofill.md, "Device checks"). The
/// simulator's Keychain skips access control, so this runs on hardware only: the app saves a test
/// card (4242…) in the real Keychain, shows that it is listed but cannot be read while nobody
/// answers the system's ask, and removes it. With no passcode on the phone it shows that a card
/// is refused. Nothing of the phone's settings or the owner's data is touched.
/// The ask itself needs a person: launch Plain Dev with `-PlainAutoFillKeychainProbe` and tap
/// "Fill test card" under the report; after Face ID, Touch ID or the passcode the button reads
/// "old card: read with ask ok, now in app" (docs/research/autofill.md, "Device checks").
@MainActor
final class AutoFillDeviceTests: XCTestCase {
    func testTheKeychainGuardsACardOnHardware() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("The simulator's Keychain skips access control; checked on the phone")
        #else
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainAutoFillKeychainProbe"]
        app.launch()
        let label = app.staticTexts["autoFill.probe"]
        XCTAssertTrue(label.waitFor(timeout: 30), "the probe did not answer")
        let report = label.label
        let attachment = XCTAttachment(string: report)
        attachment.name = "autofill-keychain-probe"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[plain-measure] autofill keychain probe: \(report.replacingOccurrences(of: "\n", with: "; "))")
        if report.contains("passcode: none") {
            XCTAssertTrue(report.contains("save card: refused, no passcode"), report)
        } else {
            XCTAssertTrue(report.contains("save card: ok"), report)
            XCTAssertTrue(report.contains("listed without ask: yes"), report)
            XCTAssertTrue(report.contains("read without ask: refused"), report)
            XCTAssertTrue(report.contains("raw read: refused"), report)
            // Only the app's own Keychain group, never the one the extensions share
            // (docs/decisions.md, "AutoFill: the app's own Keychain group").
            XCTAssertTrue(report.contains("card in: app, summary in: app"), report)
            // Reported, not judged: whether this phone lists guarded items by attributes with the
            // ask switched off. The fill never depends on it; the number sweep does.
            XCTAssertTrue(report.contains("guarded listing: "), report)
            // Replacing a card keeps one item there, with no ask.
            XCTAssertTrue(report.contains("card saved again: app, second gone"), report)
            XCTAssertTrue(report.contains("record after edit: live"), report)
            // An earlier build's card stays where it was (nothing moves at launch) and is listed;
            // saving it moves the card and its summary.
            XCTAssertTrue(report.contains("old card: shared, summary shared, listed yes"), report)
            XCTAssertTrue(report.contains("old card saved: app, summary app"), report)
        }
        XCTAssertTrue(report.contains("app group: set"), report)
        XCTAssertTrue(report.contains("card removed: yes"), report)
        XCTAssertTrue(report.contains("address in: app"), report)
        XCTAssertTrue(report.contains("address: saved, listed, removed"), report)
        // An earlier build's address: read where it is, listed once, moved by a save.
        XCTAssertTrue(report.contains("old address: shared, listed 1"), report)
        XCTAssertTrue(report.contains("old address saved: app, listed 1, edited"), report)
        XCTAssertTrue(report.contains("old address removed: yes"), report)
        #endif
    }
}
