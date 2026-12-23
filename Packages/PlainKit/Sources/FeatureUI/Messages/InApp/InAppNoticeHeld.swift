#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// A held notice (docs/research/in-app-notices.md): the card grows into its chat, the same screen
/// Messages shows (`ConversationViewController`), so the message is there in full with what came
/// before it, the reply field sends, a held bubble reacts, and what is hidden stays covered. Under
/// it, Mute (the chat list's menu) and Open.
public final class InAppNoticeHeld: UIViewController {
    private let messages: MessagesViewController
    private let model: any MessagesUIModel
    private let conversation: UUID
    private let from: CGRect
    /// Open: the chat in Messages. The notice has closed.
    public var onOpen: (() -> Void)?
    public var onClosed: (() -> Void)?

    private let scrim = UIView()
    private let shadow = UIView()
    /// Cuts the chat to the size the card has grown to: the chat itself is laid out once.
    private let panel = UIView()
    private let bar = UIStackView()
    private let mute = UIButton(configuration: InAppNoticeHeld.solid)
    private let openButton = UIButton(configuration: InAppNoticeHeld.solid)
    private var isClosing = false
    private var hasArrived = false
    /// Where the chat is, or is on its way to: a layout pass that finds it unchanged moves nothing.
    private var target = CGRect.null
    private var firstSize = CGSize.zero

