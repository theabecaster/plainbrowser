#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import UIKit
import WebEngine

/// What covers the page when it can't show: it crashed again after the engine's reloads, it
/// failed to load, or a restored form result waits to be sent again. One sentence and one main
/// button (docs/ui-reference.md, "Empty and first-run states"), in Plain's words, never WebKit's.
///
/// Where the page could not be reached there is also the lost page to fly while waiting
/// (`LostPageView`): the world lies behind the sentence, a clean tap beside the buttons starts, and
/// the sentence moves away with the ground until the round is over.
final class PageStateView: UIView, UIGestureRecognizerDelegate {
    struct State {
        var message: String
        var button: String
        var action: () -> Void
        /// A quieter second button under the main one, only where a page can't show for a reason
        /// the user can fix in two places (cellular data off for Plain: Open Settings, or join
        /// Wi-Fi and Try Again).
        var secondary: (title: String, action: () -> Void)?
        /// Which failed load this is, where the lost page may be flown meanwhile; nil for no game.
        /// The same one again leaves a run alone.
        var lostPage: AnyHashable?
        /// The network came back in a run: the sentence is also a quiet line under the score.
        var isReady = false
    }

    /// What the clock and the bars cover, for the lost page's world.
    struct Room: Equatable {
        var top: CGFloat = 0, bottom: CGFloat = 0
        /// Nothing of Plain's covers the top: the clock stands on the page.
        var isUnderClock = false
    }

    private let label = UILabel()
    /// "You can still play.", only with the world behind it.
    private let playLabel = UILabel()
    private let button = ReachingButton(configuration: .borderedProminent())
    private let secondaryButton = ReachingButton(configuration: .plain())
    private let stack = UIStackView()
    private var action: (() -> Void)?
    private var secondaryAction: (() -> Void)?

    // MARK: The lost page's state

    /// Made with the first error page that has room for it, gone with that error page.
    private(set) var lostPage: LostPageView?
    private var playID: AnyHashable?
    private var room = Room()
    /// What the layout was last decided for.
    private var fitted: Fit?
    private struct Fit: Equatable {
        var size: CGSize, room: Room, category: UIContentSizeCategory, words: [String?]
    }

