import XCTest

@MainActor
extension XCUIApplication {
    /// Drags the system's resize grabber, at an iPad window's bottom trailing corner, by `inset`
    /// from that corner. From the window's own frame, not the screen's corner: the system centers a
    /// window it takes out of full screen.
    func dragWindowGrabber(to size: CGSize, inset: CGFloat) {
        let origin = coordinate(withNormalizedOffset: .zero), appOrigin = frame.origin, window = windowFrame
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: x - appOrigin.x, dy: y - appOrigin.y))
        }
        let start = point(window.maxX - inset, window.maxY - inset)
        let end = point(window.minX + size.width - inset, window.minY + size.height - inset)
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        Thread.sleep(forTimeInterval: 2)
    }

    /// The app as a returning user launches it: the first-run intro already seen. The argument
    /// sets the same user default the intro writes (argument domain), in Release builds too.
    static func introSeen() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainIntroSeen", "YES"]
        return app
    }

    /// Plain with a throwaway database, tab state, defaults, website data, downloads and icon, so
    /// a UI test never touches the device owner's real data (TestIsolation in the app, any build).
    /// `-PlainTestStore` (a temporary on-disk store) takes precedence where a test needs relaunch
    /// persistence. The only way UI tests make Plain: scripts/lib/check-isolation.zsh fails on any
    /// other `XCUIApplication(` or on a `launchArguments =` that could drop the isolation argument.
    static func isolated() -> IsolatedApplication {
        // The test target's app, whatever bundle id it was built with (".dev" on the owner's device).
        let app = IsolatedApplication()
        app.launchArguments = [IsolatedApplication.inMemoryArgument]
        return app
    }

    /// Closes a menu, sheet or popover with a tap outside it. With the address bar at the top (the
    /// Duo's inner screen) a tap near the top would edit the address, and menus there hang from the
    /// bar on the right: the tap goes on the page's leading edge, halfway down (not lower: the
    /// keyboard's window can hold the bottom third even with no keyboard showing, and swallowed a
    /// tap there). With the bar at the bottom (a phone) sheets rise from the bottom: the tap goes
    /// near the top.
    ///
    /// The point is taken in the window, not the app: on the Duo's inner screen XCUITest reports
    /// the app's frame in the screen's portrait axes (669 × 951) while the window and every
    /// element are in the interface's landscape ones (951 × 669), so a point from the app's frame
    /// landed off the screen and the tap closed nothing.
    ///
    /// Where the bar is comes from the app's rule (`DuoLayout.chromeOnTop`), not from where the
    /// pill is: the start screen shows its search button mid-screen and the first-run field rests
    /// up by the keyboard, so a pill above the window's middle sent the tap to the bottom-left
    /// corner on an iPhone, onto the sheet or a key, and nothing closed.
    func tapOutsideOverlay() {
        let offset = chromeOnTop ? CGVector(dx: 0.05, dy: 0.5) : CGVector(dx: 0.5, dy: 0.1)
        tapInWindow(offset)
    }

    /// The bar is at the top: the app shows its top band (`topBand`, hidden without a top bar), or,
    /// while the band is faded out (find, the switcher), the app's rule
    /// (`DuoLayout.tabLayoutAvailable`): a window regular in both size classes and at least
    /// `FixedChoices.sideTabsMinimumPageWidth` (640 pt) wide: the Duo's inner screen, an iPad.
    /// Phones, the Duo's outer screen and narrow iPad windows keep it at the bottom.
    var chromeOnTop: Bool {
        if buttons["topBand"].exists { return true }
        let window = windows.firstMatch
        guard window.exists, window.frame.width >= 640, window.verticalSizeClass != .compact else { return false }
        // A window that reports no width class is judged by its width.
        return window.horizontalSizeClass == .regular || window.horizontalSizeClass == .unspecified
    }

    /// Closes the focused address field's sheet (the start screen's, or the search sheet over a
    /// page), keyboard up: its handle (the sheet rises from the bottom) or Cancel (the bar is at
    /// the top, the Duo's inner screen), else Command-period while the field has focus (its own
    /// Escape; elsewhere the key is Stop), else a tap
    /// outside. A blind tap would land on the address bar at the top, on a key at the bottom, or
    /// in the search card: beside a side pane XCTest reports Cancel as not hittable, and the tap
    /// outside landed in the card and left the field open (three tests on dev, 2026-12-10).
    func closeSearchSheet() {
        let close = buttons["search.close"]
        let cancel = buttons["search.cancel"]
        let field = textFields["searchField"].firstMatch
        if close.exists, close.isHittable {
            close.tap()
        } else if cancel.exists, cancel.isHittable {
            cancel.tap()
        } else if field.exists, field.hasKeyboardFocus {
            // Only with the field focused: elsewhere Command-period is Stop, and would stop a
            // page still loading (codex review, 2026-12-10).
            typeKey(".", modifierFlags: .command)
            if keyboards.firstMatch.waitForNonExistence(timeout: 3) { return }
            // Beside a side pane (the Duo's inner screen) XCTest finds no hit point for Cancel,
            // and the key and the tap outside left the field open (the row swipe's failure,
            // 2026-12-11): Cancel's middle, through the window.
            if cancel.exists, showsInWindow(cancel) { return tapMiddle(of: cancel) }
            tapOutsideOverlay()
        } else {
            tapOutsideOverlay()
        }
    }

    /// The app's window: where every element is, and the frame taps and drags are measured in.
    /// Never the app's own frame, which on the Duo's inner screen is in the screen's portrait axes
    /// (669 × 951) while the window and its elements are in the interface's landscape ones
    /// (951 × 669). On a phone and a full-screen iPad the two are the same.
    var windowFrame: CGRect {
        let window = windows.firstMatch
        return window.exists ? window.frame : frame
    }

    /// A point at `offset` in the window (normalized to its size, like
    /// `coordinate(withNormalizedOffset:)`). Every UI test taps and drags at a place in the window
    /// through this, not through `app.coordinate`, which lands off the Duo's inner screen.
    func windowPoint(_ offset: CGVector) -> XCUICoordinate {
        let window = windows.firstMatch
        return (window.exists ? window : self).coordinate(withNormalizedOffset: offset)
    }

    /// A tap at `offset` in the window (`windowPoint`).
    func tapInWindow(_ offset: CGVector) {
        windowPoint(offset).tap()
    }

    /// The point at `offset` of `element`'s frame (normalized), placed through the window. On the
    /// Duo's inner screen XCUITest computes an element's own hit point in the screen's portrait
    /// axes and finds none (`{-1, -1}`): its `tap()` then lands nowhere, and its swipes start
    /// from the frame's edge, on the side pane's seam.
    func point(in element: XCUIElement, at offset: CGVector = CGVector(dx: 0.5, dy: 0.5)) -> XCUICoordinate {
        let window = windowFrame
        let frame = element.frame
        return windowPoint(.zero).withOffset(CGVector(
            dx: frame.minX + frame.width * offset.dx - window.minX,
            dy: frame.minY + frame.height * offset.dy - window.minY
        ))
    }

    /// `element` is there and inside the window: what `isHittable` means to these tests, without
    /// its hit point, which the Duo's inner screen never finds (`point(in:at:)`). A view hidden
    /// or removed leaves the hierarchy, so a closed pane's list fails it.
    func showsInWindow(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard !frame.isEmpty else { return false }
        let seen = windowFrame.intersection(frame)
        return !seen.isEmpty && seen.width >= min(frame.width, 44) && seen.height >= min(frame.height, 20)
    }

    /// A tap on the middle of `element`, through the window (`point(in:at:)`).
    func tapMiddle(of element: XCUIElement) {
        point(in: element).tap()
    }

    /// Scrolls `element`, a list or the sheet that holds one, by a slow drag up its middle (down with
    /// `to` above `from`; both are parts of its height), and lets it settle. Captures scroll with
    /// this: the app's first collection view is the tab strip on a wide window, and a swipe on the
    /// whole app is measured in the screen's portrait axes on the Duo's inner screen and misses.
    func scroll(_ element: XCUIElement, from start: CGFloat = 0.8, to end: CGFloat = 0.3) {
        point(in: element, at: CGVector(dx: 0.5, dy: start)).press(
            forDuration: 0.05, thenDragTo: point(in: element, at: CGVector(dx: 0.5, dy: end)),
            withVelocity: .slow, thenHoldForDuration: 0.5
        )
        // Settled when its first row holds still (rows that scroll past change which one is first).
        let row = element.descendants(matching: .cell).firstMatch
        if row.exists { _ = row.waitForStableFrame() }
    }

    /// Scrolls `scrollable` until the whole of `target` is inside it, at most `limit` drags. Says
    /// whether it is.
    func scroll(_ scrollable: XCUIElement, until target: XCUIElement, limit: Int = 12) -> Bool {
        func shows() -> Bool {
            target.exists && scrollable.frame.intersection(windowFrame).insetBy(dx: -1, dy: 0).contains(target.frame)
        }
        for _ in 0..<limit where !shows() { scroll(scrollable) }
        return shows()
    }

    /// A swipe across a list row, inside the row and away from its edges (`point(in:at:)`):
    /// toward the trailing edge shows its leading actions. Two fifths of the row at a moderate
    /// speed, meant to show them without a full swipe running the first one (the tests assert
    /// that they show).
    func swipeRow(_ row: XCUIElement, towardTrailing: Bool) {
        let start = point(in: row, at: CGVector(dx: towardTrailing ? 0.3 : 0.7, dy: 0.5))
        let end = point(in: row, at: CGVector(dx: towardTrailing ? 0.7 : 0.3, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(500), thenHoldForDuration: 0)
    }
}

