#if canImport(UIKit)
import BrowserCore
import QuartzCore
import UIKit

/// A frame-by-frame record of the page moving between its frame and its card, for the motion
/// measurements (docs/research/tab-gallery-feel.md): where the finger was, where the page and the
/// card under it showed, and when. Off in a normal launch: with `-PlainGalleryTrace` in an
/// isolated test run (or switched on by a package test) each run's table is the value of a hidden
/// accessibility element (`plainGalleryTrace`) as it ends, which a UI test reads and attaches:
/// nothing is written on the phone. One check of `isOn` per frame when off.
@MainActor
enum TransitionTrace {
    static let argument = "-PlainGalleryTrace"
    static var isOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains(argument)
    static let identifier = "plainGalleryTrace"
    /// The finished runs' tables, newest last (package tests read them).
    private(set) static var finished: [String] = []
    private static weak var element: UIView?

    struct Frame {
        var time: CFTimeInterval
        /// The display's frame length as the link reports it.
        var frameLength: CFTimeInterval
        var settling: Bool
        var touches: Int
        var touchTime: CFTimeInterval
        var finger: CGPoint
        var progress: CGFloat
        /// The page as set (model) and as shown (presentation), in the container.
        var model: CGRect
        var shown: CGRect
        /// The card's picture under the page, as shown.
        var under: CGRect
        /// The longest gesture update since the last frame, in milliseconds.
        var cost: Double
    }

    private static var frames: [Frame] = []
    private static var touches = 0
    private static var touchTime: CFTimeInterval = 0
    private static var finger: CGPoint = .zero
    private static var cost: Double = 0
    private static var runs = 0

    /// Package tests switch it on and off.
    static func record(_ on: Bool) {
        isOn = on
        finished = []
        frames = []
    }

    /// A gesture update: the finger's translation, and how long the update took.
    static func touch(_ translation: CGPoint, began: CFTimeInterval) {
        guard isOn else { return }
        let now = CACurrentMediaTime()
        touches += 1
        touchTime = now
        finger = translation
        cost = max(cost, (now - began) * 1000)
    }

    static func frame(
        link: CADisplayLink, settling: Bool, progress: CGFloat, model: CGRect, shown: CGRect, under: CGRect
    ) {
        guard isOn else { return }
        if frames.isEmpty { frames.reserveCapacity(2048) }
        frames.append(Frame(
            time: link.timestamp, frameLength: link.targetTimestamp - link.timestamp, settling: settling,
            touches: touches, touchTime: touchTime, finger: finger, progress: progress, model: model,
            shown: shown, under: under, cost: cost
        ))
        touches = 0
        cost = 0
    }

    /// The run ended: its table becomes the hidden element's value in `view`'s window, headed by
    /// the run's number so a test can tell a new one from the last.
    static func end(_ end: String, in view: UIView) {
        guard isOn, !frames.isEmpty else { return }
        var text = "t_ms,frame_ms,settling,touches,touch_age_ms,finger_x,finger_y,progress,"
            + "model_x,model_y,model_w,model_h,shown_x,shown_y,shown_w,shown_h,under_x,under_y,under_w,under_h,cost_ms\n"
        let start = frames[0].time
        func f(_ value: CGFloat) -> String { String(format: "%.3f", Double(value)) }
        for frame in frames {
            let age = frame.touchTime > 0 ? (frame.time - frame.touchTime) * 1000 : -1
            text += [
                f((frame.time - start) * 1000), f(frame.frameLength * 1000), frame.settling ? "1" : "0",
                String(frame.touches), f(age), f(frame.finger.x), f(frame.finger.y), f(frame.progress),
                f(frame.model.minX), f(frame.model.minY), f(frame.model.width), f(frame.model.height),
                f(frame.shown.minX), f(frame.shown.minY), f(frame.shown.width), f(frame.shown.height),
                f(frame.under.minX), f(frame.under.minY), f(frame.under.width), f(frame.under.height),
                f(frame.cost),
            ].joined(separator: ",") + "\n"
        }
        text += "# end \(end)\n"
        frames = []
        touchTime = 0
        finger = .zero
        runs += 1
        finished = [text]
        guard let window = view.window else { return }
        let mark = element ?? {
            let mark = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            mark.isUserInteractionEnabled = false
            mark.isAccessibilityElement = true
            mark.accessibilityIdentifier = identifier
            mark.accessibilityLabel = "Gallery trace"
            element = mark
            return mark
        }()
        if mark.window !== window { window.addSubview(mark) }
        mark.accessibilityValue = "run \(runs)\n" + text
    }
}
#endif
