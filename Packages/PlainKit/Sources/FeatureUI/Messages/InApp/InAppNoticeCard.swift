#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import Soundtrack
import UIKit

/// The card for a message that arrives while Plain is in front (docs/research/in-app-notices.md):
/// a piece of Plain's paper at the top of the window. At rest it is a still view. Under a finger
/// it tilts and its light moves, all of it transforms and opacities the render server draws: no
/// motion sensor, no Metal, nothing running once it has left.
public final class InAppNoticeCard: UIView, UIGestureRecognizerDelegate {
    public enum Leaving: Sendable { case time, thrown(velocity: CGFloat), opened }

    /// What it says. `chat` gives the picture; nil: Plain's Messages glyph and no one's name.
    public struct Content: Equatable {
        public var title: String
        /// With no chat's picture: what the notice is about.
        public var symbol: String
        public var body: String
        public var chat: ChatSummary?

        public init(title: String, body: String, chat: ChatSummary?, symbol: String = "message.fill") {
            self.title = title
            self.symbol = symbol
            self.body = body
            self.chat = chat
        }
    }

    public var onTap: (() -> Void)?
    /// Held, or pulled down past the threshold.
    public var onLift: (() -> Void)?
    public var onThrow: ((CGFloat) -> Void)?
    /// A finger is on it: its time waits.
    public var onTouch: ((Bool) -> Void)?

    public private(set) var content: Content?
    private let stage = UIView()
    private let shadow = UIView()
    /// The sheet's thickness: the dark line where it meets what it lies on.
    private let contact = UIView()
    private let plate = UIView()
    private let light = GlintView()
    private let avatar = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
    private let glyph = UIImageView()
    private let title = UILabel()
    private let body = UILabel()
    private let press = UILongPressGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    private let pan = UIPanGestureRecognizer()
    private let tap = UITapGestureRecognizer()
    private var isArmed = false
    /// It lies still in its place. Until then every touch goes to what is under it: a finger on its
    /// way to a page's button lands on the page (lead, 2026-12-22).
    private(set) var isSettled = false
    /// For the tests: told once, as it settles.
    var onSettled: (() -> Void)?
    private let shade = UIView()
    private var isGone = false
    /// Depth and light under the finger: off in Low Power Mode, when the phone is hot, and under
    /// Reduce Motion. Read as the card is made.
    private let hasDepth: Bool
    /// The card as a sticker, when it could be made in time; without it the card is as it was.
    private var sticker: NoticeStickerFace?
    /// Which way a finger is peeling it, once it has chosen.
    private var peeling: SIMD2<Float>?
    private var whenReady: Once?
    /// It lies on the page: felt then. At once, when it is not a sticker.
    public var onContact: (() -> Void)?
    /// Its push would have been heard, so its arrival is felt. Set before `prepareToArrive`.
    public var isFelt = false
    /// The sticker's press, played with its frames. Nil: the arrival's haptic is the shell's.
    private var pressHaptics: HapticCuePlayer?
    public var playsItsOwnPress: Bool { pressHaptics != nil }

    nonisolated static let radius: CGFloat = 22
    /// The chat's header (`ChatHeaderView`, `ConversationTitleButton`): the picture, the name and
    /// their edges are where they will be when a hold opens the chat.
    private static let avatarSide: CGFloat = 32
    /// How far a pull or a push goes before it means something.
    private static let threshold: CGFloat = 24
    private static let asideThreshold: CGFloat = 90

    #if DEBUG
    /// For the films that show the two side by side.
    private static let keepsPaper = ProcessInfo.processInfo.arguments.contains("-PlainPaperNotice")
    #else
    private static let keepsPaper = false
    #endif