/// Plain, launched only in isolation. Before launching it checks that the launch arguments ask for
/// isolation, and launches nothing otherwise; right after, it checks that the app reports it (the
/// marker every isolated window carries) and terminates the app at once if it doesn't, so a build
/// that ignored the arguments (the Release perf run, once) can't go on using the owner's data.
@MainActor
final class IsolatedApplication: XCUIApplication {
    /// TestIsolation's arguments and marker (the UI tests can't import BrowserCore).
    static let inMemoryArgument = "-PlainInMemoryStore"
    static let testStoreArgument = "-PlainTestStore"
    static let markerIdentifier = "plainTestIsolation"
    static let storeReadyValue = "store:ready"

    override func launch() {
        guard isolationRequested else { return }
        applyMatrixRow()
        super.launch()
        checkIsolated()
        holdMatrixWindow()
    }

    /// The window rows' warm-up launch (`IPadCaptureTests.testCapture0WindowWarmUp`): it resizes
    /// the window but does not fail when the size shows only from the next launch on (a new
    /// install's first scene comes up full screen, and a drag there takes effect when the scene
    /// comes back).
    static var isMatrixWindowWarmUp = false

    /// A launch from a link (a widget or a shortcut launching Plain cold): the same checks,
    /// before and after.
    override func open(_ url: URL) {
        guard isolationRequested else { return }
        applyMatrixRow()
        super.open(url)
        checkIsolated()
    }

