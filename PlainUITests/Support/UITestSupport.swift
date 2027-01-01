import XCTest

// The UI tests' shared helpers. The app-side ones (isolation, the window, keys, haptics) are in
// IsolatedApplication.swift beside this file.

// MARK: - Language

/// `PLAIN_TEST_LANGUAGE` (scripts/matrix.sh --lang): `es`, `double` (Apple's double-length
/// pseudolanguage), or unset for English. IsolatedApplication passes it to the app as launch
/// arguments.
let testLanguage = ProcessInfo.processInfo.environment["PLAIN_TEST_LANGUAGE"] ?? ""

private final class LanguageBundleMarker {}

/// Plain's own text for an English key in the run's language, from the String Catalog the app shows
/// (docs/localization.md, compiled into this bundle too). For a control or a line found by its
/// words: `app.buttons[L("Done")]`. Identifiers stay the first choice.
func L(_ english: String) -> String {
    switch testLanguage {
    case "es":
        let tests = Bundle(for: LanguageBundleMarker.self)
        guard let path = tests.path(forResource: "es", ofType: "lproj"), let bundle = Bundle(path: path) else {
            XCTFail("the UI tests' bundle has no es.lproj: Localization/Localizable.xcstrings is not compiled into it")
            return english
        }
        return bundle.localizedString(forKey: english, value: english, table: nil)
    case "double":
        // NSDoubleLocalizedStrings repeats each looked-up string once, with a space.
        return english + " " + english
    default:
        return english
    }
}

/// `L` for a key with arguments ("Went to %@ instead"). The double-length run repeats the whole
/// line, as `L` does.
func LF(_ english: String, _ arguments: CVarArg...) -> String {
    switch testLanguage {
    case "double":
        let line = String(format: english, arguments: arguments)
        return line + " " + line
    default:
        return String(format: L(english), arguments: arguments)
    }
}

/// Before its first argument ("Private, %@" -> "Private, "), in the run's language: for a check
/// that the line is there whatever its arguments say.
func LPrefix(_ english: String) -> String {
    let line = testLanguage == "double" ? english : L(english)
    return String(line[..<(line.range(of: "%")?.lowerBound ?? line.endIndex)])
}

// MARK: - Waits

/// XCTest's own waits (`waitForExistence`, `XCTNSPredicateExpectation`) look about once a second,
/// so they cost about 1 s even when the element is already there.
let waitPollInterval: TimeInterval = 0.1

/// Looks at once, then every `waitPollInterval`, and one last time at the deadline. Returns whether
/// it became true.
/// The main run loop runs between looks: XCTest brings some of what a condition reads to the main
/// queue (`XCUIApplication.state`), and with the main thread asleep that never arrives.
@MainActor
@discardableResult
func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    if condition() { return true }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(waitPollInterval))
        if condition() { return true }
    }
    return condition()
}

/// `XCTWaiter().wait(for:timeout:)` for predicate expectations, looking every `waitPollInterval`
/// (XCTest looks about once a second). `.completed` when all of them hold, `.timedOut` otherwise.
@MainActor
func fastWait(for expectations: [XCTNSPredicateExpectation], timeout: TimeInterval) -> XCTWaiter.Result {
    let met = waitUntil(timeout: timeout) {
        expectations.allSatisfy { $0.predicate.evaluate(with: $0.object) }
    }
    return met ? .completed : .timedOut
}

/// Until the Passport sheet's presentation has ended (Debug builds mark its view `presented` then):
/// a tap started before that can be dropped. What a user's tap during the slide-in does is not
/// tested here.
@MainActor
@discardableResult
func waitForPassportPresented(_ app: XCUIApplication, timeout: TimeInterval = 15) -> Bool {
    let sheet = app.descendants(matching: .any)["passportSheet"].firstMatch
    return waitUntil(timeout: timeout) { sheet.exists && (sheet.value as? String) == "presented" }
}

