#if canImport(UIKit)
import BrowserCore
import Foundation
import UIKit

/// The field an inline completion is drawn in (`AddressPill`'s field; a fake in tests).
@MainActor
protocol InlineCompletionField: AnyObject {
    var text: String? { get set }
    /// An input method is composing (Japanese, Chinese, Korean): the text is the method's.
    var hasMarkedText: Bool { get }
    /// The caret is at the end of the text with nothing selected.
    var isCaretAtEnd: Bool { get }
    /// The text starts at the field's leading edge, reads left to right and leaves room after it,
    /// so a completion drawn after it is seen where it belongs.
    var canDrawCompletion: Bool { get }
    /// Draws `suffix` after the text, selected, without the caret; nil draws nothing. The field's
    /// text is never changed by it, so the keyboard's input never goes out of step.
    func drawCompletion(_ suffix: String?)
    /// Puts the caret at the end of the text.
    func moveCaretToEnd()
}

/// A hardware key the completion answers (`AddressField.pressesBegan`).
enum InlineCompletionKey: Equatable {
    /// Right Arrow, ⌘→, End or Tab: the completion becomes text, the caret at its end.
    case accept
    /// Escape or Forward Delete: the completion goes, the typed text stays.
    case dismiss

    /// What `key` does while a completion shows; nil: the key does what it always does.
    static func action(for key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags) -> InlineCompletionKey? {
        let held = modifiers.subtracting([.numericPad, .alphaShift])
        switch key {
        case .keyboardRightArrow where held.isEmpty || held == .command: return .accept
        case .keyboardEnd where held.isEmpty || held == .command: return .accept
        case .keyboardTab where held.isEmpty: return .accept
        case .keyboardEscape where held.isEmpty: return .dismiss
        case .keyboardDeleteForward where held.isEmpty: return .dismiss
        default: return nil
        }
    }
}

/// When the address field shows an inline completion (docs/decisions.md, "Inline completion").
///
/// Only right after the user typed one character at the text's end (a key, or typing over a
/// selection that ran to the end): never after a paste, a drop, dictation, a deletion, an edit in the
/// middle or a change Plain made itself, and never while an input method composes. One Backspace
/// takes the completion away and nothing comes back for that text until the next character is
/// typed. A character that runs along the completion narrows it at once, before the keystroke's
/// rows arrive, so the drawn text never blinks; the rows then confirm or replace it.
@MainActor
final class InlineCompletionController {
    private weak var field: InlineCompletionField?
    /// What VoiceOver hears for a new completion (the whole address it would open).
    private let announce: (String) -> Void
    /// The completion on screen, if any.
    private(set) var shown: InlineCompletion?
    /// The field's text after the user's last change, while that change typed at the end: the
    /// only text a completion may be drawn for. Nil once anything else changed it.
    private var typedText: String?
    /// The change on its way through the field is the user typing at the end.
    private var changeIsTyping = false
    /// The address last announced, so narrowing and repeated rows say nothing new.
    private var announcedKey: String?
    /// The completion Right Arrow, End or Tab made text, while the field still reads it: Return
    /// then opens that page, not what the text would parse to (http, `www.`).
    private var accepted: InlineCompletion?

    init(field: InlineCompletionField, announce: @escaping (String) -> Void) {
        self.field = field
        self.announce = announce
    }

    /// The field is about to replace `range` of `text` with `replacement` (the text field
    /// delegate's `shouldChangeCharactersIn`). `isKeystroke`: the keyboard is inserting it (not a
    /// paste, a drop or dictation).
    func willChange(_ text: String, range: NSRange, replacement: String, isKeystroke: Bool) {
        let length = (text as NSString).length
        changeIsTyping = isKeystroke && field?.hasMarkedText == false
            && range.location != NSNotFound && NSMaxRange(range) == length
            && replacement.count == 1 && !replacement.contains(where: \.isNewline)
    }