    /// The device matrix row (scripts/matrix.sh, docs/device-matrix.md): extra launch arguments
    /// from `PLAIN_MATRIX_ARGS` (appended, never replacing the isolation argument) and the
    /// orientation from `PLAIN_MATRIX_ORIENTATION` (`landscape` or `portrait`). Unset: nothing.
    /// The arguments go in once, as one run: a relaunch finds them already there, and an argument
    /// the test passed itself (`-PlainInMemoryStore`) never keeps the others out. The words are
    /// split on spaces, so each argument is one word (matrix.sh refuses others).
    private func applyMatrixRow() {
        let environment = ProcessInfo.processInfo.environment
        let extra = (environment["PLAIN_MATRIX_ARGS"] ?? "").split(separator: " ").map(String.init)
        let applied = launchArguments.indices.contains { launchArguments.dropFirst($0).starts(with: extra) }
        if !extra.isEmpty, !applied { launchArguments += extra }
        // The run's language (`PLAIN_TEST_LANGUAGE`, `L(_:)`): Spanish as a Latin American phone
        // has it, with any text the catalog misses shown in capitals; or the double-length
        // pseudolanguage, which finds what clips when text runs long.
        if !launchArguments.contains("-AppleLanguages") {
            switch testLanguage {
            case "es": launchArguments += ["-AppleLanguages", "(es-419)", "-AppleLocale", "es_MX", "-NSShowNonLocalizedStrings", "YES"]
            case "double": launchArguments += ["-NSDoubleLocalizedStrings", "YES"]
            default: break
            }
        }
        switch environment["PLAIN_MATRIX_ORIENTATION"] {
        case "landscape": XCUIDevice.shared.orientation = .landscapeLeft
        case "portrait": XCUIDevice.shared.orientation = .portrait
        default: break
        }
    }

