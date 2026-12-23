#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import UIKit

/// A message that arrives while Plain is in front (docs/research/in-app-notices.md): a sticker put
/// on the page at the top of the window. The card keeps its place, its words, its gestures and its
/// accessibility; `NoticeStickerFace` draws it, and nothing is drawn while it lies still. Where
/// there is no Metal the same sticker shows as a still view.
public final class InAppNoticeCard: UIView, UIGestureRecognizerDelegate {
    public enum Leaving: Sendable { case time, hurried, thrown(velocity: CGFloat), opened, atOnce }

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
    /// The screen began or stopped being recorded, mirrored or shared.
    public var onCapture: (() -> Void)?

    public private(set) var content: Content?
    /// The words and the picture. Seen only when the sticker cannot be drawn.
    private let plate = UIView()
    private let avatar = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
    private let glyph = UIImageView()
    private let title = UILabel()
    private let body = UILabel()
    private let press = UILongPressGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    private let pan = UIPanGestureRecognizer()
    private let tap = UITapGestureRecognizer()
    private var isArmed = false
    /// When it lies still. A finger on its way to a link as the card lands must not open a chat, so a
    /// tap that began before this does nothing; a swipe, a flick and a hold are meant for it at any
    /// time (owner and lead, 2026-12-22).
    private var stillAt = CFTimeInterval.infinity
    private var isTapMeant = false
    /// Where the finger came down. A pan counts only from where it was recognized, some 10 pt later.
    private var downAt: CGPoint?
    private var isGone = false
    private var sticker: NoticeStickerFace?
    /// Which way a finger is peeling it, once it has chosen.
    private var peeling: SIMD2<Float>?
    private var whenReady: Once?
    /// It starts to arrive: its press and when that began (`CACurrentMediaTime()`'s clock), or nil
    /// when it only fades in.
    public var onArrive: ((_ press: HapticFigure?, _ began: CFTimeInterval) -> Void)?

    nonisolated static let radius: CGFloat = 22
    /// The chat's header (`ChatHeaderView`, `ConversationTitleButton`): the picture, the name and
    /// their edges are where they will be when a hold opens the chat.
    private static let avatarSide: CGFloat = 32
    /// How far a pull or a push goes before it means something.
    private static let threshold: CGFloat = 24
    /// Within a thumb's slow small swipe on a big phone.
    private static let asideThreshold: CGFloat = 60

    public init(isPrivate: Bool) {
        super.init(frame: .zero)
        sticker = NoticeStickerFace()
        if isPrivate { overrideUserInterfaceStyle = .dark }
        maximumContentSizeCategory = .accessibilityExtraLarge
        accessibilityIdentifier = "inAppNotice"
        isAccessibilityElement = true
        accessibilityTraits = .button

        // Its paper is light by day and by night, a little dimmer in the dark, and its words with it.
        plate.overrideUserInterfaceStyle = .light
        plate.backgroundColor = BrandArt.paperField
        plate.layer.cornerRadius = Self.radius
        plate.layer.cornerCurve = .continuous
        plate.layer.borderWidth = NoticeStickerPicture.border
        plate.layer.borderColor = UIColor.white.cgColor
        plate.layer.shadowColor = Palette.floatingShadow.cgColor
        plate.layer.shadowOpacity = 0.3
        plate.layer.shadowRadius = 2
        plate.layer.shadowOffset = CGSize(width: 0.5, height: 1)
        plate.isHidden = true
        addSubview(plate)
        avatar.layer.cornerRadius = Self.avatarSide / 2
        glyph.contentMode = .center
        glyph.preferredSymbolConfiguration = .init(pointSize: 20, weight: .semibold)
        glyph.tintColor = Palette.ink
        title.textColor = Palette.ink
        body.textColor = Palette.ink
        body.numberOfLines = 2
        for label in [title, body] { label.adjustsFontForContentSizeCategory = true }
        for view in [avatar, glyph, title, body] as [UIView] { plate.addSubview(view) }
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
            card.moved()
        }
        registerForTraitChanges([UITraitSceneCaptureState.self]) { (card: InAppNoticeCard, _) in card.onCapture?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Its place changed size around it (a turn, a fold, a pane): drawn again for where it is.
    public func moved() {
        guard !isGone else { return }
        freshen()
        drawnSize = .zero
        setNeedsLayout()
    }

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
        accessibilityLabel = [new.title, new.body].filter { !$0.isEmpty }.joined(separator: ", ")
        if old != nil, sticker != nil {
            freshen()
            apply()
            // Drawn once it has its new size (`layoutSubviews`).
            drawnSize = .zero
            return
        }
        // A newer message in place: the words cross over, the card stays where it is.
        if old != nil, window != nil {
            Motion.crossfade(plate, changes: apply)
        } else {
            apply()
        }
    }