    /// - Parameters:
    ///   - messages: a controller of `Style.held`, wired by the shell.
    ///   - from: the card's frame in the window.
    public init(messages: MessagesViewController, model: any MessagesUIModel, conversation: UUID, from: CGRect, isPrivate: Bool) {
        self.messages = messages
        self.model = model
        self.conversation = conversation
        self.from = from
        super.init(nibName: nil, bundle: nil)
        // Only over a sheet; else it is the browser's child (`show(over:)`).
        modalPresentationStyle = .overFullScreen
        if isPrivate { overrideUserInterfaceStyle = .dark }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "inAppNotice.held"
        view.accessibilityViewIsModal = true
        scrim.backgroundColor = Palette.drawerScrim
        scrim.alpha = 0
        scrim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(scrimTapped)))
        shadow.layer.shadowColor = Palette.floatingShadow.cgColor
        shadow.layer.shadowOpacity = 0.28
        shadow.layer.shadowRadius = 28
        shadow.layer.shadowOffset = CGSize(width: 0, height: 14)
        shadow.isUserInteractionEnabled = false
        panel.layer.cornerRadius = InAppNoticeCard.radius
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        Paper.apply(to: panel)
        bar.spacing = Spacing.s
        bar.addArrangedSubview(mute)
        bar.addArrangedSubview(openButton)
        openButton.configuration?.title = MessagesWording.open
        openButton.addAction(UIAction { [weak self] _ in self?.open() }, for: .primaryActionTriggered)
        openButton.accessibilityIdentifier = "inAppNotice.open"
        mute.accessibilityIdentifier = "inAppNotice.mute"
        for view in [scrim, shadow, panel, bar] { self.view.addSubview(view) }
        MessagesObservation.track(self) { [weak self] in self?.updateMute() }
    }

    /// Solid: they float over the page's own text, which clear glass lets through their words.
    private static var solid: UIButton.Configuration {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = Palette.surface
        configuration.baseForegroundColor = Palette.ink
        return configuration
    }

    private static let height: CGFloat = 520
    /// With the keyboard up on a short screen it goes above its card's place rather than under this.
    private static let leastHeight: CGFloat = 300

    /// Over its card, wherever that was; in the middle once the window has changed size.
    private func place() -> CGRect {
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        let width = min(safe.width - 2 * Spacing.s, CGFloat(FixedChoices.inAppNoticeMaxWidth))
        let middle = view.bounds.size == firstSize ? from.midX : safe.midX
        let x = min(max(middle - width / 2, safe.minX + Spacing.s), safe.maxX - Spacing.s - width)
        let floor = min(safe.maxY, view.keyboardLayoutGuide.layoutFrame.minY) - Spacing.s - barSize.height - Spacing.m
        let least = min(Self.leastHeight, floor - safe.minY - Spacing.s)
        let y = max(min(from.minY, floor - least), safe.minY)
        return CGRect(x: x.rounded(), y: y, width: width, height: min(Self.height, floor - y))
    }

    /// Side by side, or one over the other where large text leaves no room for both.
    private var barSize: CGSize {
        bar.axis = .horizontal
        let size = bar.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        guard size.width > view.bounds.inset(by: view.safeAreaInsets).width - 2 * Spacing.s else { return size }
        bar.axis = .vertical
        return bar.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrim.frame = view.bounds
        guard hasArrived, !isClosing else { return }
        let next = place()
        guard next != target else { return }
        settle(at: next)
    }

    /// The chat at its size in `frame`, and the panel, its shadow and the bar around it.
    private func settle(at frame: CGRect) {
        target = frame
        messages.view.frame = CGRect(origin: .zero, size: frame.size)
        panel.frame = frame
        placeShadow(frame)
        placeBar(under: frame)
    }

    private func placeShadow(_ frame: CGRect) {
        shadow.frame = frame
        shadow.layer.shadowPath = UIBezierPath(roundedRect: shadow.bounds, cornerRadius: InAppNoticeCard.radius).cgPath
    }

    private func placeBar(under frame: CGRect) {
        let size = barSize
        bar.bounds = CGRect(origin: .zero, size: size)
        bar.center = CGPoint(x: frame.midX, y: frame.maxY + Spacing.m + size.height / 2)
    }

    /// Mute as the chat list has it: its four times, or Unmute.
    private func updateMute() {
        guard let summary = model.summary(conversation) else { return close() }
        let id = conversation
        mute.isHidden = summary.isReadOnly
        if summary.isMuted() {
            mute.configuration?.title = MessagesWording.unmute
            mute.configuration?.image = UIImage(systemName: "bell")
            mute.menu = nil
            mute.showsMenuAsPrimaryAction = false
            mute.removeTarget(self, action: #selector(unmute), for: .primaryActionTriggered)
            mute.addTarget(self, action: #selector(unmute), for: .primaryActionTriggered)
        } else {
            mute.configuration?.title = MessagesWording.mute
            mute.configuration?.image = UIImage(systemName: "bell.slash")
            mute.removeTarget(self, action: #selector(unmute), for: .primaryActionTriggered)
            mute.showsMenuAsPrimaryAction = true
            mute.menu = UIMenu(children: ChatMute.allCases.map { choice in
                UIAction(title: MessagesWording.mute(choice)) { [weak self] _ in self?.model.setMute(choice, for: id) }
            })
        }
        mute.configuration?.imagePadding = Spacing.xs
        // Unmute is the longer word.
        if hasArrived, !isClosing { placeBar(under: target) }
    }

    @objc private func unmute() { model.setMute(nil, for: conversation) }

    /// The chat, once this is in the window and has its text size: rows measured at another size
    /// first may keep a line of it. Its own size before anything in it is made, for the same reason.
    private func openChat() {
        addChild(messages)
        // Its size is given (`settle`), never the panel's change added to it: from the panel's
        // first, empty size that made the chat twice as wide, and its own messages were cut off.
        messages.view.autoresizingMask = []
        messages.view.frame = CGRect(x: 0, y: 0, width: from.width, height: Self.height)
        panel.addSubview(messages.view)
        messages.didMove(toParent: self)
        messages.open(conversation, animated: false)
    }

    // MARK: Coming and going

    /// Over the browser as its child, not presented: a presented screen makes iOS lay the status
    /// items out again on the Duo's inner screen, and the page's top band moves with them. The
    /// browser and not the window's root, a navigation controller, whose children are its stack.
    /// Over a sheet it has to be presented.
    public func show(over browser: UIViewController) -> Bool {
        guard let sheet = browser.presentedViewController else {
            browser.addChild(self)
            view.frame = browser.view.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            browser.view.addSubview(view)
            didMove(toParent: browser)
            arrive()
            return true
        }
        var top = sheet
        while let next = top.presentedViewController { top = next }
        guard !top.isBeingDismissed, !top.isBeingPresented else { return false }
        top.present(self, animated: false)
        return true
    }

    public override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        arrive()
    }

    private func arrive() {
        guard !hasArrived, view.window != nil else { return }
        firstSize = view.bounds.size
        // The chat is laid out once, at its full size and in its place, before anything moves.
        UIView.performWithoutAnimation {
            // The safe area and the keyboard's place are known once it is laid out.
            view.layoutIfNeeded()
            openChat()
            scrim.frame = view.bounds
            settle(at: place())
            view.layoutIfNeeded()
        }
        hasArrived = true
        bar.alpha = 0
        shadow.alpha = 0
        guard !Motion.prefersCrossfade else {
            panel.alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration) { for view in [self.panel, self.shadow, self.bar, self.scrim] { view.alpha = 1 } }
            return
        }
        // The same sheet of paper, opaque from the first frame and as tall as its card: the chat's
        // picture and name are where the card had them.
        UIView.performWithoutAnimation {
            panel.frame = from
            messages.view.alpha = 0
            bar.transform = CGAffineTransform(translationX: 0, y: from.maxY - target.maxY)
        }
        UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction, .curveLinear]) { self.messages.view.alpha = 1 }
        UIView.animate(springDuration: Motion.surfaceArriveSpring.duration, bounce: Motion.zoomSpring.bounce, options: .allowUserInteraction) {
            self.panel.frame = self.target
            self.shadow.alpha = 1
            self.bar.transform = .identity
            self.bar.alpha = 1
            self.scrim.alpha = 1
        }
    }

    @objc private func scrimTapped() {
        // The keyboard first, as everywhere: a stray tap never loses a reply being written (the
        // draft is kept either way).
        if panel.holdsFirstResponder {
            view.endEditing(true)
            return
        }
        close()
    }

    public override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    private func open() {
        close { [weak self] in self?.onOpen?() }
    }

    public func close(then next: (() -> Void)? = nil) {
        guard !isClosing else { return }
        isClosing = true
        view.endEditing(true)
        let finish = Motion.ensured(within: 0.4) { [weak self] in
            guard let self else { return }
            let done = {
                self.onClosed?()
                next?()
            }
            guard self.parent == nil else {
                self.willMove(toParent: nil)
                self.view.removeFromSuperview()
                self.removeFromParent()
                return done()
            }
            guard let presenter = self.presentingViewController else { return done() }
            presenter.dismiss(animated: false, completion: done)
        }
        // A picture of it leaves: the live chat would lay itself out again for the safe area it
        // crosses, and its header would jump.
        var leaving: UIView = panel
        if !Motion.prefersCrossfade, let picture = panel.snapshotView(afterScreenUpdates: false) {
            picture.frame = panel.frame
            view.insertSubview(picture, aboveSubview: panel)
            panel.isHidden = true
            leaving = picture
        }
        UIView.animate(springDuration: Motion.surfaceLeaveSpring.duration, bounce: 0, options: .beginFromCurrentState, animations: {
            if Motion.prefersCrossfade {
                leaving.alpha = 0
            } else {
                let up = CGAffineTransform(translationX: 0, y: -(leaving.frame.maxY + 40))
                leaving.transform = up
                self.shadow.transform = up
            }
            self.shadow.alpha = 0
            self.bar.alpha = 0
            self.scrim.alpha = 0
        }, completion: { _ in finish() })
    }
}

private extension UIView {
    var holdsFirstResponder: Bool { isFirstResponder || subviews.contains { $0.holdsFirstResponder } }
}
#endif