    /// The device matrix's iPad window rows (`PLAIN_MATRIX_WINDOW`, `<width>x<height>` in points):
    /// drags the system's resize grabber at the window's bottom trailing corner until the window
    /// has that size, so the app runs in a real window (Split View half or third, a small Stage
    /// Manager window) with its own size classes. The app holds it there (`-PlainWindowSize`).
    private func holdMatrixWindow() {
        let environment = ProcessInfo.processInfo.environment
        let values = (environment["PLAIN_MATRIX_WINDOW"] ?? "").split(separator: "x").compactMap { Double($0) }
        guard values.count == 2 else { return }
        let target = CGSize(width: values[0], height: values[1])
        func reached() -> Bool {
            let window = windows.firstMatch.frame
            // The system rounds a window to its own grid (684x984.5 for 684x980).
            return abs(window.width - target.width) < 8 && abs(window.height - target.height) < 8
        }
        if reached() { return }
        // 0. A second launch: the scene comes back under its size restrictions
        //    (`-PlainWindowSize`), which the first, restored full screen, ignored.
        terminate()
        super.launch()
        checkIsolated()
        Thread.sleep(forTimeInterval: 2)
        if reached() { return }
        // 1. The window's bottom trailing corner, where the system draws its resize grabber, with
        //    the keyboard down: the launch opens to search, and its keyboard covers the grabber.
        var lowered = false
        for inset in [CGFloat(16), 8, 26, 12] {
            if lowerKeyboard() { lowered = true }
            dragWindowGrabber(to: target, inset: inset)
            print("MATRIXWINDOW \(windows.firstMatch.frame) for \(target)")
            guard reached() else { continue }
            guard lowered else { return }
            // The test starts from the app's own first screen: launched again, in this window. Home
            // first: one killed in the foreground right after the drag came back full screen. The
            // relaunch's size is checked below; a wrong one is dragged and relaunched again.
            XCUIDevice.shared.press(.home)
            print("MATRIXWINDOW in the background: \(wait(for: .runningBackground, timeout: 5))")
            terminate()
            super.launch()
            checkIsolated()
            Thread.sleep(forTimeInterval: 2)
            if reached() { return }
        }
        if Self.isMatrixWindowWarmUp { return }
        XCTFail("the window is \(windows.firstMatch.frame.size), not the matrix row's \(target): its shots would show another layout")
    }

    /// Closes the search the app opened to, if its keyboard is up. True when it did.
    private func lowerKeyboard() -> Bool {
        let keyboard = keyboards.firstMatch
        guard keyboard.exists else { return false }
        closeSearchSheet()
        _ = keyboard.waitForNonExistence(timeout: 5)
        return true
    }

    private var isolationRequested: Bool {
        guard launchArguments.contains(Self.inMemoryArgument) || launchArguments.contains(Self.testStoreArgument) else {
            XCTFail("refusing to launch Plain without an isolation argument: \(launchArguments)")
            return false
        }
        return true
    }

