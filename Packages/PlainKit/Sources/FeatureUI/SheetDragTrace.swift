#if os(iOS) && DEBUG
import BrowserCore
import QuartzCore
import UIKit

/// A frame-by-frame record of a sheet being dragged, for the drag's cost with the keyboard up
/// (docs/decisions.md, "The keyboard sheet holds still while it is dragged"): where the sheet
/// showed, the content's height, the main thread's busy time since the last frame, and how many
/// times the screen's SwiftUI bodies ran and the sheet laid out. A dragged sheet should move as
/// one picture: no new content height and no body while it moves.
///
/// The page's scroll is recorded too. On a short screen the page stands scrolled to keep the
/// focused field above the keyboard, and a drag down then takes the page back to its top before
/// the sheet itself moves (UIKit's sheet and scroll view, as everywhere in iOS): that drag is a
/// run of its own, with `sheetTravel` near 0 and `scrollTravel` above it.
///
/// Off in a normal launch and in Release builds: with `-PlainSheetTrace` in an isolated test run,
/// each drag's summary and table become the value of a hidden accessibility element
/// (`plainSheetTrace`) once the sheet is back at rest, which a UI test reads. Nothing is written
/// on the phone.
@MainActor
enum SheetDragTrace {
    static let argument = "-PlainSheetTrace"
    static let isOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains(argument)
    static let identifier = "plainSheetTrace"

    /// A body of the traced screen ran (counted by name).
    static func body(_ name: String) {
        guard isOn else { return }
        bodies[name, default: 0] += 1
    }

    /// The sheet's container laid out.
    static func layout() {
        guard isOn else { return }
        layouts += 1
    }

