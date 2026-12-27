#if os(iOS)
import BrowserCore
@_spi(Testing) @testable import DesignSystem
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// What the main thread does as an address is submitted, and an empty tab's card picture drawn off it.
///
/// Inside `PaneGateTests`, so they run one at a time: beside them, `SearchSheetRenderedMotionTests` got too
/// few frames to measure its motion.
extension PaneGateTests {
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct FieldCloseAndStartPictureTests {
    typealias Walk = PrivateFlowWalkTests

    /// The keyboard works a new text over while it holds the field: the page's address comes after it.
    @Test func theKeyboardLetsGoBeforeTheFieldGetsThePagesAddress() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        let field = browser.pill.textField
        try #require(field.isFirstResponder)
        field.text = "example.invalid"
        var seen: [String?] = []
        let token = NotificationCenter.default.addObserver(
            forName: UITextField.textDidEndEditingNotification, object: field, queue: nil
        ) { _ in
            MainActor.assumeIsolated { seen.append(field.text) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        browser.load(try #require(URL(string: "https://example.invalid/")), kind: .typed, typed: "example.invalid")
        #expect(seen == ["example.invalid"])
        #expect(field.text == "https://example.invalid/")
        #expect(!field.isFirstResponder && !browser.isEditingAddress)
    }

    @Test(arguments: [false, true])
    func thePictureDrawnAsideIsTheSameToThePixel(isPrivate: Bool) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        browser.endAddressEditing()
        browser.sheetUI.driver.complete()
        let id = try #require(browser.currentTab?.id)
        // Before the paper's tile is made, a picture is flat, and another one than the finished.
        await Self.paperIsMade(in: browser, private: isPrivate)
        await Self.drawingEnds(in: browser)
        browser.tabsUI.startPictures = [:]
        browser.prewarmStartPictures()
        #expect(browser.tabsUI.startPictures.isEmpty && !browser.tabsUI.startPictureWork.isEmpty, "not on this turn")
        for work in browser.tabsUI.startPictureWork.values { await work.value }
        #expect(browser.tabsUI.startPictureWork.isEmpty)
        // There before anything asked for it, so it is not the one a caller draws on the spot.
        let drawn = Array(browser.tabsUI.startPictures.values)
        try #require(!drawn.isEmpty)
        let aside = try #require(await browser.startPictureOnceDrawn(for: id))
        #expect(drawn.contains { $0 === aside })
        browser.tabsUI.startPictures = [:]
        let here = try #require(browser.startPicture(for: id))
        #expect(aside !== here && aside.size == here.size && aside.scale == here.scale)
        #expect(Self.pixels(aside) == Self.pixels(here))
    }

    /// Private's paper is flat until its tile is made: a picture drawn before that is never the one
    /// that stays, whether it is drawn on the spot or aside.
    @Test(arguments: [false, true])
    func aPictureOnUnfinishedPaperIsNotKept(aside: Bool) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: true)
        browser.endAddressEditing()
        browser.sheetUI.driver.complete()
        let id = try #require(browser.currentTab?.id)
        try #require(!UIAccessibility.isReduceTransparencyEnabled && browser.view.traitCollection.accessibilityContrast != .high, "Paper is always flat: this proves nothing")
        await Self.paperIsMade(in: browser, private: true)
        await Self.drawingEnds(in: browser)
        let profile = browser.session.tabs.activeProfile
        let look = browser.startLookKey(private: true, profile: profile)
        browser.tabsUI.startPictures = [:]

        // In one turn, so the tile cannot come in between.
        let tileIsBack = Paper.debugForgetCoal()
        let unfinished = browser.startPictureKey(private: true, profile: profile)
        let revision = browser.startPictureRevision(for: id)
        let flat = try #require(browser.startPicture(for: id))
        #expect(browser.tabsUI.startPictures[unfinished] === flat)
        if aside {
            browser.tabsUI.startPictures = [:]
            browser.prewarmStartPictures()
            #expect(!browser.tabsUI.startPictureWork.isEmpty)
            // The tile comes while the picture is on its way.
            tileIsBack()
        }
        await Self.paperIsMade(in: browser, private: true)
        await Self.drawingEnds(in: browser)

        #expect(browser.startLookKey(private: true, profile: profile) == look, "only the paper changed")
        let finished = browser.startPictureKey(private: true, profile: profile)
        #expect(finished != unfinished)
        if aside { #expect(browser.tabsUI.startPictures[finished] != nil, "the one on its way was not drawn again") }
        #expect(browser.startPictureRevision(for: id) != revision, "its card asks again")
        let kept = try #require(await browser.startPictureOnceDrawn(for: id))
        browser.tabsUI.startPictures = [:]
        let fresh = try #require(browser.startPicture(for: id))
        #expect(kept !== fresh && Self.pixels(kept) == Self.pixels(fresh))
        #expect(Self.pixels(flat) != Self.pixels(fresh), "the flat one looks the same: this proves nothing")
    }

    /// A card waits for the picture on its way, and one whose look changed meanwhile gets none: the
    /// gallery would keep it under the old look.
    @Test(arguments: [false, true])
    func aCardWaitsForItsOwnLookOnly(changes: Bool) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        browser.endAddressEditing()
        browser.sheetUI.driver.complete()
        let id = try #require(browser.currentTab?.id)
        await Self.drawingEnds(in: browser)
        browser.tabsUI.startPictures = [:]
        let revision = browser.startPictureRevision(for: id)
        browser.prewarmStartPictures()
        let card = Task { await browser.startPictureOnceDrawn(for: id) }
        await Task.yield()
        if changes {
            window.overrideUserInterfaceStyle = window.traitCollection.userInterfaceStyle == .dark ? .light : .dark
            window.updateTraitsIfNeeded()
            browser.view.layoutIfNeeded()
            try #require(browser.startPictureRevision(for: id) != revision)
        }
        let picture = await card.value
        #expect((picture == nil) == changes)
    }

