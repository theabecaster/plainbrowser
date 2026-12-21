#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// Save Package's naming card (docs/research/tracking-codes.md §7.3, owner decision 3): a small
/// paper card hanging on the control that asked (a strip's glyph, the page sheet's row), with the
/// keyboard up and the suggested name selected, so typing replaces it. Return or Save saves; a tap
/// outside or a swipe away cancels.
public final class PackageNameCard: UIViewController, UIPopoverPresentationControllerDelegate, UITextFieldDelegate {
    private let suggestion: String
    private let onSave: (String) -> Void
    /// The card's own height, for the compact sheet's detent.
    private var fittedHeight: CGFloat?
    private let titleLabel = UILabel()
    let field = UITextField()
    private let saveButton = UIButton(type: .system)
    private var saved = false
    /// The chat pane's dock (regular width), held here: a transitioning delegate is weak.
    private var dock: KeyboardDock?
    private var currentSource: (() -> (any UIPopoverPresentationControllerSourceItem)?)?

    /// - Parameters:
    ///   - source: the control it hangs on; `rect` within it (its bounds when nil).
    ///   - dockedIn: regular width in a chat (the Duo open, iPad): the card sits across this pane,
    ///     just above the keyboard, inside the pane's safe area, as the compact sheet does. Hung on
    ///     the strip's glyph instead, the popover was pushed up past the pane's top by the keyboard,
    ///     under the status bar (design lead, 2026-12-19).
    public init(suggestion: String, source: UIView?, rect: CGRect? = nil, dockedIn pane: UIView? = nil, onSave: @escaping (String) -> Void) {
        self.suggestion = suggestion
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
        if let pane {
            // Decided before anything asks for `popoverPresentationController`: once made, UIKit
            // presents through it whatever the style says afterwards.
            let dock = KeyboardDock(pane: pane)
            self.dock = dock
            modalPresentationStyle = .custom
            transitioningDelegate = dock
            return
        }
        modalPresentationStyle = .popover
        if let popover = popoverPresentationController {
            popover.sourceView = source
            if let source { popover.sourceRect = rect ?? source.bounds }
            popover.permittedArrowDirections = [.up, .down]
            popover.delegate = self
            // Compact width: a sheet just the card's height, over the keyboard. A popover there
            // is squeezed between the keyboard and the top once the chat rides up with it.
            let sheet = popover.adaptiveSheetPresentationController
            sheet.detents = [.custom(identifier: .init("package.name")) { [weak self] _ in self?.fittedHeight }]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 24
            // On a phone on its side too, where UIKit otherwise draws it over the whole window with
            // no way out but Save (card-side-close, 2026-12-21). There it keeps the card's own
            // width, so the page shows beside it when the keyboard leaves no room above it; upright
            // UIKit ignores the width.
            sheet.prefersEdgeAttachedInCompactHeight = true
            sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = true
        }
    }

