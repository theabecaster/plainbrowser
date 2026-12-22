#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import UIKit

/// The countdown's ring (chat-timer-plan §4.1): a thin track and the share of the span gone. The
/// fill is one Core Animation from where it is to full at the end, so it moves in the render
/// server at the screen's rate with no work on the main thread; under Reduce Motion it steps once
/// a minute (`step`). At zero it is closed.
final class CountdownRingView: UIView {
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()
    private var animatingTo: Date?
    /// The countdown shown: a cell configured before it is on screen starts its fill once it is.
    private var shown: (countdown: ChatCountdown, reduceMotion: Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        for l in [track, fill] {
            l.fillColor = UIColor.clear.cgColor
            l.lineCap = .round
            layer.addSublayer(l)
        }
        fill.strokeEnd = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let line = max(1.5, bounds.width * CGFloat(FixedChoices.messagesCountdownRingLine))
        let rect = bounds.insetBy(dx: line / 2, dy: line / 2)
        // From the top, clockwise in every language (ui-motion: a clock is not text direction).
        let path = UIBezierPath(arcCenter: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true)
        for l in [track, fill] {
            l.frame = bounds
            l.path = path.cgPath
            l.lineWidth = line
        }
    }

    func setColors(ink: UIColor, track trackColor: UIColor) {
        fill.strokeColor = ink.cgColor
        track.strokeColor = trackColor.cgColor
    }

    /// Shows the countdown at `now`: running, the fill moves to full by itself at `end`
    /// (`reduceMotion`: held at the current minute's share, stepped by `step`); otherwise full.
    func show(_ c: ChatCountdown, now: Date, reduceMotion: Bool) {
        shown = (c, reduceMotion)
        let progress = c.isRunning(at: now) ? c.progress(at: now) : 1
        guard c.isRunning(at: now), !reduceMotion, window != nil else {
            fill.removeAllAnimations()
            animatingTo = nil
            Self.withoutAnimation { fill.strokeEnd = reduceMotion && c.isRunning(at: now) ? Self.minuteStep(c, now: now) : CGFloat(progress) }
            return
        }
        // Already on its way to this end: leave the running animation alone.
        if animatingTo == c.end, fill.animation(forKey: "fill") != nil { return }
        animatingTo = c.end
        Self.withoutAnimation { fill.strokeEnd = 1 }
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = progress
        animation.toValue = 1
        animation.duration = max(0.01, c.end.timeIntervalSince(now))
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.isRemovedOnCompletion = true
        let rate = FixedChoices.messagesCountdownRingRate
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: Float(rate.minimum), maximum: Float(rate.maximum), preferred: 0)
        fill.add(animation, forKey: "fill")
    }

    #if DEBUG
    /// The fill is moving to full by itself (`ChatMessageLiftTests`).
    var isFilling: Bool { fill.animation(forKey: "fill") != nil }
    /// The fill's frame rate, while it moves (`CountdownViewTests`).
    var fillingRate: CAFrameRateRange? { fill.animation(forKey: "fill")?.preferredFrameRateRange }
    #endif

    private static func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    /// Reduce Motion: the share at the start of the current minute (§14 A3).
    static func minuteStep(_ c: ChatCountdown, now: Date) -> CGFloat {
        let span = c.end.timeIntervalSince(c.start)
        guard span > 0 else { return 1 }
        let gone = floor(now.timeIntervalSince(c.start) / 60) * 60
        return CGFloat(min(1, max(0, gone / span)))
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Off screen: the animation goes (loops only on screen, ui-motion §5.6); back on screen,
        // the next `show` starts it from where the time is.
        if window == nil {
            fill.removeAllAnimations()
            animatingTo = nil
        } else if let shown {
            show(shown.countdown, now: Date(), reduceMotion: shown.reduceMotion)
        }
    }
}