    public init(isPrivate: Bool) {
        let info = ProcessInfo.processInfo
        let isHot = info.thermalState == .serious || info.thermalState == .critical
        hasDepth = !Motion.prefersCrossfade && !info.isLowPowerModeEnabled && !isHot
        super.init(frame: .zero)
        if hasDepth, !Self.keepsPaper { sticker = NoticeStickerFace() }
        if isPrivate { overrideUserInterfaceStyle = .dark }
        maximumContentSizeCategory = .accessibilityExtraLarge
        accessibilityIdentifier = "inAppNotice"
        isAccessibilityElement = true
        accessibilityTraits = .button

        shadow.layer.shadowColor = Palette.floatingShadow.cgColor
        shadow.layer.shadowOpacity = 0.22
        shadow.layer.shadowRadius = 16
        shadow.layer.shadowOffset = CGSize(width: 0, height: 8)
        shadow.isUserInteractionEnabled = false
        contact.layer.shadowColor = Palette.floatingShadow.cgColor
        contact.layer.shadowOpacity = 0.2
        contact.layer.shadowRadius = 1
        contact.layer.shadowOffset = CGSize(width: 0, height: 1)
        contact.isUserInteractionEnabled = false
        // The perspective is the stage's alone, so the shadow under it is never sorted into it.
        var depth = CATransform3DIdentity
        depth.m34 = -1 / 700
        stage.layer.sublayerTransform = depth
        for view in [shadow, contact, stage] { addSubview(view) }

        plate.layer.cornerRadius = Self.radius
        plate.layer.cornerCurve = .continuous
        plate.clipsToBounds = true
        stage.addSubview(plate)
        // The paper Messages is written on, grain and all; the private ground in private.
        if isPrivate { plate.backgroundColor = Palette.privateBarGround } else { Paper.apply(to: plate) }
        plate.layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
        plate.layer.borderColor = Palette.cardEdge.resolvedColor(with: traitCollection).cgColor
        plate.addSubview(light)
        shade.isUserInteractionEnabled = false
        shade.backgroundColor = .clear
        avatar.layer.cornerRadius = Self.avatarSide / 2
        glyph.contentMode = .center
        glyph.preferredSymbolConfiguration = .init(pointSize: 20, weight: .semibold)
        glyph.tintColor = Palette.ink
        title.textColor = Palette.ink
        body.textColor = Palette.ink
        body.numberOfLines = 2
        for label in [title, body] { label.adjustsFontForContentSizeCategory = true }
        for view in [avatar, glyph, title, body, shade] as [UIView] { plate.addSubview(view) }
        setFonts()

        press.minimumPressDuration = 0
        press.cancelsTouchesInView = false
        press.addTarget(self, action: #selector(pressed))
        hold.minimumPressDuration = 0.35
        hold.addTarget(self, action: #selector(held))
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(panned))
        tap.addTarget(self, action: #selector(tapped))
        tap.require(toFail: hold)
        for recognizer in [press, hold, pan, tap] as [UIGestureRecognizer] {
            recognizer.delegate = self
            addGestureRecognizer(recognizer)
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) { (card: InAppNoticeCard, _) in
            card.setFonts()
            card.plate.layer.borderColor = Palette.cardEdge.resolvedColor(with: card.traitCollection).cgColor
            card.superview?.setNeedsLayout()
            card.setNeedsLayout()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setFonts() {
        let name = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .headline, compatibleWith: traitCollection)
        title.font = UIFont(descriptor: name.withDesign(.serif) ?? name, size: 0)
        body.font = ChatMetrics.font(.subheadline, traits: traitCollection)
    }

    // MARK: Content

    public func show(_ new: Content) {
        let old = content
        content = new
        let apply = { [self] in
            title.text = new.title
            title.isHidden = new.title.isEmpty
            body.text = new.body
            avatar.isHidden = new.chat == nil
            glyph.isHidden = new.chat != nil
            glyph.image = UIImage(systemName: new.symbol)
            if let chat = new.chat { avatar.show(chat) }
            setNeedsLayout()
        }
        if old != nil, sticker != nil {
            apply()
            // Drawn once it has its new size (`layoutSubviews`).
            drawnSize = .zero
            accessibilityLabel = [new.title, new.body].filter { !$0.isEmpty }.joined(separator: ", ")
            return
        }
        // A newer message in place: the words cross over, the card stays where it is.
        if old != nil, window != nil {
            Motion.crossfade(plate, changes: apply)
        } else {
            apply()
        }
        accessibilityLabel = [new.title, new.body].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var showsPicture: Bool { !traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: arrange(width: size.width, place: false))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        shadow.frame = bounds
        contact.frame = bounds
        let outline = UIBezierPath(roundedRect: bounds, cornerRadius: Self.radius).cgPath
        shadow.layer.shadowPath = outline
        contact.layer.shadowPath = outline
        stage.frame = bounds
        // Never the frame of a tilted view.
        plate.bounds = CGRect(origin: .zero, size: bounds.size)
        plate.center = CGPoint(x: bounds.midX, y: bounds.midY)
        light.frame = plate.bounds
        shade.frame = plate.bounds
        arrange(width: bounds.width, place: true)
        if sticker != nil, isPressedOn { drawSticker() }
    }

    // MARK: The sticker

    private var drawnSize = CGSize.zero
    private var isPressedOn = false

    private func drawSticker() {
        guard let sticker, drawnSize != bounds.size else { return }
        drawnSize = bounds.size
        // Its paper is light by day and by night.
        stage.overrideUserInterfaceStyle = .light
        stage.layoutIfNeeded()
        sticker.draw([avatar, glyph, title, body], in: self, scale: max(traitCollection.displayScale, 1)) { [weak self] in
            self?.whenReady?.resume()
            self?.whenReady = nil
        }
    }

    /// Waits for the sticker's picture, never long enough to be late; without it, the card.
    public func prepareToArrive() async {
        guard sticker != nil else { return }
        // Its engine starts now, off the main thread; the press never waits for it.
        if isFelt { pressHaptics = HapticCuePlayer.make() }
        await withCheckedContinuation { waiting in
            let once = Once(waiting)
            whenReady = once
            drawSticker()
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.inAppNoticePictureWait) { once.resume() }
        }
        guard let sticker, sticker.isReady else {
            sticker = nil
            endPressHaptics()
            stage.overrideUserInterfaceStyle = .unspecified
            return
        }
        for view in [stage, shadow, contact] { view.isHidden = true }
    }

    @discardableResult
    private func arrange(width: CGFloat, place: Bool) -> CGFloat {
        let side = showsPicture ? Self.avatarSide : 0
        let left = Spacing.l + (side > 0 ? side + Spacing.s : 0)
        let room = max(0, width - left - Spacing.l)
        let limit = CGSize(width: room, height: .greatestFiniteMagnitude)
        let hasTitle = !(title.text ?? "").isEmpty
        let titleHeight = hasTitle ? ceil(title.sizeThatFits(limit).height) : 0
        let bodyHeight = ceil(body.sizeThatFits(limit).height)
        let text = titleHeight + bodyHeight + (hasTitle ? 2 : 0)
        let height = max(text, side) + 2 * Spacing.m
        guard place else { return height }
        let mirrored = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func put(_ view: UIView, _ frame: CGRect) {
            var frame = frame
            if mirrored { frame.origin.x = width - frame.maxX }
            view.frame = frame
        }
        // Beside the name and the first line, however many follow: where the chat's header has it.
        let beside = min(text, titleHeight + (hasTitle ? 2 : 0) + ceil(body.font.lineHeight))
        let picture = CGRect(x: Spacing.l, y: max(Spacing.m, (height - text) / 2 + (beside - side) / 2), width: side, height: side)
        put(avatar, picture)
        put(glyph, picture)
        // At the accessibility sizes the words have the whole width.
        glyph.isHidden = side == 0 || content?.chat != nil
        var y = (height - text) / 2
        put(title, CGRect(x: left, y: y, width: room, height: titleHeight))
        y += titleHeight + (hasTitle ? 2 : 0)
        put(body, CGRect(x: left, y: y, width: room, height: bodyHeight))
        for label in [title, body] { label.textAlignment = mirrored ? .right : .left }
        return height
    }

    // MARK: Coming and going

    /// Above the window's top edge, whatever its place.
    private var away: CGFloat { -(center.y - bounds.midY + bounds.height + Spacing.xl) }

    private func hinged(_ degrees: CGFloat) -> CATransform3D {
        // Turns about its top edge, as a note hung there would.
        let half = bounds.height / 2
        var t = CATransform3DMakeTranslation(0, -half, 0)
        t = CATransform3DRotate(t, degrees * .pi / 180, 1, 0, 0)
        return CATransform3DTranslate(t, 0, half, 0)
    }

    /// What it shows that must be decoded, made off the main thread before the card exists, so its
    /// picture is there from the first frame.
    public static func prepare(_ chat: ChatSummary?) async {
        // The paper's tile, if nothing has shown Paper yet.
        _ = Paper.resolved(for: .current)
        await NoticeStickerKit.load(within: FixedChoices.inAppNoticeKitWait)
        guard let chat else { return }
        let pixels = AvatarImages.pixels(for: avatarSide)
        if !chat.isGroup, let person = chat.people.first {
            if let data = person.avatar {
                _ = await AvatarImages.shared.image(data: data, key: AvatarImages.key(for: data), pixels: pixels)
            } else if let file = ProfilePhotos.shared.file(for: person.id.uuidString) {
                _ = await AvatarImages.shared.image(file: file, pixels: pixels)
            }
        } else if let file = ProfilePhotos.shared.file(forGroup: chat.id.uuidString) {
            _ = await AvatarImages.shared.image(file: file, pixels: pixels)
        }
    }

    /// Waits out of sight above its place: its words and layers are drawn there, before anything
    /// moves.
    public func park() {
        layoutIfNeeded()
        if Motion.prefersCrossfade { alpha = 0 } else { transform = CGAffineTransform(translationX: 0, y: away) }
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        isSettled ? super.hitTest(point, with: event) : nil
    }

    /// How long until it is still enough to be aimed at.
    private func settle(after time: TimeInterval) {
        #if DEBUG
        let time = time / SpringDriver.debugTimeScale
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + time) { [weak self] in
            guard let self, !self.isGone else { return }
            self.isSettled = true
            self.onSettled?()
            self.onSettled = nil
        }
    }

    /// The splash's paper light (`PaperMetal.lightSource`: top left, in front, flat paper exactly
    /// 1) on a flat card turned `x` and `y` degrees. A flat card has one normal, so its light is one
    /// number, and one flat layer over it draws what the shader would.
    static func light(x: CGFloat, y: CGFloat) -> CGFloat {
        let a = x * .pi / 180, b = y * .pi / 180
        let length = (0.35 * 0.35 + 0.55 * 0.55 + 0.75 * 0.75 as CGFloat).squareRoot()
        let front = 0.75 / length
        let facing = (-0.35 * sin(b) + 0.55 * sin(a) * cos(b) + 0.75 * cos(a) * cos(b)) / length
        return (0.55 + 0.45 * max(facing, 0)) / (0.55 + 0.45 * front)
    }

    private func turn(_ transform: CATransform3D, x: CGFloat, y: CGFloat) {
        plate.transform3D = transform
        let light = Self.light(x: x, y: y)
        shade.backgroundColor = light < 1 ? UIColor(white: 0, alpha: 1 - light) : UIColor(white: 1, alpha: light - 1)
    }

    /// `stays`: how long it will be there if nobody touches it.
    public func arrive(stays: TimeInterval = FixedChoices.inAppNoticeDuration) {
        layoutIfNeeded()
        if let sticker {
            transform = .identity
            isPressedOn = true
            settle(after: NoticeStickerMotion.pressed)
            sticker.onContact = { [weak self] in self?.touchedDown() }
            sticker.press(on: self, scale: max(traitCollection.displayScale, 1), stays: stays, haptics: pressHaptics) { [weak self] in
                Haptic.tap.play(in: self)
            }
            return
        }
        defer { touchedDown() }
        settle(after: Motion.prefersCrossfade ? Motion.crossfadeDuration : Motion.surfaceArriveSpring.duration)
        guard !Motion.prefersCrossfade else {
            alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: .allowUserInteraction) { self.alpha = 1 }
            return
        }
        transform = CGAffineTransform(translationX: 0, y: away)
        if hasDepth {
            turn(hinged(-52), x: -52, y: 0)
            light.place(-0.9)
        }
        Motion.animate(spring: Motion.surfaceArriveSpring) {
            self.transform = .identity
            self.turn(CATransform3DIdentity, x: 0, y: 0)
            self.light.place(GlintView.rest)
        }
    }