    /// The launch's keyboard comes first, then the card's picture.
    @Test func theCardWaitsForTheLaunchsKeyboard() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        await Self.drawingEnds(in: browser)
        browser.tabsUI.startPictures = [:]
        browser.holdLaunchKeyboard()
        browser.refreshStartLook()
        #expect(browser.tabsUI.startPictureWork.isEmpty, "under the splash")
        browser.releaseLaunchKeyboard(reload: false)
        browser.refreshStartLook()
        browser.prewarmGallery()
        #expect(browser.tabsUI.startPictureWork.isEmpty && browser.tabsUI.startPictures.isEmpty, "the keyboard is on its way")
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: nil)
        #expect(!browser.tabsUI.startPictureWork.isEmpty, "it is up")
    }

    /// The tile of the paper the start screen stands on is there (it is made off the main thread).
    private static func paperIsMade(in browser: BrowserViewController, private isPrivate: Bool) async {
        let traits = isPrivate ? browser.view.traitCollection.modifyingTraits { $0.userInterfaceStyle = .dark } : browser.view.traitCollection
        let deadline = ContinuousClock.now + .seconds(30)
        while Paper.awaitsTile(for: traits, private: isPrivate), ContinuousClock.now < deadline {
            _ = Paper.resolved(for: traits, private: isPrivate)
            // The interval of a bounded poll: the tile tells nobody when it is made.
            try? await Task.sleep(for: .milliseconds(10))
        }
        if Paper.awaitsTile(for: traits, private: isPrivate) { Issue.record("waited 30 s for the paper's tile") }
    }

    /// No start picture is on its way, one drawn again included.
    private static func drawingEnds(in browser: BrowserViewController) async {
        while let work = browser.tabsUI.startPictureWork.values.first { await work.value }
    }

    private static func pixels(_ image: UIImage) -> Data? {
        guard let source = image.cgImage, let context = CGContext(
            data: nil, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: source.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return context.data.map { Data(bytes: $0, count: source.width * source.height * 4) }
    }
}
}
#endif
