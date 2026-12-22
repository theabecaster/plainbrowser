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
    /// Where the chat ends up.
    private let room = UIView()
    private let bar = UIStackView()
    private let mute = UIButton(configuration: .glass())
    private let openButton = UIButton(configuration: .glass())
    private var isClosing = false
    private var hasArrived = false

    /// - Parameters:
    ///   - messages: a controller of `Style.held`, wired by the shell.
    ///   - from: the card's frame in the window.
    public init(messages: MessagesViewController, model: any MessagesUIModel, conversation: UUID, from: CGRect, isPrivate: Bool) {
        self.messages = messages
        self.model = model
        self.conversation = conversation
        self.from = from
        super.init(nibName: nil, bundle: nil)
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
        panel.layer.cornerRadius = 28
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        panel.backgroundColor = Palette.background
        bar.spacing = Spacing.s
        bar.addArrangedSubview(mute)
        bar.addArrangedSubview(openButton)
        openButton.configuration?.title = MessagesWording.open
        openButton.addAction(UIAction { [weak self] _ in self?.open() }, for: .primaryActionTriggered)
        openButton.accessibilityIdentifier = "inAppNotice.open"
        mute.accessibilityIdentifier = "inAppNotice.mute"
        room.isHidden = true
        for view in [scrim, room, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(view)
        }
        view.insertSubview(shadow, belowSubview: bar)
        view.insertSubview(panel, belowSubview: bar)
        addChild(messages)
        panel.addSubview(messages.view)
        messages.didMove(toParent: self)
        messages.open(conversation, animated: false)

        let safe = view.safeAreaLayoutGuide
        let width = room.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -2 * Spacing.s)
        width.priority = .defaultHigh
        let height = room.heightAnchor.constraint(equalToConstant: 520)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scrim.topAnchor.constraint(equalTo: view.topAnchor), scrim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: view.leadingAnchor), scrim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            room.topAnchor.constraint(equalTo: view.topAnchor, constant: from.minY),
            // Over its card, wherever that was (the Duo's inner screen, a split).
            room.centerXAnchor.constraint(equalTo: view.leftAnchor, constant: from.midX),
            width, height,
            room.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(FixedChoices.inAppNoticeMaxWidth)),
            bar.topAnchor.constraint(equalTo: room.bottomAnchor, constant: Spacing.m),
            bar.centerXAnchor.constraint(equalTo: room.centerXAnchor),
            bar.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.s),
        ])
        MessagesObservation.track(self) { [weak self] in self?.updateMute() }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        messages.view.frame = CGRect(origin: .zero, size: room.bounds.size)
        guard hasArrived, !isClosing else { return }
        panel.frame = room.frame
        shadow.frame = room.frame
        shadow.layer.shadowPath = UIBezierPath(roundedRect: shadow.bounds, cornerRadius: 28).cgPath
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
    }

    @objc private func unmute() { model.setMute(nil, for: conversation) }

    // MARK: Coming and going

    public override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard !hasArrived else { return }
        view.layoutIfNeeded()
        hasArrived = true
        bar.alpha = 0
        panel.alpha = 0
        shadow.alpha = 0
        shadow.frame = room.frame
        shadow.layer.shadowPath = UIBezierPath(roundedRect: shadow.bounds, cornerRadius: 28).cgPath
        guard !Motion.prefersCrossfade else {
            panel.frame = room.frame
            UIView.animate(withDuration: Motion.crossfadeDuration) { for view in [self.panel, self.shadow, self.bar, self.scrim] { view.alpha = 1 } }
            return
        }
        panel.frame = CGRect(x: room.frame.minX, y: from.minY, width: room.frame.width, height: from.height)
        bar.transform = CGAffineTransform(translationX: 0, y: from.maxY - room.frame.maxY)
        UIView.animate(withDuration: 0.1) { self.panel.alpha = 1 }
        UIView.animate(springDuration: Motion.surfaceArriveSpring.duration, bounce: Motion.zoomSpring.bounce, options: .allowUserInteraction) {
            self.panel.frame = self.room.frame
            self.shadow.alpha = 1
            self.bar.transform = .identity
            self.bar.alpha = 1
            self.scrim.alpha = 1
        }
    }

    @objc private func scrimTapped() {
        // The keyboard first, as everywhere: a stray tap never loses a reply being written (the
        // draft is kept either way).
        if view.endEditing(false), keyboardIsUp { return }
        close()
    }

    private var keyboardIsUp: Bool { view.keyboardLayoutGuide.layoutFrame.height > view.safeAreaInsets.bottom + 40 }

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
            self.presentingViewController?.dismiss(animated: false) {
                self.onClosed?()
                next?()
            }
        }
        UIView.animate(springDuration: Motion.surfaceLeaveSpring.duration, bounce: 0, options: .beginFromCurrentState, animations: {
            if !Motion.prefersCrossfade {
                let up = CGAffineTransform(translationX: 0, y: -(self.panel.center.y + self.panel.bounds.height / 2 + 40))
                self.panel.transform = up
                self.shadow.transform = up
            } else {
                self.panel.alpha = 0
            }
            self.shadow.alpha = 0
            self.bar.alpha = 0
            self.scrim.alpha = 0
        }, completion: { _ in finish() })
    }
}
#endif