@MainActor
extension XCUIElement {
    /// `waitForExistence(timeout:)`, looking every `waitPollInterval`.
    @discardableResult
    func waitFor(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { exists }
    }

    /// The other way: true as soon as the element is gone, false if it is still there after
    /// `timeout`.
    @discardableResult
    func waitForAbsence(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { !exists }
    }

    /// Tap only once the screen holding the field is up (`waitForPassportPresented`): UIKit drops a
    /// touch that lands while a sheet's presentation is still running. Returns whether the field
    /// has the focus.
    @discardableResult
    func tapToFocus(timeout: TimeInterval = 3) -> Bool {
        let hasFocus = NSPredicate(format: "hasKeyboardFocus == true")
        tap()
        return waitUntil(timeout: timeout) { hasFocus.evaluate(with: self) }
    }

    /// The same frame over two looks `interval` apart: an animation that moves the element has
    /// ended. Returns whether it settled within `timeout`.
    @discardableResult
    func waitForStableFrame(timeout: TimeInterval = 3, interval: TimeInterval = 0.15) -> Bool {
        var last: CGRect?
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if exists {
                let frame = self.frame
                if let last, last == frame { return true }
                last = frame
            } else {
                last = nil
            }
            Thread.sleep(forTimeInterval: interval)
        }
        return false
    }

    /// For a button that a late keyboard can move: on the iPad simulator the full keyboard can rise
    /// a second after the typing ends and slide a form sheet up, so a tap computed before lands
    /// where the button was. It taps once more only when the first tap changed nothing: `landed`
    /// stayed false, the button never read anything but `label` and no `failure` showed. With an
    /// earlier failure already showing it never taps again: a quick second failure would look like
    /// a miss. A send that started is never sent again here. Returns whether `landed` came true.
    /// With `keyboard`, it first waits for the full keyboard to be back (at most 4 s) and still (at
    /// most 3 s more; skipped when none came, as with a hardware keyboard): the simulator drops it
    /// while XCUITest types, and a tap made during its return can leave XCUITest waiting 60 s for
    /// the app to idle.
    @discardableResult
    func tapWhenSettled(label: String, failure: XCUIElement, keyboard: XCUIElement? = nil,
                        within timeout: TimeInterval = 3, landed: () -> Bool) -> Bool {
        if let keyboard, waitUntil(timeout: 4, { keyboard.exists && keyboard.frame.height > 120 }) {
            keyboard.waitForStableFrame(timeout: 3, interval: 0.3)
        }
        waitForStableFrame(timeout: 3, interval: 0.3)
        let failedBefore = failure.exists
        tap()
        var reacted = false
        // Read through one `snapshot()`, which throws when the button is gone: reading `label`
        // after `exists` fails the test when it goes in between. A button gone is a reaction.
        let outcome = waitUntil(timeout: timeout) {
            if (try? snapshot())?.label != label { reacted = true }
            if failure.exists != failedBefore { reacted = true }
            return landed()
        }
        if outcome { return true }
        guard !reacted, !failedBefore else { return landed() }
        waitForStableFrame(timeout: 3, interval: 0.3)
        // Anything that changed since means the first tap took after all.
        guard let now = try? snapshot(), now.isEnabled, now.label == label, !failure.exists, !landed() else { return landed() }
        tap()
        return waitUntil(timeout: timeout, landed)
    }

    /// It taps the field first.
    func clearText() {
        guard let value = value as? String, !value.isEmpty else { return }
        tap()
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
    }
}

/// For where no state shows the thing waited for (proving that something does NOT happen, a hold a
/// gesture needs, a capture's pacing). Each call says why; anywhere a state can be read, wait for
/// that state instead (`waitFor`, `waitUntil`, `waitForStableFrame`).
func pause(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
}

// MARK: - Device and app lifecycle

