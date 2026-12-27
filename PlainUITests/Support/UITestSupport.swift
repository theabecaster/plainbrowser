import XCTest

// The UI tests' shared helpers: waits, pauses, screenshots, the test server and loading a page.
// One copy here instead of one per file. The app-side helpers (isolation, the window, keys,
// haptics) are in IsolatedApplication.swift beside this file.

// MARK: - Language

/// The language the run shows Plain in: `PLAIN_TEST_LANGUAGE` (scripts/matrix.sh --lang): `es`,
/// `double` (Apple's double-length pseudolanguage), or unset for English. IsolatedApplication
/// passes it to the app as launch arguments.
let testLanguage = ProcessInfo.processInfo.environment["PLAIN_TEST_LANGUAGE"] ?? ""

private final class LanguageBundleMarker {}

/// Plain's own text for an English key in the run's language, read from the same String Catalog
/// the app shows (docs/localization.md, compiled into this bundle too). Tests that must find a
/// control or a line by its words use it: `app.buttons[L("Done")]`. Identifiers stay the first
/// choice; text is for what has none. English runs get the key back unchanged.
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

/// `L` for a key with arguments ("Went to %@ instead"): the line as the app shows it, with the
/// arguments in. The double-length run repeats the whole line, as `L` does.
func LF(_ english: String, _ arguments: CVarArg...) -> String {
    switch testLanguage {
    case "double":
        let line = String(format: english, arguments: arguments)
        return line + " " + line
    default:
        return String(format: L(english), arguments: arguments)
    }
}

/// The words a line starts with, before its first argument ("Private, %@" -> "Private, "), in the
/// run's language: for a check that the line is there whatever its arguments say.
func LPrefix(_ english: String) -> String {
    let line = testLanguage == "double" ? english : L(english)
    return String(line[..<(line.range(of: "%")?.lowerBound ?? line.endIndex)])
}

// MARK: - Waits

/// How often the fast waits look again. XCTest's own waits (`waitForExistence`,
/// `XCTNSPredicateExpectation`) look about once a second, so they cost about 1 s even when the
/// element is already there (measured 2026-12-06: 31% of TabsTests' time).
let waitPollInterval: TimeInterval = 0.1

/// Waits until `condition` is true, looking at once and then every `waitPollInterval`, for at most
/// `timeout` seconds. Returns whether it became true (it is checked one last time at the deadline).
///
/// Between looks the main run loop runs, as it does in XCTest's own waits. XCTest brings some of
/// what a condition reads to the main queue (`XCUIApplication.state`), and with the main thread
/// asleep instead, that never arrived: a wait for Plain to leave the foreground timed out with
/// another app in front (`AppLinkTests`, 2026-12-07).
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

/// `XCTWaiter().wait(for:timeout:)` for predicate expectations, fast: each expectation's predicate
/// is evaluated on its object at once and then every `waitPollInterval` (XCTest looks about once a
/// second). `.completed` when all of them hold, `.timedOut` otherwise.
@MainActor
func fastWait(for expectations: [XCTNSPredicateExpectation], timeout: TimeInterval) -> XCTWaiter.Result {
    let met = waitUntil(timeout: timeout) {
        expectations.allSatisfy { $0.predicate.evaluate(with: $0.object) }
    }
    return met ? .completed : .timedOut
}

/// Waits until the Passport sheet's presentation has ended (Debug builds mark its view
/// `presented` then). A tap started before that can be dropped: on a busy host the first tap
/// on Add Friends' field missed in 4 to 8 of 40 runs (origin/dev too). In a probe every miss
/// was a tap started 0.06 to 0.19 s before the presentation ended, and none of the 22 taps
/// started after it missed (2026-12-10). What a user's tap during the slide-in does is not
/// tested here.
@MainActor
@discardableResult
func waitForPassportPresented(_ app: XCUIApplication, timeout: TimeInterval = 15) -> Bool {
    let sheet = app.descendants(matching: .any)["passportSheet"].firstMatch
    return waitUntil(timeout: timeout) { sheet.exists && (sheet.value as? String) == "presented" }
}

@MainActor
extension XCUIElement {
    /// `waitForExistence(timeout:)`, fast: true at once when the element is already there, else
    /// it looks every 0.1 s until `timeout`. Same result and the same longest wait.
    @discardableResult
    func waitFor(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { exists }
    }

    /// The other way: true at once when the element is not there, else true as soon as it has
    /// gone, false if it is still there after `timeout`.
    @discardableResult
    func waitForAbsence(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { !exists }
    }

