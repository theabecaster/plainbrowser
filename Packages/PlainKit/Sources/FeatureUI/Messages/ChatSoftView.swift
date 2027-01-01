#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The soft pictures over a photo on its way (`PhotoSoftness`), the softest on top. It only fades
/// them, in the render server: between two reports nothing runs, however long that takes.
final class ChatSoftView: UIView {
    private var sheets: [UIImageView] = []
    private var glide: SoftGlide
    /// The last soft picture still over the photo: the level the bytes can reach.
    private let waitingLevels: Double
    private(set) var isClearing = false

    /// - Parameter steps: `PhotoSoftness.waiting`'s. The last is the picture under this view.
    init(steps: [UIImage], reached: Double) {
        waitingLevels = Double(max(0, steps.count - 1))
        glide = SoftGlide(from: 0, to: reached * waitingLevels, start: 0, duration: 0)
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        for step in steps.dropLast() { add(step) }
        show()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Under the ones there.
    private func add(_ image: UIImage) {
        let sheet = UIImageView(image: image)
        sheet.contentMode = .scaleAspectFill
        sheet.clipsToBounds = true
        sheet.frame = bounds
        sheet.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        insertSubview(sheet, at: 0)
        sheets.append(sheet)
    }

    /// - Parameter seconds: 0 puts it there.
    func follow(_ reached: Double, over seconds: TimeInterval) {
        guard !isClearing, reached * waitingLevels > glide.to else { return }
        move(to: reached * waitingLevels, over: window == nil ? 0 : seconds, eases: false)
    }

    /// From what is on screen to the photo itself, which is under this view by now.
    func clear(through steps: [UIImage], done: @escaping () -> Void) {
        isClearing = true
        UIView.performWithoutAnimation { for step in steps { add(step) } }
        CATransaction.begin()
        CATransaction.setCompletionBlock(done)
        move(to: Double(sheets.count), over: Motion.unblur, eases: true)
        CATransaction.commit()
    }

    private func move(to level: Double, over seconds: TimeInterval, eases: Bool) {
        let now = CACurrentMediaTime()
        let from = min(glide.level(at: now), level)
        glide = SoftGlide(from: from, to: level, start: now, duration: seconds, eases: eases)
        show()
        guard seconds > 0, level > from else { return }
        // Each sheet's own part of one move: enough points for the longest to look even.
        let points = 30
        for (index, sheet) in sheets.enumerated() {
            let start = PhotoSoftness.opacity(index, at: from)
            guard start != PhotoSoftness.opacity(index, at: level) else { continue }
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = (0...points).map { PhotoSoftness.opacity(index, at: from + (level - from) * glide.share(Double($0) / Double(points))) }
            fade.duration = seconds
            sheet.layer.add(fade, forKey: Self.fade)
        }
    }

    private static let fade = "soften"

    /// Each sheet where the move ends. One that is covered whole, or gone, is not drawn.
    private func show() {
        UIView.performWithoutAnimation {
            for (index, sheet) in sheets.enumerated() {
                sheet.layer.removeAnimation(forKey: Self.fade)
                sheet.alpha = PhotoSoftness.opacity(index, at: glide.to)
                sheet.isHidden = Double(index) > glide.to.rounded(.up) || Double(index + 1) <= glide.from
            }
        }
    }

    #if DEBUG
    var levelForTest: Double { glide.to }
    var sheetsForTest: Int { sheets.count }
    #endif
}
#endif