/// The simulator, both its screens: by its model identifier (`iPhone19,4`), or a phone with two
/// displays when `SIMULATOR_MODEL_IDENTIFIER` is unavailable. Always false on real hardware, where
/// Home presses and `XCUIDevice` rotation reach the app normally.
@MainActor
var isDuoDevice: Bool {
    #if targetEnvironment(simulator)
    if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !model.isEmpty {
        return model == "iPhone19,4"
    }
    return UIDevice.current.userInterfaceIdiom == .phone && XCUIScreen.screens.count > 1
    #else
    return false
    #endif
}

/// On the iPhone Duo simulator `XCUIDevice.shared.orientation` changes never reach the app;
/// rotation there happens only through Device Hub.
@MainActor
func skipIfDuoRotation() throws {
    try XCTSkipIf(isDuoDevice, "Duo rotates only through Device Hub")
}

extension UIDeviceOrientation {
    /// `PLAIN_MATRIX_ORIENTATION`, upright without one: how a test that turns the device leaves it.
    static var ofTheRow: Self {
        ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" ? .landscapeLeft : .portrait
    }
}

extension XCTestCase {
    /// For a test that turns the app itself: a device matrix row on its side
    /// (`PLAIN_MATRIX_ORIENTATION`) launches it already lying the way the test turns to. The test
    /// ends the way its row lies.
    @MainActor
    func startUpright(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .ofTheRow }
        XCUIDevice.shared.orientation = .portrait
        let window = app.windows.firstMatch
        XCTAssertTrue(waitUntil(timeout: 10) { window.frame.height > window.frame.width }, "the app never stood upright", file: file, line: line)
    }
}

/// Through `XCUIApplication.leaveForAnotherApp()`, then waits for the background, failing with the
/// last observed state. `byHome`: to the Home Screen instead (`goHome`), for a test of that way
/// out, or one that must leave at once.
@MainActor
@discardableResult
func leaveApp(
    _ app: XCUIApplication,
    byHome: Bool = false,
    timeout: TimeInterval = 15,
    file: StaticString = #filePath,
    line: UInt = #line
) -> Bool {
    if byHome { XCUIApplication.goHome() } else { XCUIApplication.leaveForAnotherApp() }
    var lastState = app.state
    let backgrounded = waitUntil(timeout: timeout) {
        lastState = app.state
        return lastState == .runningBackgroundSuspended || lastState == .runningBackground
    }
    if !backgrounded {
        XCTFail("app did not enter background within \(timeout) s (last state: \(appStateName(lastState)))", file: file, line: line)
    }
    return backgrounded
}

/// As `leaveApp`, away for `away` seconds, checked still in the background, then back in the
/// foreground.
@MainActor
func leaveAppAndReturn(
    _ app: XCUIApplication,
    byHome: Bool = false,
    away: TimeInterval = 1.2,
    timeout: TimeInterval = 15,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard leaveApp(app, byHome: byHome, timeout: timeout, file: file, line: line) else { return }
    if away > 0 {
        RunLoop.current.run(until: Date().addingTimeInterval(away))
    }
    let stateBeforeReturn = app.state
    guard stateBeforeReturn == .runningBackground || stateBeforeReturn == .runningBackgroundSuspended else {
        XCTFail("app did not stay in background while away (state: \(appStateName(stateBeforeReturn)))", file: file, line: line)
        return
    }
    app.activate()
    var lastState = app.state
    let foregrounded = waitUntil(timeout: timeout) {
        lastState = app.state
        return lastState == .runningForeground
    }
    if !foregrounded {
        XCTFail("app did not return to foreground within \(timeout) s (last state: \(appStateName(lastState)))", file: file, line: line)
    }
}

private func appStateName(_ state: XCUIApplication.State) -> String {
    switch state {
    case .unknown: "unknown (\(state.rawValue))"
    case .notRunning: "notRunning (\(state.rawValue))"
    case .runningBackgroundSuspended: "runningBackgroundSuspended (\(state.rawValue))"
    case .runningBackground: "runningBackground (\(state.rawValue))"
    case .runningForeground: "runningForeground (\(state.rawValue))"
    @unknown default: "rawValue(\(state.rawValue))"
    }
}

