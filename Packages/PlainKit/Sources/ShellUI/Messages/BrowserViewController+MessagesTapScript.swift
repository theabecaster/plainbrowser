#if canImport(UIKit) && DEBUG
import BrowserCore
import UIKit

// `-PlainMessagesTaps "2@0;3@50;5@120;3@60d90"`, Debug builds: the bar's Messages button pressed by
// the app itself, each run `count@gap` (gap in ms; 0: all in one turn of the run loop), for the
// rapid-tap tests (owner, 2026-12-09: "if I press the message button fast I can end up having no
// message tab open [while] the button shows open"). A run ending in `d<ms>` then asks for the
// page back that long after its last tap, as Messages' Done and its pane's close button do.
// XCUITest waits for the app to be idle before every tap, so it cannot tap inside a running
// transition at a chosen gap; the script can. After each run it waits for the motion to end,
// writes what it sees, and closes Messages for the next run.
//
// The report is an element named `debug.messagesTaps`: its label is `run <n>` while run n is
// tapping (a test rotates or leaves the app then), its value one line per finished run:
// `count@gap want=1 button=1 owner=1 shown=1 page=0 mid=ok view=…`, then `done`.
//   want:   what the run's last intent asked for.
//   button: the bar's Messages button shows as selected.
//   owner:  the window's state says Messages is open (`isMessagesOpen`).
//   shown:  Messages' view is on screen (not hidden, opaque, inside the window, at rest).
//   page:   a touch on the page reaches the page.
//   mid:    `ok` unless, at any frame of the run, the button's face and the state differed.
//   frames: the run's frames on the main thread, how many came later than one and a half frame
//           times, and the longest wait in ms (the toggle's hitches, as the simulator shows them).
extension BrowserViewController {
    public func debugMessagesTaps(_ script: String?) {
        guard let script, !script.isEmpty else { return }
        let runs: [(name: String, count: Int, gap: Int, done: Int?)] = script.split(separator: ";").compactMap { run in
            let parts = run.split(separator: "@")
            guard parts.count == 2, let count = Int(parts[0]) else { return nil }
            let timing = parts[1].split(separator: "d")
            guard let first = timing.first, let gap = Int(first) else { return nil }
            return (String(run), count, gap, timing.count > 1 ? Int(timing[1]) : nil)
        }
        let report = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        report.isAccessibilityElement = true
        report.accessibilityIdentifier = "debug.messagesTaps"
        report.accessibilityValue = ""
        report.accessibilityLabel = "rest"
        report.isUserInteractionEnabled = false
        report.alpha = 0.02
        view.addSubview(report)
        Task { [weak self] in
            // Once the test's page is on screen and at rest, with Messages ready.
            for _ in 0..<400 where self?.debugReadyForTaps != true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .seconds(2))
            var lines: [String] = []
            for (number, run) in runs.enumerated() {
                guard let self else { return }
                view.bringSubviewToFront(report)
                var mid = "ok"
                let watch = DebugFrameWatch { [weak self] in
                    guard let self, debugMessagesButtonSelected != isMessagesOpen else { return }
                    mid = "differed"
                }
                report.accessibilityLabel = "run \(number + 1)"
                var want = isMessagesOpen
                for index in 0..<run.count {
                    if index > 0, run.gap > 0 { try? await Task.sleep(for: .milliseconds(run.gap)) }
                    want.toggle()
                    debugTapMessagesButton()
                }
                if let done = run.done {
                    try? await Task.sleep(for: .milliseconds(done))
                    want = false
                    if messagesShowsInPane { closeSidePane(animated: true) } else { hideMessagesSurface(animated: true) }
                }
                try? await Task.sleep(for: .seconds(2))
                watch.stop()
                report.accessibilityLabel = "rest"
                lines.append(
                    "\(run.name) want=\(want ? 1 : 0) button=\(debugMessagesButtonSelected ? 1 : 0) owner=\(isMessagesOpen ? 1 : 0) "
                        + "shown=\(debugMessagesShown ? 1 : 0) page=\(debugPageTakesTouches ? 1 : 0) mid=\(mid) "
                        + "frames=\(watch.frames),late\(watch.late),worst\(Int((watch.worst * 1000).rounded())) view=\(debugMessagesViewState)"
                )
                report.accessibilityValue = lines.joined(separator: "\n")
                if isMessagesOpen || debugMessagesShown {
                    debugTapMessagesButton()
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
            lines.append("done")
            report.accessibilityValue = lines.joined(separator: "\n")
        }
    }

    private var debugReadyForTaps: Bool {
        guard messagesModel != nil, let tab = currentTab, tab.url != nil, !tab.isLoading else { return false }
        guard !isEditingAddress, presentedViewController == nil, !isShowingGallery else { return false }
        return usesVerticalBar ? barItems[.messages] != nil : buttonBar.button(.messages).window != nil
    }

    /// The tap as the control sends it.
    private func debugTapMessagesButton() {
        if usesVerticalBar {
            messagesEntryTapped(source: "bar")
        } else {
            buttonBar.button(.messages).sendActions(for: .primaryActionTriggered)
        }
    }

    /// What the button shows.
    private var debugMessagesButtonSelected: Bool {
        if usesVerticalBar, let item = barItems[.messages] { return item.isSelected }
        return buttonBar.button(.messages).accessibilityTraits.contains(.selected)
    }

    /// What is on screen: Messages' view, in the pane or as the surface, at rest inside the window.
    private var debugMessagesShown: Bool {
        func onScreen(_ candidate: UIView?) -> Bool {
            guard let candidate, candidate.window != nil else { return false }
            var walk: UIView? = candidate
            while let current = walk {
                if current.isHidden || current.alpha < 0.99 { return false }
                walk = current.superview
            }
            let frame = (candidate.layer.presentation() ?? candidate.layer).convert(candidate.layer.bounds, to: view.layer.presentation() ?? view.layer)
            let seen = frame.intersection(view.bounds)
            return !seen.isNull && seen.width > frame.width * 0.9 && seen.height > frame.height * 0.5
        }
        if onScreen(messagesUI.surface?.view) { return true }
        guard sidePaneUI.controller?.section == .messages else { return false }
        return onScreen(sidePaneUI.controller?.view)
    }

    /// Where Messages' view is, for a failed run's line: `hidden`, its opacity and its offset.
    private var debugMessagesViewState: String {
        let pane = sidePaneUI.controller?.section == .messages ? sidePaneUI.controller?.view : nil
        guard let candidate = messagesUI.surface?.view ?? pane else { return "none" }
        let layer = candidate.layer.presentation() ?? candidate.layer
        let t = layer.affineTransform()
        return "\(candidate.isHidden ? "hidden" : "there"),a\(candidate.alpha),t\(Int(t.tx)):\(Int(t.ty)),at\(Int(candidate.frame.minX)):\(Int(candidate.frame.minY))"
    }

    private var debugPageTakesTouches: Bool {
        let page = webContainer
        guard let window = view.window, page.window != nil else { return false }
        let center = page.convert(CGPoint(x: page.bounds.midX * 0.5, y: page.bounds.midY), to: window)
        guard let hit = window.hitTest(center, with: nil) else { return false }
        return hit.isDescendant(of: page)
    }
}

/// Calls `each` once per frame until stopped.
@MainActor
private final class DebugFrameWatch: NSObject {
    private var link: CADisplayLink?
    private let each: () -> Void
    private var last: CFTimeInterval = 0
    private(set) var frames = 0
    private(set) var late = 0
    private(set) var worst: CFTimeInterval = 0

    init(each: @escaping () -> Void) {
        self.each = each
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 {
            let waited = link.timestamp - last
            frames += 1
            if waited > link.duration * 1.5 { late += 1 }
            worst = max(worst, waited)
        }
        last = link.timestamp
        each()
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
#endif
