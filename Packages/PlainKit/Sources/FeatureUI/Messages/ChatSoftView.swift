#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The soft pictures over a photo on its way (`PhotoSoftness`), the softest on top. It only fades
/// them, in the render server: between two reports nothing runs, however long that takes. A tile keeps
/// its own, for the next photo it shows, with only the sheets that are seen: every view in a cell costs
/// each time the cell is reused.
final class ChatSoftView: UIView {
    private var pictures: [UIImage] = []
    /// Of the first pictures. One that is hidden holds none.
    private var sheets: [UIImageView] = []
    private var glide = SoftGlide(from: 0, to: 0, start: 0, duration: 0)
    /// The last soft picture still over the photo: the level the bytes can reach.
    private var waitingLevels = 0.0
    private(set) var isClearing = false
    /// Which photo it stands for, counted: an end that comes late is not the next one's.
    private(set) var stands = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    /// - Parameter steps: `PhotoSoftness.waiting`'s. The last is the picture under this view.
    func stand(_ steps: [UIImage], reached: Double) {
        stands += 1
        pictures = Array(steps.dropLast())
        waitingLevels = Double(pictures.count)
        glide = SoftGlide(from: reached * waitingLevels, to: reached * waitingLevels, start: 0, duration: 0)
        isClearing = false
        while sheets.count > pictures.count { sheets.removeLast().removeFromSuperview() }
        show()
        isHidden = false
    }

    /// Nothing of its photo stays.
    func rest() {
        isHidden = true
        isClearing = false
        pictures = []
        for sheet in sheets { hide(sheet) }
    }

    private func hide(_ sheet: UIImageView) {
        guard !sheet.isHidden else { return }
        sheet.isHidden = true
        sheet.image = nil
        sheet.layer.removeAnimation(forKey: Self.fade)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Under the ones there.
    private func addSheet() {
        let sheet = UIImageView()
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
        pictures += steps
        CATransaction.begin()
        CATransaction.setCompletionBlock(done)
        move(to: Double(pictures.count), over: Motion.unblur, eases: true)
        CATransaction.commit()
    }

    private func move(to level: Double, over seconds: TimeInterval, eases: Bool) {
        let now = CACurrentMediaTime()
        let from = min(glide.level(at: now), level)
        glide = SoftGlide(from: from, to: level, start: now, duration: seconds, eases: eases)
        show()
        guard seconds > 0, level > from else { return }
        for (index, sheet) in sheets.enumerated() {
            let start = PhotoSoftness.opacity(index, at: from)
            guard start != PhotoSoftness.opacity(index, at: level) else { continue }
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            let times = eases ? Self.easedTimes : PhotoSoftness.turns(index, from: from, to: level)
            fade.values = times.map { PhotoSoftness.opacity(index, at: from + (level - from) * glide.share($0)) }
            fade.keyTimes = times.map { NSNumber(value: $0) }
            fade.duration = seconds
            sheet.layer.add(fade, forKey: Self.fade)
        }
    }

    private static let fade = "soften"
    /// Enough points for the longest to look even.
    private static let easedTimes = (0...30).map { Double($0) / 30 }

    /// Each sheet where the move ends. One that is covered whole, or gone, is not drawn.
    private func show() {
        UIView.performWithoutAnimation {
            let seen = min(pictures.count, Int(glide.to.rounded(.up)) + 1)
            while sheets.count < seen { addSheet() }
            for (index, sheet) in sheets.enumerated() {
                guard index < seen, Double(index + 1) > glide.from else {
                    hide(sheet)
                    continue
                }
                sheet.layer.removeAnimation(forKey: Self.fade)
                if sheet.image !== pictures[index] { sheet.image = pictures[index] }
                sheet.alpha = PhotoSoftness.opacity(index, at: glide.to)
                sheet.isHidden = false
            }
        }
    }

    #if DEBUG
    var levelForTest: Double { glide.to }
    var picturesForTest: [UIImage?] { sheets.map { $0.isHidden ? nil : $0.image } }
    #endif
}
#endif
