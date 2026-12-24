import XCTest

/// The update intro (docs/research/update-intro.md) and the intro's Messages step
/// (messages-placement.md §7), with screenshots of each state for the lead to read.
/// `-PlainShowUpdateIntro` makes it due whatever the keys say; the splash must play, since an
/// update intro comes in only as a launch splash ends.
@MainActor
final class UpdateIntroTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launchUpdate(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainSplash"] + extra
        app.launch()
        return app
    }

    /// Whether `button` is drawn as a person sees it: its fill against the paper just above it,
    /// the same in two shots in a row. Light or dark, the button's fill is far from the paper.
    private func waitUntilDrawn(_ button: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 5) -> Bool {
        let window = app.windows.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var last: Double?
        repeat {
            let frame = button.frame, windowFrame = window.frame
            let fill = CGRect(x: frame.minX + 10, y: frame.midY - 3, width: 10, height: 6)
            let paper = CGRect(x: frame.minX + 10, y: frame.minY - 10, width: 10, height: 6)
            func luminance(_ region: CGRect) -> Double {
                let c = HelpPlaceDriver.look(of: region, in: window, frame: windowFrame).color
                return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
            }
            let contrast = abs(luminance(fill) - luminance(paper))
            if contrast > 0.5, let last, abs(contrast - last) < 0.02 { return true }
            last = contrast
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }

    /// Every screen (the Duo's open state shows on its inner screen, not the main one).
    private func shot(_ name: String) {
        let screens = XCUIScreen.screens
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private var tag: String { ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "light" }

    private func assertSearchFieldFocused(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5), "no search field", file: file, line: line)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "keyboard is not up after the update intro", file: file, line: line)
        XCTAssertTrue(field.hasKeyboardFocus, "search field is not first responder", file: file, line: line)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "the update intro is still up", file: file, line: line)
    }

    /// The Packages slide's Done, once a person could see it: the slide's parts arrive one after
    /// another (`Entrance`), and an undrawn button takes no touch.
    private func tapDone(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let done = app.buttons["updateIntroDone"]
        XCTAssertTrue(done.waitFor(timeout: 5), "no Done on the slide", file: file, line: line)
        XCTAssertTrue(done.waitForStableFrame(), "Done came to rest", file: file, line: line)
        pause(0.8)
        done.tap()
    }

    /// Packages' intro (after Messages', shown here with its fixture): one informational slide
    /// with "New in Plain", no Skip and no buttons of its own; its demo plays (the glyph fills in,
    /// the saved package rises in), and Done ends in the focused search, keyboard up. Two shots
    /// apart prove the demo moves.
    func testPackagesDoneEndsInTheSearch() {
        let app = launchUpdate(["-PlainUpdateIntroFixture", "packages"])
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 10), "the update intro did not show")
        XCTAssertTrue(app.descendants(matching: .any)["intro.packages"].exists, "the Packages slide is not the one shown")
        XCTAssertFalse(app.buttons["introSkip"].exists, "one slide has no Skip")
        XCTAssertFalse(app.buttons["introNotNow"].exists, "an informational slide has no Not Now")
        XCTAssertTrue(app.descendants(matching: .any)["introPackagesDemo"].exists, "the demo is not on the slide")
        pause(0.6)
        shot("update-packages-start-\(tag)")
        pause(3)
        shot("update-packages-\(tag)")
        tapDone(app)
        assertSearchFieldFocused(app)
        pause(0.8)
        shot("update-closed-\(tag)")
    }

    /// Hiding the controls: one informational slide, closed by Done.
    func testFramelessDoneEndsInTheSearch() {
        let app = launchUpdate(["-PlainUpdateIntroFixture", "frameless"])
        XCTAssertTrue(app.descendants(matching: .any)["intro.frameless"].firstMatch.waitFor(timeout: 10), "the update intro did not show")
        XCTAssertFalse(app.buttons["introSkip"].exists || app.buttons["introNotNow"].exists, "Done is the one way out")
        pause(1.5)
        shot("update-frameless-\(tag)")
        tapDone(app)
        assertSearchFieldFocused(app)
    }

    /// One slide: "New in Plain", no Skip; Not Now ends in the focused search, keyboard up.
    func testMessagesNotNowEndsInTheSearch() {
        let app = launchUpdate()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 10), "the update intro did not show")
        XCTAssertFalse(app.buttons["introSkip"].exists, "one slide has no Skip")
        XCTAssertTrue(app.buttons["introMessagesApple"].exists)
        XCTAssertFalse(app.buttons["introMessagesPasskey"].exists, "Apple is the only way in")
        pause(1.2)
        shot("update-messages-\(tag)")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
        pause(0.8)
        shot("update-closed-\(tag)")
    }

    /// Continue with Apple starts the sign-in and the step stays. An isolated run talks to the
    /// dev server, so what follows the tap depends on it: the server answers and the system's
    /// Apple sheet comes up over the step (the button busy under it), or it is out of reach and
    /// the step says Messages can't be reached. Either way the step and its Not Now stay.
    func testContinueWithAppleStartsTheSignIn() {
        let app = launchUpdate()
        let apple = app.buttons["introMessagesApple"]
        XCTAssertTrue(apple.waitFor(timeout: 10))
        // The step's parts arrive one after another, each after a short delay (`Entrance`): the
        // button exists, and its frame already stands still, while it is not drawn yet. Undrawn
        // (opacity 0), UIKit gives it no touch, so a tap then starts nothing (probed 2026-12-16:
        // a tap lands from the first visible frame on). Tap once a person could see it.
        XCTAssertTrue(apple.waitForStableFrame(), "Continue with Apple came to rest")
        XCTAssertTrue(waitUntilDrawn(apple, in: app), "Continue with Apple was drawn")
        apple.tap()
        let line = app.staticTexts["introMessagesLine"]
        let started = NSPredicate { _, _ in line.exists || (apple.value as? String) == "In progress" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: started, object: nil)], timeout: 8), .completed,
                       "the tap neither started the sign-in nor said Messages can't be reached")
        pause(0.6)
        shot("update-messages-line-\(tag)")
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].exists, "the step stays")
        XCTAssertTrue(app.buttons["introNotNow"].exists)
        // The system's alert (the simulator has no Apple Account) is SpringBoard's and outlives
        // the app: closed here, or it sits over the next test's launch.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let close = springboard.alerts.buttons["Close"].exists ? springboard.alerts.buttons["Close"] : springboard.buttons["Close"]
        if close.waitFor(timeout: 5) {
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5), "the system's sign-in alert stayed")
        }
        app.terminate()
    }

    /// Two slides (a fixture): the rings and Skip on the first, Next to the second, no Skip on
    /// the last; its own Not Now ends it.
    func testTwoSlideFixture() {
        let app = launchUpdate(["-PlainUpdateIntroFixture", "two"])
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 10))
        XCTAssertTrue(app.buttons["introSkip"].exists, "Skip between slides")
        pause(1.2)
        shot("update-fixture-first-\(tag)")
        app.buttons["introNext"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5))
        pause(1.2)
        XCTAssertFalse(app.buttons["introSkip"].exists, "no Skip on the last slide")
        shot("update-fixture-last-\(tag)")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
    }

    /// One informational slide: Done closes it.
    func testOneSlideFixtureDone() {
        let app = launchUpdate(["-PlainUpdateIntroFixture", "one"])
        let done = app.buttons["updateIntroDone"]
        XCTAssertTrue(done.waitFor(timeout: 10))
        pause(1.2)
        shot("update-fixture-one-\(tag)")
        done.tap()
        assertSearchFieldFocused(app)
    }

    /// The build before: a page left open (no splash, so no update intro).
    private func leaveAPage(_ server: TestServer, _ arguments: [String]) {
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainResetStore"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/launch") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].waitFor(timeout: 10))
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs and launch picture on leaving; nothing shows that from outside.
        pause(3)
        app.terminate()
    }

    /// A double tap on the last tab's page during the splash: the splash keeps the first, the
    /// second reaches the page and starts nothing, so the intro still comes in over the page.
    func testADoubleTapOnThePageDuringTheSplashStillShowsIt() throws {
        let server = try startTestServer()
        let arguments = ["-PlainTestStore", "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro"]
        leaveAPage(server, arguments)
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplash", "-PlainSplashHold", "20"]
        app.launch()
        pause(1.5)
        app.windowPoint(CGVector(dx: 0.5, dy: 0.45)).doubleTap()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 5), "a double tap that started nothing deferred the update intro")
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].waitFor(timeout: 10))
        XCTAssertFalse(app.keyboards.firstMatch.exists, "a keyboard over the last tab")
    }

    /// The first cold launch after an update shows it even when the launch reopens the last tab
    /// (owner, 2026-12-07): the page waits behind it, and closing it returns to the page as it
    /// was, the bar resting with no keyboard. The real keys and check decide
    /// (`-PlainRespectUpdateIntroSeen`), so a later launch never shows it again.
    func testShowsOverTheLastTabAndClosesToThePage() throws {
        let server = try startTestServer()
        let arguments = ["-PlainTestStore", "-PlainIntroSeen", "YES", "-PlainRespectUpdateIntroSeen"]
        leaveAPage(server, arguments)

        // The update's first cold launch opens the last tab, under the intro.
        var app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplash"]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 15), "the update intro did not show over the last tab")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "a keyboard over the update intro")
        pause(1.2)
        shot("update-over-last-tab-\(tag)")
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5), "the update intro stayed")
        pause(0.8)
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].waitFor(timeout: 10), "the page is not back")
        XCTAssertEqual(app.buttons["addressPill"].firstMatch.addressShown, "http://" + server.address("/launch"))
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the last tab comes back with the bar resting, no keyboard")
        let field = app.textFields["searchField"]
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the search took focus over the last tab")
        shot("update-over-last-tab-closed-\(tag)")
        app.terminate()

        // Never twice: the next cold launch shows the next intro (Packages', declared after
        // Messages'), not Messages' again; it closes to the page too.
        app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplash"]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 15), "the next intro did not show")
        XCTAssertTrue(app.descendants(matching: .any)["introPackagesDemo"].firstMatch.waitFor(timeout: 5), "the next intro is Packages'")
        XCTAssertFalse(app.descendants(matching: .any)["introMessagesLine"].firstMatch.exists, "Messages' intro showed a second time")
        tapDone(app)
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5), "the update intro stayed")
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].waitFor(timeout: 10), "the page is not back")
        app.terminate()

        // Then the setup they lack (here the account; the default page is off in test runs).
        app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplash"]
        app.launch()
        XCTAssertTrue(app.staticTexts["introSetup"].waitFor(timeout: 15), "the setup intro did not show")
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5))
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "setup is not news")
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.staticTexts["introSetup"].waitForNonExistence(timeout: 5), "the setup intro stayed")
        app.terminate()

        // Then the news after it: hiding the controls.
        app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplash"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["intro.frameless"].firstMatch.waitFor(timeout: 15), "the next intro is not frameless's")
        tapDone(app)
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5), "the update intro stayed")
        app.terminate()

        // And then none: the launch after shows the page alone.
        app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplash"]
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 10), "the splash did not end")
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists || app.staticTexts["introSetup"].exists, "an update intro showed a second time")
    }

    /// Someone signed in to Messages updates (owner bug, build 2612191241): Messages' check
    /// answers "not needed" (`-PlainUpdateIntroSignedIn`), and the same first cold launch falls
    /// through to Packages' intro. The real keys and checks decide (`-PlainRespectUpdateIntroSeen`).
    /// Done; the next launch shows neither again.
    func testASignedInUpdaterSeesPackagesOnTheFirstLaunch() {
        let arguments = ["-PlainTestStore", "-PlainIntroSeen", "YES", "-PlainRespectUpdateIntroSeen", "-PlainUpdateIntroSignedIn", "-PlainSplash"]
        var app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 15), "no update intro on the update's first launch")
        XCTAssertTrue(app.descendants(matching: .any)["introPackagesDemo"].firstMatch.waitFor(timeout: 5), "the intro is not Packages'")
        XCTAssertFalse(app.descendants(matching: .any)["introMessagesLine"].firstMatch.exists, "Messages' intro showed to someone signed in")
        pause(1.2)
        shot("update-signed-in-packages-\(tag)")
        tapDone(app)
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5), "the update intro stayed")
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 10), "the splash did not end")
        pause(2)
        XCTAssertFalse(app.descendants(matching: .any)["introPackagesDemo"].exists || app.buttons["introMessagesApple"].exists, "an update intro showed a second time")
    }

    /// A new install (owner, 2026-12-19): onboarding, and never an update intro, in that launch
    /// or the next. Skip ends onboarding; the update intros' real keys and checks decide.
    func testANewUserGetsOnboardingAndNoUpdateIntro() {
        let arguments = ["-PlainTestStore", "-PlainRespectIntroSeen", "-PlainRespectUpdateIntroSeen", "-PlainSplash"]
        var app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainResetStore"]
        app.launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 15), "a new install did not get onboarding")
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "an update intro before onboarding")
        skip.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 8))
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "an update intro in onboarding's launch")
        leaveAndReturn(app)
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "an update intro on a return after onboarding")
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 10), "the splash did not end")
        pause(2)
        XCTAssertFalse(app.buttons["introSkip"].exists, "onboarding showed twice")
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists || app.staticTexts["introSetup"].exists, "a new user met an update intro")
        leaveAndReturn(app)
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists || app.staticTexts["introSetup"].exists, "a new user met an update intro on a return")
    }

    /// An existing tester who lacks both: the default page, then the account page, once. The keys
    /// say the earlier intros are over (`-PlainUpdateIntroNewest`); the real check decides.
    func testTheSetupIntroShowsBothPagesOnce() {
        let arguments = ["-PlainTestStore", "-PlainIntroSeen", "YES", "-PlainRespectUpdateIntroSeen", "-PlainUpdateIntroNewest", "3",
                         "-PlainForceDefaultBrowserPrompts", "-PlainDefaultBrowserAnswer", "default", "-PlainSplash"]
        var app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 15), "the default page did not show")
        XCTAssertTrue(app.staticTexts["introSetup"].exists)
        XCTAssertFalse(app.buttons["introSkip"].exists, "Not Now is the way on")
        pause(1.2)
        shot("update-setup-default-\(tag)")
        app.buttons["introSetDefault"].tap()
        app.leaveForSettingsAndReturn()
        XCTAssertTrue(app.buttons["introNext"].waitFor(timeout: 5), "the answer did not come")
        app.buttons["introNext"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5), "the account page did not follow")
        pause(1.2)
        shot("update-setup-account-\(tag)")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 10), "the splash did not end")
        pause(2)
        XCTAssertFalse(app.staticTexts["introSetup"].exists, "the setup intro showed a second time")
    }

    /// Goes to the Home Screen and comes back: a return to a suspended Plain, not a launch.
    private func leaveAndReturn(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "Plain did not go to the background")
        pause(1)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }

    /// The real update path, from the keys real code writes (owner bug, builds 2612191241 and
    /// 2612191358): a launch meets Messages' intro (its real check) and Not Now spends it, as an
    /// earlier build did for the owner. The next cold launch, the update's first, is cut short
    /// during the splash; the return to Plain shows Packages' intro, once. Later returns show
    /// nothing, and a cold launch neither of them. `-PlainRespectUpdateIntroSeen`: the real keys and checks decide.
    func testACutShortFirstLaunchShowsPackagesOnTheReturnOnce() {
        let arguments = ["-PlainTestStore", "-PlainIntroSeen", "YES", "-PlainRespectUpdateIntroSeen", "-PlainSplash"]
        var app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 15), "no Messages intro for an updater")
        XCTAssertTrue(app.buttons["introMessagesApple"].exists, "the first intro is not Messages'")
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5))
        app.terminate()

        // The update's first launch, cut short while the splash plays.
        app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainSplashHold", "20"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "the intro came before the splash ended")
        leaveAndReturn(app)
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 8), "the return did not show the cut-short intro")
        XCTAssertTrue(app.descendants(matching: .any)["introPackagesDemo"].firstMatch.waitFor(timeout: 5), "the intro is not Packages'")
        pause(1.2)
        shot("update-return-packages-\(tag)")
        tapDone(app)
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForNonExistence(timeout: 5), "the update intro stayed")
        leaveAndReturn(app)
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "an update intro showed twice in one process")
        app.terminate()

        // A later cold launch (or a further update) with nothing left to set up: neither again.
        app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainUpdateIntroSignedIn"]
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 10), "the splash did not end")
        pause(2)
        leaveAndReturn(app)
        pause(2)
        XCTAssertFalse(app.descendants(matching: .any)["introPackagesDemo"].exists || app.buttons["introMessagesApple"].exists, "an update intro showed a second time")
    }

    /// The splash keeps the touch that ends it, so that touch starts nothing: the intro still
    /// comes in as the splash goes, and closes to the untouched search.
    func testATouchDuringTheSplashStillShowsIt() {
        let app = launchUpdate(["-PlainSplashHold", "20"])
        pause(1)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "the update intro came before the splash ended")
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.5))
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 3))
        XCTAssertEqual((report.value as? String)?.hasPrefix("skipped"), true)
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 5), "a touch during the splash deferred the update intro")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
    }

    /// No splash, no update intro: it only comes in as a splash ends.
    func testNoSplashNoUpdateIntro() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists)
    }

    /// Onboarding's Messages step: Not Now goes on (here it is the last step, so the intro ends).
    func testOnboardingMessagesStep() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages"]
        app.launch()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 15), "the Messages step did not show")
        XCTAssertFalse(app.buttons["introSkip"].exists, "the tour is over: Not Now is the way on")
        pause(1.2)
        shot("onboarding-messages-\(tag)")
        app.buttons["introNotNow"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 8))
    }
}
