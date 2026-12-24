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
        for work in browser.tabsUI.startPictureWork.values { await work.value }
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
        for work in browser.tabsUI.startPictureWork.values { await work.value }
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
