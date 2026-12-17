#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// A bar button that gives up its slot (beside the pill, hidden) takes its alpha at once: an
/// animation on a hidden layer never runs, never ends, and kept UIKit's animation state open, so
/// XCUITest waited 60 s before each step (-PlainIdleProbe, 2026-12-16: `ButtonBar.setVisibility`
/// on Back and Forward, iPad with the launch search beside the side pane).
@MainActor
@Suite(.serialized) struct ButtonBarIdleTests {
    @Test func aButtonHiddenFromItsSlotIsNotAnimated() throws {
        try #require(UIView.areAnimationsEnabled)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 600, height: 50))
        window.addSubview(bar)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        bar.setBesidePill(true)
        bar.setVisibility(.shown, for: .back, animatesAlpha: false)
        bar.layoutIfNeeded()
        let back = bar.button(.back)
        #expect(back.alpha == 1 && !back.isHidden)

        bar.setVisibility(.hidden, for: .back)

        #expect(back.isHidden, "beside the pill a hidden button gives up its slot")
        #expect(back.alpha == 0)
        #expect(back.layer.animationKeys()?.isEmpty ?? true, "no animation on a hidden layer: it would never end")
    }

    /// The same for a bar whose own row is hidden (the chrome row under the open search sheet).
    @Test func aButtonInAHiddenBarIsNotAnimated() throws {
        try #require(UIView.areAnimationsEnabled)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let row = UIView(frame: window.bounds)
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 600, height: 50))
        row.addSubview(bar)
        window.addSubview(row)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        bar.setVisibility(.shown, for: .back, animatesAlpha: false)
        bar.layoutIfNeeded()
        row.isHidden = true
        bar.setVisibility(.hidden, for: .back)
        let back = bar.button(.back)
        #expect(back.alpha == 0)
        #expect(back.layer.animationKeys()?.isEmpty ?? true, "no animation under a hidden row")
    }

    @Test func aButtonThatKeepsItsSlotStillFades() throws {
        try #require(UIView.areAnimationsEnabled)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 600, height: 50))
        window.addSubview(bar)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        bar.setVisibility(.shown, for: .back, animatesAlpha: false)
        bar.layoutIfNeeded()
        bar.setVisibility(.hidden, for: .back)
        let back = bar.button(.back)
        #expect(!back.isHidden, "away from the pill a hidden button keeps its slot")
        #expect(back.layer.animationKeys() == [ButtonBar.fadeKey], "and fades out as a layer animation, which keeps no UIKit state open")
        #expect(back.alpha == 0, "the model value is the end at once")
    }
}
#endif