    private var showsPicture: Bool { !traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: arrange(width: size.width, place: false))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        plate.frame = bounds
        plate.layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Self.radius).cgPath
        arrange(width: bounds.width, place: true)
        // Newer words that come while the first picture is still being made are the ones it shows.
        if isPressedOn || whenReady != nil { drawSticker() }
    }

    // MARK: The sticker

    private var drawnSize = CGSize.zero
    private var isPressedOn = false

    private func drawSticker() {
        guard let sticker, drawnSize != bounds.size else { return }
        drawnSize = bounds.size
        plate.layoutIfNeeded()
        sticker.draw([avatar, glyph, title, body], in: self, scale: max(traitCollection.displayScale, 1)) { [weak self] in
            self?.whenReady?.resume()
            self?.whenReady = nil
        }
    }

    /// Draws its picture out of sight. The notice waits for it: nobody is waiting for the notice.
    public func prepareToArrive() async {
        guard sticker != nil else { return }
        layoutIfNeeded()
        await withCheckedContinuation { waiting in
            let once = Once(waiting)
            whenReady = once
            drawSticker()
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.inAppNoticePictureWait) { once.resume() }
        }
        if sticker?.isReady != true { sticker = nil }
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

    /// What it shows that must be decoded, made off the main thread before the card exists, so its
    /// picture is there from the first frame.
    public static func prepare(_ chat: ChatSummary?) async {
        // The paper of the chat a hold opens, if nothing has shown it yet.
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

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Its own from the first moment it is seen (owner, 2026-12-22); until then the page's.
        isPressedOn ? super.hitTest(point, with: event) : nil
    }

    /// The last part of its stay, in which a sticker dries before its glue fails.
    public static let dries: TimeInterval = NoticeStickerPaper.dries
    public var isAging: Bool { sticker?.isLeaving == true }
    /// Main thread: it has aged, and goes now (`leave(.time)`).
    public var onAged: (() -> Void)?
    /// It has begun to leave, and its last corner is still on the page (or was, a moment ago).
    public private(set) var holdsOn = false

    /// Begins to age. False: it does not, and goes when its time is over (Reduce Motion, no Metal).
    public func age() -> Bool {
        guard !isGone, isPressedOn, !Motion.prefersCrossfade, let sticker else { return false }
        guard sticker.age(in: self, scale: max(traitCollection.displayScale, 1)) else { return false }
        ageing = CACurrentMediaTime()
        return true
    }

    private var ageing = 0.0
    /// It should have said so long ago (its frames stopped): whoever waits for it stops waiting.
    public var isAgingTooLong: Bool { isAging && CACurrentMediaTime() - ageing > Self.dries + 4 }

    /// Fresh again: something is still wanted of it.
    public func freshen() { sticker?.smooth() }

    public func arrive() {
        layoutIfNeeded()
        isPressedOn = true
        let scale = max(traitCollection.displayScale, 1)
        sticker?.onDry = { [weak self] in
            guard let self, self.isAging, !self.isGone else { return }
            self.onAged?()
        }
        guard let sticker, !Motion.prefersCrossfade else {
            // Reduce Motion: the same sticker, there and gone in a fade, and it never ages.
            if let sticker { sticker.lay(on: self, scale: scale) } else { plate.isHidden = false }
            stillAt = CACurrentMediaTime() + Motion.crossfadeDuration
            onArrive?(nil, CACurrentMediaTime())
            alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: .allowUserInteraction) { self.alpha = 1 }
            return
        }
        sticker.press(on: self, scale: scale) { [weak self] figure, began in
            guard let self, !self.isGone else { return }
            self.stillAt = began + NoticeStickerMotion.stuck * NoticeStickerMotion.slower
            self.onArrive?(figure, began)
        }
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { sticker?.stop() }
    }

    /// Leaves; `done` runs once, when it is out of sight.
    public func leave(_ how: Leaving, done: @escaping () -> Void) {
        guard !isGone else { return }
        isGone = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        if case .atOnce = how {
            isHidden = true
            return done()
        }
        // Told when it is off the screen; the clock is for a sticker whose frames stopped.
        let ages = if case .time = how { isAging } else { false }
        let done = Motion.ensured(within: ages ? 4 : 0.6, done)
        if let sticker, isPressedOn, !Motion.prefersCrossfade {
            switch how {
            case .time where ages:
                holdsOn = true
                DispatchQueue.main.asyncAfter(deadline: .now() + min(sticker.holdsFor, FixedChoices.inAppNoticeNextWait)) { [weak self] in self?.holdsOn = false }
                return sticker.fall(done: done)
            // Something else needs its place, or it could not age: up and away, as thrown.
            case .time, .hurried: return sticker.throwAway(SIMD2(0, -1), speed: 0, done: done)
            case .thrown(let velocity): return sticker.throwAway(peeling ?? SIMD2(0, -1), speed: abs(velocity), done: done)
            case .opened, .atOnce: break
            }
        }
        UIView.animate(
            withDuration: Motion.prefersCrossfade ? Motion.crossfadeDuration : 0.12, delay: 0, options: .beginFromCurrentState,
            animations: { self.alpha = 0 }, completion: { _ in done() }
        )
    }

    // MARK: Under the finger

    public override var canBecomeFirstResponder: Bool { false }

    public func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture === press || other === press
    }

    /// The sticker gives under the finger.
    private func give(at point: CGPoint?) {
        guard !isGone else { return }
        if point != nil { sticker?.smooth() }
        sticker?.touch(point, in: self)
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            downAt = gesture.location(in: superview)
            isTapMeant = CACurrentMediaTime() >= stillAt
            Haptic.threshold.prepare(in: self)
            onTouch?(true)
            give(at: gesture.location(in: self))
        case .changed:
            give(at: gesture.location(in: self))
        case .ended, .cancelled, .failed:
            give(at: nil)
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
        guard !isGone, isTapMeant else { return }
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
        let at = gesture.location(in: superview), from = downAt ?? at
        let moved = CGPoint(x: at.x - from.x, y: at.y - from.y), speed = gesture.velocity(in: superview)
        if gesture.state == .began { peeling = nil }
        if peeling == nil, gesture.state == .began || gesture.state == .changed {
            if abs(moved.x) > abs(moved.y) { peeling = SIMD2(moved.x < 0 ? -1 : 1, 0) } else if moved.y < 0 { peeling = SIMD2(0, -1) }
            // It was being pulled down first.
            if peeling != nil, transform != .identity { settle() }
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
        guard !isGone else { return false }
        onThrow?(0)
        return true
    }

    public override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard content?.chat != nil, onLift != nil else { return nil }
            return [UIAccessibilityCustomAction(name: MessagesWording.reply) { [weak self] _ in
                guard let self, !self.isGone else { return false }
                self.onLift?()
                return true
            }]
        }
        set {}
    }
}
#endif
