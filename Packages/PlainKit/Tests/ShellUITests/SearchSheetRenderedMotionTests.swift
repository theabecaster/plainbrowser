#if os(iOS)
import BrowserCore
@_spi(Testing) @testable import DesignSystem
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// The tap on the address bar: the keyboard starts in the middle of the field's growth and holds
/// the main thread, so the growth is the render server's (docs/ui-motion.md).
///
/// Inside `PaneGateTests`, so they run one at a time: `MessagesReadingTests` sends the one scene to
/// the background, and a browser open beside it left its launch and its motion.
extension PaneGateTests {
@MainActor @Suite(.serialized) struct SearchSheetRenderedMotionTests {
    /// `page`: a page is open, not the empty tab.
    @Test(arguments: [
        (CGSize(width: 390, height: 844), false), (CGSize(width: 951, height: 669), false),
        (CGSize(width: 951, height: 669), true),
    ])
    func theOpenIsPlayedAndLayoutLeavesItAlone(size: CGSize, page: Bool) async throws {
        guard !Motion.prefersCrossfade else { return }
        let (browser, window) = try Self.host(size: size)
        defer { Self.close(browser, in: window) }
        if page {
            _ = await browser.session.tabs.restoreSession()
            // The scene may give the window the phone's own size while the test waits.
            window.frame = CGRect(origin: .zero, size: size)
            browser.tabsUI.isLaunchDone = true
            let tab = browser.session.tabs.newTab(url: try #require(URL(string: "https://example.invalid/")), isPrivate: false)
            browser.show(tab)
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
        }

        browser.applyEditingLayout(true, animated: true)
        // Laid out open, drawn at rest, until the keyboard is on its way.
        #expect(browser.sheetUI.driver.isHeld && !browser.sheetUI.isPlaying)
        #expect(browser.sheetUI.driver.value == 0)
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        #expect(!browser.sheetUI.driver.isHeld && browser.sheetUI.isPlaying)
        let key = "plain.rendered.transform"
        // Under a top bar with no buttons yet (the launch) the pill rests where it opens.
        let rest = try #require(browser.sheetUI.rest)
        let moves = rest != browser.sheetUI.open
        if browser.sheetUI.style == .sheet { #expect(moves, "from \(rest) to \(browser.sheetUI.open)") }
        #expect(
            (browser.pill.layer.animation(forKey: key) != nil) == moves,
            "the pill's move is keyframes: from \(rest) to \(browser.sheetUI.open)"
        )
        #expect(browser.pill.transform == .identity, "the pill stands where it ends")
        // Whatever moves or fades is played: one layer that does stands for them all.
        let layers = browser.sheet.movingLayers + browser.pill.movingLayers
        let all: [(CALayer, String)] = layers.compactMap { layer in
            guard let key = layer.animationKeys()?.first(where: { $0.hasPrefix("plain.rendered.") }) else { return nil }
            return (layer, key)
        }
        let (played, playedKey) = try #require(all.first)
        let before = try #require(played.animation(forKey: playedKey))
        // A layout pass mid-motion (the keyboard brings several) touches none of it.
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(played.animation(forKey: playedKey) === before)

        // The card stands at its end, but a touch means what is drawn: a phone's card has hardly
        // left the bottom, so the place it goes to is still the page (a tap there closes).
        CATransaction.flush()
        if browser.sheetUI.style == .sheet {
            let sheet = browser.sheet
            let spot = CGPoint(x: sheet.placedCard.midX, y: sheet.placedCard.minY + 90)
            let drawn = try #require(sheet.movingLayers.first.flatMap(RenderedMotion.drawnFrame(of:)))
            #expect(drawn.minY > spot.y, "still on its way")
            #expect(sheet.hitTest(spot, with: nil) === sheet)
            // The field too: it is not yet where it ends.
            let row = browser.barRow, pill = browser.pill
            let end = row.convert(CGPoint(x: pill.bounds.midX, y: pill.bounds.midY), from: pill)
            let field = try #require(RenderedMotion.drawnFrame(of: pill.layer))
            #expect(!field.contains(end), "still on its way")
            #expect(row.hitTest(end, with: nil)?.isDescendant(of: pill) != true)
            let seen = CGPoint(x: field.midX, y: field.midY)
            if row.bounds.contains(seen) { #expect(row.hitTest(seen, with: nil)?.isDescendant(of: pill) == true) }
        }

        // The border comes in with it, in the render server too.
        let rim = browser.pill.rimViewForTest
        let grows = FocusRim.growthKey
        if rim.entrance == .bloom { #expect(rim.veil.animation(forKey: grows) != nil) }
        // The glass has its real size on the way, so its ends stay round: no scale anywhere.
        for layer in browser.pill.movingLayers {
            let steps = (layer.animation(forKey: key) as? CAKeyframeAnimation)?.values as? [NSValue] ?? []
            #expect(steps.allSatisfy { $0.caTransform3DValue.m11 == 1 && $0.caTransform3DValue.m22 == 1 })
        }
        if rest.width != browser.sheetUI.open.width {
            #expect(browser.pill.playsMorph)
        }

        // Turned around: a new motion from where it is, to the resting pill.
        browser.applyEditingLayout(false, animated: true)
        #expect(browser.sheetUI.driver.target == 0)
        if rim.entrance == .bloom {
            #expect(rim.layer.animation(forKey: "plain.rendered.opacity") != nil, "it fades with the field")
        }
        browser.sheetUI.driver.complete()
        #expect(!browser.sheetUI.isPlaying)
        #expect(!browser.sheetUI.isLaidOutOpen)
        #expect(browser.pill.transform == .identity)
        #expect(browser.pill.layer.animation(forKey: key) == nil && !browser.pill.playsMorph)
        #expect(rim.layer.mask == nil && rim.alpha == 0)
    }

    /// The glass is UIKit's animation and the border Plain's own: at every moment, both ways, they
    /// are one size. The glass once began some milliseconds later, and closing, the border stood
    /// inside its end.
    @Test func theGlassAndTheBorderAreOneSizeAllTheWay() async throws {
        guard !Motion.prefersCrossfade else { return }
        let size = CGSize(width: 669, height: 951)
        let (browser, window) = try Self.host(size: size)
        defer { Self.close(browser, in: window) }
        _ = await browser.session.tabs.restoreSession()
        window.frame = CGRect(origin: .zero, size: size)
        browser.tabsUI.isLaunchDone = true
        let tab = browser.session.tabs.newTab(url: try #require(URL(string: "https://example.invalid/")), isPrivate: false)
        browser.show(tab)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        let border = browser.pill.rimViewForTest
        let glass = try #require(browser.pill.subviews.first { $0 is UIVisualEffectView })
        let driver = browser.sheetUI.driver
        // Opened as the keyboard comes, closed, opened with no keyboard (it starts a little later).
        for (opens, keyboard) in [(true, true), (false, false), (true, false), (false, false)] {
            browser.applyEditingLayout(opens, animated: true)
            if keyboard { NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil) }
            if driver.isHeld { driver.stepForTesting(by: 0) }
            CATransaction.flush()
            try #require(browser.pill.playsMorph)
            var widths: Set<Int> = []
            let end = CACurrentMediaTime() + 0.25
            while CACurrentMediaTime() < end {
                let sizes = [glass, border].map { $0.layer.presentation()?.bounds.size ?? .zero }
                widths.insert(Int(sizes[0].width))
                #expect(abs(sizes[0].width - sizes[1].width) < 1 && abs(sizes[0].height - sizes[1].height) < 0.5, "\(sizes)")
                await Task.yield()
            }
            #expect(widths.count > 5, "it was seen on its way")
            driver.complete()
        }
        // The main thread is held up before the render server gets it: whoever takes it over then
        // finds it where it is drawn, and not where it would have been.
        browser.applyEditingLayout(true, animated: true)
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        Self.holdMainThread(0.1)
        CATransaction.flush()
        Self.holdMainThread(0.05)
        let drawn = glass.layer.presentation()?.bounds.width ?? 0
        driver.catchUp()
        let ui = browser.sheetUI, rest = try #require(ui.rest)
        let taken = ui.open.width * SearchSheetGeometry.scale(open: ui.open, rest: rest, progress: driver.value).width
        try #require(drawn > rest.width + 10 && drawn < ui.open.width - 10, "half way: \(drawn)")
        #expect(abs(taken - drawn) < 5, "taken over at \(taken), drawn at \(drawn)")
        // Past the glass's end there is no field yet to touch.
        let pill = browser.pill
        #expect(!pill.point(inside: CGPoint(x: pill.bounds.maxX - 2, y: pill.bounds.midY), with: nil))
        #expect(pill.point(inside: CGPoint(x: 20, y: pill.bounds.midY), with: nil))
    }

    /// The rules for the open field hide Reload before the field opens: its room, free at once, let
    /// the leaving "⚠ host" become "Not Secure — host" for a few pictures.
    @Test func theNameAndReloadLeaveAsTheyStood() async throws {
        guard !Motion.prefersCrossfade else { return }
        let (browser, window) = try Self.host(size: CGSize(width: 390, height: 844))
        defer { Self.close(browser, in: window) }
        _ = await browser.session.tabs.restoreSession()
        browser.tabsUI.isLaunchDone = true
        let tab = browser.session.tabs.newTab(url: try #require(URL(string: "http://example-site.invalid/")), isPrivate: false)
        browser.show(tab)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        let pill = browser.pill
        pill.setReload(.reload)
        pill.layoutIfNeeded()
        func find(_ view: UIView) -> UIView? {
            view.accessibilityIdentifier == "pill.reload" ? view : view.subviews.lazy.compactMap(find).first
        }
        let reload = try #require(find(pill))
        try #require(reload.alpha == 1, "Reload stands beside the name")
        let name = pill.hostLabelView.attributedText?.string
        browser.applyEditingLayout(true, animated: true)
        browser.view.layoutIfNeeded()
        #expect(browser.sheetUI.driver.value == 0)
        #expect(pill.hostLabelView.attributedText?.string == name && pill.hostLabelView.alpha == 1)
        #expect(reload.alpha == 1 && !reload.isUserInteractionEnabled, "it goes with the name, not before")
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        browser.sheetUI.driver.complete()
        #expect(reload.alpha == 0 && pill.hostLabelView.alpha == 0)
    }

    /// Reduce Motion: the open sheet fades in where it stands. It rode up inside the crossfade.
    @Test func underReduceMotionNothingMoves() throws {
        Motion.debugReducesMotion = true
        defer { Motion.debugReducesMotion = false }
        let (browser, window) = try Self.host(size: CGSize(width: 390, height: 844))
        defer { Self.close(browser, in: window) }
        browser.applyEditingLayout(true, animated: true)
        #expect(browser.sheetUI.driver.value == 1 && !browser.sheetUI.isPlaying)
        for layer in browser.sheet.movingLayers + browser.pill.movingLayers {
            let moves = (layer.animationKeys() ?? []).filter { $0.hasPrefix("transform") || $0.hasPrefix("position") || $0.hasPrefix("bounds") }
            #expect(moves.isEmpty, "\(moves) on \(layer.delegate.map { "\(type(of: $0))" } ?? "a layer")")
        }
    }

    /// A hardware keyboard, or a notice that never comes: the opening starts by itself, ends, and
    /// leaves nothing on the layers.
    @Test func withoutAKeyboardNoticeTheOpenStartsAndEndsByItself() throws {
        guard !Motion.prefersCrossfade else { return }
        let (browser, window) = try Self.host(size: CGSize(width: 390, height: 844))
        defer { Self.close(browser, in: window) }
        let ui = browser.sheetUI
        browser.applyEditingLayout(true, animated: true)
        browser.focusUI.microphoneWaits = true
        #expect(ui.driver.isHeld)
        // The start is committed once on the way, to learn when the glass begins: the border may not
        // show whole in that picture.
        let rim = browser.pill.rimViewForTest
        let probe = CommitProbe(frame: .zero)
        var commits = 0, whole = 0
        probe.onCommit = {
            commits += 1
            if rim.entrance == .bloom, rim.alpha > 0, rim.layer.mask == nil { whole += 1 }
        }
        window.addSubview(probe)
        window.layoutIfNeeded()
        commits = 0
        probe.setNeedsLayout()
        let before = CACurrentMediaTime()
        ui.driver.stepForTesting(by: 0)
        #expect(commits == 1 && whole == 0, "the border stood whole before it ran")
        #expect(!ui.driver.isHeld && ui.isPlaying, "the first frame gives it its start")
        #expect(ui.driver.startsAt >= before + Motion.searchSheetLongestWait)
        #expect(ui.driver.startsAt <= CACurrentMediaTime() + Motion.searchSheetLongestWait)
        #expect(ui.driver.value == 0)
        ui.driver.stepForTesting(by: 5)
        #expect(!ui.driver.isRunning && ui.driver.value == 1 && !ui.isPlaying)
        #expect(!browser.focusUI.microphoneWaits, "what waited for the end of the motion comes")
        let left = (browser.sheet.movingLayers + browser.pill.movingLayers).flatMap { $0.animationKeys() ?? [] }
        #expect(!left.contains { $0.hasPrefix("plain.rendered.") })
    }

    /// Laid out in the next commit: sees the views as that picture has them.
    private final class CommitProbe: UIView {
        var onCommit: () -> Void = {}
        override func layoutSubviews() { onCommit() }
    }

    /// What a keyboard starting does to it.
    private static func holdMainThread(_ seconds: TimeInterval) {
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {}
    }

    private static func host(size: CGSize) throws -> (BrowserViewController, UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let sizeClass: UIUserInterfaceSizeClass = size.width > 600 ? .regular : .compact
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.traitOverrides.horizontalSizeClass = sizeClass
        window.traitOverrides.verticalSizeClass = .regular
        // The launch does not take the keyboard: the test opens the field itself.
        browser.pill.textField.isEnabled = false
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.applyEditingLayout(false, animated: false)
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func close(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
}
#endif
