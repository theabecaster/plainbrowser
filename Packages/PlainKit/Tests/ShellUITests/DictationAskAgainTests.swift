#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import Foundation
import os
@testable import ShellUI
import Storage
import Testing
import UIKit

/// A no from iOS about on-device speech is asked again (docs/decisions.md, "Dictate asks again after
/// a no"): the microphone comes without a relaunch, and never pops into a moving field.
@MainActor
@Suite("Dictate asks again", .serialized, .timeLimit(.minutes(1)))
struct DictationAskAgainTests {
    /// What the phone answers, and how it was asked.
    private final class Phone: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (yes: false, asked: 0, onMain: 0))
        func say(_ yes: Bool) { state.withLock { $0.yes = yes } }
        var asked: Int { state.withLock { $0.asked } }
        var onMain: Int { state.withLock { $0.onMain } }
        func answer() -> Bool {
            let isMain = Thread.isMainThread
            return state.withLock {
                $0.asked += 1
                if isMain { $0.onMain += 1 }
                return $0.yes
            }
        }
    }

    @Test func aNoIsAskedAgainAndAYesNeverIs() async {
        let phone = Phone(), dictation = FieldDictation()
        var became = 0
        dictation.script = nil
        dictation.isSupported = { phone.answer() }
        dictation.onAvailable = { became += 1 }
        #expect(dictation.askAgain() == nil, "nothing to repeat before the first answer")
        let first = dictation.prepare()
        #expect(dictation.prepare() == nil, "one question at a time")
        await first?.value
        #expect(phone.asked == 1 && !dictation.isAvailable)
        phone.say(true)
        await dictation.askAgain()?.value
        #expect(phone.asked == 2 && dictation.isAvailable && became == 1)
        #expect(dictation.askAgain() == nil && dictation.prepare() == nil)
        #expect(phone.asked == 2 && became == 1)
        #expect(phone.onMain == 0)
    }

    /// The field closes, or Plain comes back to the front: asked again, and the next opening has it.
    @Test(arguments: [false, true])
    func theNextOpeningHasTheMicrophone(_ fromTheBackground: Bool) async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        browser.applyEditingLayout(true, animated: false)
        browser.updateFieldAccessory()
        #expect(!Self.hasMicrophone(browser))
        phone.say(true)
        if fromTheBackground {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        } else {
            browser.applyEditingLayout(false, animated: false)
        }
        while !browser.focusUI.dictation.isAvailable { await Task.yield() }
        browser.applyEditingLayout(false, animated: false)
        browser.applyEditingLayout(true, animated: false)
        browser.updateFieldAccessory()
        #expect(Self.hasMicrophone(browser))
        #expect(phone.onMain == 0)
    }

    @Test func aYesDuringTheMotionShowsAfterIt() async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        browser.applyEditingLayout(true, animated: true)
        try #require(browser.sheetUI.morphInterval != nil, "the field moves")
        browser.focusUI.dictation.answer(true)
        browser.updateFieldAccessory()
        #expect(!Self.hasMicrophone(browser), "not into a moving field")
        Self.endMotion(browser)
        #expect(Self.hasMicrophone(browser))
    }

    /// The same with nobody ending the motion: it comes to rest by itself, and then the microphone
    /// shows. The frames are counted, so a failure says whether the display sent none (the test's
    /// window) or the motion ran and never ended (a fault of the app).
    @Test func theMotionEndsByItselfAndTheMicrophoneShows() async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        var frames = 0
        SpringDriver.debugOnTick = { driver, _ in if driver === browser.sheetUI.driver { frames += 1 } }
        defer { SpringDriver.debugOnTick = nil }
        browser.applyEditingLayout(true, animated: true)
        try #require(browser.sheetUI.morphInterval != nil, "the field moves")
        browser.focusUI.dictation.answer(true)
        let limit = ContinuousClock.now + .seconds(30)
        while browser.sheetUI.morphInterval != nil, ContinuousClock.now < limit {
            #expect(!Self.hasMicrophone(browser), "not into a moving field")
            // A look every 50 ms, and the main thread free for the frames in between.
            try await Task.sleep(for: .milliseconds(50))
        }
        let state = "\(frames) frames, at \(browser.sheetUI.driver.value), running \(browser.sheetUI.driver.isRunning)"
        #expect(browser.sheetUI.morphInterval == nil, "the motion ended: \(state)")
        #expect(Self.hasMicrophone(browser), "\(state)")
    }

    /// A rotation or a fold moves the field with the sheet itself at rest.
    @Test func aYesDuringAFoldShowsAfterIt() async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        browser.applyEditingLayout(true, animated: false)
        browser.updateFieldAccessory()
        let resize = browser.beginWindowResize(to: browser.view.bounds.size)
        browser.focusUI.dictation.answer(true)
        #expect(!Self.hasMicrophone(browser))
        browser.endWindowResize(generation: resize)
        #expect(Self.hasMicrophone(browser))
    }

    /// A finger holds the sheet: also when a motion it took over reports its end late.
    @Test func aYesUnderAFingerWaitsForTheRelease() async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        browser.applyEditingLayout(true, animated: false)
        browser.updateFieldAccessory()
        browser.sheetUI.dragInterval = OSSignposter.disabled.beginInterval("drag")
        browser.focusUI.dictation.answer(true)
        browser.showWaitingMicrophone()
        #expect(!Self.hasMicrophone(browser))
        browser.sheetUI.dragInterval = nil
        browser.showWaitingMicrophone()
        #expect(Self.hasMicrophone(browser))
    }

    @Test func aYesInAFieldAtRestShowsAtOnceAndTheFieldKeepsItsSize() async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        browser.applyEditingLayout(true, animated: false)
        browser.updateFieldAccessory()
        browser.view.layoutIfNeeded()
        let field = browser.pill.textField.frame, pill = browser.pill.frame
        browser.focusUI.dictation.answer(true)
        #expect(Self.hasMicrophone(browser))
        browser.view.layoutIfNeeded()
        #expect(browser.pill.textField.frame == field && browser.pill.frame == pill)
    }

    @Test(arguments: [false, true])
    func aYesOverTypedTextWaitsForAnEmptyField(_ duringTheMotion: Bool) async throws {
        let (browser, window, phone) = try Self.host()
        defer { Self.tearDown(browser, in: window) }
        try await Self.hearNo(browser, phone)
        browser.applyEditingLayout(true, animated: duringTheMotion)
        browser.pill.textField.text = "plain"
        browser.focusUI.dictation.answer(true)
        Self.endMotion(browser)
        #expect(!Self.hasMicrophone(browser))
        browser.pill.textField.text = ""
        browser.updateFieldAccessory()
        #expect(Self.hasMicrophone(browser))
    }

    /// Ends the field's motion as its last frame does. A loop that waits for the frames never saw
    /// the end on a test Mac (2026-12-22): the test must not depend on the display.
    private static func endMotion(_ browser: BrowserViewController) {
        browser.sheetUI.driver.complete()
        #expect(browser.sheetUI.morphInterval == nil, "the field is at rest")
    }

    private static func hasMicrophone(_ browser: BrowserViewController) -> Bool {
        if case .options(true, _, _) = browser.pill.accessory { true } else { false }
    }

    /// The launch's own question, after its first frame, gets a no. Then the field is closed.
    private static func hearNo(_ browser: BrowserViewController, _ phone: Phone) async throws {
        let dictation = browser.focusUI.dictation
        while phone.asked == 0 || dictation.isAskingSupport { await Task.yield() }
        browser.applyEditingLayout(false, animated: false)
        // The close asked again: that no is heard too, so the test's own question is the next one.
        while dictation.isAskingSupport { await Task.yield() }
        try #require(!browser.focusUI.dictation.isAvailable)
    }

    private static func host() throws -> (BrowserViewController, UIWindow, Phone) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let phone = Phone()
        browser.focusUI.dictation.script = nil
        browser.focusUI.dictation.isSupported = { phone.answer() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        browser.view.layoutIfNeeded()
        return (browser, window, phone)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
