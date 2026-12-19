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

    /// - Parameters:
    ///   - source: the control it hangs on; `rect` within it (its bounds when nil).
    public init(suggestion: String, source: UIView?, rect: CGRect? = nil, onSave: @escaping (String) -> Void) {
        self.suggestion = suggestion
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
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
        }
    }

    /// The card hung on a bar item or a view (`sourceItem`): the page menu's More.
    public convenience init(suggestion: String, sourceItem: any UIPopoverPresentationControllerSourceItem, onSave: @escaping (String) -> Void) {
        self.init(suggestion: suggestion, source: nil, rect: nil, onSave: onSave)
        popoverPresentationController?.sourceItem = sourceItem
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.accessibilityIdentifier = "package.nameCard"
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
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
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
        traitCollection.horizontalSizeClass == .compact ? .pageSheet : .none
    }
}
#endif
