#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import SwiftUI
import UIKit

/// What a toast says: one short message, with at most one button (docs/ui-reference.md, "Toasts").
public struct Toast {
    public enum Stay: Equatable {
        /// Gone by itself after this long.
        case timed(Duration)
        /// Up until the person touches it (a closed account).
        case untilTouched
        /// Up while the work it names goes on, until `ToastView.remove(_:)` or its result.
        case whileWorking
    }

    public struct Button {
        public var title: String
        public var symbol: String?
        public var accessibilityLabel: String?
        public var identifier: String

        public init(_ title: String, symbol: String? = nil, accessibilityLabel: String? = nil, identifier: String = "toastButton") {
            self.title = title
            self.symbol = symbol
            self.accessibilityLabel = accessibilityLabel
            self.identifier = identifier
        }
    }

    /// The message; empty where the button says it all (the switcher's "Reopen Tab").
    public var text: String
    /// The thing `text` names ("notes.zip" in "notes.zip downloaded"): a line of its own where the
    /// sentence takes more than one, cut in its middle if it must be. `text` is one localized
    /// sentence, so a language puts the name where its grammar wants it.
    public var name: String?
    /// Said in place of `text` where that takes more than two lines.
    public var shorter: String?
    public var button: Button?
    /// More choices behind a long press on the button; VoiceOver gets them as actions.
    public var menu: UIMenu?
    /// The haptic of what it reports: plays as it comes on screen (docs/ui-reference.md, "Haptics", 10).
    public var haptic: Haptic?
    public var stay: Stay
    /// Names what it is about: a toast takes the place of one with the same id, and `remove(_:)`
    /// finds it.
    public var id: String?
    /// What VoiceOver hears, where that is not `text`.
    public var announcement: String?
    /// Swiped away. Not in `init`: beside `action` it would take the trailing closure.
    public var swiped: (() -> Void)?
    /// It is no longer what the toast says, whoever ended it. Not in `init` either.
    public var ended: (() -> Void)?
    /// It tells about something else on screen and is in nobody's way: around its button the page is under the finger.
    public var takesOnlyItsButton = false
    /// It hangs under a bar at the top, whose host places it there, and grows downward.
    public var hangsUnderBar = false
    public var action: (() -> Void)?
    /// Tells two toasts with the same words apart.
    let made = ContinuousClock.now

    public init(
        _ text: String, name: String? = nil, shorter: String? = nil, button: Button? = nil, menu: UIMenu? = nil,
        haptic: Haptic? = nil, stay: Stay = .timed(FixedChoices.toastDuration), id: String? = nil,
        announcement: String? = nil, action: (() -> Void)? = nil
    ) {
        self.text = text
        self.name = name
        self.shorter = shorter
        self.button = button
        self.menu = menu
        self.haptic = haptic
        self.stay = stay
        self.id = id
        self.announcement = announcement
        self.action = action
    }

    /// A sentence that also stands in running text, as a toast says it: one sentence has no full
    /// stop, two keep theirs (docs/ui-reference.md, "The toast"). For fixed wording, not for a line
    /// that may end with a name.
    public static func line(_ sentence: String) -> String {
        guard sentence.hasSuffix("."), !sentence.dropLast().contains(where: { ".?!".contains($0) }) else { return sentence }
        return String(sentence.dropLast())
    }

    /// The lines of `sentence` in `room`: whole where it fits on one; else the words before `name`,
    /// the name, cut in its middle to fit ("a-very-lo…file.zip"), and the words after it.
    static func lines(name: String, sentence: String, room: CGFloat, width: (String) -> CGFloat) -> [String] {
        guard room > 0, width(sentence) > room, let range = sentence.range(of: name) else { return [sentence] }
        let before = sentence[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        let after = sentence[range.upperBound...].trimmingCharacters(in: .whitespaces)
        func around(_ shown: String) -> [String] { [before, shown, after].filter { !$0.isEmpty } }
        guard width(name) > room else { return around(name) }
        let characters = Array(name)
        // The most characters kept, half from each end, found by halving.
        func cut(_ kept: Int) -> String {
            let head = (kept + 1) / 2
            return String(characters.prefix(head)) + "…" + String(characters.suffix(kept - head))
        }
        var low = 0, high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if width(cut(middle)) <= room { low = middle } else { high = middle - 1 }
        }
        return around(cut(low))
    }
}

