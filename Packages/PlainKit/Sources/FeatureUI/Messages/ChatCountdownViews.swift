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
        fill.add(animation, forKey: "fill")
    }

    #if DEBUG
    /// The fill is moving to full by itself (`ChatMessageLiftTests`).
    var isFilling: Bool { fill.animation(forKey: "fill") != nil }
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

/// The answers row's capsule: In, Late, Can't. Drawn at its layout's height; it takes taps 44 pt tall.
final class CountdownCapsule: UIButton {
    var answer: CountdownAnswer = .going

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let extra = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: -2, dy: -extra).contains(point)
    }
}

/// One answer face: the person's picture with a small badge that says the answer at a glance:
/// a check for In, a clock for Late, a cross for Can't (whose face is dimmed too). The badge is
/// what tells an answer from a seen face (fix-seen-face-twice, design lead 2026-12-15).
final class CountdownFaceView: UIView {
    let avatar = ChatAvatarView()
    /// The paper ring the glyph sits in, so it reads over any picture.
    private let badge = UIView()
    private let glyph = UIImageView()
    private(set) var person: UUID?
    private var answer: CountdownAnswer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(avatar)
        addSubview(badge)
        badge.addSubview(glyph)
        badge.clipsToBounds = true
        badge.isUserInteractionEnabled = false
        glyph.contentMode = .scaleAspectFit
        isUserInteractionEnabled = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: CountdownFaceView, _) in
            view.colorBadge()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The badge's glyph for an answer: filled circles, so the mark is a shape on its own disc.
    static func badgeSymbol(_ answer: CountdownAnswer) -> String {
        switch answer {
        case .going: "checkmark.circle.fill"
        case .late: "clock.circle.fill"
        case .out: "xmark.circle.fill"
        }
    }

    func show(_ answer: ChatCountdown.Answer, side: CGFloat) {
        person = answer.person.id
        self.answer = answer.answer
        avatar.frame = CGRect(x: 0, y: 0, width: side, height: side)
        avatar.layer.cornerRadius = side / 2
        avatar.layer.borderWidth = 1.5
        avatar.show(answer.person)
        // Big enough to read beside the face; Can't dimmed but legible (design read, Codex #3).
        let b = round(side * 0.62)
        // At the lower trailing corner, whichever way the language reads.
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        badge.frame = CGRect(x: rtl ? -2 : side - b + 2, y: side - b + 2, width: b, height: b)
        badge.layer.cornerRadius = b / 2
        glyph.frame = badge.bounds.insetBy(dx: 1, dy: 1)
        glyph.image = UIImage(systemName: Self.badgeSymbol(answer.answer))
        avatar.alpha = answer.answer == .out ? 0.6 : 1
        colorBadge()
    }

    /// After a glide lands here: the badge fades in over the face (`Motion.crossfadeDuration`).
    func revealBadge() {
        guard !Motion.prefersCrossfade else { return }
        badge.alpha = 0
        UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState]) { self.badge.alpha = 1 }
    }

    /// In in the accent (checkmarks on paper), Late and Can't in the secondary ink; the glyph's
    /// mark in the paper, so it stands out of its disc in light and dark.
    private func colorBadge() {
        let paper = Palette.paperCard.resolvedColor(with: traitCollection)
        avatar.layer.borderColor = paper.cgColor
        badge.backgroundColor = paper
        let disc = answer == .going ? Palette.accentOnPaper : Palette.inkSecondary
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(paletteColors: [paper, disc])
        glyph.tintColor = disc
    }
}
#endif
