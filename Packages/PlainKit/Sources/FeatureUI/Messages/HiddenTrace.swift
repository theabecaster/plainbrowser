#if os(iOS) && DEBUG
import BrowserCore
import QuartzCore
import UIKit

/// A frame-by-frame record of a hidden message's cover opening or closing, for the motion
/// measurements (docs/research/hidden-rework.md): the history's scroll offset, where the message
/// acted on and the row under the eye showed on screen, and the cover's frame and opacity, as
/// drawn (presentation layers), every frame for `length` seconds from the change. Debug builds
/// only: with `-PlainHiddenTrace` in an isolated test run the table is the value of a hidden
/// accessibility element (`plainHiddenTrace`) once it ends, which a UI test reads and attaches.
/// Nothing is written on the phone.
@MainActor
final class HiddenTrace: NSObject {
    static let isOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainHiddenTrace")
    static let identifier = "plainHiddenTrace"
    /// How long a run records: the slowest motion and its tail.
    static let length: CFTimeInterval = 1.0

    private static var current: HiddenTrace?
    private static var runs = 0
    private static weak var element: UIView?

    private weak var controller: ConversationViewController?
    private let kind: String
    private let target: UUID?
    private let eye: ChatTimeline.RowID?
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var lines: [String] = []

    /// Starts a run before the change is made: the first line is the screen as it was.
    static func begin(_ kind: String, target: UUID?, in controller: ConversationViewController) {
        guard isOn, controller.isViewLoaded else { return }
        current?.finish()
        let trace = HiddenTrace(kind: kind, target: target, controller: controller)
        current = trace
        trace.startLink()
    }

    private init(kind: String, target: UUID?, controller: ConversationViewController) {
        self.kind = kind
        self.target = target
        self.controller = controller
        let collection = controller.collectionView
        // The row under the middle of the history: what the reader's eye is on.
        let middle = CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)
        let path = collection.indexPathForItem(at: middle)
            ?? collection.indexPathsForVisibleItems.sorted().dropFirst(collection.indexPathsForVisibleItems.count / 2).first
        eye = path.flatMap { controller.rows.indices.contains($0.item) ? controller.rows[$0.item].id : nil }
        super.init()
        start = CACurrentMediaTime()
        lines.append(Self.header)
        lines.append(sample(time: 0, frame: 0))
    }

    private static let header = "t_ms,frame_ms,offset,content_h,target_top,target_h,eye_top,cover_y,cover_w,cover_h,cover_a,glyph_a,content_a,footer_y"

    private func startLink() {
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Each line's time is when its frame shows (`targetTimestamp`), after the change was
        // made, so it is never 0: 0 is the line before the change.
        let time = link.targetTimestamp - start
        lines.append(sample(time: time, frame: link.targetTimestamp - link.timestamp))
        if time >= Self.length { finish() }
    }

    /// One line: what shows now.
    private func sample(time: CFTimeInterval, frame: CFTimeInterval) -> String {
        guard let controller else { return "" }
        let collection = controller.collectionView
        let shownBounds = collection.layer.presentation()?.bounds ?? collection.bounds
        let offset = shownBounds.minY
        func f(_ value: CGFloat) -> String { String(format: "%.2f", Double(value)) }
        func top(of id: ChatTimeline.RowID?) -> (CGFloat, CGFloat)? {
            guard let id, let index = controller.rows.firstIndex(where: { $0.id == id }),
                  let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) else { return nil }
            let shown = cell.layer.presentation()?.frame ?? cell.frame
            return (shown.minY - offset + collection.frame.minY, shown.height)
        }
        let targetRow = target.flatMap { id in controller.rows.first { $0.id.message == id && $0.id.part == .message }?.id }
        let targetShown = top(of: targetRow)
        let eyeShown = top(of: eye)
        var cover = "-,-,-,-,-,-,-"
        if let targetRow, let index = controller.rows.firstIndex(where: { $0.id == targetRow }),
           let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell {
            let parts = cell.debugCoverParts()
            cover = [
                parts.cover.map { f($0.minY) } ?? "-", parts.cover.map { f($0.width) } ?? "-", parts.cover.map { f($0.height) } ?? "-",
                parts.coverAlpha.map { f($0) } ?? "-", parts.glyphAlpha.map { f($0) } ?? "-", parts.contentAlpha.map { f($0) } ?? "-",
                parts.footerY.map { f($0) } ?? "-",
            ].joined(separator: ",")
        }
        return [
            String(format: "%.1f", time * 1000), String(format: "%.1f", frame * 1000), f(offset), f(collection.contentSize.height),
            targetShown.map { f($0.0) } ?? "-", targetShown.map { f($0.1) } ?? "-", eyeShown.map { f($0.0) } ?? "-", cover,
        ].joined(separator: ",")
    }

    private func finish() {
        link?.invalidate()
        link = nil
        if Self.current === self { Self.current = nil }
        guard let controller, let window = controller.view.window else { return }
        Self.runs += 1
        let mark = Self.element ?? {
            let mark = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            mark.isUserInteractionEnabled = false
            mark.isAccessibilityElement = true
            mark.accessibilityIdentifier = Self.identifier
            mark.accessibilityLabel = "Hidden trace"
            Self.element = mark
            return mark
        }()
        if mark.window !== window { window.addSubview(mark) }
        mark.accessibilityValue = "run \(Self.runs) \(kind)\n" + lines.joined(separator: "\n") + "\n# end\n"
    }
}
#endif
