import XCTest

@MainActor
extension XCUIApplication {
    /// By `inset` from the window's bottom trailing corner. From the window's own frame, not the
    /// screen's corner: the system centers a window it takes out of full screen.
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

    /// As a returning user: the first-run intro already seen. The argument sets the same user
    /// default the intro writes (argument domain), in Release builds too.
    static func introSeen() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainIntroSeen", "YES"]
        return app
    }

    /// Plain with a throwaway database, tab state, defaults, website data, downloads and icon, so a
    /// UI test never touches the device owner's real data (TestIsolation in the app, any build).
    /// `-PlainTestStore` (a temporary on-disk store) takes precedence where a test needs relaunch
    /// persistence. The only way UI tests make Plain: scripts/lib/check-isolation.zsh fails on any
    /// other `XCUIApplication(` or on a `launchArguments =` that could drop the isolation argument.
    static func isolated() -> IsolatedApplication {
        // Whatever bundle id it was built with (".dev" on a device).
        let app = IsolatedApplication()
        app.launchArguments = [IsolatedApplication.inMemoryArgument]
        return app
    }

    /// Closes a menu, sheet or popover. With the bar at the top the menus hang from the right, so
    /// the tap goes on the page's leading edge, halfway down (not lower: the keyboard's window can
    /// hold the bottom third and swallow a tap even with no keyboard showing). With the bar at the
    /// bottom sheets rise from there, so the tap goes near the top.
    /// Where the bar is comes from the app's rule (`DuoLayout.chromeOnTop`), not from where the
    /// pill is: the start screen's search button is mid-screen and the first-run field rests up by
    /// the keyboard. The point is taken in the window (`windowFrame`).
    func tapOutsideOverlay() {
        let offset = chromeOnTop ? CGVector(dx: 0.05, dy: 0.5) : CGVector(dx: 0.5, dy: 0.1)
        tapInWindow(offset)
    }

    /// The app shows its top band (`topBand`, hidden without a top bar), or, while the band is
    /// faded out (find, the switcher), the app's rule holds (`DuoLayout.tabLayoutAvailable`): a
    /// window regular in both size classes and at least `FixedChoices.sideTabsMinimumPageWidth`
    /// (640 pt) wide.
    var chromeOnTop: Bool {
        if buttons["topBand"].exists { return true }
        let window = windows.firstMatch
        guard window.exists, window.frame.width >= 640, window.verticalSizeClass != .compact else { return false }
        // A window that reports no width class is judged by its width.
        return window.horizontalSizeClass == .regular || window.horizontalSizeClass == .unspecified
    }

    /// With the keyboard up: its handle (the sheet rises from the bottom) or Cancel (the bar is at
    /// the top), else Command-period while the field has focus, else a tap outside. A blind tap
    /// would land on the address bar at the top, on a key at the bottom, or in the search card.
    func closeSearchSheet() {
        let close = buttons["search.close"]
        let cancel = buttons["search.cancel"]
        let field = textFields["searchField"].firstMatch
        if close.exists, close.isHittable {
            close.tap()
        } else if cancel.exists, cancel.isHittable {
            cancel.tap()
        } else if field.exists, field.hasKeyboardFocus {
            // Only with the field focused: elsewhere Command-period is Stop, and would stop a page
            // still loading.
            typeKey(".", modifierFlags: .command)
            if keyboards.firstMatch.waitForNonExistence(timeout: 3) { return }
            // Beside a side pane (the Duo's inner screen) XCTest finds no hit point for Cancel: its
            // middle, through the window.
            if cancel.exists, showsInWindow(cancel) { return tapMiddle(of: cancel) }
            tapOutsideOverlay()
        } else {
            tapOutsideOverlay()
        }
    }

    /// Where every element is, and the frame taps and drags are measured in. Never the app's own
    /// frame, which on the Duo's inner screen is in the screen's portrait axes (669 × 951) while
    /// the window and its elements are in the interface's landscape ones (951 × 669).
    var windowFrame: CGRect {
        let window = windows.firstMatch
        return window.exists ? window.frame : frame
    }

    /// Normalized to the window's size. Every UI test taps and drags through this, not through
    /// `app.coordinate`, which lands off the Duo's inner screen.
    func windowPoint(_ offset: CGVector) -> XCUICoordinate {
        let window = windows.firstMatch
        return (window.exists ? window : self).coordinate(withNormalizedOffset: offset)
    }

    func tapInWindow(_ offset: CGVector) {
        windowPoint(offset).tap()
    }

    /// At `offset` of the element's frame (normalized), placed through the window. On the Duo's
    /// inner screen XCUITest finds no hit point for an element (`{-1, -1}`): its `tap()` then lands
    /// nowhere, and its swipes start from the frame's edge, on the side pane's seam.
    func point(in element: XCUIElement, at offset: CGVector = CGVector(dx: 0.5, dy: 0.5)) -> XCUICoordinate {
        let window = windowFrame
        let frame = element.frame
        return windowPoint(.zero).withOffset(CGVector(
            dx: frame.minX + frame.width * offset.dx - window.minX,
            dy: frame.minY + frame.height * offset.dy - window.minY
        ))
    }

    /// There and inside the window: what `isHittable` means to these tests, without its hit point,
    /// which the Duo's inner screen never finds (`point(in:at:)`).
    func showsInWindow(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard !frame.isEmpty else { return false }
        let seen = windowFrame.intersection(frame)
        return !seen.isEmpty && seen.width >= min(frame.width, 44) && seen.height >= min(frame.height, 20)
    }

    func tapMiddle(of element: XCUIElement) {
        point(in: element).tap()
    }

    /// A slow drag up its middle (down with `to` above `from`; both are parts of its height), then
    /// lets it settle. Not a swipe on the app's first collection view, which is the tab strip on a
    /// wide window, nor on the whole app, which misses on the Duo's inner screen.
    func scroll(_ element: XCUIElement, from start: CGFloat = 0.8, to end: CGFloat = 0.3) {
        point(in: element, at: CGVector(dx: 0.5, dy: start)).press(
            forDuration: 0.05, thenDragTo: point(in: element, at: CGVector(dx: 0.5, dy: end)),
            withVelocity: .slow, thenHoldForDuration: 0.5
        )
        // Settled when its first row holds still (rows that scroll past change which one is first).
        let row = element.descendants(matching: .cell).firstMatch
        if row.exists { _ = row.waitForStableFrame() }
    }

    /// At most `limit` drags. Says whether the whole of `target` is inside.
    func scroll(_ scrollable: XCUIElement, until target: XCUIElement, limit: Int = 12) -> Bool {
        func shows() -> Bool {
            target.exists && scrollable.frame.intersection(windowFrame).insetBy(dx: -1, dy: 0).contains(target.frame)
        }
        for _ in 0..<limit where !shows() { scroll(scrollable) }
        return shows()
    }

    /// Away from the row's edges: toward the trailing edge shows its leading actions. Two fifths of
    /// the row at a moderate speed, meant to show them without a full swipe running the first one.
    func swipeRow(_ row: XCUIElement, towardTrailing: Bool) {
        let start = point(in: row, at: CGVector(dx: towardTrailing ? 0.3 : 0.7, dy: 0.5))
        let end = point(in: row, at: CGVector(dx: towardTrailing ? 0.7 : 0.3, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(500), thenHoldForDuration: 0)
    }
}