    /// Taps a text field once and waits until it has the keyboard focus. Returns whether it has.
    /// Tap only once the screen holding the field is up (`waitForPassportPresented`): UIKit drops
    /// a touch that lands while a sheet's presentation is still running.
    @discardableResult
    func tapToFocus(timeout: TimeInterval = 3) -> Bool {
        let hasFocus = NSPredicate(format: "hasKeyboardFocus == true")
        tap()
        return waitUntil(timeout: timeout) { hasFocus.evaluate(with: self) }
    }

    /// Waits until the element exists and its frame stays the same over two looks `interval`
    /// apart (an animation that moves it has ended). Returns whether it settled within `timeout`.
    /// For checks that read a frame after a spring or a sheet's slide.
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

    /// Taps a button that a late keyboard can move. On the iPad simulator the full keyboard can
    /// rise a second after the typing ends and slide a form sheet up: a tap computed before the
    /// slide lands where the button was and does nothing (seen in the Notices appeal and the
    /// banned Passport, 2026-12-10). Waits for the button to hold still and taps. It taps once
    /// more only when the first tap changed nothing: `landed` stayed false, the button never
    /// read anything but `label` and no `failure` showed (a send that fails leaves its line).
    /// When an earlier send's failure is already showing it never taps again: a quick second
    /// failure would look the same as a miss, and by then the keyboard is up and still, so the
    /// late rise this works around is over. A send that started is never sent again here.
    /// Returns whether `landed` came true.
    ///
    /// With `keyboard`, it first waits for the full keyboard to be back (at most 4 s) and still
    /// (at most 3 s more; skipped when no full keyboard came, as with a hardware keyboard):
    /// the iPad simulator drops it while XCUITest types and brings it back a second or two later,
    /// and a tap made during that return left XCUITest waiting 60 s for the app to idle, twice
    /// (the app's main thread was idle in the spindump; 2026-12-10).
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
        // The button is read through one `snapshot()`, which throws when it is gone: reading
        // `label` after `exists` fails the test when it goes in between (a send that finished
        // between two slow polls on a loaded simulator, 2026-12-10). A button gone is a reaction.
        let outcome = waitUntil(timeout: timeout) {
            if (try? snapshot())?.label != label { reacted = true }
            if failure.exists != failedBefore { reacted = true }
            return landed()
        }
        if outcome { return true }
        guard !reacted, !failedBefore else { return landed() }
        waitForStableFrame(timeout: 3, interval: 0.3)
        // Looked at again just before the second tap: anything that changed since means the
        // first one took after all.
        guard let now = try? snapshot(), now.isEnabled, now.label == label, !failure.exists, !landed() else { return landed() }
        tap()
        return waitUntil(timeout: timeout, landed)
    }

    /// Deletes the text in a field (it taps the field first).
    func clearText() {
        guard let value = value as? String, !value.isEmpty else { return }
        tap()
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
    }
}

/// A fixed wait, for where no state shows the thing waited for (proving that something does NOT
/// happen, a hold a gesture needs, a capture's pacing). Each call says why; anywhere a state can
/// be read, wait for that state instead (`waitFor`, `waitUntil`, `waitForStableFrame`).
func pause(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
}

// MARK: - Device and app lifecycle

/// True on the iPhone Duo simulator (both its outer and inner screens): matches its model
/// identifier (`iPhone19,4`, matching the `iOS-27-2-iPhone19-4` runtime), falling back to a phone
/// with two displays when `SIMULATOR_MODEL_IDENTIFIER` is unavailable. Always false on real
/// hardware, where Home presses and `XCUIDevice` rotation reach the app normally.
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

/// Skips a rotation-dependent test on the iPhone Duo simulator, where `XCUIDevice.shared.orientation`
/// changes never reach the app; rotation there happens only through Device Hub.
@MainActor
func skipIfDuoRotation() throws {
    try XCTSkipIf(isDuoDevice, "Duo rotates only through Device Hub")
}

extension UIDeviceOrientation {
    /// The way the device matrix's row lies (`PLAIN_MATRIX_ORIENTATION`), upright without one: how a
    /// test that turns the device leaves it.
    static var ofTheRow: Self {
        ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" ? .landscapeLeft : .portrait
    }
}

extension XCTestCase {
    /// Turns the launched app upright, for a test that turns it itself: a device matrix row on its
    /// side (`PLAIN_MATRIX_ORIENTATION`) launches the app already lying the way the test turns to.
    /// The test ends the way its row lies, upright without one.
    @MainActor
    func startUpright(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .ofTheRow }
        XCUIDevice.shared.orientation = .portrait
        let window = app.windows.firstMatch
        XCTAssertTrue(waitUntil(timeout: 10) { window.frame.height > window.frame.width }, "the app never stood upright", file: file, line: line)
    }
}