    /// Starts recording `sheet` (its presented view's place) and `content` (its height).
    static func attach(sheet: UIViewController, content: UIView) {
        guard isOn, link == nil else { return }
        self.sheet = sheet
        self.content = content
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated {
                if activity == .afterWaiting {
                    busySince = now
                } else if busySince > 0 {
                    busy += now - busySince
                    busySince = 0
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        let link = CADisplayLink(target: Ticker.shared, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    static func detach() {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }

    private struct Frame {
        var time: CFTimeInterval
        var frameLength: CFTimeInterval
        var sheetY: CGFloat
        var scrollY: CGFloat
        var contentHeight: CGFloat
        var busyMs: Double
        var bodies: Int
        var names: [String: Int]
        var layouts: Int
    }

    private static weak var sheet: UIViewController?
    private static weak var content: UIView?
    private static var link: CADisplayLink?
    private static var observer: CFRunLoopObserver?
    private static var busySince: CFTimeInterval = 0
    private static var busy: CFTimeInterval = 0
    private static var bodies: [String: Int] = [:]
    private static var layouts = 0
    private static var restY: CGFloat?
    private static var restScrollY: CGFloat = 0
    private static weak var scroll: UIScrollView?
    private static var frames: [Frame] = []
    private static var stillFrames = 0
    private static var runs = 0
    private static weak var element: UIView?

    private final class Ticker: NSObject {
        static let shared = Ticker()
        @objc func tick(_ link: CADisplayLink) {
            MainActor.assumeIsolated { SheetDragTrace.tick(link) }
        }
    }

    private static func tick(_ link: CADisplayLink) {
        guard let sheet, let content, let window = sheet.view.window,
              let moving = sheet.presentationController?.presentedView ?? sheet.view as UIView? else { return }
        let layer = moving.layer.presentation() ?? moving.layer
        let y = layer.convert(layer.bounds, to: window.layer).minY
        if scroll?.window == nil { scroll = pageScroll(in: content) }
        let scrollY = scroll.map { $0.contentOffset.y + $0.adjustedContentInset.top } ?? 0
        let count = bodies.values.reduce(0, +)
        let frame = Frame(time: link.timestamp, frameLength: link.targetTimestamp - link.timestamp, sheetY: y,
                          scrollY: scrollY, contentHeight: content.bounds.height, busyMs: busy * 1000, bodies: count, names: bodies, layouts: layouts)
        busy = 0
        bodies = [:]
        layouts = 0
        // At rest while no drag runs: the place it returns to.
        guard let rest = restY else {
            restY = y
            restScrollY = scrollY
            return
        }
        if frames.isEmpty {
            guard abs(y - rest) > 0.5 || abs(scrollY - restScrollY) > 0.5 else {
                restScrollY = scrollY
                return
            }
        }
        let still = frames.last.map { abs($0.sheetY - y) <= 0.5 && abs($0.scrollY - scrollY) <= 0.5 } ?? false
        frames.append(frame)
        stillFrames = still ? stillFrames + 1 : 0
        // Still for a quarter second: the drag (with its return) is over, and where the sheet
        // stands is its rest.
        if stillFrames >= 15 {
            let from = (rest, restScrollY)
            restY = y
            restScrollY = scrollY
            finish(in: sheet.view, from: from)
        }
    }

    /// The page's scroll view: the largest one that shows.
    private static func pageScroll(in view: UIView) -> UIScrollView? {
        var queue = [view]
        var best: UIScrollView?
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let found = next as? UIScrollView, !found.isHidden, found.window != nil,
               found.bounds.width * found.bounds.height > (best.map { $0.bounds.width * $0.bounds.height } ?? 0) {
                best = found
            }
            queue += next.subviews
        }
        return best
    }

    private static func finish(in view: UIView, from rest: (sheetY: CGFloat, scrollY: CGFloat)) {
        let run = frames.dropLast(stillFrames)
        frames = []
        stillFrames = 0
        guard run.count > 1 else { return }
        runs += 1
        var heightChanges = 0
        var late = 0
        var previous: Frame?
        var text = "t_ms,frame_ms,sheet_y,scroll_y,content_h,busy_ms,bodies,layouts\n"
        for frame in run {
            if let previous {
                if abs(frame.contentHeight - previous.contentHeight) > 0.5 { heightChanges += 1 }
                if frame.time - previous.time > 1.5 * max(previous.frameLength, 1.0 / 120) { late += 1 }
            }
            text += String(format: "%.1f,%.2f,%.2f,%.2f,%.2f,%.2f,%d,%d\n", (frame.time - run.first!.time) * 1000,
                           frame.frameLength * 1000, Double(frame.sheetY), Double(frame.scrollY), Double(frame.contentHeight), frame.busyMs,
                           frame.bodies, frame.layouts)
            previous = frame
        }
        let busy = run.map(\.busyMs).sorted()
        let names = run.reduce(into: [String: Int]()) { total, frame in total.merge(frame.names, uniquingKeysWith: +) }
        let sheetTravel = run.map { abs($0.sheetY - rest.sheetY) }.max() ?? 0
        let scrollTravel = run.map { abs($0.scrollY - rest.scrollY) }.max() ?? 0
        let byName = names.keys.sorted().map { "\($0):\(names[$0] ?? 0)" }.joined(separator: ",")
        let summary = String(
            format: "run=%d frames=%d heightChanges=%d bodies=%d layouts=%d late=%d busyMedianMs=%.2f busyMaxMs=%.2f busyTotalMs=%.1f sheetTravel=%.0f scrollTravel=%.0f which=%@",
            runs, run.count, heightChanges, run.map(\.bodies).reduce(0, +), run.map(\.layouts).reduce(0, +), late,
            busy[busy.count / 2], busy.last ?? 0, busy.reduce(0, +), Double(sheetTravel), Double(scrollTravel), (byName.isEmpty ? "-" : byName) as NSString
        )
        NSLog("PLAINSHEETTRACE %@", summary)
        let mark = element ?? {
            let mark = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            mark.isUserInteractionEnabled = false
            mark.isAccessibilityElement = true
            mark.accessibilityIdentifier = identifier
            mark.accessibilityLabel = "Sheet trace"
            element = mark
            return mark
        }()
        if mark.superview !== view { view.addSubview(mark) }
        mark.accessibilityValue = summary + "\n" + text
    }
}
#endif