/// Launched only in isolation: it launches nothing when the arguments do not ask for it, and right
/// after the launch it checks the marker every isolated window carries and terminates the app at
/// once if it is missing, so a build that ignores the arguments can't use the owner's data.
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
    /// install's first scene comes up full screen).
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
    /// from `PLAIN_MATRIX_ARGS` (split on spaces; appended, never replacing the isolation argument)
    /// and the orientation from `PLAIN_MATRIX_ORIENTATION` (`landscape` or `portrait`). The
    /// arguments go in once, as one run: a relaunch finds them already there, and an argument the
    /// test passed itself never keeps the others out.
    private func applyMatrixRow() {
        let environment = ProcessInfo.processInfo.environment
        let extra = (environment["PLAIN_MATRIX_ARGS"] ?? "").split(separator: " ").map(String.init)
        let applied = launchArguments.indices.contains { launchArguments.dropFirst($0).starts(with: extra) }
        if !extra.isEmpty, !applied { launchArguments += extra }
        // `PLAIN_TEST_LANGUAGE`, `L(_:)`: Spanish as a Latin American phone has it, with any text
        // the catalog misses shown in capitals; or the double-length pseudolanguage, which finds
        // what clips when text runs long.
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

    /// The iPad window rows (`PLAIN_MATRIX_WINDOW`, `<width>x<height>` in points): drags the
    /// system's resize grabber until the window has that size, so the app runs in a real window
    /// with its own size classes. The app holds it there (`-PlainWindowSize`).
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
            // Launched again, in this window, so the test starts from the app's own first screen.
            // Home first: an app killed in the foreground right after the drag comes back full
            // screen. The relaunch's size is checked below.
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
    /// By bringing Settings forward: the app leaves the foreground, which saves its tabs and its
    /// launch picture. The Home button does not do this on the iPhone Duo simulator. On a real
    /// phone it presses Home instead, so no other app is opened on it.
    static func leaveForAnotherApp() {
        #if targetEnvironment(simulator)
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        #else
        XCUIDevice.shared.press(.home)
        #endif
    }

    /// A swipe up from the bottom edge on the iPhone Duo simulator, whose Home press closes no app;
    /// the Home press everywhere else. Never `XCUIDevice.shared.press(.home)` in a test that runs
    /// on the Duo: the app stays in front.
    static func goHome() {
        guard isDuoDevice else {
            XCUIDevice.shared.press(.home)
            return
        }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
            .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
    }

    /// So the next launch opens to the last tab, as a person's would: it leaves the foreground
    /// first, which writes the launch hint and its picture. `terminate()` alone writes no hint, and
    /// the next launch opens to search with the keyboard up over the last page (`LaunchRules`).
    func terminateKeepingLastTab() {
        Self.leaveForAnotherApp()
        _ = wait(for: .runningBackground, timeout: 5)
        // The picture's snapshot (`LaunchMemory.snapshotTimeout`, 2 s) and its write. The write has
        // no sign the runner can read, so the product's own limit bounds the sleep
        // (docs/testing.md, "A product's own time limit is a deadline too").
        Thread.sleep(forTimeInterval: 3)
        terminate()
    }

    /// Open, migrated and attached: the isolation marker's value gains `store:ready`. Drives no UI,
    /// so it holds in every layout.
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

    /// The isolation marker's `swiping:0` (Debug builds). False when the marker never says.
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

    /// The moment itself, not a screen that should have changed by now. `timeout` only bounds an
    /// event that never comes.
    func waitForNote(_ event: String, after count: Int, timeout: TimeInterval = 60) -> Bool {
        let came = NSPredicate { [unowned self] _, _ in (noted(event) ?? 0) > count }
        return fastWait(for: [XCTNSPredicateExpectation(predicate: came, object: nil)], timeout: timeout) == .completed
    }

    /// The app says so (`noticeRests`): the card is in the tree before it is drawn, and a tap
    /// before it rests is not for it, on purpose.
    func waitForNoticeAtRest(_ card: XCUIElement) -> Bool {
        waitForNote("noticeRests", after: 0) && card.waitForStableFrame()
    }

    /// Next Tab / Previous Tab presses that waited behind a running switch so far: the isolation
    /// marker's `queued:N`. Nil when the build counts none.
    var tabSwitchPressesQueued: Int? {
        let marker = descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        guard marker.exists, let value = marker.value as? String,
              let range = value.range(of: #"queued:\d+"#, options: .regularExpression) else { return nil }
        return Int(value[range].dropFirst(7))
    }

    /// As `typeKey`, but skips the test when the key never reached Plain. The iPhone Duo simulator
    /// can stop delivering typed keys outside a text field to an app launched after the first key
    /// test of a run (docs/decisions.md, "⌘-key UI tests on the Duo simulator"). A key that arrives
    /// and does nothing still fails. With the address field open the simulator loses some keys, so
    /// one that never arrived is typed once more.
    func typeKeyReachingPlain(_ key: String, modifierFlags: XCUIElement.KeyModifierFlags) throws {
        // A build that counts no keys: the test's own checks decide.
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
    /// The Duo's vertical bar and the top bar. The phone bar has none (docs/state-rules.md, section
    /// 3).
    var barHasNewTab: Bool {
        let plus = buttons["newTab"].firstMatch
        return plus.exists && plus.isHittable
    }

    /// Read on a page: Back on the pill's row at the window's foot, upright or on its side. Not the
    /// Duo's vertical bar (Back in a column beside the pill's row) or the top bar (the pill high in
    /// the window).
    var onPhoneBar: Bool {
        let back = buttons["back"].firstMatch, pill = buttons["addressPill"].firstMatch
        guard back.exists, pill.exists else { return false }
        return pill.frame.midY > windows.firstMatch.frame.midY && abs(back.frame.midY - pill.frame.midY) < 2
    }

    /// From a page: the bar's "+", or on a phone the page sheet's New Tab chip.
    func tapNewTab(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(buttons["more"].firstMatch.waitFor(timeout: 3), file: file, line: line)
        if barHasNewTab { return buttons["newTab"].firstMatch.tap() }
        buttons["more"].firstMatch.tap()
        let chip = buttons["more.newTab"]
        XCTAssertTrue(chip.waitFor(timeout: 3), "the page sheet has New Tab where the bar has no +", file: file, line: line)
        chip.tap()
    }

    /// The long press on the bar's "+", or on a phone the tabs menu.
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

    /// An isolated run only: the app records every haptic that passed its gates on a hidden
    /// element, `plainHapticLog`, valued `"<count> <kind>,<kind>,…"` (the last 8).
    static let hapticLogArgument = "-PlainHapticLog"

    /// The last few kinds, oldest first.
    func haptics() -> (count: Int, recent: [String]) {
        let log = descendants(matching: .any).matching(identifier: "plainHapticLog").firstMatch
        guard log.exists, let value = log.value as? String else { return (0, []) }
        let parts = value.split(separator: " ", maxSplits: 1)
        let count = parts.first.flatMap { Int($0) } ?? 0
        let recent = parts.count > 1 ? parts[1].split(separator: ",").map(String.init) : []
        return (count, recent)
    }

    /// Exactly `kinds`, in order: it waits for them, then `settle` seconds more so a double fire or
    /// a late one shows up too.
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