/// Plain's one toast: a capsule of paper over whatever it belongs to. The host gives this view the
/// room (`fit(in:)`) and the line its bottom stands on; the capsule is as wide as its words, in the
/// middle of the room, and grows upward (`Toast.hangsUnderBar`: downward). Only the capsule takes touches. Nothing runs at rest.
public final class ToastView: UIView, UIGestureRecognizerDelegate {
    private enum Phase { case hidden, up, leaving }

    private let paper = UIView()
    /// The message and the button: one thing to fade when another toast takes this one's place.
    private let words = UIView()
    private let label = UILabel()
    private let button = ToastButton(type: .system)
    private var phase = Phase.hidden
    private var toast: Toast?
    /// Toasts that stay (a closed account, work going on) put aside by another or by `hide`.
    private var aside: [Toast] = []
    private var hideTask: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    /// What this toast itself last set `speaksUntil` to.
    private var spokeUntil: ContinuousClock.Instant?
    private var isMenuOpen = false
    /// The toast the button was pressed on.
    private var pressed: ContinuousClock.Instant?
    /// A touch can still bring a leaving toast back: its time ran out, nobody sent it away.
    private var canComeBack = false
    /// Its place is free once it is gone: nothing came over it.
    private var givesWay = false
    /// The old words are on their way out.
    private var isChangingWords = false
    /// The paper is on its way to the new words' shape: its shadow follows it, with no path of its own.
    private var isReshaping = false
    private var changes = 0
    private var isPrivate = false

    /// Runs as a toast starts to show.
    public var willShow: (() -> Void)?
    /// Runs as a toast starts to show and once it is gone, so the host ties the place to the
    /// keyboard only meanwhile.
    public var placementChanged: (() -> Void)?
    /// Runs once a toast is gone and its place is free (not after `hide`): what waits may come.
    public var didLeave: (() -> Void)?

