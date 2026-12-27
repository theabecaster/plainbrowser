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
/// (`LostPageView`): the world lies behind the sentence, Play Instead starts, and the sentence moves
/// away with the ground until the round is over. Then Play Again starts the next.
final class PageStateView: UIView {
    struct State {
        var message: String
        var button: String
        var action: () -> Void
        /// A quieter second button under the main one, only where a page can't show for a reason
        /// the user can fix in two places (cellular data off for Plain: Open Settings, or join
        /// Wi-Fi and Reload).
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
    private let button = UIButton(configuration: .borderedProminent())
    private let secondaryButton = UIButton(configuration: .plain())
    /// Starts the lost page's runs; only with the world behind it.
    private let playButton = UIButton(configuration: .tinted())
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
        button.addAction(UIAction { [weak self] _ in self?.press() }, for: .primaryActionTriggered)
        button.accessibilityIdentifier = "pageState.button"
        secondaryButton.tintColor = Palette.accent
        secondaryButton.isHidden = true
        secondaryButton.accessibilityIdentifier = "pageState.secondary"
        secondaryButton.addAction(UIAction { [weak self] _ in self?.secondaryAction?() }, for: .primaryActionTriggered)

        playButton.configuration?.cornerStyle = .capsule
        // The page's own ink: blue words on the blue wash are 3:1.
        playButton.configuration?.baseForegroundColor = Palette.textPrimary
        playButton.tintColor = Palette.accent
        playButton.isHidden = true
        playButton.accessibilityIdentifier = "pageState.play"
        playButton.addAction(UIAction { [weak self] _ in self?.play() }, for: .primaryActionTriggered)

        for part in [label, button, secondaryButton, playButton] { stack.addArrangedSubview(part) }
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
        ] + [button, secondaryButton, playButton].map {
            // Under required: a hidden button is 0 high.
            let height = $0.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget)
            height.priority = .required - 1
            return height
        })
        stack.setCustomSpacing(Spacing.xs, after: button)

        isMultipleTouchEnabled = true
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
            playButton.configuration?.title = String(localized: "Play Instead")
            showPlayButton(true)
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
        // It had no room before: measured with its button back, in the pass this asks for.
        if playButton.isHidden { return showPlayButton(true) }
        fitted = wanted
        // `center`, not `frame`: in a run the sentence is on its way out.
        let size = stack.bounds.size
        let words = CGRect(x: stack.center.x - size.width / 2, y: stack.center.y - size.height / 2, width: size.width, height: size.height)
        guard let place = LostPageLayout(size: bounds.size, words: words, top: room.top, bottom: room.bottom) else {
            let wasPlaying = isPlaying
            dropLostPage()
            // What the page says may have changed in the run: asked once this layout is done.
            if wasPlaying { DispatchQueue.main.async { [weak self] in self?.runEnded() } }
            return
        }
        let world = lostPage ?? makeLostPage()
        world.frame = bounds
        world.isUnderClock = room.isUnderClock
        world.place = place
        world.wordsEnd = words.maxX
    }

    private func showPlayButton(_ shows: Bool) {
        playButton.isHidden = !shows
        stack.setCustomSpacing(shows ? Spacing.s : Spacing.xs, after: button)
        setNeedsLayout()
    }

    private func makeLostPage() -> LostPageView {
        let world = LostPageView(frame: bounds)
        world.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        world.isCovered = { [weak self] in self?.isCovered() ?? true }
        world.phaseChanged = { [weak self] in self?.lostPagePhaseChanged($0) }
        world.groundMoved = { [weak self] in self?.moveWords($0) }
        world.note = readyMessage
        insertSubview(world, belowSubview: stack)
        // Its first pictures are for this page's paper: private's, not the app's.
        world.updateTraitsIfNeeded()
        lostPage = world
        return world
    }

    /// The world goes, with its pictures; the sentence stands as on any other error page.
    private func dropLostPage() {
        lostPage?.pause()
        lostPage?.removeFromSuperview()
        lostPage = nil
        showPlayButton(false)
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
            playButton.configuration?.title = String(localized: "Play Again")
            showWords()
            stack.alpha = 0
            // There as the rest ends. A button blends its old title into the new one by itself, as
            // long as a crossfade: that is over before the words show.
            let delay = FixedChoices.lostPageRestDelay - Motion.crossfadeDuration
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: delay, options: .allowUserInteraction) { self.stack.alpha = 1 }
        }
        accessibilityElements = phase == .flying ? [planeElement] : nil
        UIAccessibility.post(notification: .layoutChanged, argument: phase == .flying ? planeElement : label)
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
        stack.alpha = max(0, 1 - distance / 120)
    }

    // MARK: Touches

    private func press() {
        // The last tap of a lost round, by VoiceOver too.
        guard now() >= restsUntil else { return }
        action?()
    }

    private func play() {
        guard now() >= restsUntil else { return }
        lostPage?.start()
    }

    /// In a run the whole page is the plane's, and just after it nothing answers: the last tap of a
    /// lost round is not a press.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        return isPlaying || (lostPage != nil && now() < restsUntil) ? self : hit
    }

    /// The plane goes up as the finger lands, not as it leaves. A run that waits goes on.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if isPlaying { lostPage?.puff() }
    }

    // MARK: VoiceOver

    /// The plane in a run: one button that lifts it, and says the score. At rest the buttons are all
    /// there is.
    private lazy var planeElement: PlaneElement = {
        let element = PlaneElement(accessibilityContainer: self)
        element.accessibilityLabel = String(localized: "Paper plane")
        element.accessibilityTraits = .button
        element.accessibilityIdentifier = "lostPage.plane"
        element.frame = { [weak self] in self?.lostPage?.planeFrame ?? .zero }
        element.activated = { [weak self] in self?.lostPage?.puff() }
        element.score = { [weak self] in self?.lostPage?.score.formatted() }
        return element
    }()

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
