import PerfSignposts
import XCTest

/// The first viewer open by a tap on a photo in a large gallery (Trail Crew, `-PlainMessagesDesign
/// gallery`: 3,000 items), after a fresh launch each time: hitches over the open, the app's CPU
/// work, and the viewer's zoom (`messages.viewer.open`). Run on the phone in Release
/// (gallery-hold-cost, 2026-12-16): does the first open drop a frame a person sees?
@MainActor
final class GalleryViewerOpenPerfTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testFirstViewerOpenFromALargeGallery() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_GALLERY_PERF"] == "1", "measured on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "gallery", "-PlainMessagesOpen", "conversation:0"]
        let options = XCTMeasureOptions()
        options.iterationCount = 10
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        let zoom = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesViewerOpen)
        )
        let metrics: [any XCTMetric] = [XCTHitchMetric(application: app), XCTCPUMetric(application: app), zoom]
        measure(metrics: metrics, options: options) {
            app.launch()
            let cancel = app.buttons["search.cancel"].firstMatch
            if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
            XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
            let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
            XCTAssertTrue(title.waitFor(timeout: 10))
            // The title's leading edge (the group's picture): the test phone keeps a floating
            // AssistiveTouch button over the title's middle (its settings are not ours to change).
            title.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
            XCTAssertTrue(app.descendants(matching: .any)["chat.gallery.tabs"].firstMatch.waitFor(timeout: 10), "Info shows the gallery")
            let tile = app.descendants(matching: .any).matching(identifier: "chat.gallery.tile").firstMatch
            XCTAssertTrue(tile.waitFor(timeout: 10), "a tile shows")
            // The gallery settles (its first pages, the viewer's warm-up in idle turns), as a person
            // looks before tapping.
            pause(2)
            startMeasuring()
            tile.tap()
            XCTAssertTrue(app.descendants(matching: .any)["viewer"].firstMatch.waitFor(timeout: 5), "the viewer opens")
            pause(1)
            stopMeasuring()
            app.terminate()
        }
    }
}