    private func checkIsolated() {
        let marker = descendants(matching: .any).matching(identifier: Self.markerIdentifier).firstMatch
        guard marker.waitFor(timeout: 10) else {
            terminate()
            XCTFail("Plain did not report test isolation; terminated it so it can't touch the owner's data")
            return
        }
    }
}

@MainActor
extension XCUIApplication {
    /// Sends Plain to the background by bringing Settings forward: the app resigns active and
    /// leaves the foreground, which saves its tabs and its launch picture. The Home button does not
    /// do this on the iPhone Duo simulator (Plain stays active there).
    /// On a real phone (the owner's own) it presses Home instead, which does background the app there,
    /// so no other app is opened on it.
    static func leaveForAnotherApp() {
        #if targetEnvironment(simulator)
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        #else
        XCUIDevice.shared.press(.home)
        #endif
    }

    /// Goes to the Home Screen, as a person does: a swipe up from the bottom edge on the iPhone Duo
    /// simulator, whose Home press closes no app, not even Settings; the Home press everywhere else.
    /// Never `XCUIDevice.shared.press(.home)` in a test that runs on the Duo: the app stays in front.
    static func goHome() {
        guard isDuoDevice else {
            XCUIDevice.shared.press(.home)
            return
        }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
            .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
    }

    /// Ends the app so its next launch opens to the last tab, as a person's would: it leaves the
    /// foreground first (`leaveForAnotherApp`), which writes the launch hint and its picture, and
    /// only then is terminated. `terminate()` alone kills it in the foreground with no hint, and
    /// the next launch opens to search with the keyboard up over the last page (`LaunchRules`).
    func terminateKeepingLastTab() {
        Self.leaveForAnotherApp()
        _ = wait(for: .runningBackground, timeout: 5)
        // The picture's snapshot (`LaunchMemory.snapshotTimeout`, 2 s) and its write. The sleep
        // stays on purpose: the write has no sign the runner can read, and the product's own
        // limit bounds it (docs/testing.md, "A product's own time limit is a deadline too").
        Thread.sleep(forTimeInterval: 3)
        terminate()
    }