/// Leaves `app` for another app via `XCUIApplication.leaveForAnotherApp()` (Settings on every
/// simulator, since the Duo simulator drops Home presses; Home on hardware so no other app opens
/// on the owner's phone) and waits deterministically for it to enter the background, failing with
/// the last observed state if it does not. `byHome`: to the Home Screen instead (`goHome`), for a
/// test of that way out, or one that must leave at once.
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

/// Leaves `app` for another app, waits deterministically for it to enter the background, stays away
/// for `away` seconds, checks it is still backgrounded, then returns and waits for it to be
/// foreground again. Uses Settings on every simulator via `XCUIApplication.leaveForAnotherApp()`
/// (the Duo simulator drops Home presses) and presses Home on hardware so no other app opens on the
/// owner's phone. `byHome` as in `leaveApp`.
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
    /// Attaches every screen that is on, named `name` (with the screen's size where there are two:
    /// on the Duo `XCUIApplication.screenshot()` is the outer screen, dark while the phone is open).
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

    /// Attaches the one screen that shows the app, named `name` with no size: on the Duo the other
    /// screen is dark (the brighter of the two is taken), so a contact sheet's rows line up.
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

    /// An all-black picture shows nothing of the app: the capture fails. No test photographs black
    /// on purpose; one that must can attach its own screenshot.
    private func failBlack(_ name: String, _ file: StaticString, _ line: UInt) {
        XCTFail("\(name): the picture is all black, no screen shows the app", file: file, line: line)
    }

    /// Mean brightness of a 16 by 16 thumbnail: a dark screen is near 0.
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

    /// Attaches the screen in use, named `name`. Not `XCUIScreen.main`: on the Duo that is the
    /// outer screen, off while the phone is open, and every such picture came out black.
    @MainActor
    func attachMainScreen(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        attachShowingScreen(name, file: file, line: line)
    }

    // MARK: - Wide windows

    /// Skips, before the app launches, a test that needs a wide window (the top bar, the strip,
    /// the sidebar, a split, the side pane), where this run can never have one: a phone with one
    /// screen (every iPhone but the Duo). The Duo (two screens) and an iPad launch, and the test's
    /// own width check after launch decides, as before (the Duo open is wide, closed is not).
    /// `PLAIN_WIDE` overrides: `1` never skips here, `0` skips on every phone (a runner that knows
    /// the Duo is closed, e.g. `TEST_RUNNER_PLAIN_WIDE=0`, saves the launch there too).
    /// Checking here instead of after `launch()` saves a launch (5-7 s) per test on an iPhone.
    @MainActor
    func skipUnlessAWideWindowIsPossible() throws {
        let override = ProcessInfo.processInfo.environment["PLAIN_WIDE"]
        if override == "1" { return }
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        try XCTSkipIf(override == "0" || XCUIScreen.screens.count < 2,
                      "needs a wide window: an iPad or the Duo open (Wide test plan)")
    }

    /// Skips, before the app launches, a test that runs only on an iPad.
    @MainActor
    func skipUnlessIPad(_ why: String = "iPad only") throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, why)
    }

    // MARK: - Test server

    /// A started local test server that stops when the test ends.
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
    /// Waits until the app has left the foreground (after `leaveForAnotherApp()`): it has resigned
    /// active and its scene is in the background. Returns whether it did within `timeout`.
    @discardableResult
    func waitForBackground(timeout: TimeInterval = 15) -> Bool {
        waitUntil(timeout: timeout) { state == .runningBackground || state == .runningBackgroundSuspended }
    }

    /// Opens the address field (a tap on the pill, unless the field is already focused) and submits
    /// `address`.
    func submit(_ address: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2), file: file, line: line)
        }
        field.typeText(address + "\n")
    }

    /// Submits `address` (`submit`) and waits for the page's `heading` to show.
    func go(to address: String, heading: String, timeout: TimeInterval = 10,
            file: StaticString = #filePath, line: UInt = #line) {
        submit(address, file: file, line: line)
        waitForPage(heading, timeout: timeout, file: file, line: line)
    }

    /// Fails unless a page whose text has `heading` shows within `timeout`.
    func waitForPage(_ heading: String, timeout: TimeInterval = 10,
                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(webViews.staticTexts[heading].firstMatch.waitFor(timeout: timeout),
                      "page \"\(heading)\" did not show", file: file, line: line)
    }
}

