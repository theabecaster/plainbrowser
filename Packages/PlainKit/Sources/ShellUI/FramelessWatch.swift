#if DEBUG && canImport(UIKit)
import BrowserCore
import UIKit

/// `-PlainFramelessWatch`, isolated runs only: looks at what is drawn in every frame, from the moment a sheet comes
/// over a frameless page, or another page or tab does, until half a second after the sheet has gone or the page has
/// loaded. Notes `framelessBarSeen` once if anything of the bars was there, and `framelessWatched` when it ran. A
/// test's own looks are too far apart to catch a flash.
@MainActor
final class FramelessWatch: NSObject {
    private static var running: FramelessWatch?
    private weak var browser: BrowserViewController?
    private var link: CADisplayLink?
    private var seen: String?
    private var frames = 0
    /// Counts what it was begun for: an end that was on its way when another page or sheet came is not this one's.
    private var occasions = 0

    static func begin(over browser: BrowserViewController) {
        guard TestIsolation.isActive, ProcessInfo.processInfo.arguments.contains("-PlainFramelessWatch"),
              browser.framelessUI.isOn else { return }
        if let running { return running.occasions += 1 }
        let watch = FramelessWatch()
        watch.browser = browser
        let link = CADisplayLink(target: watch, selector: #selector(look))
        link.add(to: .main, forMode: .common)
        watch.link = link
        running = watch
    }

    static func endSoon() {
        guard let watch = running else { return }
        let occasions = watch.occasions
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // A sheet that is still up ends it when it goes.
            guard running === watch, watch.occasions == occasions, watch.browser?.isUnderPresentation != true else { return }
            running = nil
            watch.link?.invalidate()
            if watch.frames > 10 { TestIsolation.note("framelessWatched") }
            if let seen = watch.seen {
                NSLog("FramelessWatch saw %@", seen)
                TestIsolation.note("framelessBarSeen")
            }
        }
    }

    @objc private func look() {
        guard let browser else { return }
        frames += 1
        guard seen == nil else { return }
        let bars: [(String, UIView?)] = [
            ("pill", browser.pill), ("buttons", browser.buttonBar), ("band", browser.duo.top.band.glass),
            ("sidebar", browser.duo.sidebar?.view), ("column", browser.verticalBarGround),
        ]
        seen = bars.first { $0.1.map { isDrawn($0, in: browser.view) } == true }?.0
            ?? (browser.prefersStatusBarHidden ? nil : "status items") ?? (browser.navigationController?.isToolbarHidden == false ? "vertical bar" : nil)
    }

    /// Something of `view` is on the screen, from the layers as they are drawn now.
    private func isDrawn(_ view: UIView, in root: UIView) -> Bool {
        guard view.window != nil, let shown = view.layer.presentation(), let screen = root.layer.presentation() else { return false }
        var layer: CALayer? = shown, opacity: Float = 1
        while let next = layer {
            if next.isHidden { return false }
            opacity *= next.opacity
            layer = next.superlayer
        }
        let frame = shown.convert(shown.bounds, to: screen).intersection(screen.bounds)
        return opacity > 0.02 && frame.width > 1 && frame.height > 1
    }
}
#endif
