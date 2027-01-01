#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The words under a photo on its way (`PhotoComing`), and the light that passes through them while its
/// bytes come. The cell says it to VoiceOver.
final class ChatComingLine: UIView {
    private var sheet: Sheet?
    private(set) var words: PhotoComing.Words?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            // Two of them come on any thread.
            NotificationCenter.default.addObserver(self, selector: #selector(conditionsChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Out of sight, though still in the window: no light runs.
    var rests = false { didSet { if rests != oldValue { light() } } }

    @objc private nonisolated func conditionsChanged() {
        Task { @MainActor [weak self] in self?.light() }
    }

    /// The same words with another share change in place; other words come once these have faded.
    func say(_ text: String, words: PhotoComing.Words, font: UIFont, trailing: Bool, animated: Bool) {
        layer.removeAnimation(forKey: "opacity")
        let wasHidden = isHidden || alpha == 0 || sheet == nil
        isHidden = false
        alpha = 1
        if let sheet, self.words == words, !wasHidden {
            if sheet.label.text != text { sheet.label.text = text }
            if sheet.frame != bounds { sheet.frame = bounds }
            return
        }
        self.words = words
        // Nobody sees the one of a line that was hidden: it takes the new words.
        let old = wasHidden ? nil : sheet
        let new = (wasHidden ? sheet : nil) ?? Sheet()
        new.set(text, font: font, trailing: trailing)
        new.frame = bounds
        if new.superview == nil { addSubview(new) }
        sheet = new
        light()
        guard animated, window != nil else {
            old?.removeFromSuperview()
            return
        }
        // One after the other: words fading through words read as neither.
        new.alpha = 0
        let leaves = old == nil ? 0 : Motion.crossfadeDuration
        UIView.animate(withDuration: leaves, delay: 0, options: [.curveLinear, .allowUserInteraction]) { old?.alpha = 0 } completion: { _ in old?.removeFromSuperview() }
        UIView.animate(withDuration: Motion.crossfadeDuration, delay: leaves, options: [.curveLinear, .allowUserInteraction]) { new.alpha = 1 }
    }

    /// At once, it keeps its sheet: making one costs more than all else a photo scrolled into view does.
    func hide(over seconds: TimeInterval) {
        words = nil
        guard seconds > 0 else {
            guard !isHidden else { return }
            isHidden = true
            for view in subviews where view !== sheet { view.removeFromSuperview() }
            sheet?.layer.removeAnimation(forKey: "opacity")
            sheet?.alpha = 1
            return light()
        }
        guard !isHidden, let sheet else { return }
        self.sheet = nil
        UIView.animate(withDuration: seconds, delay: 0, options: [.curveEaseIn, .allowUserInteraction]) { sheet.alpha = 0 } completion: { _ in
            sheet.removeFromSuperview()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        light()
    }

    private func light() {
        let process = ProcessInfo.processInfo
        sheet?.isLit = window != nil && !rests && words != nil && words != .waiting && !Motion.prefersCrossfade && !process.isLowPowerModeEnabled
            && process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    #if DEBUG
    var textForTest: String? { isHidden ? nil : sheet?.label.text }
    var isLitForTest: Bool { sheet?.isLit ?? false }
    #endif

    /// A strip of ink with a light in it, seen through the words.
    private final class Sheet: UIView {
        let label = UILabel()
        private let ink = CAGradientLayer()
        private var trailing = false
        private var font: UIFont?
        private static let pass = "light"

        init() {
            super.init(frame: .zero)
            label.textAlignment = .left
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.6
            mask = label
            let band = Motion.comingLightWidth
            // As wide as to cover the words wherever its light stands.
            ink.bounds = CGRect(x: 0, y: 0, width: 2 * (Motion.comingLightTravel + 2 * band + CGFloat(FixedChoices.messagesColumnMaxWidth)), height: 200)
            ink.startPoint = CGPoint(x: 0, y: 0.5)
            ink.endPoint = CGPoint(x: 1, y: 0.5)
            let half = Double(band / 2 / ink.bounds.width)
            ink.locations = [0, 0.5 - half, 0.5, 0.5 + half, 1].map { NSNumber(value: $0) }
            layer.addSublayer(ink)
            paint()
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (sheet: Sheet, _: UITraitCollection) in sheet.paint() }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func set(_ text: String, font: UIFont, trailing: Bool) {
            if label.text != text { label.text = text }
            if self.font != font {
                self.font = font
                // Its share counts up without the words beside it moving.
                label.font = UIFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: [[
                    UIFontDescriptor.FeatureKey.type: kNumberSpacingType, UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
                ]]]), size: 0)
            }
            guard self.trailing != trailing else { return }
            self.trailing = trailing
            label.textAlignment = trailing ? .right : .left
            setNeedsLayout()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            paint()
        }

        private func paint() {
            let base = Palette.inkSecondary.resolvedColor(with: traitCollection).cgColor
            let high = traitCollection.accessibilityContrast == .high
            let lit = Palette.ink.resolvedColor(with: traitCollection).withAlphaComponent(
                traitCollection.userInterfaceStyle == .dark ? 1 : high ? FixedChoices.messagesComingLitHighContrast : FixedChoices.messagesComingLit
            ).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ink.colors = [base, base, lit, base, base]
            CATransaction.commit()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            label.frame = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ink.position = CGPoint(x: start - Motion.comingLightWidth, y: bounds.midY)
            CATransaction.commit()
            if isLit, litFrom != start { light() }
        }

        /// The light crosses the end the words stand at.
        private var start: CGFloat { trailing ? max(0, bounds.width - Motion.comingLightTravel) : 0 }
        private var litFrom: CGFloat?

        var isLit = false {
            didSet {
                guard isLit != oldValue else { return }
                if isLit { light() } else { ink.removeAnimation(forKey: Self.pass) }
            }
        }

        private func light() {
            litFrom = start
            let start = self.start - Motion.comingLightWidth, end = start + Motion.comingLightTravel + 2 * Motion.comingLightWidth
            let pass = CAKeyframeAnimation(keyPath: "position.x")
            pass.values = effectiveUserInterfaceLayoutDirection == .rightToLeft ? [end, start, start] : [start, end, end]
            pass.keyTimes = [0, NSNumber(value: Motion.comingLightPass), 1]
            pass.duration = Motion.comingLightPeriod
            pass.repeatCount = .infinity
            // Counted from one clock, so all the lines on screen are lit as one.
            pass.beginTime = (CACurrentMediaTime() / Motion.comingLightPeriod).rounded(.down) * Motion.comingLightPeriod
            pass.isRemovedOnCompletion = false
            // Slow enough that nobody sees the rate, and the screen may rest.
            pass.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            ink.add(pass, forKey: Self.pass)
        }
    }
}
#endif