// MARK: - Screenshots

extension XCTestCase {
    /// Every screen that is on, with its size in the name where there are two: on the Duo
    /// `XCUIApplication.screenshot()` is the outer screen, dark while the phone is open.
    @MainActor
    func attachEveryScreen(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let shots = XCUIScreen.screens.map { $0.screenshot() }
        for image in shots {
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        // One of the Duo's two screens is off; with none lit the pictures show nothing.
        if !shots.contains(where: { isLit($0.image) }) { failBlack(name, file, line) }
    }

    /// The one screen that shows the app, with no size in the name so a contact sheet's rows line
    /// up: on the Duo the brighter of the two.
    @MainActor
    func attachShowingScreen(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let shots = XCUIScreen.screens.map { $0.screenshot() }
        let shot = shots.max { brightness($0.image) < brightness($1.image) } ?? XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if !isLit(shot.image) { failBlack(name, file, line) }
    }

    /// An all-black picture shows nothing of the app. A test that must photograph black can attach
    /// its own screenshot.
    private func failBlack(_ name: String, _ file: StaticString, _ line: UInt) {
        XCTFail("\(name): the picture is all black, no screen shows the app", file: file, line: line)
    }

    /// Of a 16 by 16 thumbnail: a dark screen is near 0.
    private func brightness(_ image: UIImage) -> Double {
        let pixels = thumbnail(image, side: 16)
        return pixels.isEmpty ? 0 : Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count * 255)
    }

    /// Whether anything at all is drawn: a black page in dark colors still shows its clock and bar.
    private func isLit(_ image: UIImage) -> Bool {
        (thumbnail(image, side: 64).max() ?? 0) > 5
    }

    /// The red, green and blue of a `side` by `side` thumbnail, one after another.
    private func thumbnail(_ image: UIImage, side: Int) -> [UInt8] {
        guard let cg = image.cgImage else { return [] }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        return pixels.indices.filter { $0 % 4 != 3 }.map { pixels[$0] }
    }

    /// The screen in use. Not `XCUIScreen.main`: on the Duo that is the outer screen, black while
    /// the phone is open.
    @MainActor
    func attachMainScreen(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        attachShowingScreen(name, file: file, line: line)
    }

    // MARK: - Wide windows

    /// Before the app launches (it saves a launch per test on an iPhone), where this run can never
    /// have a wide window: a phone with one screen. The Duo and an iPad launch, and the test's own
    /// width check decides. `PLAIN_WIDE` overrides: `1` never skips here, `0` skips on every phone
    /// (a runner that knows the Duo is closed: `scripts/test.sh` sets `TEST_RUNNER_PLAIN_WIDE=0`
    /// for it).
    @MainActor
    func skipUnlessAWideWindowIsPossible() throws {
        let override = ProcessInfo.processInfo.environment["PLAIN_WIDE"]
        if override == "1" { return }
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        try XCTSkipIf(override == "0" || XCUIScreen.screens.count < 2,
                      "needs a wide window: an iPad or the Duo open (Wide test plan)")
    }

    /// Before the app launches.
    @MainActor
    func skipUnlessIPad(_ why: String = "iPad only") throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, why)
    }

    // MARK: - Test server

    /// Stops when the test ends.
    func startTestServer() throws -> TestServer {
        let server = try TestServer()
        try server.start()
        addTeardownBlock { server.stop() }
        return server
    }
}

// MARK: - Loading a page

@MainActor
extension XCUIApplication {
    /// After `leaveForAnotherApp()`: the app has resigned active and its scene is in the
    /// background. Returns whether it did within `timeout`.
    @discardableResult
    func waitForBackground(timeout: TimeInterval = 15) -> Bool {
        waitUntil(timeout: timeout) { state == .runningBackground || state == .runningBackgroundSuspended }
    }

