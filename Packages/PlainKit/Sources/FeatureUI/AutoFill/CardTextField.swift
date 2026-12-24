#if os(iOS)
import DesignSystem
import SwiftUI
import UIKit

/// The card editor's number or expiry field: a UIKit field that shapes each edit in its delegate
/// (`CardFieldShaper`) and sets the text and caret in the same call, so a key never lands on text
/// that is not on screen yet. It looks like the editor's other fields: the body font at the
/// user's text size, ink text, the placeholder in the secondary ink. The number wraps (a text
/// view: at the accessibility sizes its last digits would otherwise scroll out of view); the
/// expiry is one line (a text field).
struct CardTextField: View {
    let title: String
    let kind: CardFieldShaper.Kind
    @Binding var text: String
    /// The editor's focus is on this field.
    let isFocused: Bool
    /// The field took (true) or left (false) the keyboard.
    let onFocus: (Bool) -> Void

    var body: some View {
        switch kind {
        case .number: CardNumberView(title: title, text: $text, isFocused: isFocused, onFocus: onFocus)
        case .expiry: CardExpiryView(title: title, text: $text, isFocused: isFocused, onFocus: onFocus)
        }
    }
}

/// What both fields share: the caret, an edit applied with its undo, and focus.
@MainActor
private protocol CardInput: UIView, UITextInput {
    var currentText: String { get set }
    var wantsFocus: Bool { get set }
    /// Tells the editor the field's new text.
    var onText: ((String) -> Void)? { get set }
}

@MainActor
private extension CardInput {
    /// The selection (a caret when empty), in UTF-16 units.
    var selection: NSRange {
        guard let range = selectedTextRange else { return NSRange(location: (currentText as NSString).length, length: 0) }
        let start = offset(from: beginningOfDocument, to: range.start)
        return NSRange(location: start, length: offset(from: range.start, to: range.end))
    }

    func place(_ text: String, caret: Int) {
        place(text, selection: NSRange(location: caret, length: 0))
    }

    func place(_ text: String, selection: NSRange) {
        currentText = text
        if let start = position(from: beginningOfDocument, offset: selection.location),
           let end = position(from: start, offset: selection.length) {
            selectedTextRange = textRange(from: start, to: end)
        }
    }

    /// Applies an edit and registers its undo (the field's own undo stack can't follow text set
    /// in code).
    func apply(_ edit: CardFieldShaper.Edit) {
        registerUndo(back: currentText, selection: selection)
        place(edit.text, caret: edit.caret)
        onText?(edit.text)
    }

    func registerUndo(back text: String, selection: NSRange) {
        // Both field classes answer it (`@objc(undoCardEdit:)`); a protocol extension can't name
        // it with #selector.
        undoManager?.registerUndo(withTarget: self, selector: NSSelectorFromString("undoCardEdit:"),
                                  object: [text, selection.location, selection.length] as NSArray)
    }

    /// Undo or redo: puts back the text and selection, and registers the way back.
    func undoCardEdit(_ state: NSArray) {
        guard state.count == 3, let text = state[0] as? String, let location = state[1] as? Int,
              let length = state[2] as? Int else { return }
        registerUndo(back: currentText, selection: selection)
        place(text, selection: NSRange(location: location, length: length))
        onText?(text)
    }

    /// Takes or leaves the keyboard as the editor asks, once the field is in a window.
    func applyFocus() {
        if wantsFocus, window != nil, !isFirstResponder {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsFocus, self.window != nil, !self.isFirstResponder else { return }
                _ = self.becomeFirstResponder()
            }
        } else if !wantsFocus, isFirstResponder {
            _ = resignFirstResponder()
        }
    }
}

private func cardFont() -> UIFont { UIFont.preferredFont(forTextStyle: .body) }

// MARK: The expiry: one line

private final class CardExpiryInput: UITextField, CardInput {
    var currentText: String {
        get { text ?? "" }
        set { text = newValue }
    }

    var wantsFocus = false {
        didSet { applyFocus() }
    }

    var onText: ((String) -> Void)?

    @objc(undoCardEdit:) func undoCardEditObjC(_ state: NSArray) { undoCardEdit(state) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyFocus()
    }
}

private struct CardExpiryView: UIViewRepresentable {
    let title: String
    @Binding var text: String
    let isFocused: Bool
    let onFocus: (Bool) -> Void

    func makeUIView(context: Context) -> CardExpiryInput {
        let field = CardExpiryInput()
        field.keyboardType = .numberPad
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartInsertDeleteType = .no
        field.textContentType = .creditCardExpiration
        field.accessibilityLabel = title
        let coordinator = context.coordinator
        field.onText = { [weak coordinator] in coordinator?.parent.text = $0 }
        field.font = cardFont()
        field.adjustsFontForContentSizeCategory = true
        field.textColor = Palette.ink
        field.attributedPlaceholder = NSAttributedString(string: title, attributes: [.foregroundColor: Palette.inkSecondary])
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.setContentHuggingPriority(.defaultHigh, for: .vertical)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.accessibilityIdentifier = "autoFill.field.expiry"
        return field
    }