/// An answer button under someone else's countdown: its emoji, then its word ("👍 I'm in",
/// countdown-answers-clear, owner 2026-12-16), on a quiet paper face with a firm edge (no shadow:
/// no button in the chat has one). Drawn at its layout's height; it takes taps 44 pt tall. The
/// conversation's tap answers (`part(at:)`); VoiceOver activates it as a button and hears the word
/// alone (the emoji is silent). On an answer the emoji is what flies to the reaction chip
/// (`emojiView`, `ChatMessageCell.showCountdown`).
final class CountdownCapsule: UIButton {
    private(set) var answer: CountdownAnswer = .going
    let emojiView = UILabel()
    let wordView = UILabel()
    /// VoiceOver's double tap (the view takes no touches of its own).
    var onActivate: ((CountdownAnswer) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for label in [emojiView, wordView] {
            label.isAccessibilityElement = false
            label.adjustsFontForContentSizeCategory = false
            addSubview(label)
        }
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// In a column the emoji and word start at the leading inset (the three line up); in a row
    /// they sit in the middle of their own fitted width.
    private var leading = false

    func show(_ answer: CountdownAnswer, font: UIFont, leading: Bool = false) {
        self.answer = answer
        self.leading = leading
        emojiView.font = font
        wordView.font = font
        emojiView.text = CountdownWording.emoji(answer)
        wordView.text = CountdownWording.capsule(answer)
        wordView.textColor = Palette.ink
        backgroundColor = waiting == .waiting ? Palette.pressed : Palette.paperCard
        accessibilityLabel = CountdownWording.capsule(answer)
        accessibilityIdentifier = "chat.countdown.answer.\(answer.rawValue)"
        updateEdge()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        let emoji = emojiView.sizeThatFits(bounds.size), word = wordView.sizeThatFits(bounds.size)
        let inset = ChatRowLayout.capsuleInset
        let wordWidth = min(word.width, bounds.width - 2 * inset - emoji.width - ChatRowLayout.capsuleEmojiGap)
        let startX = leading ? inset : max(inset, (bounds.width - emoji.width - ChatRowLayout.capsuleEmojiGap - wordWidth) / 2)
        let flipped = effectiveUserInterfaceLayoutDirection == .rightToLeft
        emojiView.frame = CGRect(x: startX, y: ((bounds.height - emoji.height) / 2).rounded(), width: emoji.width, height: emoji.height)
        wordView.frame = CGRect(
            x: emojiView.frame.maxX + ChatRowLayout.capsuleEmojiGap, y: ((bounds.height - word.height) / 2).rounded(),
            width: max(0, wordWidth), height: word.height
        )
        // Right to left: the emoji leads from the right, the word after it.
        if flipped {
            for view in [emojiView, wordView] { view.frame.origin.x = bounds.width - view.frame.maxX }
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateEdge()
    }

    /// The edge in the ink's own tone, firm enough to read as a button on the paper (the face
    /// alone is 1.02:1 to the ground): 16% by day, 24% by night, more under Increase Contrast.
    private func updateEdge() {
        let high = traitCollection.accessibilityContrast == .high
        let dark = traitCollection.userInterfaceStyle == .dark
        if waiting == .waiting {
            layer.borderColor = Palette.accent.resolvedColor(with: traitCollection).withAlphaComponent(high ? 0.9 : 0.6).cgColor
            return
        }
        layer.borderColor = Palette.ink.resolvedColor(with: traitCollection)
            .withAlphaComponent(high ? 0.45 : (dark ? 0.24 : 0.16)).cgColor
    }

    /// How this answer stands while one is being taken (countdown-answer-pending).
    enum Waiting: Equatable {
        case none
        /// Tapped, not yet shown by the bubble: the press's tint holds and the emoji breathes.
        case waiting
        /// Another answer waits: this one steps back.
        case calm
    }

    private(set) var waiting: Waiting = .none
    private static let breathKey = "answer.wait"

    /// Idempotent: a configure that reset the capsule (its alpha, its tint) gets the look back,
    /// and a breath already running keeps its phase.
    func setWaiting(_ next: Waiting) {
        let changed = next != waiting
        waiting = next
        let still = Motion.prefersCrossfade
        let apply = {
            self.alpha = next == .calm ? Motion.answerWaitCalm : 1
            self.backgroundColor = next == .waiting ? Palette.pressed : Palette.paperCard
            self.emojiView.alpha = next == .waiting && still ? Motion.typingDotStill : 1
        }
        if changed {
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
        } else {
            apply()
        }
        if next != .waiting || still { emojiView.layer.removeAnimation(forKey: Self.breathKey) }
        if next == .waiting, !still, emojiView.layer.animation(forKey: Self.breathKey) == nil {
            let breath = CABasicAnimation(keyPath: "opacity")
            breath.fromValue = 1
            breath.toValue = Motion.answerWaitRest
            breath.duration = Motion.answerWaitPeriod / 2
            breath.autoreverses = true
            breath.repeatCount = .infinity
            breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            emojiView.layer.add(breath, forKey: Self.breathKey)
        }
        accessibilityTraits = next == .waiting ? [.button, .selected] : .button
        updateEdge()
    }

    func clearRefused() { layer.removeAnimation(forKey: "answer.refused") }

    /// The answer could not be taken: its edge turns Coral for a moment, then back.
    func showRefused() {
        let coral = Palette.coral.cgColor
        let edge = CABasicAnimation(keyPath: "borderColor")
        edge.fromValue = coral
        edge.toValue = layer.borderColor
        edge.duration = FixedChoices.messagesCountdownAnswerFailedSeconds
        edge.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(edge, forKey: "answer.refused")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let extra = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: -2, dy: -extra).contains(point)
    }

    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return false }
        ActivationWithoutTouch.announce(self)
        onActivate(answer)
        return true
    }
}

/// The message's own element while its answers are elements of their own: the row's actions
/// (reply, react, the countdown's), built only when VoiceOver asks, as the row's are.
final class CountdownSpokenElement: UIAccessibilityElement {
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { (accessibilityContainer as? UIView)?.accessibilityCustomActions }
        set {}
    }
}

/// The answers' group for VoiceOver: the three buttons, named as the answer to whose countdown
/// ("Answer to Ana's countdown"), with the one-time line read before them when it shows.
final class CountdownAnswersGroup: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityContainerType = .semanticGroup
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

#endif
