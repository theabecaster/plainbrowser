#if canImport(UIKit) && DEBUG
import DesignSystem
import UIKit

// `-PlainSheetPaneTapAfter <ms>`, Debug builds: the next time the search sheet starts opening
// animated, the app taps the side pane's History segment `<ms>` later through the same routing a
// finger takes. XCUITest waits for the app to be idle before every tap, so it cannot tap inside a
// running transition at a chosen gap; this script can.
//
// The report is a tiny element named `debug.sheetPaneTap` on the root view: label `rest` once
// motion ends (or `timeout` if the 10 s settle deadline passes), value one line:
// `progress=<0.00> hit=<segment|pane|sheet|other|nowatcher> editing=<0|1> laidOutOpen=<0|1> sheetHidden=<0|1> final=<0.00> reopened=<0|1> section=<history|...> dismissal=<reason|none>`.
private enum SheetPaneTapScript {
    /// `-PlainSheetPaneTapAfter <ms>`, read once from the launch arguments.
    static let delayMs: Double? = BrowserViewController.debugNumber("-PlainSheetPaneTapAfter")
    /// One-shot: fires on the first animated search-sheet open.
    static var didArm = false
}

private final class SheetPaneTapWatch {
    var reopened = false
}

extension BrowserViewController {
    /// Armed by `-PlainSheetPaneTapAfter <ms>`: taps the side pane's History segment mid-open and
    /// writes the settled state to `debug.sheetPaneTap`.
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
            // `fromFirstFrame` starts the spring clock on the first display tick; under heavy load
            // wait briefly so the spring has left 0 before tapping.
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

            // Route through the pane's installed touch watcher with the hit-tested view, then send
            // the segment's primary action if the hit reached it.
            if let watcher = sidePaneUI.touchWatcher, let watcherView = watcher.view, watcherView === paneView {
                if watcher.isEnabled, let hitView, hitView.isDescendant(of: watcherView) {
                    _ = watcher.began(on: [hitView])
                    if let segment, hitView.isDescendant(of: segment), let control = segment as? UIControl {
                        control.sendActions(for: .primaryActionTriggered)
                    }
                    // A finger lifts after the control acts (`SidePaneTouchWatcher.onControlLift`).
                    watcher.debugLiftControl()
                }
            } else {
                hit = "nowatcher"
            }

            // The lift's close runs on the next turn of the main loop: the watch starts after it.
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

            // Wait for the sheet's spring and the side pane's section change to settle, bounded at 10 s.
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