    public var isShowing: Bool { phase == .up }
    /// Until it is gone, its fade included.
    public var isOnScreen: Bool { phase != .hidden }
    /// What it says now (nil once hidden).
    public var message: String? { isShowing ? toast?.text : nil }
    /// Nothing is on screen, and nothing waits to come back.
    public var isFree: Bool { phase == .hidden && aside.isEmpty }
    /// Its place is under the bar, not over the page's bottom.
    public var hangsUnderBar: Bool { toast?.hangsUnderBar == true }
    /// It shows one that goes by itself: another that waited lets it finish.
    public var isBusy: Bool { isShowing && !stays(toast) }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "toast"
        // Past this the longest message covers the page it is about.
        maximumContentSizeCategory = .accessibilityLarge
        paper.layer.cornerCurve = .continuous
        paper.layer.shadowOpacity = 0.18
        paper.layer.shadowRadius = 10
        paper.layer.shadowOffset = CGSize(width: 0, height: 3)
        paper.alpha = 0
        addSubview(paper)
        paper.addSubview(words)
        label.numberOfLines = 0
        words.addSubview(label)
        var configuration = UIButton.Configuration.plain()
        configuration.imagePadding = Spacing.s
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] attributes in
            var attributes = attributes
            attributes.font = self?.font(.semibold)
            return attributes
        }
        button.configuration = configuration
        button.addAction(UIAction { [weak self] _ in
            self?.pressed = self?.toast?.made
            self?.hold()
        }, for: .touchDown)
        button.addAction(UIAction { [weak self] _ in
            self?.pressed = nil
            self?.scheduleHide()
        }, for: [.touchUpOutside, .touchCancel])
        button.addAction(UIAction { [weak self] _ in
            guard let self, phase == .up else { return }
            defer { pressed = nil }
            // Pressed on the toast before this one: its action is gone, and this one's was not asked.
            guard pressed == nil || pressed == toast?.made else { return scheduleHide() }
            let action = toast?.action
            leave()
            action?()
        }, for: .primaryActionTriggered)
        button.menuShown = { [weak self] shown in
            self?.isMenuOpen = shown
            if shown { self?.hideTask?.cancel() } else { self?.scheduleHide() }
        }
        words.addSubview(button)
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swipedDown))
        swipe.direction = .down
        swipe.delegate = self
        addGestureRecognizer(swipe)
        registerForTraitChanges([
            UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitPreferredContentSizeCategory.self,
            PrivateLook.self,
        ]) { (view: ToastView, _: UITraitCollection) in
            view.color()
            view.setNeedsLayout()
        }
        color()
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Its room: in the middle of `room`, as wide as that less the margins, 420 pt at most. The
    /// caller adds its bottom.
    public func fit(in room: UILayoutGuide) -> [NSLayoutConstraint] {
        translatesAutoresizingMaskIntoConstraints = false
        let fill = widthAnchor.constraint(equalTo: room.widthAnchor, constant: -Spacing.l * 2)
        fill.priority = .required - 1
        return [
            centerXAnchor.constraint(equalTo: room.centerXAnchor), fill,
            widthAnchor.constraint(lessThanOrEqualToConstant: FixedChoices.toastWidth),
            heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
        ]
    }

    /// Puts it over `host`, `Spacing.s` above `bottom` (the lowest control there).
    public func place(in host: UIView, above bottom: NSLayoutYAxisAnchor) {
        guard superview !== host else { return host.bringSubviewToFront(self) }
        hide(animated: false)
        removeFromSuperview()
        // One toast in one place, whoever put the other there.
        for case let other as ToastView in host.subviews { other.hide(animated: false) }
        host.addSubview(self)
        NSLayoutConstraint.activate(fit(in: host.safeAreaLayoutGuide) + [bottomAnchor.constraint(equalTo: bottom, constant: -Spacing.s)])
    }

    /// Lifted Coal with a button in its ink while a private tab is on screen.
    public func setPrivate(_ isPrivate: Bool) {
        self.isPrivate = isPrivate
        setPrivateLook(isPrivate)
        color()
    }

    private func color() {
        let high = traitCollection.accessibilityContrast == .high
        // In the dark a step over the cards and bubbles it can cover, which are `paperCard` too.
        let card = traitCollection.userInterfaceStyle == .dark && !high ? Palette.surface : Palette.paperCard
        // In private a step over Coal, which the start screen and the switcher under it are.
        paper.backgroundColor = isPrivate ? Palette.paperCard : card
        paper.layer.borderWidth = high ? 1 : 0.5
        paper.layer.borderColor = (high ? Palette.paperHairline : Palette.cardEdge).resolvedColor(with: traitCollection).cgColor
        paper.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: traitCollection).cgColor
        label.textColor = Palette.ink
        label.font = font(.regular)
        button.configuration?.baseForegroundColor = Palette.accentOnPaper
    }

    private func font(_ weight: UIFont.Weight) -> UIFont {
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        guard weight != .regular else { return font }
        return UIFont(descriptor: font.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]]), size: font.pointSize)
    }

    // MARK: Showing

    public func show(
        _ text: String, button title: String? = nil, menu: UIMenu? = nil, haptic: Haptic? = nil,
        duration: Duration = FixedChoices.toastDuration, action: (() -> Void)? = nil
    ) {
        show(Toast(text, button: title.map { Toast.Button($0) }, menu: menu, haptic: haptic, stay: .timed(duration), action: action))
    }

    /// Shows `toast`, in place of one already up: the old words go, the paper takes its new shape,
    /// the new words come.
    /// - Parameter animated: false where it arrives with something that moves it (the switcher).
    public func show(_ toast: Toast, animated: Bool = true) {
        Signposts.signposter.emitEvent(Signposts.toast)
        speak(toast)
        if let shown = self.toast, phase == .up, stays(shown) { aside.append(shown) }
        if let id = toast.id { aside.removeAll { $0.id == id } }
        present(toast, animated: animated)
    }

    /// Until when a toast, or a message's card at the top, is felt and heard. They may show
    /// together, but the later one waits for this with its haptic and its announcement; whoever
    /// speaks sets it (`speech(of:)`).
    public static var speaksUntil = ContinuousClock.now

    /// How long `text` takes: a haptic's moment, or VoiceOver reading it.
    public static func speech(of text: String) -> Duration {
        UIAccessibility.isVoiceOverRunning ? .seconds(1 + Double(text.count) * 0.07) : .milliseconds(400)
    }

    private func speak(_ toast: Toast) {
        speechTask?.cancel()
        let words = toast.announcement ?? toast.text
        let say = { [weak self] in
            Self.speaksUntil = .now + Self.speech(of: words)
            if let self { toast.haptic?.play(in: self) }
            UIAccessibility.post(notification: .announcement, argument: words)
        }
        // Its own kind replaces what it said, as the words on screen do.
        guard Self.speaksUntil > .now, spokeUntil != Self.speaksUntil else {
            say()
            spokeUntil = Self.speaksUntil
            return
        }
        speechTask = Task { [weak self] in
            while Self.speaksUntil > .now {
                try? await Task.sleep(until: Self.speaksUntil, clock: .continuous)
                if Task.isCancelled { return }
            }
            say()
            self?.spokeUntil = Self.speaksUntil
        }
    }

    private func present(_ toast: Toast, animated: Bool = true) {
        willShow?()
        let before = phase, ended = phase == .up ? self.toast?.ended : nil
        self.toast = toast
        phase = .up
        ended?()
        placementChanged?()
        scheduleHide()
        guard before == .up else {
            changes += 1
            isChangingWords = false
            isReshaping = false
            words.alpha = 1
            // Its place first (the keyboard tie, a rotation meanwhile), so only the arrival moves.
            fill()
            superview?.layoutIfNeeded()
            layoutPaper()
            if before == .hidden {
                isHidden = false
                if !Motion.prefersCrossfade { paper.transform = CGAffineTransform(translationX: 0, y: toast.hangsUnderBar ? -12 : 12) }
            }
            return animated ? arrive() : UIView.performWithoutAnimation(settle)
        }
        changeWords()
    }

    private func arrive() {
        Motion.animate(Motion.reflow, crossfading: self, changes: settle)
    }

    private func settle() {
        paper.alpha = 1
        paper.transform = .identity
    }

    /// Never two texts at once; a third toast meanwhile only changes which words come.
    private func changeWords() {
        guard !isChangingWords else { return }
        isChangingWords = true
        changes += 1
        let change = changes
        UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: [.curveLinear, .beginFromCurrentState]) {
            self.words.alpha = 0
        } completion: { [weak self] _ in
            guard let self, change == changes else { return }
            isChangingWords = false
            guard phase != .hidden else { return }
            fill()
            isReshaping = true
            Motion.animate(Motion.reflow, crossfading: self, changes: { self.layoutPaper() }, completion: Motion.ensured(Motion.reflowSpring) { [weak self] in
                guard let self, change == changes else { return }
                isReshaping = false
                setNeedsLayout()
            })
            let delay = Motion.prefersCrossfade ? 0 : Motion.selectionLabelInDelay
            UIView.animate(withDuration: Motion.selectionLabelIn, delay: delay, options: [.curveLinear, .allowUserInteraction]) {
                self.words.alpha = 1
            }
        }
    }

    /// The shown toast's words and button.
    private func fill() {
        guard let toast else { return }
        // VoiceOver reads the sentence, not the lines it is drawn on.
        label.accessibilityLabel = toast.text
        label.isHidden = toast.text.isEmpty
        button.isHidden = toast.button == nil
        if let shown = toast.button {
            button.configuration?.title = shown.title
            button.configuration?.image = shown.symbol.flatMap { UIImage(systemName: $0) }
            let inset = toast.text.isEmpty ? Spacing.l : Spacing.s
            button.configuration?.contentInsets = .init(top: 0, leading: inset, bottom: 0, trailing: inset)
            button.accessibilityLabel = shown.accessibilityLabel
            button.accessibilityIdentifier = shown.identifier
        }
        setMenu(toast.menu)
        setNeedsLayout()
    }

    /// The button's menu: each item also closes the toast; VoiceOver lists them as actions.
    private func setMenu(_ menu: UIMenu?) {
        let items = menu?.children.compactMap { $0 as? UIAction } ?? []
        button.menu = menu.map { menu in
            UIMenu(title: menu.title, options: menu.options, children: items.map { item in
                let copy = UIAction(title: item.title, subtitle: item.subtitle, image: item.image, attributes: item.attributes) { [weak self] _ in
                    self?.leave()
                    item.performWithSender(nil, target: nil)
                }
                copy.accessibilityIdentifier = item.accessibilityIdentifier
                return copy
            })
        }
        button.accessibilityCustomActions = menu == nil ? nil : items.map { item in
            UIAccessibilityCustomAction(name: item.title) { [weak self] _ in
                self?.leave()
                item.performWithSender(nil, target: nil)
                return true
            }
        }
    }

    // MARK: Leaving

    private func stays(_ toast: Toast?) -> Bool {
        if case .timed? = toast?.stay { false } else { toast != nil }
    }

    /// Gone after its time, from now.
    private func scheduleHide() {
        hideTask?.cancel()
        guard phase == .up, !isMenuOpen, case .timed(let duration)? = toast?.stay else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.go(animated: true, comesBack: true, next: true)
        }
    }

    /// The app takes it down (a screen comes over it). One that stays is put aside for `resume()`.
    public func hide(animated: Bool) {
        if let toast, phase == .up, stays(toast) { aside.append(toast) }
        go(animated: animated, comesBack: false)
    }

    /// The offer of an earlier act goes; a toast that stays is nobody's offer.
    public func hideOffer() {
        if isBusy { go(animated: true, comesBack: false, next: true) }
    }

    /// Shows one put aside, where nothing else is up. It was heard and felt the first time.
    public func resume() {
        guard phase != .up, !aside.isEmpty else { return }
        present(aside.removeFirst())
    }

    /// Takes down the toast about `id`, wherever it waits.
    public func remove(_ id: String) {
        aside.removeAll { $0.id == id }
        if toast?.id == id, phase == .up { leave() }
    }

    /// Done with, for good: what waited comes next.
    private func leave() { go(animated: true, comesBack: false, next: true) }

    private func go(animated: Bool, comesBack: Bool, next: Bool = false) {
        hideTask?.cancel()
        guard phase != .hidden else { return }
        let ended = phase == .up ? toast?.ended : nil
        defer { ended?() }
        guard animated else {
            paper.layer.removeAllAnimations()
            paper.alpha = 0
            return gone()
        }
        guard phase == .up else {
            canComeBack = canComeBack && comesBack
            givesWay = givesWay && next
            return
        }
        phase = .leaving
        canComeBack = comesBack
        givesWay = next
        pressed = nil
        Motion.animate(Motion.quick, crossfading: self, changes: {
            self.paper.alpha = 0
            if !Motion.prefersCrossfade { self.paper.transform = CGAffineTransform(translationX: 0, y: self.hangsUnderBar ? -8 : 8) }
        }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, phase == .leaving else { return }
            gone()
            if givesWay { didLeave?() }
        })
    }

    private func gone() {
        phase = .hidden
        toast = nil
        words.layer.removeAllAnimations()
        isHidden = true
        setMenu(nil)
        placementChanged?()
    }

    // MARK: Touches

    /// Only the paper: around it the page is under the finger. As it leaves it still holds its
    /// place, so a tap meant for it never lands on the page.
    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        switch phase {
        case .hidden: false
        case .up: paper.frame.contains(point)
        // Where it stood, and where it goes.
        case .leaving: paper.frame.union(paper.frame.offsetBy(dx: -paper.transform.tx, dy: -paper.transform.ty)).contains(point)
        }
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, self.point(inside: point, with: event) else { return nil }
        // Asked by frame: a view on its way out has no opacity to be hit by.
        let isOnButton = !button.isHidden && !isChangingWords && (phase == .up || canComeBack) && button.bounds.contains(button.convert(point, from: self))
        return isOnButton ? button : toast?.takesOnlyItsButton == true ? nil : self
    }

    /// A finger on it: it waits, or comes back.
    private func hold() {
        hideTask?.cancel()
        guard phase == .leaving, canComeBack else { return }
        phase = .up
        arrive()
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { hold() }
    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { scheduleHide() }
    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if toast?.stay == .untilTouched { leave() } else { scheduleHide() }
    }

    /// The swipe is the toast's: a sheet's or a photo's own drag waits for it to fail.
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer
    }

    @objc private func swipedDown() {
        guard phase == .up else { return }
        toast?.swiped?()
        leave()
    }

    public override func accessibilityPerformEscape() -> Bool {
        guard phase == .up else { return false }
        leave()
        return true
    }

    public override var accessibilityFrame: CGRect {
        get { UIAccessibility.convertToScreenCoordinates(paper.frame, in: self) }
        set {}
    }

    // MARK: Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        // The words up are still the old toast's; the change lays out the new ones.
        if !isChangingWords, phase != .hidden { layoutPaper() }
    }

    /// The paper around the words, in the middle of the room, its bottom on this view's.
    private func layoutPaper() {
        guard let toast, bounds.width > 0 else { return }
        let buttonSize = toast.button == nil ? .zero : button.sizeThatFits(bounds.size)
        let buttonWidth = min(ceil(buttonSize.width), bounds.width)
        // Beside a button at the largest sizes the words had a word a line: it stands under them.
        let stacks = toast.button != nil && !toast.text.isEmpty && traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let isBeside = toast.button != nil && !toast.text.isEmpty && !stacks
        let chrome = Spacing.l + (isBeside ? Spacing.xs * 2 + buttonWidth : Spacing.l)
        let room = max(1, floor(bounds.width - chrome))
        let text = toast.text.isEmpty ? .zero : wrap(toast, room: room)
        let textHeight = max(Metrics.tapTarget, ceil(text.height) + Spacing.s * 2)
        let buttonHeight = max(Metrics.tapTarget, ceil(buttonSize.height))

        let size = if toast.text.isEmpty {
            CGSize(width: buttonWidth, height: buttonHeight)
        } else if stacks {
            CGSize(width: max(ceil(text.width) + chrome, buttonWidth), height: textHeight + buttonHeight - Spacing.s)
        } else {
            CGSize(width: ceil(text.width) + chrome, height: max(textHeight, isBeside ? buttonHeight : 0))
        }
        paper.bounds.size = size
        paper.center = CGPoint(x: bounds.midX, y: toast.hangsUnderBar ? size.height / 2 : bounds.maxY - size.height / 2)
        paper.layer.cornerRadius = min(size.height, Metrics.tapTarget + Spacing.s) / 2
        paper.layer.shadowPath = isReshaping ? nil : UIBezierPath(roundedRect: paper.bounds, cornerRadius: paper.layer.cornerRadius).cgPath
        words.frame = paper.bounds

        let isRightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
        label.textAlignment = isBeside ? .natural : .center
        let labelX = isBeside && isRightToLeft ? size.width - Spacing.l - ceil(text.width) : (isBeside ? Spacing.l : (size.width - ceil(text.width)) / 2)
        label.frame = CGRect(x: labelX, y: 0, width: ceil(text.width), height: stacks ? textHeight : size.height)
        if stacks {
            button.frame = CGRect(x: 0, y: size.height - buttonHeight, width: size.width, height: buttonHeight)
        } else {
            let x = isBeside ? (isRightToLeft ? Spacing.xs : size.width - Spacing.xs - buttonWidth) : 0
            button.frame = CGRect(x: x, y: 0, width: buttonWidth, height: size.height)
        }
    }

    /// Sets the label to what fits `room` and gives its size: the message, its shorter form past two
    /// lines, or the lines around a name.
    private func wrap(_ toast: Toast, room: CGFloat) -> CGSize {
        let font = font(.regular)
        func size(_ text: String, _ width: CGFloat) -> CGSize {
            (text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
                attributes: [.font: font], context: nil
            ).size
        }
        var text = toast.text
        if let name = toast.name {
            text = Toast.lines(name: name, sentence: text, room: room) { ceil(size($0, .greatestFiniteMagnitude).width) }.joined(separator: "\n")
        } else if let shorter = toast.shorter, size(text, room).height > font.lineHeight * 2 + 1 {
            text = shorter
        }
        if label.text != text { label.text = text }
        // A hair over, so the label never breaks a line this measured whole.
        let shown = size(text, room)
        return CGSize(width: min(shown.width + 1, room), height: shown.height)
    }
}

