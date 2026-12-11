import XCTest

/// Every Passport confirmation comes from the control that asked (owner, 2026-12-09, on the Duo:
/// "the dialogs for Sign Out and Delete Account show way off, like in the top of the screen;
/// they should come from the button it came from"). iOS 27 draws a confirmation dialog as a
/// popover pointing at the view it hangs on, on the phones too: these check, from the system's
/// own popover, that its arrow's tip is at its control and that it stays off it, on the screen.
/// A wide screen must show the popover; a phone may show the bottom sheet instead (the system's
/// choice), which is checked at the bottom. At the largest text sizes, where a question is taller
/// than the room beside its control, it must be a centered alert instead (`alertFrom`). Every point and drag is in the window's space
/// (`XCUIApplication.coordinate(atWindowPoint:)`), so the Duo's inner screen runs them too.
/// Each dialog still answers: a tap outside (or Cancel) closes it and the control works again.
/// Scenes: `-PlainPassport home|setup-missing|banned` (`PassportHost.startDebug`).
@MainActor
final class PassportDialogAnchorTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scene: String, ready: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene] + extra
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)[ready].firstMatch.waitFor(timeout: 15), "no \(ready) in the \(scene) scene")
        // Read once, while the list's first rows (the card) are made: the sheet holds still
        // after, and a lazy list may drop the card's row once scrolled.
        XCTAssertNotNil(app.descendants(matching: .any)[ready].firstMatch.settledFrame(), "\(ready) did not settle in the \(scene) scene")
        listRegion = passportVisibleRegion(app)
        return app
    }

    /// The Passport list's part on the screen, from the launch.
    private var listRegion = CGRect.null

    /// Brings `element` wholly into the Passport list's part on the screen (window space, so the
    /// Duo's inner screen too) and fails plainly when it can't.
    private func reach(_ element: XCUIElement, in app: XCUIApplication, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let region = listRegion.isNull ? passportVisibleRegion(app) : listRegion
        XCTAssertTrue(scroll(app, until: element, isWhollyVisibleIn: region), "\(what) can't be brought on the screen: \(element.exists ? "\(element.frame)" : "not made") in \(region)",
                      file: file, line: line)
    }

    private static let signOutTitle = "Messages on this"
    private static let deleteTitle = "Your Passport, username and messages are deleted."
    /// Sign Out's and Delete Account's questions are alerts from AX4
    /// (`FixedChoices.passportLeaveAlertFromAccessibilitySize`); Start Fresh's from AX1.
    static let leaveAlertFrom = UIContentSizeCategory.accessibilityExtraExtraLarge
    static let startFreshAlertFrom = UIContentSizeCategory.accessibilityMedium

    /// Asked, cancelled, asked again (nothing left stuck), then answered: the account signs out.
    func testSignOutAsksFromItsRow() {
        let app = launch("home", ready: "passportCard")
        let signOut = app.buttons["passportSignOut"]
        reach(signOut, in: app, "Sign Out")
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, asked: ask(signOut), shot: "passport-signout-confirm", alertFrom: Self.leaveAlertFrom)
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, asked: ask(signOut), answer: true, alertFrom: Self.leaveAlertFrom)
        XCTAssertTrue(app.descendants(matching: .any)["passportContinueWithApple"].firstMatch.waitFor(timeout: 10), "the answer did not sign out")
    }

    /// Asked and cancelled, then the other question (one question's state never blocks the
    /// other), then answered: an Apple account is deleted.
    func testDeleteAccountAsksFromItsWords() {
        let app = launch("delete-apple", ready: "passportCard")
        let delete = app.buttons["passportDelete"]
        let signOut = app.buttons["passportSignOut"]
        reach(delete, in: app, "Delete Account")
        assertDialog(in: app, title: Self.deleteTitle, confirm: "Delete Account", comesFrom: delete, asked: ask(delete), shot: "passport-delete-confirm", alertFrom: Self.leaveAlertFrom)
        reach(signOut, in: app, "Sign Out")
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, asked: ask(signOut), alertFrom: Self.leaveAlertFrom)
        reach(delete, in: app, "Delete Account")
        assertDialog(in: app, title: Self.deleteTitle, confirm: "Delete Account", comesFrom: delete, asked: ask(delete), answer: true, alertFrom: Self.leaveAlertFrom)
        XCTAssertTrue(app.descendants(matching: .any)["passportContinueWithApple"].firstMatch.waitFor(timeout: 10), "the answer did not delete")
    }

    /// Asked twice, cancelled twice: the choice stays where it was.
    func testStartFreshAsksFromItsButton() {
        // The setup's words first: at the largest text sizes they fill an iPhone SE, and the
        // lazy list makes the button only once scrolled to.
        let app = launch("setup-missing", ready: "passportSetupMissing")
        let button = app.buttons["passportStartFresh"]
        reach(button, in: app, "Start Fresh")
        for round in 0..<2 {
            assertDialog(in: app, title: "Start fresh on this", confirm: "Start Fresh", comesFrom: button, asked: ask(button),
                         shot: round == 0 ? "passport-startfresh-confirm" : nil, alertFrom: Self.startFreshAlertFrom,
                         warning: "won't get your earlier messages")
        }
        XCTAssertTrue(button.isWhollyVisible(in: app.frameWindow.frame), "Start Fresh went away after Cancel")
    }

    /// The banned Passport's two buttons, each with its own question; Sign Out's answer works.
    func testBannedSignOutAndDeleteAskFromTheirButtons() {
        let app = launch("banned", ready: "banned.signOut")
        let signOut = app.buttons["banned.signOut"]
        let delete = app.buttons["banned.deleteAccount"]
        // The notice's words grow with the text size and its buttons scroll below them (SE at AX5).
        reach(signOut, in: app, "the banned Sign Out")
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, asked: ask(signOut), shot: "passport-banned-signout-confirm", alertFrom: Self.leaveAlertFrom)
        reach(delete, in: app, "the banned Delete Account")
        assertDialog(in: app, title: Self.deleteTitle, confirm: "Delete Account", comesFrom: delete, asked: ask(delete), shot: "passport-banned-delete-confirm", alertFrom: Self.leaveAlertFrom)
        reach(signOut, in: app, "the banned Sign Out")
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, asked: ask(signOut), answer: true, alertFrom: Self.leaveAlertFrom)
        XCTAssertTrue(app.descendants(matching: .any)["bannedNotice"].firstMatch.waitForNonExistence(timeout: 10),
                      "the banned Passport's Sign Out did not sign out")
    }

    /// A frame strip of Delete Account's question arriving from its words, at a tenth of the
    /// speed (`-PlainAnimationSpeed`), for reading the motion. Runs on request (`PLAIN_CAPTURE=1`).
    func testCaptureDeleteAccountArrivalStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch("home", ready: "passportCard", extra: ["-PlainAnimationSpeed", "0.1"])
        pause(6)
        let delete = app.buttons["passportDelete"]
        reach(delete, in: app, "Delete Account")
        pause(8)
        delete.tap()
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 6 {
            index += 1
            attachScreens("passport-delete-strip-\(String(format: "%02d", index))")
        }
    }
}