    func updateUIView(_ field: CardExpiryInput, context: Context) {
        context.coordinator.parent = self
        // Text set from outside (the scanner, a saved card); never over text still being composed.
        if field.currentText != text, field.markedTextRange == nil { field.place(text, caret: (text as NSString).length) }
        field.wantsFocus = isFocused
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: CardExpiryInput, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? field.intrinsicContentSize.width, height: field.intrinsicContentSize.height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: CardExpiryView
        init(parent: CardExpiryView) { self.parent = parent }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            guard let field = field as? CardExpiryInput else { return true }
            if let edit = CardFieldShaper.edit(field.currentText, replacing: range, with: string, as: .expiry, selection: field.selection) {
                field.apply(edit)
            }
            return false
        }

        /// Text that reached the field without the delegate (AutoFill, dictation): shaped whole.
        @objc func changed(_ field: UITextField) {
            guard let field = field as? CardExpiryInput, field.markedTextRange == nil else { return }
            let shaped = CardFieldShaper.shaped(text: field.currentText, as: .expiry)
            if shaped != field.currentText { field.place(shaped, caret: (shaped as NSString).length) }
            if parent.text != shaped { parent.text = shaped }
        }

        func textFieldDidBeginEditing(_ field: UITextField) { parent.onFocus(true) }
        func textFieldDidEndEditing(_ field: UITextField) { parent.onFocus(false) }
    }
}

// MARK: The number: wraps at the accessibility sizes

private final class CardNumberInput: UITextView, CardInput {
    let placeholder = UILabel()

    var onText: ((String) -> Void)?

    @objc(undoCardEdit:) func undoCardEditObjC(_ state: NSArray) { undoCardEdit(state) }

    var currentText: String {
        get { text ?? "" }
        set {
            text = newValue
            placeholder.isHidden = !newValue.isEmpty
        }
    }

    var wantsFocus = false {
        didSet { applyFocus() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyFocus()
    }
}

private struct CardNumberView: UIViewRepresentable {
    let title: String
    @Binding var text: String
    let isFocused: Bool
    let onFocus: (Bool) -> Void

    func makeUIView(context: Context) -> CardNumberInput {
        let view = CardNumberInput()
        view.keyboardType = .numberPad
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartInsertDeleteType = .no
        view.textContentType = .creditCardNumber
        view.accessibilityLabel = title
        let coordinator = context.coordinator
        view.onText = { [weak coordinator] in coordinator?.parent.text = $0 }
        view.font = cardFont()
        view.adjustsFontForContentSizeCategory = true
        view.textColor = Palette.ink
        view.backgroundColor = .clear
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = "autoFill.field.number"

        let placeholder = view.placeholder
        placeholder.text = title
        placeholder.font = cardFont()
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = Palette.inkSecondary
        placeholder.numberOfLines = 0
        placeholder.isAccessibilityElement = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: view.frameLayoutGuide.leadingAnchor),
            placeholder.trailingAnchor.constraint(equalTo: view.frameLayoutGuide.trailingAnchor),
            placeholder.topAnchor.constraint(equalTo: view.frameLayoutGuide.topAnchor),
        ])
        return view
    }

    func updateUIView(_ view: CardNumberInput, context: Context) {
        context.coordinator.parent = self
        // Text set from outside (the scanner, a saved card); never over text still being composed.
        if view.currentText != text, view.markedTextRange == nil { view.place(text, caret: (text as NSString).length) }
        view.wantsFocus = isFocused
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: CardNumberInput, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let height = view.currentText.isEmpty ? view.placeholder.sizeThatFits(fit).height : view.sizeThatFits(fit).height
        return CGSize(width: width, height: ceil(max(height, cardFont().lineHeight)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CardNumberView
        init(parent: CardNumberView) { self.parent = parent }

        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText string: String) -> Bool {
            guard let view = view as? CardNumberInput else { return true }
            if let edit = CardFieldShaper.edit(view.currentText, replacing: range, with: string, as: .number, selection: view.selection) {
                view.apply(edit)
                view.invalidateIntrinsicContentSize()
            }
            return false
        }

        /// Text that reached the view without the delegate (AutoFill, dictation): shaped whole.
        func textViewDidChange(_ view: UITextView) {
            guard let view = view as? CardNumberInput, view.markedTextRange == nil else { return }
            let shaped = CardFieldShaper.shaped(text: view.currentText, as: .number)
            if shaped != view.currentText { view.place(shaped, caret: (shaped as NSString).length) }
            view.placeholder.isHidden = !shaped.isEmpty
            if parent.text != shaped { parent.text = shaped }
        }

        func textViewDidBeginEditing(_ view: UITextView) { parent.onFocus(true) }
        func textViewDidEndEditing(_ view: UITextView) { parent.onFocus(false) }
    }
}
#endif