    /// The card hung on a bar item or a view: the page menu's More. `currentSource` is asked again
    /// when a window that turned wide makes the sheet a popover: More has moved with the bar.
    public convenience init(
        suggestion: String, currentSource: @escaping () -> (any UIPopoverPresentationControllerSourceItem)?, onSave: @escaping (String) -> Void
    ) {
        self.init(suggestion: suggestion, source: nil, rect: nil, onSave: onSave)
        self.currentSource = currentSource
        popoverPresentationController?.sourceItem = currentSource()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.accessibilityIdentifier = "package.nameCard"
        if dock == nil {
            // Turned with the card up.
            registerForTraitChanges([UITraitVerticalSizeClass.self]) { (card: PackageNameCard, _) in
                card.popoverPresentationController?.adaptiveSheetPresentationController.prefersGrabberVisible =
                    card.traitCollection.verticalSizeClass != .compact
            }
        }
        titleLabel.text = PackagesWording.savePackage
        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Palette.ink
        titleLabel.accessibilityTraits = .header

        field.text = suggestion
        field.placeholder = PackagesWording.name
        field.font = UIFont.preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = Palette.ink
        field.backgroundColor = Palette.paperCard
        field.layer.cornerRadius = 10
        field.layer.cornerCurve = .continuous
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        field.leftViewMode = .always
        field.clearButtonMode = .whileEditing
        field.returnKeyType = .done
        field.autocapitalizationType = .sentences
        field.delegate = self
        field.accessibilityIdentifier = "package.nameField"
        field.addTarget(self, action: #selector(textChanged), for: .editingChanged)

        var config = UIButton.Configuration.filled()
        config.title = PackagesWording.save
        config.baseBackgroundColor = Palette.accentFill
        config.cornerStyle = .capsule
        saveButton.configuration = config
        saveButton.accessibilityIdentifier = "package.nameSave"
        saveButton.addTarget(self, action: #selector(save), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, field, saveButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        // Docked, the card already sits inside the pane's safe area: the window's insets (the
        // Duo's status rail) would only push its contents off center.
        let sides: (NSLayoutXAxisAnchor, NSLayoutXAxisAnchor, NSLayoutYAxisAnchor) = dock == nil
            ? (view.safeAreaLayoutGuide.leadingAnchor, view.safeAreaLayoutGuide.trailingAnchor, view.safeAreaLayoutGuide.topAnchor)
            : (view.leadingAnchor, view.trailingAnchor, view.topAnchor)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: sides.0, constant: 16),
            stack.trailingAnchor.constraint(equalTo: sides.1, constant: -16),
            stack.topAnchor.constraint(equalTo: sides.2, constant: 16),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            saveButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        let width: CGFloat = 300
        let fitted = stack.systemLayoutSizeFitting(
            CGSize(width: width - 32, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        preferredContentSize = CGSize(width: width, height: ceil(fitted.height) + 32)
        fittedHeight = ceil(fitted.height) + 32
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The keyboard comes with the card, the suggestion selected: typing replaces it.
        field.becomeFirstResponder()
        DispatchQueue.main.async { [weak self] in self?.field.selectAll(nil) }
    }

    @objc private func textChanged() {
        saveButton.isEnabled = !(field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func save() {
        guard !saved else { return }
        let name = (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        saved = true
        Haptic.success.play(in: view)
        let onSave = onSave
        // Its keys go with it: nothing is left to hand the keyboard back to afterwards.
        field.resignFirstResponder()
        // The card folds back into the control; the control answers (the glyph fills).
        dismiss(animated: true) { onSave(name) }
    }

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        save()
        return false
    }

    public func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        // No handle on a phone on its side: with the keyboard up the sheet reaches the window's top,
        // where a drag is iOS's own pull-down (`FixedChoices.fittedSheetTopGap`). A tap outside and
        // a swipe down on the card close it there.
        popoverPresentationController?.adaptiveSheetPresentationController.prefersGrabberVisible = traitCollection.verticalSizeClass != .compact
        return traitCollection.horizontalSizeClass == .compact ? .pageSheet : .none
    }

    public func prepareForPopoverPresentation(_ popover: UIPopoverPresentationController) {
        pointAgain(popover)
    }

    /// The sheet turns into the popover in a window made wide with the card open: from something on
    /// screen now (the shell points it at More again once the bar has settled).
    public func presentationController(
        _ presentationController: UIPresentationController, willPresentWithAdaptiveStyle style: UIModalPresentationStyle,
        transitionCoordinator: (any UIViewControllerTransitionCoordinator)?
    ) {
        guard style == .none, let popover = presentationController as? UIPopoverPresentationController else { return }
        pointAgain(popover)
    }

    private func pointAgain(_ popover: UIPopoverPresentationController) {
        if let source = currentSource?() {
            popover.sourceItem = source
        } else if popover.sourceView?.window == nil, let host = presentingViewController?.view {
            // A chat's strip that scrolled away meanwhile: UIKit ends the app on a popover from a
            // view that is not on screen. The middle of what is there, as for a message with no strip.
            popover.sourceView = host
            popover.sourceRect = CGRect(x: host.bounds.midX, y: host.bounds.midY, width: 1, height: 1)
        }
    }
}

/// `PackageNameCard(dockedIn:)`'s presentation.
private final class KeyboardDock: NSObject, UIViewControllerTransitioningDelegate {
    weak var pane: UIView?

    init(pane: UIView) { self.pane = pane }

    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?, source: UIViewController) -> UIPresentationController? {
        KeyboardDockPresentation(presentedViewController: presented, presenting: presenting, pane: pane)
    }
}

/// The card across the pane, its foot just above the keyboard (or the pane's safe bottom with no
/// keyboard), never above the pane's safe top. A tap outside cancels, as the popover's did.
private final class KeyboardDockPresentation: UIPresentationController {
    private weak var pane: UIView?
    private let outside = UIView()
    /// Follows the keyboard's top, so the container lays the card out again as it moves.
    private let probe = UIView()

    init(presentedViewController: UIViewController, presenting: UIViewController?, pane: UIView?) {
        self.pane = pane
        super.init(presentedViewController: presentedViewController, presenting: presenting)
    }

    override func presentationTransitionWillBegin() {
        guard let container = containerView else { return }
        presentedViewController.loadViewIfNeeded()
        outside.frame = container.bounds
        outside.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        outside.backgroundColor = .clear
        outside.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(cancel)))
        container.insertSubview(outside, at: 0)
        probe.isUserInteractionEnabled = false
        probe.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(probe)
        NSLayoutConstraint.activate([
            probe.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            probe.widthAnchor.constraint(equalToConstant: 1),
            probe.heightAnchor.constraint(equalToConstant: 1),
            probe.bottomAnchor.constraint(equalTo: container.keyboardLayoutGuide.topAnchor),
        ])
        container.layoutIfNeeded()
        if let card = presentedView {
            card.layer.cornerRadius = 24
            card.layer.cornerCurve = .continuous
            card.layer.borderWidth = 0.5
            card.layer.borderColor = Palette.paperHairline.cgColor
            card.clipsToBounds = true
            card.accessibilityViewIsModal = true
        }
    }

    override func dismissalTransitionDidEnd(_ completed: Bool) {
        guard completed else { return }
        outside.removeFromSuperview()
        probe.removeFromSuperview()
    }

    override var frameOfPresentedViewInContainerView: CGRect {
        guard let container = containerView else { return .zero }
        let host = pane ?? container
        var area = host.convert(host.bounds.inset(by: host.safeAreaInsets), to: container)
        // Never under the window's own top (the status bar): the pane's view may start above it.
        let safeTop = container.safeAreaInsets.top
        if area.minY < safeTop { area = CGRect(x: area.minX, y: safeTop, width: area.width, height: max(area.maxY - safeTop, 0)) }
        let margin = Spacing.s
        let height = presentedViewController.preferredContentSize.height
        // The keyboard's top as the probe was last laid out (the guide's own frame lags a layout).
        let keyboardTop = probe.superview == nil ? container.bounds.maxY : probe.frame.maxY
        let foot = min(area.maxY, keyboardTop) - margin
        let top = max(area.minY + margin, foot - height)
        return CGRect(x: area.minX + margin, y: top, width: max(area.width - 2 * margin, 0), height: height)
    }

    override func containerViewDidLayoutSubviews() {
        super.containerViewDidLayoutSubviews()
        let frame = frameOfPresentedViewInContainerView
        if presentedView?.frame != frame { presentedView?.frame = frame }
    }

    @objc private func cancel() {
        presentedViewController.dismiss(animated: true)
    }
}
#endif
