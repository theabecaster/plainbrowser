#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The phone bar's grabber: it says the bar pulls up. It only draws: no touches, and no element of its own for VoiceOver (the address
/// carries the tab count and Show All Tabs). It hides where the host's text would come within `FixedChoices.pillGrabberClearance` of it.
final class PillGrabber: UIView {
    private var isWanted = false
    private var fits = true
    private var isPrivate = false

    static var size: CGSize {
        CGSize(width: FixedChoices.pillGrabberWidth, height: FixedChoices.pillGrabberHeight)
    }

    override init(frame: CGRect) {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.cornerRadius = Self.size.height / 2
        layer.cornerCurve = .continuous
        isHidden = true
        applyLook()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `ControlRules.barGrabber`.
    func setWanted(_ wanted: Bool) {
        guard wanted != isWanted else { return }
        isWanted = wanted
        updateHidden()
    }

    func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        applyLook()
    }

    func setFade(_ alpha: CGFloat) {
        if self.alpha != alpha { self.alpha = alpha }
    }

    /// `hostTextTop`: the top of the host's line, in the same space.
    func place(in content: CGRect, hostTextTop: CGFloat) {
        let size = Self.size
        let frame = CGRect(
            x: content.midX - size.width / 2, y: content.minY + CGFloat(FixedChoices.pillGrabberInset),
            width: size.width, height: size.height
        )
        if self.frame != frame { self.frame = frame }
        let fits = hostTextTop - frame.maxY >= CGFloat(FixedChoices.pillGrabberClearance)
        guard fits != self.fits else { return }
        self.fits = fits
        updateHidden()
    }

    private func updateHidden() {
        let hidden = !(isWanted && fits)
        if isHidden != hidden { isHidden = hidden }
    }

    private func applyLook() {
        backgroundColor = isPrivate ? Palette.privateGlyphDimmed : Palette.sheetGrabber
    }
}
#endif
