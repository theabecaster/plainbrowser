#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// Someone is typing: a bubble on the other side's edge under the last message, three dots in it
/// (docs/decisions.md, "Messages: typing indicators"). In a group the faces of who is typing
/// stand beside it where a message's avatar would, overlapping when several write at once.
///
/// It is not a row: it sits in the room `ChatCollectionLayout.footer` keeps under the rows, so a
/// signal coming or going never measures a message again. The dots are one Core Animation loop
/// (`Motion.typingDot…`), running only while the bubble is in a window; under Reduce Motion they
/// stand still.
final class ChatTypingView: UIView {
    private let bubble = UIView()
    private let dots = (0..<3).map { _ in UIView() }
    private var faces: [(id: UUID, view: ChatAvatarView)] = []
    private(set) var people: [ChatPerson] = []
    private var isGroup = false
    private var dotSide: CGFloat = 8
    private static let dotsKey = "typing.dots"
    /// How far each face of a stack stands from the one before it.
    private static let faceStep: CGFloat = 18

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        bubble.backgroundColor = MessagesDesign.theirBubble
        bubble.layer.cornerCurve = .continuous
        bubble.layer.borderWidth = 0.5
        addSubview(bubble)
        for dot in dots {
            dot.backgroundColor = Palette.inkSecondary
            bubble.addSubview(dot)
        }
        colorEdges()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChatTypingView, _) in
            view.colorEdges()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(motionSettingChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityIdentifier = "chat.typing"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func colorEdges() {
        bubble.layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
        let paper = Palette.background.resolvedColor(with: traitCollection).cgColor
        for face in faces { face.view.layer.borderColor = paper }
    }

    // MARK: Measures

    private static func dotSide(_ fonts: ChatFonts) -> CGFloat { max(6, (fonts.body.pointSize * 0.45).rounded()) }

    /// The bubble: a one-line message's height, wide enough for the dots.
    static func bubbleSize(fonts: ChatFonts) -> CGSize {
        let insets = ChatMetrics.bubbleInsets
        let dot = dotSide(fonts)
        return CGSize(
            width: 3 * dot + 2 * (dot * 0.6).rounded() + 2 * (insets.left + 2),
            height: ceil(fonts.body.lineHeight) + insets.top + insets.bottom
        )
    }

    /// The room the bubble takes under the last message: a new turn's space, then the bubble.
    static func height(fonts: ChatFonts) -> CGFloat { ChatMetrics.turnSpacing + bubbleSize(fonts: fonts).height }

    // MARK: Showing

    /// - Parameter animated: who is typing changed while the bubble shows: a face arrives or
    ///   leaves in place and the bubble makes room on `Motion.content`.
    func show(_ people: [ChatPerson], isGroup: Bool, fonts: ChatFonts, animated: Bool) {
        self.people = people
        self.isGroup = isGroup
        dotSide = Self.dotSide(fonts)
        accessibilityLabel = MessagesWording.typingSpoken(people)
        let shown = isGroup ? Array(people.prefix(FixedChoices.messagesTypingFaces)) : []
        let ids = shown.map(\.id)
        var arriving: [UIView] = []
        let leaving = faces.filter { !ids.contains($0.id) }
        var kept = faces.filter { ids.contains($0.id) }
        for person in shown where !kept.contains(where: { $0.id == person.id }) {
            let face = ChatAvatarView()
            face.bounds.size = CGSize(width: ChatMetrics.smallAvatar, height: ChatMetrics.smallAvatar)
            insertSubview(face, at: 0)
            kept.append((person.id, face))
            arriving.append(face)
        }
        // In the order they started: the first to type is in front, at the leading edge.
        faces = shown.compactMap { person in kept.first { $0.id == person.id } }
        for (index, person) in shown.enumerated() {
            faces[index].view.show(person)
            faces[index].view.layer.zPosition = CGFloat(-index)
            // A ring of paper keeps overlapping faces apart.
            faces[index].view.layer.borderWidth = shown.count > 1 ? 1.5 : 0
        }
        colorEdges()
        guard animated, window != nil, !leaving.isEmpty || !arriving.isEmpty else {
            for face in leaving { face.view.removeFromSuperview() }
            place()
            return
        }
        // New faces start where they will stand; the rest glide there.
        let settled = Set(arriving.map(ObjectIdentifier.init))
        UIView.performWithoutAnimation {
            for (index, face) in faces.enumerated() where settled.contains(ObjectIdentifier(face.view)) {
                face.view.frame = faceFrame(index)
                face.view.alpha = 0
            }
        }
        Motion.animate(Motion.content, crossfading: self, changes: {
            for face in leaving { face.view.alpha = 0 }
            for face in arriving { face.alpha = 1 }
            self.place()
        }, completion: Motion.ensured(Motion.contentSpring) {
            for face in leaving { face.view.removeFromSuperview() }
        })
    }

    private func mirrored(_ rect: CGRect) -> CGRect {
        effectiveUserInterfaceLayoutDirection == .rightToLeft
            ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
    }

    private func faceFrame(_ index: Int) -> CGRect {
        let side = ChatMetrics.smallAvatar
        return mirrored(CGRect(x: ChatMetrics.margin + CGFloat(index) * Self.faceStep, y: bounds.height - side, width: side, height: side))
    }

    private func place() {
        // Before the conversation gives it its room there is nothing to place, and a negative
        // height would move the bubble's bounds origin, and the dots with it.
        guard bounds.height > ChatMetrics.turnSpacing else { return }
        let size = CGSize(
            width: 3 * dotSide + 2 * (dotSide * 0.6).rounded() + 2 * (ChatMetrics.bubbleInsets.left + 2),
            height: bounds.height - ChatMetrics.turnSpacing
        )
        for index in faces.indices { faces[index].view.frame = faceFrame(index) }
        let stack = faces.isEmpty ? 0 : ChatMetrics.smallAvatar + CGFloat(faces.count - 1) * Self.faceStep + ChatMetrics.avatarGap
        // `center` and `bounds`, never `frame`: the dots' loop moves nothing here, but a frame
        // set during the arrival's transform would be wrong.
        let frame = mirrored(CGRect(x: ChatMetrics.margin + stack, y: ChatMetrics.turnSpacing, width: size.width, height: size.height))
        bubble.bounds = CGRect(origin: .zero, size: frame.size)
        bubble.center = CGPoint(x: frame.midX, y: frame.midY)
        bubble.layer.cornerRadius = min(MessagesDesign.bubbleRadius, size.height / 2)
        let gap = (dotSide * 0.6).rounded()
        let first = (size.width - 3 * dotSide - 2 * gap) / 2
        for (index, dot) in dots.enumerated() {
            dot.bounds.size = CGSize(width: dotSide, height: dotSide)
            dot.center = CGPoint(x: first + dotSide / 2 + CGFloat(index) * (dotSide + gap), y: size.height / 2)
            dot.layer.cornerRadius = dotSide / 2
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    // MARK: Arriving and leaving

    /// The bubble's own view, for the conversation's arrival and leave: it grows from the corner
    /// by the avatar's side (ui-motion §4.2, "scale only for growth from a source").
    var bubbleView: UIView { bubble }

    /// How small the bubble starts, and ends: enough to read as growing out of the edge.
    static let growScale: CGFloat = 0.6

    /// The transform that shrinks the bubble toward its leading bottom corner.
    func foldedTransform() -> CGAffineTransform {
        let scale = Self.growScale
        let leading: CGFloat = effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 : -1
        let dx = leading * bubble.bounds.width * (1 - scale) / 2, dy = bubble.bounds.height * (1 - scale) / 2
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
    }

    // MARK: The dots

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDots()
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { updateDots() } }
    }

    @objc private func motionSettingChanged() { updateDots() }

    /// The loop runs only while the bubble can be seen, and never under Reduce Motion.
    private func updateDots() {
        let moves = window != nil && !isHidden && !Motion.prefersCrossfade
        for (index, dot) in dots.enumerated() {
            let running = dot.layer.animation(forKey: Self.dotsKey) != nil
            if !moves {
                dot.layer.removeAnimation(forKey: Self.dotsKey)
                dot.layer.opacity = Float(Motion.prefersCrossfade ? Motion.typingDotStill : Motion.typingDotRest)
                continue
            }
            guard !running else { continue }
            dot.layer.opacity = Float(Motion.typingDotRest)
            dot.layer.add(Self.wave(delay: Double(index) * Motion.typingDotStagger, on: dot.layer), forKey: Self.dotsKey)
        }
    }

    /// One dot's part of the wave: up and to full ink, back down, then rest for the period's
    /// remainder. The render server runs it; the app does nothing per frame.
    private static func wave(delay: TimeInterval, on layer: CALayer) -> CAAnimation {
        let period = Motion.typingDotPeriod
        let peak = NSNumber(value: Motion.typingDotActive / 2 / period), end = NSNumber(value: Motion.typingDotActive / period)
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [Motion.typingDotRest, 1, Motion.typingDotRest, Motion.typingDotRest]
        let lift = CAKeyframeAnimation(keyPath: "transform.translation.y")
        lift.values = [0, -Motion.typingDotLift, 0, 0]
        for animation in [opacity, lift] {
            animation.keyTimes = [0, peak, end, 1]
            animation.timingFunctions = [ease, ease, ease]
        }
        let group = CAAnimationGroup()
        group.animations = [opacity, lift]
        group.duration = period
        group.repeatCount = .infinity
        group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        // Kept through a trip to the background, which removes animations otherwise.
        group.isRemovedOnCompletion = false
        // A slow pulse needs no more than 60 frames a second, on any screen.
        group.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        return group
    }
}
#endif