    /// A tap on the pill first, unless the field is already focused.
    func submit(_ address: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2), file: file, line: line)
        }
        field.typeText(address + "\n")
    }

    func go(to address: String, heading: String, timeout: TimeInterval = 10,
            file: StaticString = #filePath, line: UInt = #line) {
        submit(address, file: file, line: line)
        waitForPage(heading, timeout: timeout, file: file, line: line)
    }

    func waitForPage(_ heading: String, timeout: TimeInterval = 10,
                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(webViews.staticTexts[heading].firstMatch.waitFor(timeout: timeout),
                      "page \"\(heading)\" did not show", file: file, line: line)
    }
}

// MARK: - The switcher and the tabs menu

/// Every test reaches the switcher and the tabs menu through these. The phone bar (every iPhone but
/// the Duo, a compact iPad window) has no Tabs button: the grabber in the pill stands for it and
/// has no element of its own; its ways in are the swipe up, the page sheet's Show All Tabs and
/// More's hold (docs/state-rules.md).
@MainActor
extension XCUIApplication {
    /// Where the bar has one (the Duo's screens, iPad, a wide window). For tests about the button
    /// itself; the way into the switcher or the menu is `openSwitcher` or `openTabsMenu`.
    var tabsButton: XCUIElement { buttons["tabs"].firstMatch }

    /// More shows and Tabs does not. It waits for the bar first (Tabs or More), so a bar still
    /// coming in is not taken for the phone bar.
    func hasPhoneBar(timeout: TimeInterval = 3) -> Bool {
        let tabs = tabsButton, more = buttons["more"].firstMatch
        waitUntil(timeout: timeout) { tabs.exists || more.exists }
        return !tabs.exists && more.exists
    }

    /// A tap on Tabs, or on the phone bar the page sheet's Show All Tabs. The swipe up has its own
    /// tests (`PhoneBarGrabberTests`).
    func openSwitcher(file: StaticString = #filePath, line: UInt = #line) {
        if hasPhoneBar() {
            buttons["more"].firstMatch.tap()
            let chip = buttons["more.allTabs"]
            XCTAssertTrue(chip.waitFor(timeout: 3), "the page sheet has Show All Tabs", file: file, line: line)
            chip.tap()
        } else {
            let tabs = tabsButton
            XCTAssertTrue(tabs.waitFor(timeout: 3), "Tabs is on the bar", file: file, line: line)
            tabs.tap()
        }
    }

    /// With no sheet closing over the measured transition: a tap on Tabs, or on the phone bar Show
    /// All Tabs' key (⇧⌘\). `phoneBar` is looked up once (`hasPhoneBar`) before the measured block,
    /// since every query costs the app's main thread.
    func openSwitcherDirectly(phoneBar: Bool) {
        if phoneBar {
            typeKey("\\", modifierFlags: [.command, .shift])
        } else {
            tabsButton.tap()
        }
    }

    /// `ordinary`, so an ordinary hold stays proved, except on the Duo's system vertical bar at the
    /// accessibility text sizes: there UIKit shows its own large view of the button first and the
    /// menu opens about 1.2 s in, and a shorter hold acts as a tap (docs/decisions.md, "Large
    /// Content Viewer"). Read it on a page, with the bar on screen.
    func barMenuHold(ordinary: TimeInterval = 1.0) -> TimeInterval {
        usesAccessibilityTextSize && onSystemVerticalBar ? max(ordinary, 2.0) : ordinary
    }

    /// The Duo's outer screen, read from the bar itself so it holds on a real Duo too
    /// (`isDuoDevice` is the simulator's only): Tabs is on the bar, and the bar is not Plain's own
    /// top bar.
    private var onSystemVerticalBar: Bool {
        !hasPhoneBar() && !chromeOnTop
    }

