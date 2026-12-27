import AVFAudio
import PerfSignposts
import UIKit
import XCTest

/// The device pass at the end of a release (docs/device-matrix.md, "Device pass"), the parts a UI test can
/// prove, on the test iPhone. Release build. Made-up data and local pages only. Each prints `DEVICEPASS` lines.
@MainActor
final class DevicePassTests: XCTestCase {
    private var server: TestServer!
    private var misses: [String] = []

    override func setUp() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("the device pass runs on the test iPhone")
        #endif
        continueAfterFailure = false
    }

    private func say(_ line: String) { print("DEVICEPASS \(line)") }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static var heat: String {
        let process = ProcessInfo.processInfo
        return ["nominal", "fair", "serious", "critical"][min(3, process.thermalState.rawValue)] + (process.isLowPowerModeEnabled ? " low-power" : "")
    }

    /// The phone's own state, and how long a fixed piece of arithmetic takes: the same phone, slowed or not.
    func testPhoneState() {
        var times: [Double] = []
        for _ in 0..<10 {
            let start = Date()
            var x: UInt64 = 88_172_645
            for _ in 0..<40_000_000 { x ^= x << 13; x ^= x >> 7; x ^= x << 17 }
            times.append(Date().timeIntervalSince(start) * 1000 + (x == 0 ? 1 : 0))
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        say("state thermal \(Self.heat) battery \(UIDevice.current.batteryLevel) charging \(UIDevice.current.batteryState.rawValue) work ms \(times.map { Int($0) })")
    }

    // MARK: 20 cold launches

    /// 20 cold launches with the splash, each left by Home: every fourth as soon as the opening shows (then
    /// brought back), the others after 3 s in use. A launch that crashes, or does not take a key, fails.
    func testTwentyColdLaunches() throws {
        executionTimeAllowance = 600
        var app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.waitForStoreReady())
        app.terminate()
        var early = 0
        for n in 1...20 {
            app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainTestStore", "-PlainSplash"]
            let start = Date()
            app.launch()
            let launched = Date().timeIntervalSince(start)
            let leavesEarly = n % 4 == 0
            if leavesEarly {
                XCUIDevice.shared.press(.home)
                XCTAssertTrue(app.waitForBackground(timeout: 10), "launch \(n): it left")
                pause(1.5)
                XCTAssertNotEqual(app.state, .notRunning, "launch \(n): gone after it was left in the opening")
                app.activate()
            }
            XCTAssertTrue(app.waitForFirstScreen(timeout: 10), "launch \(n): no first screen")
            let field = app.textFields["searchField"]
            XCTAssertTrue(waitUntil(timeout: 10) { field.exists && field.hasKeyboardFocus }, "launch \(n): the field has no keys")
            let ready = Date().timeIntervalSince(start)
            let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
            let ending = report.waitFor(timeout: 8) ? report.value as? String ?? "" : "none"
            if leavesEarly, ending.hasPrefix("left") { early += 1 }
            field.typeText("a")
            XCTAssertTrue(waitUntil(timeout: 5) { (field.value as? String)?.hasPrefix("a") == true }, "launch \(n): no key was taken")
            pause(leavesEarly ? 0.5 : 3)
            XCTAssertEqual(app.state, .runningForeground, "launch \(n)")
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.waitForBackground(timeout: 10), "launch \(n): it left")
            pause(1)
            XCTAssertNotEqual(app.state, .notRunning, "launch \(n): gone after it was left")
            app.terminate()
            say(String(format: "launch %d early=%@ launch()=%.2f s field=%.2f s splash=%@", n, "\(leavesEarly)", launched, ready, ending))
        }
        say("launches 20, left in the opening \(early) of 5, thermal \(Self.heat)")
    }

    // MARK: 10 minutes

    /// Ten minutes of use. The same scroll is measured three times before and three times after, in a new tab.
    func testTenMinuteSession() throws {
        executionTimeAllowance = 900
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "gallery"]
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read", timeout: 20)
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitFor(timeout: 5))
        pause(1)
        let options = XCTMeasureOptions()
        // The first run of the block is thrown away by XCTest.
        options.iterationCount = 6
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        var run = 0
        say("session begins thermal \(Self.heat)")
        measure(metrics: [XCTHitchMetric(application: app), XCTMemoryMetric(application: app), XCTCPUMetric(application: app)], options: options) {
            if run == 4 { session(app, seconds: 600) }
            run += 1
            let page = app.webViews.firstMatch
            startMeasuring()
            for _ in 0..<3 { page.swipeUp(velocity: .fast) }
            for _ in 0..<3 { page.swipeDown(velocity: .fast) }
            stopMeasuring()
        }
        say("session over thermal \(Self.heat) state \(app.state.rawValue) misses \(misses.count): \(misses.joined(separator: " | "))")
        shot("session-end")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertLessThan(misses.count, 10, "\(misses)")
    }

    /// Memory after every further 100 seconds of the same use: level, or climbing.
    func testMemoryOverTheSession() throws {
        executionTimeAllowance = 900
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "gallery"]
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read", timeout: 20)
        let options = XCTMeasureOptions()
        options.iterationCount = 6
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [XCTMemoryMetric(application: app)], options: options) {
            session(app, seconds: 85)
            let page = app.webViews.firstMatch
            startMeasuring()
            page.swipeUp(velocity: .fast)
            page.swipeDown(velocity: .fast)
            stopMeasuring()
        }
        say("memory session over thermal \(Self.heat) misses \(misses.count)")
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func check(_ what: String, _ ok: Bool) {
        guard !ok else { return }
        misses.append(what)
        say("miss \(what)")
        shot("miss-\(misses.count)")
    }

    private func newTab(_ app: XCUIApplication, _ path: String, _ text: String) {
        app.openTabsMenu()
        let item = app.buttons["menu.newTab"].firstMatch
        guard item.waitFor(timeout: 4) else { return check("no New Tab", false) }
        item.tap()
        let field = app.textFields["searchField"]
        guard waitUntil(timeout: 5, { field.exists && field.hasKeyboardFocus }) else { return check("no field in a new tab", false) }
        field.typeText(server.address(path) + "\n")
        check("page \(path)", app.webViews.staticTexts[text].firstMatch.waitFor(timeout: 10))
        pause(0.6)
    }

    private func session(_ app: XCUIApplication, seconds: TimeInterval) {
        let start = Date()
        var cycle = 0, opened = 0, closed = 0, switched = 0, frameless = 0, chats = 0, tabs = 1
        let pages = [("/long", "Long Read"), ("/a", "Page A"), ("/article", "The Quiet Page"), ("/tab3", "Tab 3"), ("/b", "Page B")]
        while Date().timeIntervalSince(start) < seconds, app.state == .runningForeground {
            cycle += 1
            let next = pages[cycle % pages.count]
            newTab(app, next.0, next.1)
            opened += 1; tabs += 1
            let page = app.webViews.firstMatch
            for _ in 0..<3 { page.swipeUp(velocity: .fast) }
            page.swipeDown(velocity: .fast)
            pause(0.5)
            // The bar is small or away after a scroll: a move down brings it back.
            page.swipeDown(velocity: .slow)
            pause(0.7)
            let pill = app.buttons["addressPill"].firstMatch
            if pill.exists, pill.isHittable {
                pill.swipeRight(velocity: .fast); pause(0.9)
                pill.swipeLeft(velocity: .fast); pause(0.9)
                switched += 2
            } else { check("no bar to swipe", false) }
            app.openSwitcherDirectly(phoneBar: true)
            pause(1.2)
            let gallery = app.scrollViews["tabGallery"]
            if gallery.waitFor(timeout: 3) {
                gallery.swipeDown(velocity: .fast); pause(0.5)
                let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard").allElementsBoundByIndex.filter(\.isHittable)
                if let card = cards.first { card.tap(); switched += 1 } else { check("no card", false); app.buttons["galleryDone"].tap() }
                check("the switcher closes", gallery.waitForNonExistence(timeout: 4))
                pause(0.6)
            } else { check("no switcher", false) }
            if cycle % 2 == 0 { framelessRound(app) { frameless += 1 } }
            if cycle % 2 == 1 { chatRound(app) { chats += 1 } }
            while tabs > 6 {
                app.openTabsMenu()
                let close = app.buttons["menu.closeTab"].firstMatch
                guard close.waitFor(timeout: 4) else { check("no Close Tab", false); break }
                close.tap()
                pause(1)
                tabs -= 1; closed += 1
            }
            say(String(format: "cycle %d at %.0f s thermal %@ tabs %@", cycle, Date().timeIntervalSince(start), Self.heat, app.barTabCount()))
        }
        say("did cycles \(cycle) opened \(opened) closed \(closed) switched \(switched) frameless \(frameless) chats \(chats)")
        XCTAssertEqual(app.state, .runningForeground, "Plain is gone")
        newTab(app, "/long", "Long Read")
        pause(2)
    }

    private func barShows(_ app: XCUIApplication) -> Bool {
        let pill = app.buttons["addressPill"].firstMatch
        guard pill.exists else { return false }
        let frame = pill.frame
        guard app.windows.firstMatch.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return false }
        return pill.isHittable
    }

    /// The address pushed off the bottom edge, a scroll with nothing but the page, and a tap on the edge.
    private func framelessRound(_ app: XCUIApplication, done: () -> Void) {
        guard barShows(app) else { return check("no bar to push", false) }
        let window = app.windows.firstMatch, pill = app.buttons["addressPill"].firstMatch
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let way = min(44, window.frame.maxY - pill.frame.midY - 2)
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: way)), withVelocity: 120, thenHoldForDuration: 0.3)
        guard waitUntil(timeout: 4, { !barShows(app) }) else { return check("frameless in", false) }
        pause(1)
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        pause(1)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 1)).withOffset(CGVector(dx: 0, dy: -36)).tap()
        guard waitUntil(timeout: 5, { barShows(app) }) else { return check("frameless out", false) }
        pause(0.8)
        done()
    }

    /// The made-up group with 3,000 items: its messages, its gallery, and back to the page.
    private func chatRound(_ app: XCUIApplication, done: () -> Void) {
        let button = app.buttons["bar.messages"].firstMatch
        guard button.waitFor(timeout: 4) else { return check("no Messages button", false) }
        button.tap()
        let chat = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["messages.pinned", "messages.row"]))
            .matching(NSPredicate(format: "label BEGINSWITH 'Trail'")).firstMatch
        let history = app.descendants(matching: .any)["chat.messages"].firstMatch
        if !history.exists {
            guard chat.waitFor(timeout: 8) else { check("no Trail Crew", false); return leaveMessages(app) }
            pause(0.5)
            chat.tap()
        }
        guard history.waitFor(timeout: 10) else { check("no chat", false); return leaveMessages(app) }
        for _ in 0..<2 { history.swipeDown(velocity: .fast) }
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        if title.waitFor(timeout: 4) {
            title.tap()
            let info = app.descendants(matching: .any)["chat.info.list"].firstMatch
            if info.waitFor(timeout: 8) {
                for _ in 0..<4 { info.swipeUp(velocity: .fast) }
                info.swipeDown(velocity: .fast)
                pause(0.5)
                let close = app.buttons["chat.info.done"].firstMatch.exists ? app.buttons["chat.info.done"].firstMatch : app.buttons["Done"].firstMatch
                if close.exists, close.isHittable { close.tap() } else {
                    let back = app.navigationBars.buttons.firstMatch
                    if back.exists { back.tap() }
                }
                pause(1)
            } else { check("no Info", false) }
        }
        leaveMessages(app)
        if app.buttons["addressPill"].firstMatch.waitFor(timeout: 5) { done() } else { check("Messages did not close", false) }
    }

    private func leaveMessages(_ app: XCUIApplication) {
        let done = app.buttons["messages.done"].firstMatch, back = app.buttons["chat.back"].firstMatch
        for _ in 0..<3 where !(done.exists && done.isHittable) {
            if back.exists, back.isHittable { back.tap() }
            pause(0.8)
        }
        if done.exists, done.isHittable { done.tap() }
        pause(1)
    }

    // MARK: Memory pressure

    /// Heavy tabs until iOS ends pages' processes or warns; then the first tabs again: their page, never a blank one.
    func testManyHeavyTabs() throws {
        executionTimeAllowance = 780
        server = try startTestServer()
        let megabytes = 900, most = 14
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDeviceProbe", "-PlainOpen", "http://" + server.address("/heavy-tab1-\(megabytes)")]
        app.launch()
        let holding = app.webViews.staticTexts["Holding \(megabytes) MB"].firstMatch
        XCTAssertTrue(holding.waitFor(timeout: 40), "the first page")
        var last = 1
        for n in 2...most {
            app.openTabsMenu()
            let item = app.buttons["menu.newTab"].firstMatch
            XCTAssertTrue(item.waitFor(timeout: 5))
            item.tap()
            app.go(to: server.address("/heavy-tab\(n)-\(megabytes)"), heading: "Heavy \(n)", timeout: 25)
            let full = holding.waitFor(timeout: 40)
            last = n
            let text = probeText(app)
            let ended = text.filter { $0.hasPrefix("ended") }, warned = text.filter { $0 == "memoryWarning" }.count
            say("tab \(n) holds=\(full) ended=\(ended.count) warnings=\(warned)")
            XCTAssertEqual(app.state, .runningForeground)
            if ended.count >= 3, n >= 8 { break }
        }
        shot("heavy-last")
        say("before going back: \(probeText(app).joined(separator: "; "))")
        for n in 1...3 {
            app.openSwitcher()
            let gallery = app.scrollViews["tabGallery"].firstMatch
            XCTAssertTrue(gallery.waitFor(timeout: 5))
            let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Plain Heavy \(n),")).firstMatch
            let loose = gallery.descendants(matching: .any).matching(identifier: "tabCard")
                .matching(NSPredicate(format: "label MATCHES %@", "Plain Heavy \(n)([^0-9].*)?")).firstMatch
            // The phone's cards lie side by side, the first tabs to the left, and those left of the front one lie
            // under it: a card is tapped by its left edge, once that edge is clear of the pile.
            let found = loose.exists && !card.exists ? loose : card
            func isClear() -> Bool { found.exists && (40...330).contains(found.frame.minX) }
            for _ in 0..<14 where !isClear() {
                if n == 1 { gallery.swipeRight(velocity: .fast) } else { gallery.swipeLeft(velocity: .slow) }
                pause(1)
            }
            XCTAssertTrue(isClear(), "card \(n) of \(last)")
            let start = Date()
            found.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 30, dy: 0)).tap()
            let heading = app.webViews.staticTexts["Heavy \(n)"].firstMatch
            let came = heading.waitFor(timeout: 25)
            let took = Date().timeIntervalSince(start)
            let load = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Load '")).firstMatch
            say(String(format: "back to %d came=%@ in %.1f s %@", n, "\(came)", took, load.exists ? load.label : "no load"))
            XCTAssertTrue(came, "tab \(n) is blank")
            _ = holding.waitFor(timeout: 40)
            pause(1)
            shot("heavy-back-\(n)")
        }
        say("after: \(probeText(app).joined(separator: "; ")) thermal \(Self.heat)")
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func probeText(_ app: XCUIApplication) -> [String] {
        let value = app.descendants(matching: .any)["deviceProbe"].firstMatch.value as? String ?? "no probe"
        return value.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    // MARK: 120 Hz

    /// Run it with the test plan's screen capture set to screenshots: XCTest's own screen recording takes a frame
    /// from the screen every 100 ms while the sticker falls, and the numbers read as 111 frames a second.
    func testStickerAndBarSwipeFrames() throws {
        executionTimeAllowance = 400
        server = try startTestServer()
        say("low power \(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal \(Self.heat)")
        // The notice: ages, then its glue fails and it falls.
        var app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainDeviceProbe", "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard", "-PlainInAppNotices", "-PlainStickerSeed", "11",
            "-PlainStickerProbe", "-PlainOpen", "http://" + server.address("/article"),
        ]
        app.launch()
        pause(6)
        let card = app.descendants(matching: .any)["inAppNotice"].firstMatch
        for n in 1...5 {
            Self.post(4)
            XCTAssertTrue(card.waitForExistence(timeout: 5), "notice \(n)")
            pause(9)
            XCTAssertTrue(card.waitForNonExistence(timeout: 8), "notice \(n) left by itself")
            pause(2)
        }
        for line in probeText(app) { say("sticker \(line)") }
        app.terminate()

        app = XCUIApplication.introSeen()
        let pages = ["/a", "/long"].map { "http://" + server.address($0) }.joined(separator: ",")
        app.launchArguments += ["-PlainDeviceProbe", "-PlainOpen", pages]
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].firstMatch.waitFor(timeout: 20))
        pause(2)
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 5))
        for n in 1...20 {
            if n % 2 == 1 { pill.swipeRight(velocity: .fast) } else { pill.swipeLeft(velocity: .fast) }
            pause(1.3)
        }
        for line in probeText(app) { say("swipe \(line)") }
        say("thermal \(Self.heat)")
    }

    nonisolated private static func post(_ n: Int) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.inAppNotice.\(n)" as CFString), nil, nil, true
        )
    }

    // MARK: Sound

    private var othersPlay: Bool { AVAudioSession.sharedInstance().isOtherAudioPlaying }

    /// A video's sound, as this other app hears it from the system: on while it plays, off when the person leaves
    /// Plain, and off when the tab closes. The page's own word stands beside it.
    func testAVideosSoundStops() throws {
        executionTimeAllowance = 200
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainOpen", "http://" + server.address("/video")]
        app.launch()
        XCTAssertTrue(app.webViews.buttons["Play Video"].firstMatch.waitFor(timeout: 20))
        say("sound before \(othersPlay)")
        XCTAssertFalse(othersPlay, "something else plays: nothing can be told")
        let play = app.webViews.buttons["Play Video"].firstMatch
        for _ in 0..<4 where !play.isHittable { app.webViews.firstMatch.swipeUp(velocity: .slow) }
        pause(1.5)
        play.tap()
        let on = waitUntil(timeout: 8) { othersPlay }
        say("sound while the video plays \(on)")
        shot("video-plays")
        XCTAssertTrue(on, "the system sees no sound from the video")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.waitForBackground())
        let offAway = waitUntil(timeout: 8) { !othersPlay }
        say("sound off after leaving Plain \(offAway)")
        shot("video-left")
        app.activate()
        pause(2)
        say("sound after coming back \(othersPlay)")
        if !othersPlay {
            for _ in 0..<4 where !play.isHittable { app.webViews.firstMatch.swipeUp(velocity: .slow) }
            play.tap()
        }
        XCTAssertTrue(waitUntil(timeout: 8) { othersPlay }, "it plays again")
        // The bar went away with the scroll: a move down brings it back.
        for _ in 0..<3 where !barShows(app) { app.webViews.firstMatch.swipeDown(velocity: .slow); pause(0.7) }
        app.openTabsMenu()
        let close = app.buttons["menu.closeTab"].firstMatch
        XCTAssertTrue(close.waitFor(timeout: 5))
        close.tap()
        let offClosed = waitUntil(timeout: 8) { !othersPlay }
        say("sound off after closing the tab \(offClosed)")
        shot("video-tab-closed")
        XCTAssertTrue(offAway, "the sound went on after leaving Plain")
        XCTAssertTrue(offClosed, "the sound went on after its tab closed")
    }

    // MARK: Away in the middle of something

    /// Picture in Picture from the page: it plays on over another tab and over the Home Screen, and its own button
    /// brings the video back into the page.
    func testPictureInPictureAndBack() throws {
        executionTimeAllowance = 200
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainOpen", "http://" + server.address("/video")]
        app.launch()
        let web = app.webViews.firstMatch
        let play = app.webViews.buttons["Play Video"].firstMatch, start = app.webViews.buttons["Start Picture in Picture"].firstMatch
        XCTAssertTrue(play.waitFor(timeout: 20))
        for _ in 0..<4 where !start.isHittable { web.swipeUp(velocity: .slow) }
        pause(1.5)
        play.tap()
        pause(1.5)
        start.tap()
        let inside = app.webViews.staticTexts["In picture in picture"].firstMatch
        let began = inside.waitFor(timeout: 8)
        say("pip started \(began) sound \(othersPlay)")
        shot("pip-1-page")
        XCTAssertTrue(began)
        // Below the small window, so the finger is the page's, and short: a long pull reloads the page.
        let from = web.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45))
        from.press(forDuration: 0.02, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 60)))
        pause(1)
        newTab(app, "/a", "Page A")
        pause(2)
        say("pip over another tab: sound \(othersPlay)")
        shot("pip-2-other-tab")
        let onInOtherTab = othersPlay
        XCUIDevice.shared.press(.home)
        // Its small window keeps Plain running "in front" for XCTest: nothing to wait for but time.
        pause(4)
        say("pip over the Home Screen: sound \(othersPlay)")
        shot("pip-3-home")
        let onAtHome = othersPlay
        app.activate()
        pause(2)
        shot("pip-4-back-in-plain")
        // The small window's own button: a tap shows its buttons, then the one at its top right.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.21)).tap()
        pause(0.7)
        shot("pip-5-buttons")
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.914, dy: 0.096)).tap()
        pause(3)
        shot("pip-6-restored")
        let left = app.webViews.staticTexts["Left picture in picture"].firstMatch.exists
        say("pip over: page says it left \(left) sound \(othersPlay) address \(app.buttons["addressPill"].firstMatch.value as? String ?? "-")")
        pause(10)
        say("10 s later: sound \(othersPlay)")
        shot("pip-7-later")
        XCTAssertTrue(onInOtherTab && onAtHome, "it stopped on the way")
        // Known (1.0 too): the small window closes, Plain stays on the other tab, and the video plays on unseen.
        // WebKit tells an app of the return button only by a private delegate call.
        XCTExpectFailure("The return button does not bring the video's tab to the front") {
            XCTAssertTrue(left, "the video did not come back to the front")
        }
    }

    /// The same with the video's own tab in front: its button puts the video back in its place in the page.
    func testPictureInPictureBackIntoItsPage() throws {
        executionTimeAllowance = 200
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainOpen", "http://" + server.address("/video")]
        app.launch()
        let web = app.webViews.firstMatch
        let play = app.webViews.buttons["Play Video"].firstMatch, start = app.webViews.buttons["Start Picture in Picture"].firstMatch
        XCTAssertTrue(play.waitFor(timeout: 20))
        for _ in 0..<4 where !start.isHittable { web.swipeUp(velocity: .slow) }
        pause(1.5)
        play.tap()
        pause(1.5)
        start.tap()
        XCTAssertTrue(app.webViews.staticTexts["In picture in picture"].firstMatch.waitFor(timeout: 8))
        pause(5)
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.21)).tap()
        pause(0.7)
        shot("own-1-buttons")
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.914, dy: 0.096)).tap()
        let left = app.webViews.staticTexts["Left picture in picture"].firstMatch.waitFor(timeout: 8)
        pause(1.5)
        say("pip back into its page: left \(left) sound \(othersPlay)")
        shot("own-2-restored")
        XCTAssertTrue(left)
    }

    /// A video on its way in a made-up chat (twelve seconds) while Plain is in the background: it goes once, whole.
    /// The upload is made up, so this proves the chat's screen and state, not the network.
    func testASendWhileAway() throws {
        executionTimeAllowance = 200
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:0", "-PlainPickFiles", "one", "-PlainSlowUploads",
        ]
        app.launch()
        let attach = app.buttons["chat.composer.attach"].firstMatch
        XCTAssertTrue(attach.waitFor(timeout: 30))
        let own = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS 'Video'"))
        let before = own.count
        attach.tap()
        let files = app.buttons["Files"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()
        XCTAssertTrue(app.buttons["chat.composer.tray.remove"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["chat.composer.send"].firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { own.count == before + 1 }, "it went as a video")
        pause(1.5)
        shot("send-under-way")
        say("send under way: \(own.allElementsBoundByIndex.last?.label ?? "-")")
        leaveAppAndReturn(app, byHome: true, away: 8)
        pause(1)
        shot("send-back")
        say("send back: \(own.count - before) new, \(own.allElementsBoundByIndex.last?.label ?? "-")")
        XCTAssertTrue(waitUntil(timeout: 25) { own.count == before + 1 && ["Sending", "Waiting"].allSatisfy { own.allElementsBoundByIndex.last?.label.contains($0) == false } }, "it is sent")
        pause(14)
        shot("send-done")
        say("send done: \(own.count - before) new, \(own.allElementsBoundByIndex.last?.label ?? "-")")
        XCTAssertEqual(own.count, before + 1, "once")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
