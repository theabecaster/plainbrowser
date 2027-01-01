#if canImport(UIKit) && DEBUG
import DesignSystem
import UIKit

// `-PlainSheetPaneTapAfter <ms>` (Debug builds): `<ms>` into the search sheet's next animated open, the app taps
// the side pane's History segment through the routing a finger takes. XCUITest waits for the app to be idle, so it
// cannot tap inside a running transition.
//
// The element `debug.sheetPaneTap` reports: label `rest` once motion ends (or `timeout` after 10 s), value one line:
// `progress=<0.00> hit=<segment|pane|sheet|other|nowatcher> editing=<0|1> laidOutOpen=<0|1> sheetHidden=<0|1> final=<0.00> reopened=<0|1> section=<history|...> dismissal=<reason|none>`.
private enum SheetPaneTapScript {
    static let delayMs: Double? = BrowserViewController.debugNumber("-PlainSheetPaneTapAfter")
    static var didArm = false
}

private final class SheetPaneTapWatch {
    var reopened = false
}

extension BrowserViewController {
    func debugSheetPaneTapOnOpen(animated: Bool) {
        guard animated, let delayMs = SheetPaneTapScript.delayMs, !SheetPaneTapScript.didArm else { return }
        SheetPaneTapScript.didArm = true
        sheetUI.debugLastDismissal = nil

        let report = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        report.isAccessibilityElement = true
        report.accessibilityIdentifier = "debug.sheetPaneTap"
        report.accessibilityLabel = "running"
        report.accessibilityValue = ""
        report.isUserInteractionEnabled = false
        report.alpha = 0.02
        view.addSubview(report)
        view.bringSubviewToFront(report)

        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self else { return }
            // Under heavy load the spring may still be at 0.
            let moveDeadline = ContinuousClock.now + .seconds(1)
            while sheetUI.driver.isRunning, sheetUI.driver.value < 0.01, ContinuousClock.now < moveDeadline {
                try? await Task.sleep(for: .milliseconds(8))
            }

            let progress = sheetUI.driver.value
            let paneView = sidePaneUI.controller?.viewIfLoaded
            let segment = paneView.flatMap { Self.debugView(withIdentifier: "sidePane.section.history", in: $0) }
            var hitView: UIView?
            var hit: String
            if let window = view.window, let paneView, let segment {
                let center = CGPoint(x: segment.bounds.midX, y: segment.bounds.midY)
                let pointInWindow = segment.convert(center, to: window)
                hitView = window.hitTest(pointInWindow, with: nil)
                if let hitView {
                    if hitView.isDescendant(of: segment) {
                        hit = "segment"
                    } else if hitView.isDescendant(of: paneView) {
                        hit = "pane"
                    } else if hitView.isDescendant(of: sheet) {
                        hit = "sheet"
                    } else {
                        hit = "other"
                    }
                } else {
                    hit = "other"
                }
            } else {
                hit = "other"
            }

            // Through the pane's touch watcher, then the segment's primary action if the hit reached it.
            if let watcher = sidePaneUI.touchWatcher, let watcherView = watcher.view, watcherView === paneView {
                if watcher.isEnabled, let hitView, hitView.isDescendant(of: watcherView) {
                    _ = watcher.began(on: [hitView])
                    if let segment, hitView.isDescendant(of: segment), let control = segment as? UIControl {
                        control.sendActions(for: .primaryActionTriggered)
                    }
                    // A finger lifts after the control acts.
                    watcher.debugLiftControl()
                }
            } else {
                hit = "nowatcher"
            }

            // The lift's close runs on the next turn of the main loop.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

            let watch = SheetPaneTapWatch()
            if sheetUI.driver.target >= 1 || isEditingAddress { watch.reopened = true }
            let previousTick = SpringDriver.debugOnTick
            SpringDriver.debugOnTick = { [weak self, weak watch] driver, tick in
                previousTick?(driver, tick)
                guard let self, let watch, driver === self.sheetUI.driver else { return }
                if driver.target >= 1 || self.isEditingAddress { watch.reopened = true }
            }
            defer { SpringDriver.debugOnTick = previousTick }

            let settleDeadline = ContinuousClock.now + .seconds(10)
            var settledFrames = 0
            while ContinuousClock.now < settleDeadline {
                if sheetUI.driver.target >= 1 || isEditingAddress { watch.reopened = true }
                let sheetSettled = !sheetUI.driver.isRunning && (isEditingAddress || !sheetUI.isLaidOutOpen)
                let paneSettled: Bool
                if let pane = sidePaneUI.controller {
                    let expectedIndex = pane.picker.sections.firstIndex(of: sidePaneUI.section)
                    let contentStill = pane.view.subviews.allSatisfy { ($0.layer.animationKeys() ?? []).isEmpty }
                    paneSettled = pane.section == sidePaneUI.section
                        && (expectedIndex == nil || pane.picker.selectedIndex == expectedIndex)
                        && !sidePaneUI.isAnimating
                        && !sidePaneUI.slideDriver.isRunning
                        && contentStill
                } else {
                    paneSettled = true
                }
                if sheetSettled && paneSettled {
                    settledFrames += 1
                    if settledFrames >= 5 { break }
                } else {
                    settledFrames = 0
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            let settled = settledFrames >= 5

            if sheetUI.driver.target >= 1 || isEditingAddress { watch.reopened = true }
            let section = sidePaneUI.isRequested ? sidePaneUI.section.rawValue : "none"
            let dismissal = sheetUI.debugLastDismissal?.rawValue ?? "none"
            let line = [
                "progress=\(String(format: "%.2f", Double(progress)))",
                "hit=\(hit)",
                "editing=\(isEditingAddress ? 1 : 0)",
                "laidOutOpen=\(sheetUI.isLaidOutOpen ? 1 : 0)",
                "sheetHidden=\(sheet.isHidden ? 1 : 0)",
                "final=\(String(format: "%.2f", Double(sheetUI.driver.value)))",
                "reopened=\(watch.reopened ? 1 : 0)",
                "section=\(section)",
                "dismissal=\(dismissal)",
            ].joined(separator: " ")
            view.bringSubviewToFront(report)
            report.accessibilityValue = line
            report.accessibilityLabel = settled ? "rest" : "timeout"
        }
    }

    private static func debugView(withIdentifier identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let found = debugView(withIdentifier: identifier, in: subview) { return found }
        }
        return nil
    }
}
#endif