    /// The one its launch arguments set, else the simulator's from the matrix
    /// (`PLAIN_MATRIX_TEXT_SIZE`).
    private var usesAccessibilityTextSize: Bool {
        if let name = launchArguments.lastIndex(of: "-UIPreferredContentSizeCategoryName") {
            return launchArguments.dropFirst(name + 1).first?.contains("Accessibility") ?? false
        }
        return ProcessInfo.processInfo.environment["PLAIN_MATRIX_TEXT_SIZE"]?.hasPrefix("accessibility-") ?? false
    }

    /// A hold on Tabs, or on the phone bar a hold on More. `duration` nil: as long as the bar needs
    /// (`barMenuHold`).
    func openTabsMenu(holdFor duration: TimeInterval? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let owner = hasPhoneBar() ? buttons["more"].firstMatch : tabsButton
        XCTAssertTrue(owner.waitFor(timeout: 3), "the tabs menu's button is on the bar", file: file, line: line)
        owner.press(forDuration: duration ?? barMenuHold())
    }

    /// As the bar says it ("3 tabs", or "3 tabs, Work" with two profiles): Tabs' value, or on the
    /// phone bar the end of the address's value ("apple.com, 3 tabs").
    func barTabCount() -> String {
        if hasPhoneBar() {
            let value = buttons["addressPill"].firstMatch.value as? String ?? ""
            return value.range(of: #"\d+ tabs?(, [^,]+)?$"#, options: .regularExpression).map { String(value[$0]) } ?? ""
        }
        return tabsButton.value as? String ?? ""
    }
}

@MainActor
extension XCUIElement {
    /// The pill's value without "Not Secure" before it and the tab count the phone bar's ends with
    /// ("Not Secure, http://localhost:1234/a, 3 tabs").
    var addressShown: String? {
        guard var value = value as? String else { return nil }
        let warning = "Not Secure, "
        if value.hasPrefix(warning) { value.removeFirst(warning.count) }
        guard let count = value.range(of: #", \d+ tabs?(, [^,]+)?$"#, options: .regularExpression) else { return value }
        return String(value[..<count.lowerBound])
    }
}

// MARK: - The tabs menu and Site Settings

@MainActor
extension XCUIApplication {
    /// New Private Tab, Reopen Closed Tab and Archived Tabs live there and in the switcher, not in
    /// the page sheet (docs/decisions.md, "The page sheet, simplified").
    func pickInTabsMenu(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        openTabsMenu(file: file, line: line)
        let item = buttons[identifier].firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3), "\"\(identifier)\" is in the tabs menu", file: file, line: line)
        item.tap()
    }