    private func touchedDown() {
        guard !isGone else { return }
        onContact?()
        onContact = nil
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            sticker?.stop()
            endPressHaptics()
        }
    }

    /// Taps that have not played never do.
    private func endPressHaptics() {
        pressHaptics?.stop()
        pressHaptics = nil
    }

    /// Leaves; `done` runs once, when it is out of sight.
    public func leave(_ how: Leaving, done: @escaping () -> Void) {
        guard !isGone else { return }
        isGone = true
        endPressHaptics()
        isUserInteractionEnabled = false
        let done = Motion.ensured(within: 0.6, done)
        if let sticker, isPressedOn {
            switch how {
            case .time:
                return sticker.fall(done: done)
            case .thrown(let velocity):
                return sticker.throwAway(peeling ?? SIMD2(0, -1), speed: abs(velocity), done: done)
            case .opened: break
            }
        }
        if Motion.prefersCrossfade {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: { self.alpha = 0 }, completion: { _ in done() })
            return
        }
        if case .opened = how {
            UIView.animate(withDuration: 0.12, delay: 0, options: .beginFromCurrentState, animations: { self.alpha = 0 }, completion: { _ in done() })
            return
        }
        var pace: CGFloat = 0
        if case .thrown(let velocity) = how { pace = velocity }
        let distance = transform.ty - away
        let spring = Motion.surfaceLeaveSpring
        let velocity = Motion.releaseVelocity(speed: max(0, -pace), distance: distance, spring: spring)
        UIView.animate(
            springDuration: spring.duration, bounce: 0, initialSpringVelocity: velocity, delay: 0,
            options: [.beginFromCurrentState],
            animations: {
                self.transform = CGAffineTransform(translationX: 0, y: self.away)
                // It tips away the way it is thrown.
                if self.hasDepth {
                    let degrees = -min(48, 14 + abs(pace) / 40)
                    self.turn(self.hinged(degrees), x: degrees, y: 0)
                }
            }, completion: { _ in done() }
        )
    }

    // MARK: Under the finger

    public override var canBecomeFirstResponder: Bool { false }

    public func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture === press || other === press
    }

    /// The card gives under the finger: the part pressed goes down, and its light runs to it.
    private func tilt(to point: CGPoint?) {
        guard hasDepth, !isGone else { return }
        if let sticker { return sticker.touch(point, in: self) }
        guard let point, bounds.width > 0, bounds.height > 0 else {
            Motion.animate(spring: Motion.cardReturnSpring) {
                self.turn(CATransform3DIdentity, x: 0, y: 0)
                self.light.place(GlintView.rest)
            }
            return
        }
        let x = min(max(point.x / bounds.width * 2 - 1, -1), 1), y = min(max(point.y / bounds.height * 2 - 1, -1), 1)
        var t = CATransform3DMakeScale(0.985, 0.985, 1)
        t = CATransform3DRotate(t, -y * 7 * .pi / 180, 1, 0, 0)
        t = CATransform3DRotate(t, x * 5 * .pi / 180, 0, 1, 0)
        Motion.animate(spring: Motion.quickSpring) {
            self.turn(t, x: -y * 7, y: x * 5)
            self.light.place(x)
        }
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            Haptic.threshold.prepare(in: self)
            onTouch?(true)
            tilt(to: gesture.location(in: self))
        case .changed:
            tilt(to: gesture.location(in: self))
        case .ended, .cancelled, .failed:
            tilt(to: nil)
            onTouch?(false)
        default: break
        }
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !isGone else { return }
        lift()
    }

    private func lift() {
        Haptic.threshold.play(in: self)
        onLift?()
    }

    @objc private func tapped() {
        guard !isGone else { return }
        onTap?()
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard !isGone else { return }
        if sticker != nil, peeled(gesture) { return }
        let y = gesture.translation(in: superview).y
        switch gesture.state {
        case .changed:
            // Up: with the finger. Down: it gives, less and less.
            let shift = y < 0 ? y : 60 * (1 - 1 / (y * 0.55 / 60 + 1))
            transform = CGAffineTransform(translationX: 0, y: shift)
            let armed = abs(shift) > Self.threshold
            if armed != isArmed {
                isArmed = armed
                (armed ? Haptic.threshold : Haptic.selection).play(in: self)
            }
        case .ended:
            let velocity = gesture.velocity(in: superview).y
            if y < 0, isArmed || velocity < -200 {
                // A quick flick leaves before the threshold: it is felt as it goes.
                if !isArmed { Haptic.threshold.play(in: self) }
                onThrow?(velocity)
            } else if y > 0, isArmed || velocity > 300 {
                if !isArmed { Haptic.threshold.play(in: self) }
                onLift?()
            } else {
                settle()
            }
        case .cancelled, .failed: settle()
        default: break
        }
    }

    /// A sticker comes off up or to a side, its edge under the finger. Down is the pull that opens
    /// the chat, as on the card.
    private func peeled(_ gesture: UIPanGestureRecognizer) -> Bool {
        let moved = gesture.translation(in: superview), speed = gesture.velocity(in: superview)
        if gesture.state == .began { peeling = nil }
        if peeling == nil, gesture.state == .began || gesture.state == .changed {
            if abs(moved.x) > abs(moved.y) { peeling = SIMD2(moved.x < 0 ? -1 : 1, 0) } else if moved.y < 0 { peeling = SIMD2(0, -1) }
        }
        guard let way = peeling else { return false }
        let isUp = way.y != 0
        let travel = isUp ? -moved.y : moved.x * CGFloat(way.x), pace = isUp ? -speed.y : speed.x * CGFloat(way.x)
        switch gesture.state {
        case .began, .changed:
            sticker?.peel(way, by: max(travel, 0))
            // Aside it has further to go before half of it is up.
            let armed = travel > (isUp ? Self.threshold : Self.asideThreshold)
            if armed != isArmed {
                isArmed = armed
                (armed ? Haptic.threshold : Haptic.selection).play(in: self)
            }
        case .ended where (isArmed && pace > -100) || pace > (isUp ? 200 : 400):
            // A quick flick is felt once, as it peels off. Past the tick it was announced already.
            if !isArmed { Haptic.close.play(in: self) }
            onThrow?(-pace)
        case .ended, .cancelled, .failed:
            isArmed = false
            peeling = nil
            sticker?.layDown()
        default: break
        }
        return true
    }

    private func settle() {
        isArmed = false
        Motion.animate(spring: Motion.cardReturnSpring) { self.transform = .identity }
    }

    // MARK: Accessibility

    public override func accessibilityActivate() -> Bool {
        guard !isGone else { return false }
        onTap?()
        return true
    }

    public override func accessibilityPerformEscape() -> Bool {
        onThrow?(0)
        return true
    }

    public override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard content?.chat != nil, onLift != nil else { return nil }
            return [UIAccessibilityCustomAction(name: MessagesWording.reply) { [weak self] _ in
                self?.onLift?()
                return true
            }]
        }
        set {}
    }
}

/// The card's light: one soft white glint, slanted as the Passport card's, slid by a transform.
private final class GlintView: UIView {
    /// Off the card's leading edge: a card nobody touches shows no light.
    static let rest: CGFloat = -1.7
    private let band = UIView()
    private let gradient = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.locations = [0, 0.5, 1]
        band.layer.addSublayer(gradient)
        addSubview(band)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: GlintView, _) in view.color() }
        color()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func color() {
        let peak: CGFloat = traitCollection.userInterfaceStyle == .dark ? 0.16 : 0.85
        gradient.colors = [0, peak, 0].map { UIColor(white: 1, alpha: $0).cgColor }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        band.bounds = CGRect(x: 0, y: 0, width: bounds.width * 0.55, height: bounds.width)
        band.center = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = band.bounds
        CATransaction.commit()
        if band.transform.isIdentity { place(Self.rest) }
    }

    /// −1 the leading edge, 1 the trailing one.
    func place(_ x: CGFloat) {
        band.transform = CGAffineTransform(translationX: x * bounds.width / 2, y: 0).rotated(by: 24 * .pi / 180)
    }
}
#endif