    /// Waits until the app reports its database open, migrated and attached: the isolation
    /// marker's value gains `store:ready`. Reads the marker only and drives no UI, so it holds in
    /// every layout.
    func waitForStoreReady(timeout: TimeInterval = 10) -> Bool {
        let ready = NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@",
            IsolatedApplication.markerIdentifier, IsolatedApplication.storeReadyValue
        )
        return descendants(matching: .any).matching(ready).firstMatch.waitFor(timeout: timeout)
    }

    /// Launch is done: the search field is up (search first) or the pill rests over the last tab.
    func waitForFirstScreen(timeout: TimeInterval = 5) -> Bool {
        let field = textFields["searchField"]
        let pill = buttons["addressPill"]
        let up = NSPredicate { _, _ in field.exists || pill.exists }
        return fastWait(for: [XCTNSPredicateExpectation(predicate: up, object: nil)], timeout: timeout) == .completed
    }

    /// The key events that reached Plain's windows so far: the isolation marker's `keys:N`. Nil
    /// when the build counts none (Release).
    var keyEventsReached: Int? {
        let marker = descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        guard marker.exists, let value = marker.value as? String,
              let range = value.range(of: #"keys:\d+"#, options: .regularExpression) else { return nil }
        return Int(value[range].dropFirst(5))
    }

    /// Waits until a tab switch is running or waiting its turn: the isolation marker's `swiping:1`
    /// (Debug builds, the ones UI tests run). False when the marker never says.
    func waitForTabSwitchStart(timeout: TimeInterval = 10) -> Bool {
        let marker = descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        let started = NSPredicate { _, _ in (marker.value as? String)?.contains("swiping:1") == true }
        return fastWait(for: [XCTNSPredicateExpectation(predicate: started, object: nil)], timeout: timeout) == .completed
    }

    /// Waits until no tab switch runs or waits its turn: the isolation marker's `swiping:0`
    /// (Debug builds, the ones UI tests run). False when the marker never says.
    func waitForTabSwitchEnd(timeout: TimeInterval = 10) -> Bool {
        let marker = descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        let ended = NSPredicate { _, _ in (marker.value as? String)?.contains("swiping:0") == true }
        return fastWait(for: [XCTNSPredicateExpectation(predicate: ended, object: nil)], timeout: timeout) == .completed
    }

    /// How often the app noted `event` so far (`TestIsolation.note`, the marker's `ev:`): 0 before
    /// the first. Nil when the build notes none (Release).
    func noted(_ event: String) -> Int? {
        let marker = descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        guard marker.exists, let value = marker.value as? String, let list = value.range(of: " ev:") else { return nil }
        for pair in value[list.upperBound...].split(separator: ";") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, parts[0] == event { return Int(parts[1]) }
        }
        return 0
    }

    /// Waits until the app has noted `event` more than `count` times: the moment itself, not a
    /// screen that should have changed by now. `timeout` only bounds an event that never comes.
    func waitForNote(_ event: String, after count: Int, timeout: TimeInterval = 60) -> Bool {
        let came = NSPredicate { [unowned self] _, _ in (noted(event) ?? 0) > count }
        return fastWait(for: [XCTNSPredicateExpectation(predicate: came, object: nil)], timeout: timeout) == .completed
    }

    /// Waits until the launch's first in-app notice lies still. It is in the tree before it is drawn, and its
    /// frame never moves as it is pressed on; a tap before it is stuck (0.45 s) is not for it, on purpose.
    func waitForNoticeAtRest(_ card: XCUIElement) -> Bool {
        guard waitForNote("noticeArrives", after: 0, timeout: 5) else { return false }
        Thread.sleep(forTimeInterval: 0.6)
        return card.waitForStableFrame()
    }

    /// Next Tab / Previous Tab presses that waited behind a running switch so far: the isolation
    /// marker's `queued:N`. Nil when the build counts none.
    var tabSwitchPressesQueued: Int? {
        let marker = descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        guard marker.exists, let value = marker.value as? String,
              let range = value.range(of: #"queued:\d+"#, options: .regularExpression) else { return nil }
        return Int(value[range].dropFirst(7))
    }

    /// Types a key, as `typeKey`, and skips the test when the key never reached Plain at all. The
    /// iPhone Duo simulator on the test Macs (and test Mac 2's iPhone) stops delivering typed keys
    /// outside a text field to an app launched after the first key test of a run: not one event
    /// reaches the app's windows, so the test can't check anything there (docs/decisions.md,
    /// "⌘-key UI tests on the Duo simulator"). A key that arrives and does nothing still fails.
    /// With the address field open the simulator loses some keys (no event reaches
    /// `UIApplication`) and delivers a later one in the same launch (probed 2026-12-21): a key
    /// that never arrived is typed once more.
    func typeKeyReachingPlain(_ key: String, modifierFlags: XCUIElement.KeyModifierFlags) throws {
        // A build that counts no keys: the test's own checks decide, as before.
        guard let before = keyEventsReached else { return typeKey(key, modifierFlags: modifierFlags) }
        typeKey(key, modifierFlags: modifierFlags)
        let arrived = NSPredicate { [unowned self] _, _ in (keyEventsReached ?? 0) > before }
        var result = fastWait(for: [XCTNSPredicateExpectation(predicate: arrived, object: nil)], timeout: 3)
        if result != .completed {
            typeKey(key, modifierFlags: modifierFlags)
            result = fastWait(for: [XCTNSPredicateExpectation(predicate: arrived, object: nil)], timeout: 3)
        }
        if result != .completed {
            throw XCTSkip("the simulator delivered no key event to Plain (keys:\(before) before and after; "
                + "docs/decisions.md, \"⌘-key UI tests on the Duo simulator\")")
        }
    }
}

@MainActor
extension XCUIApplication {
    /// The bar holds a "+" (the Duo's vertical bar and top bar). The phone bar has none: there
    /// New Tab is the page sheet's chip, the tabs menu's first item, the swipe past the last tab
    /// and Command-T (docs/state-rules.md, section 3).
    var barHasNewTab: Bool {
        let plus = buttons["newTab"].firstMatch
        return plus.exists && plus.isHittable
    }

