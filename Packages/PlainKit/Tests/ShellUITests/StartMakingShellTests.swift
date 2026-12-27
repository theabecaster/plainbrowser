#if os(iOS)
import BrowserCore
@_spi(Testing) @testable import DesignSystem
import Foundation
@testable import ShellUI
@testable import TabGalleryUI
import Testing
import UIKit

/// A new tab's start screen in the window: made first, the field typed in from the first moment, the
/// sheet after it or at the first key (owner, 2026-12-22), the same in private (2026-12-23).
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2))) struct StartMakingShellTests {
    typealias Walk = PrivateFlowWalkTests

    /// A browser at rest on an empty tab of `isPrivate`'s mode, the pictures of both modes made.
    /// `offersMessages`: whether the start screen has its Messages shortcut, which draws the unread count.
    private static func host(
        private isPrivate: Bool, width: Walk.Width = .phone, offersMessages: Bool = true
    ) async throws -> (BrowserViewController, UIWindow) {
        // A test Mac may be hot.
        Motion.debugPlaysPaper = true
        let (browser, window) = try await Walk.makeHost(width: width, layout: .above)
        browser.messagesUI.offerForTest = offersMessages
        browser.openNewTab(private: isPrivate)
        browser.endAddressEditing()
        browser.sheetUI.driver.complete()
        try #require(!browser.sheetUI.isLaidOutOpen)
        try await until("the keyboard gone") { !browser.sheet.keyboardIsUp }
        browser.view.layoutIfNeeded()
        browser.tabsUI.imprintKeys = [:]
        browser.prepareImprints()
        let relief = browser.tabsUI.start.reliefForTests
        try await until("the shown mode's pictures") { relief.isMade(private: isPrivate) }
        try await until("the other mode's pictures") { relief.isMade(private: !isPrivate) }
        browser.tabsUI.lastStartMaking = nil
        return (browser, window)
    }

    /// The next frame. A package test's window is on no screen, so its frames are given by hand.
    private static func frame(_ browser: BrowserViewController) { browser.sheetUI.driver.stepForTesting(by: 0) }

    /// A key. A package test has no application to carry the field's target and action, so the change is
    /// told by hand; the real app's is in the UI tests (`NewTabTests`).
    private static func type(_ text: String, in browser: BrowserViewController) {
        browser.pill.textField.insertText(text)
        browser.queryChanged()
    }

    /// The interval of a bounded poll: nothing reports that pictures or a motion are done. The pictures
    /// are made at low priority, and in a Debug build beside other tests that takes many seconds.
    private static func until(_ what: String, line: Int = #line, _ done: () -> Bool) async throws {
        for _ in 0..<1500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), "line \(line): \(what)")
    }

    /// The pictures lie outside Plain's memory: the background keeps them, and a return makes none.
    @Test func theBackgroundKeepsThePicturesAndAWarningLetsThemGo() async throws {
        // The unread count is one for the whole process: another suite's chats, come while the pictures
        // were made here, were a new look, and its picture rightly made anew.
        let (browser, window) = try await Self.host(private: false, offersMessages: false)
        defer { Walk.tearDown(browser, in: window) }
        let start = browser.tabsUI.start, relief = start.reliefForTests, keys = browser.tabsUI.imprintKeys
        // Under an open sheet the start screen is in the paper: away from the screen it comes out of it.
        browser.openNewTab(private: false)
        try #require(start.isImprinted)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(relief.isMade(private: false) && relief.isMade(private: true) && !start.isImprinted)
        browser.prepareImprints()
        #expect(browser.tabsUI.imprintKeys == keys && relief.isOnDisk, "nothing is made anew: \(keys) then \(browser.tabsUI.imprintKeys)")
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(!relief.isMade(private: false) && !relief.isMade(private: true) && browser.tabsUI.imprintKeys.isEmpty)
    }

    @Test(arguments: [false, true])
    func aNewTabIsMadeAndTheSheetComesAfterIt(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        let start = browser.tabsUI.start
        #expect(start.isPrivate == isPrivate && start.isImprinted)
        #expect(browser.isEditingAddress && browser.pill.textField.isFirstResponder, "the keyboard never waits")
        #expect(browser.sheetUI.waitsForMaking && start.reliefForTests.isUnder)
        Self.frame(browser)
        #expect(!browser.sheetUI.waitsForMaking, "made from the first frame that shows it")
        let wait = browser.sheetUI.driver.startsAt - CACurrentMediaTime()
        #expect(wait > 0.2 && wait <= FixedChoices.newTabSheetDelay + 0.02, "the sheet waits \(wait)")
        #expect(browser.sheetUI.driver.value == 0)
        // The keyboard's word does not put the sheet forward.
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        #expect(browser.sheetUI.driver.startsAt - CACurrentMediaTime() > 0.1)
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
        try await Self.until("under the sheet") { start.reliefForTests.isUnder }
        // Closed: the start screen is whole again.
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.complete()
        #expect(!browser.sheetUI.isLaidOutOpen)
        try await Self.until("out of the paper") { !start.reliefForTests.isPlaying }
        #expect(start.showsButtons)
    }

    /// From a page the bar changes its shape for the start screen, and its glass still moves for that as
    /// the sheet gets its start. The sheet went by that older motion and came at once, over a mark with
    /// no color yet. Each new tab here comes from a page, the last one while the bar still turns to it.
    @Test(arguments: [false, true])
    func theSheetWaitsWhileTheBarStillChangesItsShape(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        let glass = try #require(browser.pill.subviews.first { $0 is UIVisualEffectView }).layer
        var keys: [String] = []
        for turn in 0..<4 {
            let url = try #require(URL(string: "https://example.invalid/\(turn)"))
            browser.show(browser.session.tabs.newTab(url: url, isPrivate: isPrivate))
            browser.view.layoutIfNeeded()
            if turn < 3 { try await Self.until("the bar at rest") { glass.animationKeys()?.isEmpty ?? true } }
            browser.tabsUI.lastStartMaking = nil
            browser.openNewTab(private: isPrivate)
            try #require(browser.sheetUI.waitsForMaking)
            keys.append((glass.animationKeys() ?? []).joined(separator: " "))
            let earliest = CACurrentMediaTime() + FixedChoices.newTabSheetDelay - 0.01
            Self.frame(browser)
            let starts = (browser.sheet.movingLayers + browser.pill.movingLayers).flatMap { layer in
                (layer.animationKeys() ?? []).filter { $0.hasPrefix("plain.rendered.") }
                    .compactMap { layer.animation(forKey: $0).map { layer.convertTime($0.beginTime, to: nil) } }
            }
            #expect(!starts.isEmpty && starts.allSatisfy { $0 >= earliest }, "new tab \(turn): \(starts.map { $0 - earliest })")
            // The field's glass, its border and the sheet start as one.
            let drawn = try #require(browser.pill.glassStart, "new tab \(turn): the glass's own animation is known")
            #expect(drawn >= earliest && starts.allSatisfy { abs($0 - drawn) < 0.001 }, "new tab \(turn): \(starts.map { $0 - drawn })")
            // The driver goes by what is drawn from its next frame on.
            Self.frame(browser)
            #expect(browser.sheetUI.driver.startsAt >= earliest && browser.sheetUI.driver.value == 0, "new tab \(turn)")
            browser.sheetUI.driver.complete()
            browser.dismissSearchSheet(.escape)
            browser.sheetUI.driver.complete()
            try await Self.until("the keyboard gone") { !browser.sheet.keyboardIsUp }
        }
        // In a test's window the private bar takes its shape at once; the app's moves there too.
        #expect(isPrivate || keys.contains { $0.contains("bounds.size") }, "the glass never moved for the bar: \(keys)")
    }

    /// A new tab of the other mode: the ink plays alone, with its own taps. Nothing is made under it, and the
    /// keyboard and the sheet wait for nothing.
    @Test(arguments: [false, true], [false, true])
    func theOtherModesInkPlaysAlone(toPrivate: Bool, types: Bool) async throws {
        let (browser, window) = try await Self.host(private: !toPrivate)
        defer { Walk.tearDown(browser, in: window) }
        let start = browser.tabsUI.start
        var felt: [String] = []
        start.imprintFigures = { if let figure = $0 { felt.append(figure.name) } }
        browser.openNewTab(private: toPrivate)
        try #require(browser.modeFillUI.ink != nil)
        #expect(start.isPrivate == toPrivate && !start.reliefForTests.isUnder && !start.reliefForTests.isPlaying)
        #expect(browser.tabsUI.lastStartMaking == nil, "nothing was made in front of the person")
        #expect(browser.isEditingAddress && browser.pill.textField.isFirstResponder, "the keyboard never waits")
        Self.frame(browser)
        #expect(!browser.sheetIsStillToCome && start.isBare)
        #expect(browser.sheetUI.driver.startsAt - CACurrentMediaTime() <= Motion.searchSheetLongestWait)
        if types {
            Self.type("p", in: browser)
            #expect(browser.pill.textField.text == "p")
        }
        browser.sheetUI.driver.complete()
        try await Self.until("under the sheet") { start.reliefForTests.isUnder }
        #expect(felt.isEmpty, "only the ink is felt: \(felt)")
        browser.pill.textField.text = ""
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.complete()
        try await Self.until("out of the paper") { !start.reliefForTests.isPlaying }
        #expect(felt == ["startOut"] && start.showsButtons)
    }

    /// No pictures (not made yet, large text, flat paper): the start screen steps back at once, so no
    /// sheet waits over bare paper, through no door.
    @Test(arguments: [false, true], [false, true])
    func withoutPicturesTheSheetComesAtOnce(fromPrivate: Bool, toPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: fromPrivate)
        defer { Walk.tearDown(browser, in: window) }
        let start = browser.tabsUI.start
        start.dropImprints()
        browser.openNewTab(private: toPrivate)
        #expect((browser.modeFillUI.ink != nil) == (fromPrivate != toPrivate))
        #expect(!start.isImprinted && browser.isEditingAddress && browser.pill.textField.isFirstResponder)
        #expect(!browser.sheetUI.waitsForMaking && browser.sheetUI.notBefore == nil && !browser.sheetIsStillToCome)
        Self.frame(browser)
        // The longest wait is the keyboard's, as for a tap on the field.
        #expect(browser.sheetUI.driver.startsAt - CACurrentMediaTime() <= Motion.searchSheetLongestWait)
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
    }

    /// The pictures go while the sheet still waits (a memory warning): the sheet comes then.
    @Test(arguments: [false, true])
    func picturesLostWhileTheSheetWaitsBringIt(afterAFrame: Bool) async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        if afterAFrame { Self.frame(browser) }
        try #require(browser.sheetIsStillToCome)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(!browser.sheetIsStillToCome && !browser.sheetUI.driver.isHeld)
        #expect(browser.sheetUI.driver.startsAt <= CACurrentMediaTime())
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1 && browser.isEditingAddress)
    }

    /// A new tab while the last search's sheet still shrinks: it turns around at once, and the first tap
    /// after it is not taken for one that asks for a waiting sheet.
    @Test func aNewTabOverAClosingSheetWaitsForNothing() async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        browser.sheetUI.driver.complete()
        // The new tab brings the closing spring up to the real time, and on a loaded Mac that was past its
        // end: slowed, it is still on its way. No other test runs before the speed is back.
        SpringDriver.debugTimeScale = 0.1
        defer { SpringDriver.debugTimeScale = 1 }
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.stepForTesting(by: 0.5)
        let share = browser.sheetUI.driver.value
        try #require(browser.closingSearchSheet && share > 0 && share < 1)
        browser.tabsUI.lastStartMaking = nil
        browser.openNewTab(private: false)
        #expect(browser.isEditingAddress && !browser.sheetUI.driver.isHeld && !browser.sheetIsStillToCome)
        SpringDriver.debugTimeScale = 1
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.complete()
        let start = browser.tabsUI.start
        try await Self.until("whole") { !start.reliefForTests.isPlaying && !start.reliefForTests.isUnder }
        #expect(start.showsButtons)
    }

    /// A finger on the sheet, moved by hand.
    private final class Finger: UIPanGestureRecognizer {
        var stage = UIGestureRecognizer.State.possible, down: CGFloat = 0, speed: CGFloat = 0
        override var state: UIGestureRecognizer.State { get { stage } set { stage = newValue } }
        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: down) }
        override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: speed) }
    }

    enum Release: CaseIterable { case down, up, cancelled }

    /// The sheet under a finger: the start screen is whole at every place, does nothing once the sheet
    /// is let go down, and is under again only when the sheet is back over it.
    @Test(arguments: Release.allCases, [false, true])
    func aPulledSheetUncoversAWholeStartScreen(_ release: Release, isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        let start = browser.tabsUI.start, relief = start.reliefForTests, finger = Finger()
        browser.beginAddressEditing()
        Self.frame(browser)
        browser.sheetUI.driver.complete()
        try await Self.until("under the sheet") { relief.isUnder }
        var felt: [String] = []
        start.imprintFigures = { if let figure = $0 { felt.append(figure.name) } }
        func isWhole() -> Bool { start.showsButtons && !start.isPaperMoving && relief.share(of: .mark) == 1 && relief.share(of: .captions) == 1 }
        finger.stage = .began
        browser.searchSheetPanned(finger)
        #expect(browser.sheetUI.driver.value == 1 && isWhole(), "whole before anything is uncovered")
        finger.stage = .changed
        for share in [0.25, 0.5, 0.75] {
            finger.down = browser.sheetUI.travel * share
            browser.searchSheetPanned(finger)
            #expect(abs(browser.sheetUI.driver.value - (1 - share)) < 0.01 && isWhole(), "\(share) of the way down")
            // The rows can change under the finger.
            browser.queryChanged()
            #expect(isWhole())
        }
        finger.stage = release == .cancelled ? .cancelled : .ended
        finger.speed = release == .down ? 2000 : -2000
        browser.searchSheetPanned(finger)
        #expect(isWhole(), "whole as it is let go")
        browser.sheetUI.driver.stepForTesting(by: 0.03)
        #expect(isWhole(), "whole while the sheet is on its way")
        browser.sheetUI.driver.complete()
        #expect(felt.isEmpty, "\(felt)")
        if release == .down {
            #expect(!browser.sheetUI.isLaidOutOpen && isWhole())
            // The next search presses it in as ever.
            try await Self.until("the keyboard gone") { !browser.sheet.keyboardIsUp }
            browser.view.layoutIfNeeded()
            #expect(!start.stands && start.takesTouches)
            browser.beginAddressEditing()
            Self.frame(browser)
            browser.sheetUI.driver.complete()
            try await Self.until("under again") { relief.isUnder }
        } else {
            #expect(browser.sheetUI.driver.value == 1 && relief.isUnder && start.isReceded && !start.stands)
            // A tap closes it as ever.
            browser.dismissSearchSheet(.outside)
            #expect(start.isPaperMoving && felt == ["startOut"])
        }
    }

    enum Asks: CaseIterable { case key, tap }

    @Test(arguments: Asks.allCases, [false, true])
    func aKeyOrATapBringsTheSheetAtOnceAndNothingTypedIsLost(_ asks: Asks, isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        Self.frame(browser)
        #expect(browser.sheetUI.driver.startsAt > CACurrentMediaTime())
        switch asks {
        case .key: Self.type("p", in: browser)
        case .tap:
            // Wherever the finger lands: where the field, the mark and the card's rows will be too.
            let field = browser.pill.convert(browser.pill.bounds, to: browser.view)
            for point in [CGPoint(x: field.midX, y: field.midY), CGPoint(x: field.maxX - 20, y: field.midY),
                          CGPoint(x: browser.view.bounds.midX, y: browser.view.bounds.midY)] {
                #expect(browser.view.hitTest(point, with: nil) === browser.sheet, "\(point)")
            }
            browser.sheet.onDismiss(.outside)
        }
        #expect(browser.sheetUI.driver.startsAt <= CACurrentMediaTime())
        #expect(browser.isEditingAddress)
        #expect(browser.pill.textField.text == (asks == .key ? "p" : ""))
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
        #expect(browser.pill.textField.text == (asks == .key ? "p" : ""))
    }

    /// The key can come before the first frame of the new tab.
    @Test func aKeyBeforeTheFirstFrameCounts() async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        Self.type("p", in: browser)
        #expect(!browser.sheetUI.waitsForMaking && !browser.sheetUI.driver.isHeld && browser.sheetUI.notBefore == nil)
        #expect(browser.pill.textField.text == "p")
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
        try await Self.until("under the sheet") { browser.tabsUI.start.reliefForTests.isUnder }
    }

    /// Closed before it was made: a whole start screen, not blank paper.
    @Test(arguments: [false, true]) func closingBeforeItIsMadeLeavesItWhole(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.complete()
        let start = browser.tabsUI.start
        #expect(!browser.sheetUI.isLaidOutOpen)
        try await Self.until("whole") { !start.reliefForTests.isPlaying && !start.reliefForTests.isUnder }
        #expect(start.showsButtons && start.takesTouches)
    }

    /// Another new tab while the first one's sheet still waits: its sheet comes at once.
    @Test func aSecondNewTabDoesNotWait() async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        Self.frame(browser)
        try #require(browser.sheetUI.driver.startsAt > CACurrentMediaTime())
        browser.openNewTab(private: false)
        #expect(!browser.sheetUI.waitsForMaking && browser.sheetUI.notBefore == nil && browser.isEditingAddress)
        #expect(browser.sheetUI.driver.startsAt <= CACurrentMediaTime())
    }

    /// Reduce Motion, Low Power Mode, a hot phone: nothing is pressed and nothing waits.
    @Test func withoutPaperMotionNothingWaits() async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        Motion.debugPlaysPaper = false
        browser.openNewTab(private: false)
        #expect(!browser.sheetUI.waitsForMaking && browser.sheetUI.notBefore == nil && browser.isEditingAddress)
        #expect(!browser.tabsUI.start.isImprinted && browser.tabsUI.lastStartMaking == nil)
    }

    /// On a wide screen the sheet does not wait, and the other mode's fold is still the only thing felt.
    @Test func theFoldIsFeltAloneOnAWideScreen() async throws {
        let (browser, window) = try await Self.host(private: false, width: .wide)
        defer { Walk.tearDown(browser, in: window) }
        var felt: [String] = []
        browser.tabsUI.start.imprintFigures = { if let figure = $0 { felt.append(figure.name) } }
        browser.openNewTab(private: true)
        try #require(browser.modeFillUI.ink != nil)
        Self.frame(browser)
        browser.sheetUI.driver.complete()
        #expect(felt.isEmpty, "only the fold is felt: \(felt)")
    }

    /// The swipe past the last tab was felt as its card armed: the start screen goes under unfelt. Search opened
    /// on it afterwards is felt again.
    @Test(arguments: [false, true])
    func aTabTheSwipeOpenedIsNotFeltAgain(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        let start = browser.tabsUI.start
        var felt: [String] = []
        start.imprintFigures = { if let figure = $0 { felt.append(figure.name) } }
        browser.openNewTab(private: isPrivate, keepingSwipeQueue: true)
        try #require(start.isImprinted && !browser.sheetUI.waitsForMaking)
        Self.frame(browser)
        browser.sheetUI.driver.complete()
        #expect(felt.isEmpty, "the swipe was felt already: \(felt)")
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.complete()
        try await Self.until("out of the paper") { !start.reliefForTests.isPlaying }
        felt = []
        browser.beginAddressEditing()
        Self.frame(browser)
        #expect(felt == ["startIn"], "\(felt)")
    }

    /// A page over the start screen before it is made: nothing is felt there and nothing waits.
    @Test func whatCoversItFirstLeavesNothingToFeel() async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        var felt: [String] = []
        let start = browser.tabsUI.start
        start.imprintFigures = { if let figure = $0 { felt.append(figure.name) } }
        browser.openNewTab(private: false)
        start.isHidden = true
        Self.frame(browser)
        #expect(!browser.sheetIsStillToCome && felt.isEmpty && !start.isPaperMoving)
        start.isHidden = false
    }

    /// Coming out of the paper is no card picture.
    @Test func aMovingStartScreenIsNotTheCardsPicture() async throws {
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        let start = browser.tabsUI.start
        #expect(browser.startScreenPicture() != nil)
        try #require(start.takeImprint(blank: true))
        start.make(at: CACurrentMediaTime())
        #expect(start.isPaperMoving && browser.startScreenPicture() == nil)
    }

    /// Tabs in a row, a wide screen whose card covers it: today's order, no wait.
    @Test func whereItIsNotMadeTheSheetDoesNotWait() async throws {
        let (browser, window) = try await Self.host(private: false)
        browser.openNewTab(private: false)
        browser.sheetUI.driver.complete()
        browser.dismissSearchSheet(.escape)
        browser.sheetUI.driver.complete()
        #expect(!browser.sheetUI.isLaidOutOpen)
        browser.openNewTab(private: false)
        #expect(!browser.sheetUI.waitsForMaking && !(browser.tabsUI.start.reliefForTests.isUnder))
        Walk.tearDown(browser, in: window)

        let (wide, other) = try await Self.host(private: false, width: .wide)
        defer { Walk.tearDown(wide, in: other) }
        wide.openNewTab(private: false)
        #expect(!wide.sheetUI.waitsForMaking)
    }

    /// The last tab closed: made in full, with no field.
    @Test(arguments: [false, true]) func theLastTabClosedMakesTheStartScreen(isPrivate: Bool) async throws {
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        for _ in 0..<10 {
            guard let tab = browser.currentTab, !browser.session.tabs.isFallback(tab.id) else { break }
            browser.tabsUI.lastStartMaking = nil
            browser.closeTab(tab, offer: .undoOnly)
        }
        let start = browser.tabsUI.start
        try await Self.until("made") { !browser.sheetUI.waitsForMaking && !start.reliefForTests.isPlaying }
        #expect(browser.tabsUI.lastStartMaking != nil && !browser.isEditingAddress)
        #expect(start.showsButtons && start.isPrivate == browser.showsPrivateMode)
    }
}
#endif
