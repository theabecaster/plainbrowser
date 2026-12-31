#if os(iOS) && DEBUG
import BrowserCore
import QuartzCore
import UIKit

/// A reaction frame by frame, as drawn: its pill, its row and the rows beside it, with each measure
/// and apply on the way. For tests (`-PlainReactionProbe` in a UI test: a `plainReactionProbe` element).
@MainActor final class ReactionProbe: NSObject {
    static let isOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainReactionProbe")

    struct Frame {
        var ms: Double
        /// In the window, as drawn; nil: no pill, or none drawn yet.
        var pill: CGRect?
        var pillOpacity: Double
        var pillText: String
        /// The drawn tops of the row before, the message's own, and the two after it.
        var tops: [Int: CGFloat]
        var offset: CGFloat
        /// The message as its menu draws it.
        var lifted: CGRect?
    }

    private(set) var frames: [Frame] = []
    private(set) var marks: [(ms: Double, what: String)] = []
    private(set) var applyMs: [Double] = []
    private let start = CACurrentMediaTime()
    private weak var controller: ConversationViewController?
    private let message: UUID
    private var link: CADisplayLink?
    private var mark: UIView?

    init(_ controller: ConversationViewController, message: UUID, seconds: Double = 1.6) {
        self.controller = controller
        self.message = message
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.end() }
    }

    func note(_ what: String) { marks.append(((CACurrentMediaTime() - start) * 1000, what)) }
    func noteApply(_ duration: Duration) {
        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        applyMs.append(ms)
        note(String(format: "applied %.2f ms", ms))
    }

    func count(_ prefix: String) -> Int { marks.count { $0.what.hasPrefix(prefix) } }

    @objc private func tick() {
        guard let controller, let index = controller.indexByMessage[message] else { return }
        let list = controller.collectionView
        func cell(_ index: Int) -> ChatMessageCell? { list.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell }
        let own = cell(index)
        var tops: [Int: CGFloat] = [:]
        for step in -1...2 {
            if let row = cell(index + step), let top = Self.drawn(row)?.minY { tops[step] = top }
        }
        let pill = own?.reactionsView
        let lifted = own.flatMap { own in ChatMessageCell.mirror(of: own.liftView).flatMap { Self.drawn($0) } }
        frames.append(Frame(
            ms: (CACurrentMediaTime() - start) * 1000, pill: pill.flatMap { Self.drawn($0) },
            pillOpacity: Double(pill?.layer.presentation()?.opacity ?? 0), pillText: (pill as? UILabel)?.text ?? "",
            tops: tops, offset: list.layer.presentation()?.bounds.minY ?? list.contentOffset.y, lifted: lifted
        ))
    }

    private func end() {
        link?.invalidate()
        link = nil
        guard Self.isOn, let window = controller?.view.window else { return }
        let mark = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        mark.isUserInteractionEnabled = false
        mark.isAccessibilityElement = true
        mark.accessibilityIdentifier = "plainReactionProbe"
        mark.accessibilityLabel = "Reaction probe"
        mark.accessibilityValue = report
        window.addSubview(mark)
        self.mark = mark
    }

    func clear() { mark?.removeFromSuperview() }

    var isRunning: Bool { link != nil }

    /// One line per frame that differs from the last, and every mark.
    var report: String {
        var lines: [(Double, String)] = marks.map { ($0.ms, String(format: "%7.1f  -- %@", $0.ms, $0.what)) }
        var last = ""
        for frame in frames {
            let pill = frame.pill.map { String(format: "x %.1f y %.1f w %.1f h %.1f a %.2f", $0.minX, $0.minY, $0.width, $0.height, frame.pillOpacity) } ?? "none"
            let tops = (-1...2).map { step in frame.tops[step].map { String(format: "%.1f", $0) } ?? "-" }.joined(separator: " ")
            let lifted = frame.lifted.map { String(format: " lifted y %.1f h %.1f", $0.minY, $0.height) } ?? ""
            let text = "pill \(pill) \(frame.pillText) rows \(tops) offset \(String(format: "%.1f", frame.offset))\(lifted)"
            if text != last { lines.append((frame.ms, String(format: "%7.1f  %@", frame.ms, text))) }
            last = text
        }
        return lines.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n")
    }

    /// `view`'s bounds in its window as the screen shows them: each layer's drawn place on the way up.
    static func drawn(_ view: UIView) -> CGRect? {
        guard view.window != nil, let first = view.layer.presentation() else { return nil }
        var rect = first.bounds
        var layer: CALayer = view.layer
        while let parent = layer.superlayer {
            let shown = layer.presentation() ?? layer
            let anchor = CGPoint(x: shown.bounds.minX + shown.anchorPoint.x * shown.bounds.width, y: shown.bounds.minY + shown.anchorPoint.y * shown.bounds.height)
            rect = rect.offsetBy(dx: -anchor.x, dy: -anchor.y).applying(shown.affineTransform())
                .offsetBy(dx: shown.position.x, dy: shown.position.y)
            layer = parent
        }
        return rect
    }
}
#endif