extension XCTestCase {
    /// The confirmation titled `title` (its start) is up with `confirm`, and comes from `source`.
    /// Read from the system's own container, never from the text inside it: a `Popover` (iOS 27
    /// draws a confirmation dialog as one from the view it hangs on, on phones too) whose frame
    /// takes in its edge and arrow, or a `Sheet` at the bottom (a phone may still show the action
    /// sheet; never a screen 600 pt or wider, where the owner's bug was), or, from the text size
    /// `alertFrom` up and only there, a centered `Alert`.
    /// A popover must be on the screen, its arrow on the side facing the control, the arrow's tip
    /// at the control's near edge (not at a neighbour's), and nothing of it past the control's
    /// middle line: the control stays in sight. Its answer is enabled. Then `answer` taps it, or a
    /// dismissal (Cancel, or a tap outside the popover) closes it and leaves `source` usable.
    /// A control the popover hides from accessibility (a popover is modal: on an iPad the question
    /// asked from the Messages list is up before the Passport's button is read) is measured right
    /// after the dismissal, where the sheet has not moved.
    /// `warning` is words of the question's own message where it has one apart from its title
    /// (Start Fresh's): an alert must hold it, readable whole.
    @MainActor
    func assertDialog(in app: XCUIApplication, title: String, confirm: String, comesFrom source: XCUIElement, asked before: CGRect? = nil, shot name: String? = nil,
                      answer: Bool = false, alertFrom: UIContentSizeCategory? = nil, warning: String? = nil,
                      file: StaticString = #filePath, line: UInt = #line) {
        let titled = NSPredicate(format: "label BEGINSWITH %@", title)
        let titleText = app.staticTexts.matching(titled).firstMatch
        XCTAssertTrue(titleText.waitFor(timeout: 5), "no confirmation \"\(title)…\"", file: file, line: line)
        let window = app.frameWindow.frame

        // The alert: from the caller's text size up, and only there.
        let wantsAlert = alertFrom.map { deviceTextSize >= $0 } ?? false
        let anyAlert = app.alerts.firstMatch
        if wantsAlert {
            XCTAssertTrue(anyAlert.waitFor(timeout: 3), "no alert at the text size \(deviceTextSize.rawValue)", file: file, line: line)
        }
        if anyAlert.exists, anyAlert.staticTexts.matching(titled).firstMatch.exists || anyAlert.label.hasPrefix(title) {
            XCTAssertTrue(wantsAlert, "an alert, not a question from its control, at the text size \(deviceTextSize.rawValue)", file: file, line: line)
            // On the screen, its title and its warning each readable whole (the alert scrolls
            // where the words are taller than it) and its answer reachable inside it.
            let alertFrame = anyAlert.settledFrame() ?? anyAlert.frame
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(alertFrame), "the alert is off the screen: \(alertFrame) in \(window)", file: file, line: line)
            let inAlert = alertFrame.intersection(window)
            var texts = [("title", anyAlert.staticTexts.matching(titled).firstMatch)]
            if let warning {
                let message = anyAlert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch
                XCTAssertTrue(message.exists, "the alert has no warning \"…\(warning)…\"", file: file, line: line)
                texts.append(("warning", message))
            }
            for (what, text) in texts where text.exists {
                XCTAssertTrue(scroll(app, until: text, isWhollyVisibleIn: inAlert), "the alert's \(what) can't be read whole: \(text.frame) in \(inAlert)", file: file, line: line)
            }
            if let name { attachScreens(name) }
            let answerButton = anyAlert.buttons[confirm].firstMatch
            XCTAssertTrue(answerButton.exists && answerButton.isEnabled, "the alert's \(confirm) is dead", file: file, line: line)
            XCTAssertTrue(scroll(app, until: answerButton, isWhollyVisibleIn: inAlert), "the alert's \(confirm) is off the alert: \(answerButton.frame) in \(inAlert)", file: file, line: line)
            anyAlert.buttons[answer ? confirm : "Cancel"].firstMatch.tap()
            XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the alert stayed after its answer", file: file, line: line)
            if !answer { XCTAssertTrue(source.waitFor(timeout: 3) && source.isEnabled, "the control did not come back usable", file: file, line: line) }
            return
        }

