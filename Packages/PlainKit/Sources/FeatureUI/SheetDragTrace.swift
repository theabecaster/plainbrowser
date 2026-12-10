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
/// A run stops at the keyboard's own move: a keyboard that goes or comes as the sheet settles (a
/// sprung-back drag can end editing, on origin/dev too) relays the page out once for its new
/// room, which is the keyboard's change and not the drag's. The summary says so:
/// `keyboardMoved=1` once the sheet had stopped, `2` while it still moved or when it moved after
/// (a test fails that), unless it had come back to where the drag took it from: an iPad's form
/// sheet goes lower once the keyboard has gone, and that move is the keyboard's.
///
/// The page's scroll is recorded too. On a short screen the page stands scrolled to keep the
/// focused field above the keyboard, and a drag down then takes the page back to its top before
/// the sheet itself moves (UIKit's sheet and scroll view, as everywhere in iOS): that drag is a
/// run of its own, with `sheetTravel` near 0 and `scrollTravel` above it, and `scrollFrom` (where
/// the page stood as the run began, 0 at its top) above 0.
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
    /// "recording" while a run is under way, "idle" between runs: a test waits for idle before
    /// it reads the last run and drags.
    static let stateIdentifier = "plainSheetTraceState"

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
        reset()
        self.sheet = sheet
        self.content = content
        let state = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        state.isUserInteractionEnabled = false
        state.isAccessibilityElement = true
        state.accessibilityIdentifier = stateIdentifier
        state.accessibilityLabel = "Sheet trace state"
        state.accessibilityValue = "idle"
        sheet.view.addSubview(state)
        stateElement = state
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
        keyboardObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if !frames.isEmpty, keyboardMovedAt == nil {
                    keyboardMovedAt = frames.count
                    // The sheet alone: the page's scroll may move with the keyboard.
                    let last = frames.count - 1
                    keyboardMovedStill = last > 0 && abs(frames[last].sheetY - frames[last - 1].sheetY) <= 0.5
                }
            }
        }
        let link = CADisplayLink(target: Ticker.shared, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Stops recording, when `sheet` is the one recorded (a sheet over it, such as a report over
    /// the Passport, never ends the Passport's recording).
    static func detach(sheet: UIViewController) {
        guard self.sheet === sheet || self.sheet == nil else { return }
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        if let keyboardObserver { NotificationCenter.default.removeObserver(keyboardObserver) }
        keyboardObserver = nil
        reset()
    }

    /// Nothing of an earlier sheet's recording carries into the next.
    private static func reset() {
        element?.removeFromSuperview()
        element = nil
        stateElement?.removeFromSuperview()
        stateElement = nil
        sheet = nil
        content = nil
        scroll = nil
        scrollPickedAt = 0
        restY = nil
        restScrollY = 0
        restHeight = 0
        frames = []
        stillFrames = 0
        stillSince = nil
        keyboardMovedAt = nil
        runs = 0
        busy = 0
        busySince = 0
        bodies = [:]
        layouts = 0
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
    private static var keyboardObserver: NSObjectProtocol?
    /// How many frames the run had when the keyboard began to move: the run ends there.
    private static var keyboardMovedAt: Int?
    /// Whether the sheet stood still when the keyboard began to move.
    private static var keyboardMovedStill = false
    private static var busySince: CFTimeInterval = 0
    private static var busy: CFTimeInterval = 0
    private static var bodies: [String: Int] = [:]
    private static var layouts = 0
    private static var restY: CGFloat?
    private static var restScrollY: CGFloat = 0
    /// The content's height in the last still frame before a run: a change as the run starts counts.
    private static var restHeight: CGFloat = 0
    private static weak var scroll: UIScrollView?
    private static var scrollPickedAt: CFTimeInterval = 0
    private static var stillSince: CFTimeInterval?
    private static weak var stateElement: UIView?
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
        // The main thread's open awake span counts toward this frame, so work that runs across
        // frames lands in the frames it ran in.
        if busySince > 0 {
            let now = CACurrentMediaTime()
            busy += now - busySince
            busySince = now
        }
        guard let sheet, let content, let window = sheet.view.window,
              let moving = sheet.presentationController?.presentedView ?? sheet.view as UIView? else { return }
        let layer = moving.layer.presentation() ?? moving.layer
        let y = layer.convert(layer.bounds, to: window.layer).minY
        // Picked again between runs (a pushed page has its own scroll view), never during one.
        if scroll?.window == nil || (frames.isEmpty && link.timestamp - scrollPickedAt > 0.5) {
            scroll = pageScroll(in: content, window: window)
            scrollPickedAt = link.timestamp
        }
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
            restHeight = content.bounds.height
            return
        }
        if frames.isEmpty {
            guard abs(y - rest) > 0.5 || abs(scrollY - restScrollY) > 0.5 else {
                restScrollY = scrollY
                restHeight = content.bounds.height
                return
            }
        }
        if frames.isEmpty { stateElement?.accessibilityValue = "recording" }
        let still = frames.last.map { abs($0.sheetY - y) <= 0.5 && abs($0.scrollY - scrollY) <= 0.5 } ?? false
        frames.append(frame)
        stillFrames = still ? stillFrames + 1 : 0
        if !still { stillSince = nil } else if stillSince == nil { stillSince = frames[frames.count - 2].time }
        // Still for a quarter second (by the clock, not a count of frames, which a loaded Mac
        // delivers late): the drag, with its return, is over, and where the sheet stands is its
        // rest.
        if let stillSince, frame.time - stillSince >= 0.25, stillFrames >= 3 {
            let from = (rest, restScrollY, restHeight)
            restY = y
            restScrollY = scrollY
            restHeight = content.bounds.height
            finish(in: sheet.view, from: from)
            stateElement?.accessibilityValue = "idle"
        }
    }

    /// The page's scroll view: the largest one that shows in `window` (no hidden or transparent
    /// view above it, and on the screen).
    private static func pageScroll(in view: UIView, window: UIWindow) -> UIScrollView? {
        var queue = [view]
        var best: UIScrollView?
        var bestArea: CGFloat = 0
        while !queue.isEmpty {
            let next = queue.removeFirst()
            guard !next.isHidden, next.alpha > 0.01 else { continue }
            if let found = next as? UIScrollView, found.window === window {
                let shown = found.convert(found.bounds, to: window).intersection(window.bounds)
                let area = shown.isNull ? 0 : shown.width * shown.height
                if area > bestArea {
                    best = found
                    bestArea = area
                }
            }
            queue += next.subviews
        }
        return best
    }

    private static func finish(in view: UIView, from rest: (sheetY: CGFloat, scrollY: CGFloat, height: CGFloat)) {
        // `run`: the frames that moved (its length and late frames). `all`: those and the still
        // quarter second after them, whose work (a relayout as the finger lifts) counts too. Both
        // end where the keyboard began to move.
        let cut = min(keyboardMovedAt ?? frames.count, frames.count)
        let all = Array(frames.prefix(cut))
        let run = all.prefix(max(0, min(cut, frames.count - stillFrames)))
        // 0: the keyboard stood still; 1: it moved once the sheet had stopped; 2: while the
        // sheet still moved, or the sheet moved after it (its scroll may follow the keyboard).
        // A sheet that the drag moved and that had come back to where it was taken from was done:
        // a move after that is the keyboard's own (UIKit sets a form sheet lower once the keyboard
        // goes, on an iPad). One that never left (the page's scroll alone moved) was not. When the
        // keyboard's note came on the very frame the sheet arrived (sparse frames on a loaded Mac),
        // the frames after it decide: a sheet that stays at rest, or leaves it for good (the iPad's
        // new place), was done; one that leaves rest and comes back was a spring still crossing it,
        // however small its last step before the note.
        let sheetMovedAfter = cut < frames.count && frames[cut...].contains { abs($0.sheetY - frames[cut - 1].sheetY) > 0.5 }
        let sheetLeft = all.contains { abs($0.sheetY - rest.sheetY) > 0.5 }
        let backAtRest = sheetLeft && abs(frames[cut - 1].sheetY - rest.sheetY) <= 0.5
        let springCrossing = cut < frames.count && frames[cut...]
            .drop { abs($0.sheetY - rest.sheetY) <= 0.5 }
            .contains { abs($0.sheetY - rest.sheetY) <= 0.5 }
        let settled = backAtRest ? !springCrossing : keyboardMovedStill
        let keyboardMoved = keyboardMovedAt == nil ? 0 : settled && (backAtRest || !sheetMovedAfter) ? 1 : 2
        frames = []
        stillFrames = 0
        stillSince = nil
        keyboardMovedAt = nil
        // Every run is published, a single moving frame too: the test tells an undersampled
        // drag (a starved Mac) from no drag at all.
        guard !run.isEmpty else { return }
        runs += 1
        var heightChanges = 0
        var late = 0
        var previous: Frame?
        var text = "t_ms,frame_ms,sheet_y,scroll_y,content_h,busy_ms,bodies,layouts\n"
        var height = rest.height
        for (index, frame) in all.enumerated() {
            if abs(frame.contentHeight - height) > 0.5 { heightChanges += 1 }
            height = frame.contentHeight
            if let previous {
                if index < run.count, frame.time - previous.time > 1.5 * max(previous.frameLength, 1.0 / 120) { late += 1 }
            }
            text += String(format: "%.1f,%.2f,%.2f,%.2f,%.2f,%.2f,%d,%d\n", (frame.time - all[0].time) * 1000,
                           frame.frameLength * 1000, Double(frame.sheetY), Double(frame.scrollY), Double(frame.contentHeight), frame.busyMs,
                           frame.bodies, frame.layouts)
            previous = frame
        }
        let busy = all.map(\.busyMs).sorted()
        let names = all.reduce(into: [String: Int]()) { total, frame in total.merge(frame.names, uniquingKeysWith: +) }
        let sheetTravel = all.map { abs($0.sheetY - rest.sheetY) }.max() ?? 0
        let scrollTravel = all.map { abs($0.scrollY - rest.scrollY) }.max() ?? 0
        let byName = names.keys.sorted().map { "\($0):\(names[$0] ?? 0)" }.joined(separator: ",")
        let summary = String(
            format: "run=%d frames=%d heightChanges=%d bodies=%d layouts=%d late=%d busyMedianMs=%.2f busyMaxMs=%.2f busyTotalMs=%.1f sheetTravel=%.0f scrollTravel=%.0f ms=%.0f which=%@ keyboardMoved=%d scrollFrom=%.1f",
            runs, run.count, heightChanges, all.map(\.bodies).reduce(0, +), all.map(\.layouts).reduce(0, +), late,
            busy[busy.count / 2], busy.last ?? 0, busy.reduce(0, +), Double(sheetTravel), Double(scrollTravel), ((run.last?.time ?? 0) - (run.first?.time ?? 0)) * 1000, (byName.isEmpty ? "-" : byName) as NSString, keyboardMoved, Double(rest.scrollY)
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