/// Says when its long-press menu opens and closes, so the toast waits for it.
private final class ToastButton: UIButton {
    var menuShown: ((Bool) -> Void)?

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        menuShown?(true)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        menuShown?(false)
    }
}

extension View {
    /// A toast over the foot of this view. It moves and times itself, and clears `toast` when gone.
    public func toast(_ toast: Binding<Toast?>) -> some View {
        overlay(alignment: .bottom) {
            ToastOverlay(toast)
                .padding(.horizontal, Spacing.l)
                .padding(.bottom, Spacing.s)
                .allowsHitTesting(toast.wrappedValue != nil)
        }
    }
}

struct ToastOverlay: UIViewRepresentable {
    @Binding private var toast: Toast?

    init(_ toast: Binding<Toast?>) { _toast = toast }

    final class Coordinator { var made: ContinuousClock.Instant? }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> ToastView { ToastView() }

    func updateUIView(_ view: ToastView, context: Context) {
        let coordinator = context.coordinator, shown = $toast
        // A newer one may be set and not drawn yet: only the one that left is cleared.
        view.didLeave = { if shown.wrappedValue?.made == coordinator.made { shown.wrappedValue = nil } }
        guard context.coordinator.made != toast?.made else { return }
        context.coordinator.made = toast?.made
        if let toast { view.show(toast) } else { view.hide(animated: true) }
    }

    /// Tall enough for the paper to grow in: touches outside this view never reach it.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ToastView, context: Context) -> CGSize? {
        CGSize(width: min(proposal.width ?? FixedChoices.toastWidth, FixedChoices.toastWidth), height: 240)
    }
}
#endif