// MARK: - The switcher and the tabs menu

/// Every test reaches the switcher and the tabs menu through these, so a change to the bar's way in
/// touches this one place. The phone bar (every iPhone but the Duo, a compact iPad window) has no
/// Tabs button: the grabber in the pill stands for it and has no element of its own; its ways in
/// are the swipe up, the page sheet's Show All Tabs and More's hold (docs/state-rules.md).
@MainActor
extension XCUIApplication {
    /// The bar's Tabs button, where the bar has one (the Duo's screens, iPad, a wide window). For
    /// tests about the button itself; the way into the switcher or the menu is `openSwitcher` or
    /// `openTabsMenu`.
    var tabsButton: XCUIElement { buttons["tabs"].firstMatch }

    /// Whether the bar on screen is the phone bar: More shows and Tabs does not. It waits for the
    /// bar first (Tabs or More), so a bar still coming in is not taken for the phone bar.
    func hasPhoneBar(timeout: TimeInterval = 3) -> Bool {
        let tabs = tabsButton, more = buttons["more"].firstMatch
        waitUntil(timeout: timeout) { tabs.exists || more.exists }
        return !tabs.exists && more.exists
    }

    /// Opens the tab switcher the bar's own way: a tap on Tabs, or on the phone bar the page
    /// sheet's Show All Tabs (More, then the chip). The swipe up has its own tests
    /// (`PhoneBarGrabberTests`).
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

    /// Opens the switcher with nothing on the way: a tap on Tabs, or on the phone bar Show All
    /// Tabs' key (⇧⌘\), so the measured transition is the one Tabs' tap starts, with no sheet
    /// closing over it. For the perf runs; `phoneBar` is looked up once (`hasPhoneBar`) before the
    /// measured block, since every query costs the app's main thread.
    func openSwitcherDirectly(phoneBar: Bool) {
        if phoneBar {
            typeKey("\\", modifierFlags: [.command, .shift])
        } else {
            tabsButton.tap()
        }
    }

    /// How long to hold a bar button with a menu so the menu opens: `ordinary`, so an ordinary hold
    /// stays proved, except on the Duo's system vertical bar at the accessibility text sizes. There
    /// UIKit shows its own large view of the button first and the menu opens about 1.2 s in; a
    /// shorter hold acts as a tap (docs/decisions.md, "Large Content Viewer"). Read it on a page,
    /// with the bar on screen.
    func barMenuHold(ordinary: TimeInterval = 1.0) -> TimeInterval {
        usesAccessibilityTextSize && onSystemVerticalBar ? max(ordinary, 2.0) : ordinary
    }

    /// The system's vertical bar (the Duo's outer screen), read from the bar itself so it holds on
    /// a real Duo too (`isDuoDevice` is the simulator's only): Tabs is on the bar (the phone bar
    /// has none) and the bar is not Plain's own top bar (the inner screen, an iPad).
    private var onSystemVerticalBar: Bool {
        !hasPhoneBar() && !chromeOnTop
    }

    /// The app runs at an accessibility text size: the one its launch arguments set, else the
    /// simulator's from the matrix (`PLAIN_MATRIX_TEXT_SIZE`).
    private var usesAccessibilityTextSize: Bool {
        if let name = launchArguments.lastIndex(of: "-UIPreferredContentSizeCategoryName") {
            return launchArguments.dropFirst(name + 1).first?.contains("Accessibility") ?? false
        }
        return ProcessInfo.processInfo.environment["PLAIN_MATRIX_TEXT_SIZE"]?.hasPrefix("accessibility-") ?? false
    }

    /// Opens the tabs menu: a hold on Tabs, or on the phone bar a hold on More. `duration` nil:
    /// as long as the bar needs (`barMenuHold`).
    func openTabsMenu(holdFor duration: TimeInterval? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let owner = hasPhoneBar() ? buttons["more"].firstMatch : tabsButton
        XCTAssertTrue(owner.waitFor(timeout: 3), "the tabs menu's button is on the bar", file: file, line: line)
        owner.press(forDuration: duration ?? barMenuHold())
    }