    /// The field's text changed (`.editingChanged`, or Plain set it and asked for rows again).
    /// Returns the completion still drawn: the shown one narrowed by the character typed.
    @discardableResult
    func textDidChange() -> InlineCompletion? {
        let typing = changeIsTyping
        changeIsTyping = false
        guard let field else { return nil }
        let text = field.text ?? ""
        if let accepted, accepted.text != text || field.hasMarkedText { self.accepted = nil }
        guard typing || text == typedText, !field.hasMarkedText else {
            typedText = nil
            hide()
            return nil
        }
        guard typing else { return shown }
        typedText = text
        if let narrowed = shown?.narrowed(to: text), field.isCaretAtEnd, field.canDrawCompletion {
            show(narrowed)
        } else {
            hide()
        }
        return shown
    }

    /// The rows for `typed` arrived, with `candidate` as their completion. Shows it when the field
    /// still holds that text as the user typed it; otherwise leaves the field alone. Returns the
    /// completion now shown, so the rows can put its row nearest the field.
    @discardableResult
    func offer(_ candidate: InlineCompletion?, for typed: String) -> InlineCompletion? {
        guard let field, field.text ?? "" == typed else { return shown }
        guard let candidate, typedText == typed, !field.hasMarkedText, field.isCaretAtEnd, field.canDrawCompletion else {
            hide()
            return nil
        }
        show(candidate)
        return candidate
    }

    /// Backspace. True when it took the completion away (the field's text stays as typed).
    func deleteBackward() -> Bool {
        guard shown != nil else { return false }
        // Out of sight, Backspace is the field's own.
        guard current != nil else {
            drawingLost()
            return false
        }
        typedText = nil
        hide()
        return true
    }

    /// A hardware key. True when the completion used it.
    func handle(_ key: InlineCompletionKey) -> Bool {
        guard let completion = current, let field else { return false }
        switch key {
        case .accept:
            typedText = nil
            hide()
            field.text = completion.text
            field.moveCaretToEnd()
            accepted = completion
        case .dismiss:
            typedText = nil
            hide()
        }
        return true
    }

    /// The completion Return goes to: the one drawn, while the field still holds what it completes
    /// and it can still be seen there.
    var current: InlineCompletion? {
        guard let shown, let field, field.text ?? "" == shown.typed, !field.hasMarkedText, field.isCaretAtEnd,
              field.canDrawCompletion
        else { return nil }
        return shown
    }

    /// Where Return goes instead of the typed text: the completion drawn, or the one just made
    /// text while the field still reads exactly it.
    var returnTarget: InlineCompletion? {
        if let current { return current }
        guard let accepted, let field, field.text ?? "" == accepted.text, !field.hasMarkedText else { return nil }
        return accepted
    }

    /// The field can no longer draw it (narrowed, scrolled): it goes, as if dismissed.
    func drawingLost() {
        guard shown != nil else { return }
        typedText = nil
        hide()
    }

    /// The selection moved: a caret put elsewhere, a selection made or an input method starting
    /// leave the typed text as it is, without the completion, and rows still on their way for it
    /// bring none back (typing at the end again does).
    func selectionDidChange() {
        guard let field, !field.isCaretAtEnd || field.hasMarkedText else { return }
        typedText = nil
        hide()
    }

    /// The field closed, was cleared or Plain changed its text: nothing is drawn or remembered.
    func reset() {
        changeIsTyping = false
        typedText = nil
        accepted = nil
        hide()
    }

    private func show(_ completion: InlineCompletion) {
        guard completion != shown else { return }
        shown = completion
        field?.drawCompletion(completion.suffix)
        if completion.key != announcedKey {
            announcedKey = completion.key
            announce(completion.text)
        }
    }

    private func hide() {
        announcedKey = nil
        guard shown != nil else { return }
        shown = nil
        field?.drawCompletion(nil)
    }
}
#endif