    private var readyMessage: String?
    /// Nothing answers before this (`FixedChoices.lostPageRestDelay`).
    private var restsUntil: TimeInterval = 0
    /// Touches' own clock; a test has its own.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var press: (time: TimeInterval, place: CGPoint, world: ObjectIdentifier)?
    private lazy var planeElement = PlaneElement(accessibilityContainer: self)
    /// Whether something covers the page; asked each frame of a run.
    var isCovered: () -> Bool = { false }
    /// A round is over: what the page says may have changed meanwhile.
    var runEnded: () -> Void = {}
    /// Someone is flying: a reload would take the page from under them.
    var isPlaying: Bool { lostPage?.phase == .flying }

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: self)
        accessibilityIdentifier = "pageState"
        isHidden = true

        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textPrimary
        label.textAlignment = .center
        label.numberOfLines = 0

        button.configuration?.cornerStyle = .capsule
        // Private's button is pale: white words would be lost on it.
        button.configuration?.baseForegroundColor = Palette.onAccent
        button.tintColor = Palette.accent
        button.addAction(UIAction { [weak self] _ in self?.action?() }, for: .primaryActionTriggered)
        button.accessibilityIdentifier = "pageState.button"
        secondaryButton.tintColor = Palette.accent
        secondaryButton.isHidden = true
        secondaryButton.accessibilityIdentifier = "pageState.secondary"
        secondaryButton.addAction(UIAction { [weak self] _ in self?.secondaryAction?() }, for: .primaryActionTriggered)

        playLabel.text = String(localized: "You can still play.")
        playLabel.font = .preferredFont(forTextStyle: .subheadline)
        playLabel.adjustsFontForContentSizeCategory = true
        playLabel.textColor = Palette.inkSecondary
        playLabel.textAlignment = .center
        playLabel.numberOfLines = 0
        playLabel.isHidden = true
        // The plane says it (`planeElement`).
        playLabel.isAccessibilityElement = false

        for part in [label, playLabel, button, secondaryButton] { stack.addArrangedSubview(part) }
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.l
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: safeAreaLayoutGuide.centerYAnchor, constant: -Spacing.xl * 2),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: readableContentGuide.trailingAnchor),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            secondaryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        stack.setCustomSpacing(Spacing.xs, after: button)

        isMultipleTouchEnabled = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The tab's paper: private's Coal with its own ink, or the regular one.
    func setPrivate(_ isPrivate: Bool) {
        guard traitOverrides.contains(PrivateLook.self) != isPrivate else { return }
        setPrivateLook(isPrivate)
        Paper.apply(to: self, private: isPrivate)
    }

    /// Shows `state`, or hides the view for nil.
    func show(_ state: State?) {
        guard let state else {
            isHidden = true
            action = nil
            secondaryAction = nil
            endLostPage()
            return
        }
        if playID != state.lostPage { endLostPage() }
        if isPlaying {
            // The sentence is on its way out, or gone: what it says now shows after the round
            // (`runEnded`), and nothing is measured again under a run.
            let ready = state.isReady ? state.message : nil
            if ready != nil, ready != readyMessage { UIAccessibility.post(notification: .announcement, argument: ready) }
            readyMessage = ready
            lostPage?.note = ready
            return
        }
        label.text = state.message
        button.configuration?.title = state.button
        action = state.action
        secondaryButton.configuration?.title = state.secondary?.title
        secondaryAction = state.secondary?.action
        secondaryButton.isHidden = state.secondary == nil
        isHidden = false
        // Other words may need more room.
        if playID != nil { setNeedsLayout() }
        if playID != state.lostPage {
            playID = state.lostPage
            showPlayLine(true)
        }
        readyMessage = state.isReady ? state.message : nil
        lostPage?.note = readyMessage
    }

    // MARK: The lost page

    func setRoom(_ room: Room) {
        guard room != self.room else { return }
        self.room = room
        if playID != nil { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fitLostPage()
    }

    /// Gives the world its place, or takes it away where the sentence and its buttons need the
    /// page. Decided once for each size, text and room.
    private func fitLostPage() {
        guard playID != nil, bounds.width > 0 else { return }
        let wanted = Fit(
            size: bounds.size, room: room, category: traitCollection.preferredContentSizeCategory,
            words: [label.text, button.configuration?.title, secondaryButton.isHidden ? nil : secondaryButton.configuration?.title]
        )
        guard wanted != fitted else { return }
        // It had no room before: measured with its line back, in the pass this asks for.
        if playLabel.isHidden { return showPlayLine(true) }
        fitted = wanted
        // `center`, not `frame`: in a run the sentence is on its way out.
        let size = stack.bounds.size
        let words = CGRect(x: stack.center.x - size.width / 2, y: stack.center.y - size.height / 2, width: size.width, height: size.height)
        guard let place = LostPageLayout(size: bounds.size, words: words, top: room.top, bottom: room.bottom) else {
            return dropLostPage()
        }
        let world = lostPage ?? makeLostPage()
        world.frame = bounds
        world.isUnderClock = room.isUnderClock
        world.place = place
        world.wordsEnd = words.maxX
        updateAccessibility()
    }

    private func showPlayLine(_ shows: Bool) {
        playLabel.isHidden = !shows
        stack.setCustomSpacing(shows ? Spacing.s : Spacing.l, after: label)
        setNeedsLayout()
    }

    private func makeLostPage() -> LostPageView {
        let world = LostPageView(frame: bounds)
        world.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        world.isCovered = { [weak self] in self?.isCovered() ?? true }
        world.phaseChanged = { [weak self] in self?.lostPagePhaseChanged($0) }
        world.appeared = { [weak self] in
            self?.updateAccessibility()
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
        }
        world.groundMoved = { [weak self] in self?.moveWords($0) }
        world.note = readyMessage
        insertSubview(world, belowSubview: stack)
        // Its first pictures are for this page's paper: private's, not the app's.
        world.updateTraitsIfNeeded()
        lostPage = world
        for button in [button, secondaryButton] { button.reaches = true }
        return world
    }

    /// The world goes, with its pictures; the sentence stands as on any other error page.
    private func dropLostPage() {
        lostPage?.pause()
        lostPage?.removeFromSuperview()
        lostPage = nil
        press = nil
        for button in [button, secondaryButton] { button.reaches = false }
        showPlayLine(false)
        showWords()
        accessibilityElements = nil
    }

    private func endLostPage() {
        guard playID != nil else { return }
        playID = nil
        fitted = nil
        readyMessage = nil
        restsUntil = 0
        dropLostPage()
    }

    private func lostPagePhaseChanged(_ phase: LostPageView.Phase) {
        switch phase {
        case .resting: break
        case .flying:
            stack.isUserInteractionEnabled = false
            if Motion.prefersCrossfade { UIView.animate(withDuration: Motion.crossfadeDuration) { self.stack.alpha = 0 } }
        case .over:
            restsUntil = now() + FixedChoices.lostPageRestDelay
            let world = lostPage
            runEnded()
            // The page may have gone meanwhile, or be another one.
            guard world != nil, world === lostPage else { return }
            showWords()
            stack.alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: .allowUserInteraction) { self.stack.alpha = 1 }
        }
        updateAccessibility()
        if phase == .over { UIAccessibility.post(notification: .layoutChanged, argument: label) }
    }

    private func showWords() {
        stack.layer.removeAllAnimations()
        stack.transform = .identity
        stack.alpha = 1
        stack.isUserInteractionEnabled = true
    }

    /// The sentence stands in the world: it goes by with the ground.
    private func moveWords(_ distance: CGFloat) {
        guard !Motion.prefersCrossfade, stack.alpha > 0 else { return }
        stack.transform = CGAffineTransform(translationX: -distance, y: 0)
        stack.alpha = max(0, 1 - distance / 170)
    }

    // MARK: Touches

    /// Try Again and the button under it reach a little past their edges, so a tap beside one never
    /// starts a run instead.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard lostPage != nil, !isHidden, isUserInteractionEnabled, self.point(inside: point, with: event) else {
            return super.hitTest(point, with: event)
        }
        guard stack.isUserInteractionEnabled else { return self }
        let buttons = [button, secondaryButton].filter { !$0.isHidden }
        let touched = buttons.first { $0.bounds.contains($0.convert(point, from: self)) }
            ?? buttons.first { $0.point(inside: $0.convert(point, from: self), with: event) }
        guard let touched else { return self }
        // The last tap of a lost round is not a press.
        return now() < restsUntil ? self : touched
    }

    /// In a run the plane goes up as the finger lands, not as it leaves.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if isPlaying, lostPage?.isPaused == false { lostPage?.puff() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // A run that waits goes on with a tap too, not with a swipe that only passes.
        guard touch.view === self, let lostPage, lostPage.hasAppeared, lostPage.phase != .flying || lostPage.isPaused,
              touch.timestamp >= restsUntil else { return false }
        press = (touch.timestamp, touch.location(in: self), ObjectIdentifier(lostPage))
        return true
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard let press, let lostPage, press.world == ObjectIdentifier(lostPage), Self.isCleanTap(
            seconds: now() - press.time,
            moved: hypot(tap.location(in: self).x - press.place.x, tap.location(in: self).y - press.place.y)
        ) else { return }
        self.press = nil
        fly(lostPage)
    }

    private func fly(_ world: LostPageView) {
        if world.phase == .flying { world.puff() } else if now() >= restsUntil { world.start() }
    }

    /// A press, a scroll or a swipe never starts a run.
    static func isCleanTap(seconds: TimeInterval, moved: CGFloat) -> Bool {
        seconds <= FixedChoices.lostPageTapDuration && moved <= FixedChoices.lostPageTapSlop
    }

    // MARK: VoiceOver

    /// The sentence, its buttons, then the plane: one button that starts, and flies.
    private func updateAccessibility() {
        guard let lostPage else { return }
        planeElement.accessibilityLabel = String(localized: "Paper plane")
        planeElement.accessibilityHint = String(localized: "You can still play.")
        planeElement.accessibilityTraits = .button
        planeElement.accessibilityIdentifier = "lostPage.plane"
        planeElement.frame = { [weak lostPage] in lostPage?.planeFrame ?? .zero }
        planeElement.activated = { [weak self, weak lostPage] in
            if let lostPage { self?.fly(lostPage) }
        }
        planeElement.score = { [weak lostPage] in
            guard let lostPage, lostPage.phase != .resting else { return nil }
            return lostPage.score.formatted()
        }
        let words: [Any] = secondaryButton.isHidden ? [label, button] : [label, button, secondaryButton]
        accessibilityElements = lostPage.phase == .flying ? [planeElement] : words + (lostPage.hasAppeared ? [planeElement] : [])
    }

    private final class PlaneElement: UIAccessibilityElement {
        var frame: () -> CGRect = { .zero }
        var activated: () -> Void = {}
        var score: () -> String? = { nil }
        override var accessibilityValue: String? {
            get { score() }
            set {}
        }
        override var accessibilityFrameInContainerSpace: CGRect {
            get { frame() }
            set {}
        }
        override func accessibilityActivate() -> Bool {
            activated()
            return true
        }
    }

    /// Takes touches a little past its edges, where the lost page's field would.
    private final class ReachingButton: UIButton {
        /// Only with the field round it: elsewhere two buttons would take each other's edges.
        var reaches = false

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            let reach = reaches ? FixedChoices.lostPageButtonReach : 0
            return bounds.insetBy(dx: -reach, dy: -reach).contains(point)
        }
    }

    /// A load that failed for want of the network (`LoadFailure.offline`), as opposed to the site
    /// or its certificate: where cellular data off for Plain is the reason to name.
    /// `simulated` (Debug's `-PlainSystemAccess cellular=denied`) counts a host that isn't
    /// answering or can't be found too, so captures can show the cellular page on a simulator
    /// that is online.
    static func isNetworkFailure(_ error: LoadError, simulated: Bool = false) -> Bool {
        switch error.failure {
        case .offline: true
        case .notAnswering, .refused, .notFound, .timedOut: simulated
        default: false
        }
    }

    /// Plain's sentence for a failed load, from the known error cases (`LoadFailure`;
    /// docs/ui-reference.md, "Wording": never the raw WebKit or server text).
    static func message(for error: LoadError) -> String {
        error.failure.message
    }
}
#endif