    /// The phone bar (docs/state-rules.md, "The phone bar"), read on a page: Back on the pill's row
    /// at the window's foot, upright or on its side. Not the Duo's vertical bar (Back in a column
    /// beside the pill's row) or the top bar (the pill high in the window).
    var onPhoneBar: Bool {
        let back = buttons["back"].firstMatch, pill = buttons["addressPill"].firstMatch
        guard back.exists, pill.exists else { return false }
        return pill.frame.midY > windows.firstMatch.frame.midY && abs(back.frame.midY - pill.frame.midY) < 2
    }

    /// New Tab of the kind on screen, from a page: the bar's "+", or on a phone the page sheet's
    /// New Tab chip.
    func tapNewTab(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(buttons["more"].firstMatch.waitFor(timeout: 3), file: file, line: line)
        if barHasNewTab { return buttons["newTab"].firstMatch.tap() }
        buttons["more"].firstMatch.tap()
        let chip = buttons["more.newTab"]
        XCTAssertTrue(chip.waitFor(timeout: 3), "the page sheet has New Tab where the bar has no +", file: file, line: line)
        chip.tap()
    }

    /// A tab of the other kind, from a page (`toPrivate`: from a regular page): the long press on
    /// the bar's "+", or on a phone the tabs menu (New Private Tab; New Tab from a private page).
    func tapNewTabOfOtherKind(toPrivate: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(buttons["more"].firstMatch.waitFor(timeout: 3), file: file, line: line)
        let item: XCUIElement
        if barHasNewTab {
            buttons["newTab"].firstMatch.press(forDuration: barMenuHold())
            item = buttons[toPrivate ? "newTabMenu.private" : "newTabMenu.regular"]
        } else {
            openTabsMenu()
            item = buttons[toPrivate ? "menu.newPrivateTab" : "menu.newTab"]
        }
        XCTAssertTrue(item.waitFor(timeout: 3), "the other kind of tab is offered", file: file, line: line)
        item.tap()
    }

    /// `-PlainHapticLog` (an isolated run only): the app records every haptic that passed its
    /// gates on a hidden element, `plainHapticLog`, valued `"<count> <kind>,<kind>,…"` (the last 8).
    static let hapticLogArgument = "-PlainHapticLog"

    /// The haptics played so far: how many, and the last few kinds, oldest first.
    func haptics() -> (count: Int, recent: [String]) {
        let log = descendants(matching: .any).matching(identifier: "plainHapticLog").firstMatch
        guard log.exists, let value = log.value as? String else { return (0, []) }
        let parts = value.split(separator: " ", maxSplits: 1)
        let count = parts.first.flatMap { Int($0) } ?? 0
        let recent = parts.count > 1 ? parts[1].split(separator: ",").map(String.init) : []
        return (count, recent)
    }

    /// Runs `action`, then checks that exactly `kinds` played, in order: it waits for them, then
    /// `settle` seconds more so a double fire or a late one shows up too.
    func expectHaptics(
        _ kinds: [String], timeout: TimeInterval = 5, settle: TimeInterval = 0.8,
        file: StaticString = #filePath, line: UInt = #line, after action: () -> Void
    ) {
        let before = haptics().count
        action()
        let deadline = Date().addingTimeInterval(timeout)
        while haptics().count < before + kinds.count, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(settle))
        let after = haptics()
        let new = after.count - before
        let played = new > 0 ? Array(after.recent.suffix(min(new, after.recent.count))) : []
        // In the test log, as evidence of what played (HapticsTests).
        print("haptic log: +\(new) \(played) (expected \(kinds))")
        XCTAssertEqual(new, kinds.count, "expected haptics \(kinds), got \(new): \(played)", file: file, line: line)
        XCTAssertEqual(played, kinds, file: file, line: line)
    }
}

@MainActor
extension XCUIElement {
    var hasKeyboardFocus: Bool {
        (value(forKey: "hasKeyboardFocus") as? Bool) ?? false
    }
}