    /// Scrolled to where the menu is taller than the screen gives it (the largest text sizes, a
    /// phone on its side). Fails when scrolling does not reach it.
    func reachInMenu(_ item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        // New Tab, the menu's first item, says the menu is up; its column is the menu's.
        let first = buttons["menu.newTab"].firstMatch
        XCTAssertTrue(first.waitFor(timeout: 3), "the tabs menu is open", file: file, line: line)
        let x = first.frame.midX - windowFrame.minX
        for _ in 0 ..< 8 where !wholeInMenu(item) {
            let before = item.exists ? item.frame : .null
            let start = windowPoint(CGVector(dx: 0, dy: 0.8)).withOffset(CGVector(dx: x, dy: 0))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -windowFrame.height * 0.35)),
                        withVelocity: .slow, thenHoldForDuration: 0.1)
            // The drag moved nothing: the menu's end.
            if before != .null, item.exists, item.frame == before { break }
        }
        print("MENUREACH \(item.identifier): item \(item.frame), window \(windowFrame)")
        XCTAssertTrue(item.exists && item.isHittable, "scrolling the menu reaches the item", file: file, line: line)
        return item
    }

    /// Hittable and clear of the menu's bottom edge. `isHittable` alone passes an item that edge
    /// cuts, and a tap at its middle then falls outside the menu and closes it. The menu's list
    /// reports no visible frame (its frame runs past the window), so the measure is the window's
    /// bottom less the menu's margin.
    private func wholeInMenu(_ item: XCUIElement) -> Bool {
        guard item.exists, item.isHittable else { return false }
        let window = windowFrame
        return item.frame.minY >= window.minY && item.frame.maxY <= window.maxY - Self.menuBottomMargin(window.size)
    }

    /// On a phone on its side the bottom safe area (21 pt) and a little more. An iPhone with a Home
    /// button (a 16:9 window) has none there, and its menu ends 8 pt from the edge: with 24 pt a
    /// menu that fits looks cut, and the drags slide along its items and pick one.
    private static func menuBottomMargin(_ window: CGSize) -> CGFloat {
        // An iPad window smaller than the screen has no safe area at its bottom: the menu ends 10
        // pt from its edge.
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_WINDOW"]?.isEmpty == false { return 10 }
        let long = max(window.width, window.height), short = min(window.width, window.height)
        return abs(long / max(short, 1) - 16.0 / 9) < 0.01 ? 10 : 24
    }

    /// The page sheet it opened from stays: a tap by the window's leading edge, near its top. The
    /// menu reaches the top edge in the middle on a small phone on its side, and higher up the
    /// status bar and the Dynamic Island take the tap.
    func closeSiteSettings(file: StaticString = #filePath, line: UInt = #line) {
        let item = buttons["menu.zoomOut"].firstMatch
        guard item.exists else { return }
        if chromeOnTop { tapOutsideOverlay() } else { tapInWindow(CGVector(dx: 0.04, dy: 0.1)) }
        XCTAssertTrue(item.waitForNonExistence(timeout: 3), "Site Settings closed", file: file, line: line)
    }

    /// A tap on the page outside it, or a swipe down where the sheet leaves no page to tap (the
    /// largest text sizes on a small phone).
    func closePageSheet(file: StaticString = #filePath, line: UInt = #line) {
        let sheet = otherElements["pageSheet"]
        guard sheet.exists else { return }
        let covered = sheet.frame.minY - windowFrame.minY < windowFrame.height * 0.1 + 8
        if chromeOnTop {
            tapOutsideOverlay()
        } else if covered {
            sheet.swipeDown(velocity: .fast)
        } else {
            tapInWindow(CGVector(dx: 0.04, dy: 0.1))
        }
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3), "the page sheet closed", file: file, line: line)
    }

    /// More, then Site Settings.
    func openSiteSettings(file: StaticString = #filePath, line: UInt = #line) {
        let row = buttons["menu.siteSettings"].firstMatch
        if !row.exists {
            let more = buttons["more"].firstMatch
            XCTAssertTrue(more.waitFor(timeout: 3), "More is on the bar", file: file, line: line)
            more.tap()
        }
        XCTAssertTrue(row.waitFor(timeout: 3), "Site Settings is in the page sheet", file: file, line: line)
        row.tap()
    }

    /// Settings > Tab Layout > `choice`, then Done, on a wide window. Settings shows its rows
    /// disabled until the stored settings are read (`SettingsModel.load`), which can take seconds
    /// on a loaded test Mac. A row that is off for good shows its footer ("too narrow"): so, no
    /// footer, then the row turns on.
    func chooseTabLayout(_ choice: String, file: StaticString = #filePath, line: UInt = #line) {
        // Beside the sidebar the bar has no More: the sidebar's footer has it.
        let more = buttons["more"]
        (more.exists ? more : buttons["sideTabs.more"]).tap()
        let settings = buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3), file: file, line: line)
        settings.tap()
        let layout = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Tab Layout"))).firstMatch
        XCTAssertTrue(layout.waitFor(timeout: 3), "Tab Layout is in Settings", file: file, line: line)
        XCTAssertTrue(waitUntil(timeout: 15) { layout.isEnabled },
                      "Tab Layout turns on once the stored settings are read", file: file, line: line)
        layout.tap()
        let option = buttons[choice]
        XCTAssertTrue(option.waitFor(timeout: 2), "\"\(choice)\" is not a Tab Layout choice", file: file, line: line)
        option.tap()
        buttons[L("Done")].tap()
    }
}
