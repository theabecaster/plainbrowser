#if os(iOS)
import BrowserCore
@_spi(Testing) import DesignSystem
import Foundation
@testable import ShellUI
@testable import TabGalleryUI
import Testing
import UIKit

/// A new tab's start screen in the window: made first, the field typed in from the first moment, the
/// sheet after it or at the first key (owner, 2026-12-22), the same in private (2026-12-23).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct StartMakingShellTests {
    typealias Walk = PrivateFlowWalkTests

    /// A browser at rest on an empty tab of `isPrivate`'s mode, the pictures of both modes made.
    private static func host(private isPrivate: Bool, width: Walk.Width = .phone) async throws -> (BrowserViewController, UIWindow) {
        let (browser, window) = try await Walk.makeHost(width: width, layout: .above)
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

    /// The interval of a bounded poll: nothing reports that pictures or a motion are done.
    private static func until(_ what: String, line: Int = #line, _ done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), "line \(line): \(what)")
    }

    @Test(arguments: [false, true], [false, true])
    func aNewTabIsMadeAndTheSheetComesAfterIt(from: Bool, to isPrivate: Bool) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (browser, window) = try await Self.host(private: from)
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

    enum Asks: CaseIterable { case key, tap }

    @Test(arguments: Asks.allCases, [false, true])
    func aKeyOrATapBringsTheSheetAtOnceAndNothingTypedIsLost(_ asks: Asks, isPrivate: Bool) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (browser, window) = try await Self.host(private: isPrivate)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        Self.frame(browser)
        #expect(browser.sheetUI.driver.startsAt > CACurrentMediaTime())
        switch asks {
        case .key: browser.pill.textField.insertText("p")
        case .tap: browser.sheet.onDismiss(.outside)
        }
        // UIKit tells of a key in a later turn. Its half second would run out by itself: only asking
        // for the sheet clears `notBefore`.
        try await Self.until("the sheet asked for") { browser.sheetUI.notBefore == nil }
        #expect(browser.sheetUI.driver.startsAt <= CACurrentMediaTime())
        #expect(browser.isEditingAddress)
        #expect(browser.pill.textField.text == (asks == .key ? "p" : ""))
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
        #expect(browser.pill.textField.text == (asks == .key ? "p" : ""))
    }

    /// The key can come before the first frame of the new tab.
    @Test func aKeyBeforeTheFirstFrameCounts() async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (browser, window) = try await Self.host(private: false)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        browser.pill.textField.insertText("p")
        try await Self.until("the sheet asked for") { !browser.sheetUI.waitsForMaking }
        #expect(!browser.sheetUI.driver.isHeld && browser.sheetUI.notBefore == nil)
        #expect(browser.pill.textField.text == "p")
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.driver.value == 1)
        try await Self.until("under the sheet") { browser.tabsUI.start.reliefForTests.isUnder }
    }

    /// Closed before it was made: a whole start screen, not blank paper.
    @Test(arguments: [false, true]) func closingBeforeItIsMadeLeavesItWhole(isPrivate: Bool) async throws {
        guard EmptyTabView.imprintPlays else { return }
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

    /// Tabs in a row, a wide screen whose card covers it, Reduce Motion: today's order, no wait.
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
        guard EmptyTabView.imprintPlays else { return }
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