        // The container: the popover holding the title, else the sheet holding it.
        let popover = app.popovers.containing(titled).firstMatch
        let sheet = app.sheets.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        let sheetWithTitle = app.sheets.containing(titled).firstMatch
        var container: XCUIElement?
        var isPopover = false
        _ = waitUntil(timeout: 3) {
            if popover.exists {
                container = popover
                isPopover = true
                return true
            }
            if sheet.exists || sheetWithTitle.exists {
                container = sheet.exists ? sheet : sheetWithTitle
                return true
            }
            return false
        }
        guard let box = container else {
            XCTFail("the confirmation is in no popover, sheet or alert", file: file, line: line)
            return
        }
        guard let frame = box.settledFrame() else {
            XCTFail("the confirmation's \(isPopover ? "popover" : "sheet") did not settle", file: file, line: line)
            return
        }
        // Its own answer: the button with those words inside it.
        let answerButton = box.buttons.matching(NSPredicate(format: "label == %@", confirm)).firstMatch
        XCTAssertTrue(answerButton.waitFor(timeout: 3) && answerButton.isEnabled, "the confirmation's \(confirm) is dead", file: file, line: line)
        XCTAssertTrue(answerButton.isWhollyVisible(in: frame.insetBy(dx: -1, dy: -1)) && answerButton.isWhollyVisible(in: window), "the confirmation's \(confirm) is off its dialog or the screen", file: file, line: line)
        if let name { attachScreens(name) }
        XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(frame), "the dialog is off the screen: dialog \(frame), window \(window)", file: file, line: line)
        if !isPopover {
            XCTAssertLessThan(window.width, 600, "a sheet, not a popover from its control, on a screen 600 pt or wider: \(frame) in \(window)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(frame.maxY, window.maxY - 60, "the compact dialog is not at the bottom: \(frame) in \(window)", file: file, line: line)
        }
        // The popover's arrow: the side where the popover's frame passes its content's.
        var arrow: (edge: CGRectEdge, tip: CGFloat)?
        if isPopover {
            // The dialog inside it (a `Sheet` on iOS 27), else the first smaller frame inside.
            let inner = box.sheets.firstMatch
            let content = inner.exists ? inner.frame : box.descendants(matching: .other).allElementsBoundByIndex.prefix(12)
                .map(\.frame).first { $0 != frame && !$0.isEmpty && frame.contains($0) } ?? frame
            let sides: [(CGRectEdge, CGFloat, CGFloat)] = [
                (.minYEdge, content.minY - frame.minY, frame.minY), (.maxYEdge, frame.maxY - content.maxY, frame.maxY),
                (.minXEdge, content.minX - frame.minX, frame.minX), (.maxXEdge, frame.maxX - content.maxX, frame.maxX),
            ]
            if let side = sides.max(by: { $0.1 < $1.1 }), side.1 >= 4 { arrow = (side.0, side.2) }
            XCTAssertNotNil(arrow, "the popover has no arrow: popover \(frame), content \(content)", file: file, line: line)
        }

        // Answered, or dismissed: Cancel inside it, else a tap outside the popover (its dismiss
        // region takes a tap anywhere else).
        // Measured before the tap (`ask`): the popover is modal, and the control under it can
        // leave the accessibility tree while it is up.
        let anchorNow: CGRect? = before ?? (source.exists && !source.frame.isEmpty ? source.frame : nil)
        if answer {
            guard let anchor = anchorNow else {
                XCTFail("the control that asked is not on the screen to answer from", file: file, line: line)
                return
            }
            if let arrow { assertArrow(arrow, of: frame, pointsAt: anchor, in: window, file: file, line: line) }
            answerButton.tap()
            XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the confirmation stayed after its answer", file: file, line: line)
            return
        }
        let cancel = box.buttons.matching(NSPredicate(format: "label == %@", "Cancel")).firstMatch
        if cancel.exists, cancel.isWhollyVisible(in: window) {
            cancel.tap()
        } else {
            let keepOff = [frame.insetBy(dx: -12, dy: -12)] + (anchorNow.map { [$0.insetBy(dx: -12, dy: -12)] } ?? [])
            // The free point nearest the window's middle, never within 4% of its sides or 8% of
            // its top and bottom (the status bar, the home indicator, the Duo's inner system bar
            // along one side). At the accessibility text sizes a popover can cover the whole
            // middle of an iPhone SE (round of 2026-12-10), so the search runs to those margins.
            var points: [CGPoint] = []
            for y in stride(from: CGFloat(0.08), through: 0.92, by: 0.02) {
                for x in stride(from: CGFloat(0.04), through: 0.96, by: 0.04) {
                    points.append(CGPoint(x: window.minX + window.width * x, y: window.minY + window.height * y))
                }
            }
            let centre = CGPoint(x: window.midX, y: window.midY)
            func distance(_ p: CGPoint) -> CGFloat { hypot(p.x - centre.x, p.y - centre.y) }
            points.sort { distance($0) < distance($1) }
            guard let away = points.first(where: { p in !keepOff.contains { $0.contains(p) } }) else {
                XCTFail("no point to tap away from the popover: popover \(frame), window \(window)", file: file, line: line)
                return
            }
            app.tap(atWindowPoint: away)
        }
        XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the confirmation stayed after its dismissal", file: file, line: line)
        XCTAssertTrue(source.waitFor(timeout: 3) && source.isEnabled, "the control did not come back usable", file: file, line: line)
        let anchor = anchorNow ?? source.frame
        if let arrow { assertArrow(arrow, of: frame, pointsAt: anchor, in: window, file: file, line: line) }
    }

    /// The popover `frame` points at `anchor` (`PopoverAim.fault`), or the test fails saying why.
    @MainActor
    private func assertArrow(_ arrow: (edge: CGRectEdge, tip: CGFloat), of frame: CGRect, pointsAt anchor: CGRect, in window: CGRect,
                             file: StaticString, line: UInt) {
        if let fault = PopoverAim.fault(edge: arrow.edge, tip: arrow.tip, popover: frame, control: anchor, window: window) {
            XCTFail(fault, file: file, line: line)
        }
    }

    /// Taps `source` to ask its question, and gives its frame from just before, once still: the
    /// popover that comes is modal, and what it points at can leave the accessibility tree.
    @MainActor
    func ask(_ source: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> CGRect? {
        let frame = source.settledFrame()
        XCTAssertNotNil(frame, "the control that asks did not settle before its tap", file: file, line: line)
        source.tap()
        return frame
    }

    /// The Passport list's part on the screen: the list's frame in the window, below the sheet's
    /// own top bar (its Done), where a row under the bar is not in sight.
    @MainActor
    func passportVisibleRegion(_ app: XCUIApplication) -> CGRect {
        let window = app.frameWindow.frame
        let list = app.collectionViews.containing(.any, identifier: "passportCard").firstMatch
        var region = window
        if list.exists {
            region = list.frame.intersection(window)
        } else {
            // The banned notice has no card: its own scroll view, inside its sheet as shown (an
            // iPad's form sheet is smaller than the window).
            let notice = app.descendants(matching: .any)["bannedNotice"].firstMatch
            let scroll = app.scrollViews.containing(.any, identifier: "banned.signOut").firstMatch
            if scroll.exists { region = scroll.frame.intersection(window) }
            if notice.exists { region = region.intersection(notice.frame) }
        }
        let done = app.buttons["Done"].firstMatch
        if done.exists, region.contains(CGPoint(x: done.frame.midX, y: done.frame.midY)) {
            region = CGRect(x: region.minX, y: done.frame.maxY, width: region.width, height: region.maxY - done.frame.maxY)
        }
        return region
    }

    /// Every screen's shot, kept (the Duo has two).
    @MainActor
    func attachScreens(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

/// Whether a popover points at a control, from frames alone. Accessibility gives the popover's
/// frame (arrow included) and its content's, so the arrow's side and the tip's distance along
/// that axis, but not where along the edge the tip is. The other axis comes from how the system
/// places a popover: centred on the view it hangs on, and moved off that centre only when the
/// window's edge pushes it. So a popover that is not pushed and is centred on the control hangs
/// on the control; one pushed against an edge (lopsided, close to one edge) cannot be told from
/// one hung on a neighbour, and fails. The Passport's controls are centred in their list, so
/// their popovers never touch an edge; a control at a window edge would need its own rule.
enum PopoverAim {
    /// Why the popover does not point at the control, or nil when it does. The tip is from 12 pt
    /// before the control's near edge to its middle line (a footer button's frame is its
    /// footer's, its words below that edge; a neighbour's edge is a row away).
    static func fault(edge: CGRectEdge, tip: CGFloat, popover frame: CGRect, control anchor: CGRect, window: CGRect) -> String? {
        let side = edge == .minYEdge ? "top" : edge == .maxYEdge ? "bottom" : edge == .minXEdge ? "left" : "right"
        let report = "popover \(frame), arrow at its \(side) tip \(tip), control \(anchor), window \(window)"
        let tipOK: Bool
        let vertical = edge == .maxYEdge || edge == .minYEdge
        switch edge {
        case .maxYEdge:  // Above the control, pointing down.
            tipOK = tip >= anchor.minY - 12 && tip <= anchor.midY
        case .minYEdge:  // Below it, pointing up.
            tipOK = tip <= anchor.maxY + 12 && tip >= anchor.midY
        case .maxXEdge:  // Before it, pointing toward its leading edge.
            tipOK = tip >= anchor.minX - 12 && tip <= anchor.midX
        default:  // .minXEdge: after it.
            tipOK = tip <= anchor.maxX + 12 && tip >= anchor.midX
        }
        guard tipOK else { return "the popover's arrow is not at its control's edge (another control's, or over it): \(report)" }
        let (popMin, popMax, popMid, controlMid, winMin, winMax) = vertical
            ? (frame.minX, frame.maxX, frame.midX, anchor.midX, window.minX, window.maxX)
            : (frame.minY, frame.maxY, frame.midY, anchor.midY, window.minY, window.maxY)
        let before = popMin - winMin, after = winMax - popMax
        if min(before, after) <= 24, abs(before - after) > 8 {
            return "the popover is pushed against the window's edge, so it can't be told from one hung on a neighbour: \(report)"
        }
        guard abs(popMid - controlMid) <= 4 else { return "the popover is not centred on its control (it hangs on something beside it): \(report)" }
        return nil
    }
}

/// The rule's own checks, with no app: the cases it must reject and the screens it must pass.
final class PopoverAimTests: XCTestCase {
    func testAPopoverFromItsControlPasses() {
        // iPhone 17: Delete Account's footer cell, the popover above its words.
        XCTAssertNil(PopoverAim.fault(edge: .maxYEdge, tip: 774, popover: CGRect(x: 81, y: 549, width: 240, height: 225),
                                      control: CGRect(x: 16, y: 718, width: 370, height: 122), window: CGRect(x: 0, y: 0, width: 402, height: 874)))
        // iPhone SE at AX5: a popover nearly as wide as the screen, centred.
        XCTAssertNil(PopoverAim.fault(edge: .maxYEdge, tip: 400, popover: CGRect(x: 10, y: 100, width: 355, height: 300),
                                      control: CGRect(x: 16, y: 400, width: 343, height: 60), window: CGRect(x: 0, y: 0, width: 375, height: 667)))
    }

    func testAPopoverFromANeighbourFails() {
        // Pushed against the left edge while its arrow points at x 90 (review round 3).
        XCTAssertNotNil(PopoverAim.fault(edge: .maxYEdge, tip: 500, popover: CGRect(x: 20, y: 200, width: 300, height: 300),
                                         control: CGRect(x: 240, y: 500, width: 40, height: 44), window: CGRect(x: 0, y: 0, width: 800, height: 900)))
        // The same, with the control under the pushed popover's middle.
        XCTAssertNotNil(PopoverAim.fault(edge: .maxYEdge, tip: 500, popover: CGRect(x: 20, y: 200, width: 300, height: 300),
                                         control: CGRect(x: 150, y: 500, width: 40, height: 44), window: CGRect(x: 0, y: 0, width: 800, height: 900)))
        // Centred on the neighbour beside the control, at the same height.
        XCTAssertNotNil(PopoverAim.fault(edge: .maxYEdge, tip: 500, popover: CGRect(x: 300, y: 200, width: 200, height: 300),
                                         control: CGRect(x: 100, y: 500, width: 100, height: 44), window: CGRect(x: 0, y: 0, width: 800, height: 900)))
        // Beside its control and centred on it, but close to the window's lower edge and
        // lopsided (review round 4): a popover pushed there from a neighbour looks the same in
        // frames, so the rule says it can't tell rather than pass. None of the screens these
        // tests run on place a Passport question so (every one points up or down, clear of the
        // edges); a control that does needs the arrow measured from pixels.
        XCTAssertEqual(PopoverAim.fault(edge: .minXEdge, tip: 551, popover: CGRect(x: 551, y: 379, width: 240, height: 266),
                                        control: CGRect(x: 400, y: 490, width: 151, height: 44), window: CGRect(x: 0, y: 0, width: 951, height: 669))?
                           .hasPrefix("the popover is pushed against the window's edge"), true)
        // The arrow at the row above.
        XCTAssertNotNil(PopoverAim.fault(edge: .maxYEdge, tip: 440, popover: CGRect(x: 300, y: 140, width: 200, height: 300),
                                         control: CGRect(x: 300, y: 500, width: 200, height: 44), window: CGRect(x: 0, y: 0, width: 800, height: 900)))
    }
}