    /// The tab count as the bar says it ("3 tabs", or "3 tabs, Work" with two profiles): Tabs'
    /// value, or on the phone bar the end of the address's value ("apple.com, 3 tabs").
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
    /// The address the pill shows: its value without the tab count the phone bar's pill ends it
    /// with ("http://localhost:1234/a, 3 tabs" reads "http://localhost:1234/a"). Other bars' pills
    /// carry no count, so their value is the address as it is.
    var addressShown: String? {
        guard let value = value as? String else { return nil }
        guard let count = value.range(of: #", \d+ tabs?(, [^,]+)?$"#, options: .regularExpression) else { return value }
        return String(value[..<count.lowerBound])
    }
}

// MARK: - The tabs menu and Site Settings

@MainActor
extension XCUIApplication {
    /// Picks `identifier` in the tabs menu (a long press on Tabs): New Private Tab, Reopen Closed
    /// Tab and Archived Tabs live there and in the switcher, not in the page sheet
    /// (docs/decisions.md, "The page sheet, simplified").
    func pickInTabsMenu(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        openTabsMenu(file: file, line: line)
        let item = buttons[identifier].firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3), "\"\(identifier)\" is in the tabs menu", file: file, line: line)
        item.tap()
    }

    /// An item of the menu on screen, scrolled to where the menu is taller than the screen gives it
    /// (the largest text sizes, a phone on its side). Fails when scrolling does not reach it.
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
            // The menu's end: the drag moved nothing, so the item sits where the menu can show it.
            if before != .null, item.exists, item.frame == before { break }
        }
        print("MENUREACH \(item.identifier): item \(item.frame), list \(menuList.exists ? menuList.frame : .null), window \(windowFrame)")
        XCTAssertTrue(item.exists && item.isHittable, "scrolling the menu reaches the item", file: file, line: line)
        return item
    }

    /// `item` is hittable and clear of the menu's bottom edge. `isHittable` alone passes an item
    /// that edge cuts: on an iPhone mini on its side one drag left Close All (y 335 to 377 in a
    /// 375-pt window) half under the menu's edge at about 354, and the tap at its middle fell
    /// just outside the menu and closed it. The menu's list reports no visible frame (its frame
    /// runs past the window), so the measure is the window's bottom less the menu's margin there.
    private func wholeInMenu(_ item: XCUIElement) -> Bool {
        guard item.exists, item.isHittable else { return false }
        let window = windowFrame
        // A menu that fits needs no drag, and a drag there slides along its items and picks the one
        // it lifts on. Its list lies whole in the window, with the item in it. On an iPhone with a
        // Home button that menu ends closer to the bottom than the margin below (iPhone SE, where
        // the drags picked New Private Tab, 2026-12-27).
        let list = menuList
        if list.exists, window.contains(list.frame), list.frame.contains(item.frame) { return true }
        return item.frame.minY >= window.minY && item.frame.maxY <= window.maxY - Self.menuBottomMargin
    }

    /// The list of the tabs menu on screen: the one that holds New Tab.
    private var menuList: XCUIElement {
        collectionViews.containing(.button, identifier: "menu.newTab").firstMatch
    }

    /// The menu's distance from the window's bottom on a phone on its side (21 pt, the bottom safe
    /// area), and a little more.
    private static let menuBottomMargin: CGFloat = 24

    /// Closes Site Settings' menu, which leaves the page sheet it opened from on screen: a tap by
    /// the window's leading edge, near its top. The menu reaches the top edge in the middle on a
    /// small phone on its side, and higher up the status bar and the Dynamic Island take the tap.
    func closeSiteSettings(file: StaticString = #filePath, line: UInt = #line) {
        let item = buttons["menu.zoomOut"].firstMatch
        guard item.exists else { return }
        if chromeOnTop { tapOutsideOverlay() } else { tapInWindow(CGVector(dx: 0.04, dy: 0.1)) }
        XCTAssertTrue(item.waitForNonExistence(timeout: 3), "Site Settings closed", file: file, line: line)
    }

    /// Closes the page sheet: a tap on the page outside it, or a swipe down where the sheet leaves
    /// no page to tap (the largest text sizes on a small phone).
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

    /// Opens the page sheet's Site Settings (More, then Site Settings): Zoom, Hide Distracting
    /// Items and the site's other remembered choices are in it.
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

    /// Settings > Tab Layout > `choice`, then Done, where Tab Layout applies (a wide window).
    /// Settings shows its rows disabled until the stored settings are read (`SettingsModel.load`,
    /// off the main thread, so a save never writes defaults over them); on a loaded test Mac that
    /// read took seconds and a check made the moment the row appeared saw it off (Wide plan,
    /// 2026-12-10). The row being off for good is a different thing, and says so: its footer
    /// ("too narrow") shows. So: no footer, then the row turns on once the read is in.
    func chooseTabLayout(_ choice: String, file: StaticString = #filePath, line: UInt = #line) {
        // Beside the sidebar the bar has no More: the sidebar's footer has it (2026-12-01).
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
