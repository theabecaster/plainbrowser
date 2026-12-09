import XCTest

/// A group's photo in its Info (docs/decisions.md, "Messages: group photos"): the picture is the
/// control, a photo goes through the crop circle and lands, Remove Photo takes it away, and a
/// photo that can't be sent changes nothing and says so. On the fixtures
/// (`-PlainMessagesDesign standard`); `-PlainMessagesGroupPhoto crop` opens the crop circle on a
/// made-up photo, as the system's picker can't be driven.
@MainActor
final class GroupPhotoTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testChangeAndRemoveInInfo() throws {
        let app = launch("crop")
        openRunClubInfo(app)
        // The crop circle, then the photo lands: the control says Change Photo.
        let choose = app.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(choose.waitFor(timeout: 12), "the crop circle shows")
        // The cover is still coming up: a tap before it rests is lost.
        pause(1)
        choose.tap()
        let menu = app.buttons["chat.info.photoMenu"].firstMatch
        XCTAssertTrue(menu.waitFor(timeout: 8), "Info offers the photo")
        XCTAssertTrue(waitForLabel(menu, "Change Photo"), "the photo is set")
        // The name is edited in the same place.
        XCTAssertTrue(app.textFields["chat.info.name"].firstMatch.exists, "the name's field")
        // Remove Photo, from the same menu.
        menu.tap()
        let remove = app.buttons["chat.info.removePhoto"].firstMatch
        XCTAssertTrue(remove.waitFor(timeout: 5), "Remove Photo is offered once there is one")
        XCTAssertTrue(app.buttons["chat.info.choosePhoto"].firstMatch.exists, "Choose Photo")
        remove.tap()
        XCTAssertTrue(waitForLabel(menu, "Add Photo"), "the photo is removed")
        // With none, the menu offers no Remove Photo.
        menu.tap()
        XCTAssertTrue(app.buttons["chat.info.choosePhoto"].firstMatch.waitFor(timeout: 5))
        XCTAssertFalse(app.buttons["chat.info.removePhoto"].firstMatch.exists, "nothing to remove")
        app.terminate()
    }

    func testAPhotoThatCantBeSentChangesNothing() throws {
        let app = launch("crop-fails")
        openRunClubInfo(app)
        let choose = app.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(choose.waitFor(timeout: 12), "the crop circle shows")
        // The cover is still coming up: a tap before it rests is lost.
        pause(1)
        choose.tap()
        XCTAssertTrue(app.staticTexts["chat.info.photoFailed"].firstMatch.waitFor(timeout: 8), "one line says it didn't change")
        XCTAssertEqual(app.buttons["chat.info.photoMenu"].firstMatch.label, "Add Photo", "nothing changed")
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ mode: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainMessagesGroupPhoto", mode]
        app.launch()
        return app
    }

    private func openRunClubInfo(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        let groups = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Run club'"))
        XCTAssertTrue(groups.firstMatch.waitFor(timeout: 10), "Run club is in the list")
        onScreen(groups).tap()
        onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
    }

    private func onScreen(_ query: XCUIElementQuery, timeout: TimeInterval = 10) -> XCUIElement {
        _ = query.firstMatch.waitFor(timeout: timeout)
        for _ in 0..<10 {
            if let element = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return element }
            pause(0.5)
        }
        return query.firstMatch
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 8) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
