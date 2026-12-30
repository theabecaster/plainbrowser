#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// An animation on a hidden layer never runs and never ends: it keeps UIKit's animation state open,
/// and XCUITest then waits 60 s before each step.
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

    /// The chrome row under the open search sheet.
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

    /// An inherited animation would never end either.
    @Test func aButtonHiddenInsideAnAnimationIsNotAnimated() throws {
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
        UIView.animate(withDuration: 0.3) { bar.setVisibility(.hidden, for: .back, animatesAlpha: false) }
        #expect(back.isHidden && back.alpha == 0)
        let keys = back.layer.animationKeys() ?? []
        #expect(!keys.contains("opacity") && !keys.contains(ButtonBar.fadeKey), "no inherited fade on a hidden layer: \(keys)")
    }

    @Test func aFadeCutByAHideEnds() throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 600, height: 50))
        window.addSubview(bar)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        bar.setVisibility(.shown, for: .back, animatesAlpha: false)
        bar.layoutIfNeeded()
        let back = bar.button(.back)
        bar.setVisibility(.hidden, for: .back)
        #expect(back.layer.animationKeys() == [ButtonBar.fadeKey])
        bar.setBesidePill(true)
        bar.setVisibility(.hidden, for: .back)
        #expect(back.isHidden)
        #expect(back.layer.animationKeys()?.isEmpty ?? true, "the running fade ended with the hide")
    }

    @Test func aButtonThatKeepsItsSlotStillFades() throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade)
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
