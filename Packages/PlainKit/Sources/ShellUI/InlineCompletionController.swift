#if canImport(UIKit)
import BrowserCore
import Foundation
import UIKit

/// `AddressPill`'s field; a fake in tests.
@MainActor
protocol InlineCompletionField: AnyObject {
    var text: String? { get set }
    /// An input method is composing (Japanese, Chinese, Korean).
    var hasMarkedText: Bool { get }
    var isCaretAtEnd: Bool { get }
    /// The text starts at the field's leading edge, reads left to right and leaves room after it.
    var canDrawCompletion: Bool { get }
    /// Nil draws nothing. It never changes the field's text, so the keyboard's input never goes out of step.
    func drawCompletion(_ suffix: String?)
    func moveCaretToEnd()
}

enum InlineCompletionKey: Equatable {
    /// Right Arrow, ⌘→, End or Tab.
    case accept
    /// Escape or Forward Delete.
    case dismiss

    /// Nil: the key does what it always does.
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

/// When the address field shows an inline completion (docs/decisions.md, "Inline completion"): only right after the user typed one character
/// at the text's end. A character that runs along the completion narrows it at once, before the keystroke's rows arrive, so the drawn text
/// never blinks.
@MainActor
final class InlineCompletionController {
    private weak var field: InlineCompletionField?
    private let announce: (String) -> Void
    private(set) var shown: InlineCompletion?
    /// The field's text after a change that typed at its end: the only text a completion may be drawn for.
    private var typedText: String?
    private var changeIsTyping = false
    /// So narrowing and repeated rows say nothing new.
    private var announcedKey: String?
    /// Made text, while the field still reads it: Return then opens that page, not what the text would parse to (http, `www.`).
    private var accepted: InlineCompletion?

    init(field: InlineCompletionField, announce: @escaping (String) -> Void) {
        self.field = field
        self.announce = announce
    }

    /// From the field's `shouldChangeCharactersIn`. `isKeystroke`: from the keyboard, not a paste, a drop or dictation.
    func willChange(_ text: String, range: NSRange, replacement: String, isKeystroke: Bool) {
        let length = (text as NSString).length
        changeIsTyping = isKeystroke && field?.hasMarkedText == false
            && range.location != NSNotFound && NSMaxRange(range) == length
            && replacement.count == 1 && !replacement.contains(where: \.isNewline)
    }

    /// Also when Plain set the text and asked for rows again. Returns the completion still drawn.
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

    /// Shows `candidate` when the field still holds `typed` as the user typed it. Returns the completion now shown.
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

    /// Backspace. True when it took the completion away.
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

    /// The one drawn, while it can still be seen in the field.
    var current: InlineCompletion? {
        guard let shown, let field, field.text ?? "" == shown.typed, !field.hasMarkedText, field.isCaretAtEnd,
              field.canDrawCompletion
        else { return nil }
        return shown
    }

    /// Where Return goes instead of the typed text.
    var returnTarget: InlineCompletion? {
        if let current { return current }
        guard let accepted, let field, field.text ?? "" == accepted.text, !field.hasMarkedText else { return nil }
        return accepted
    }

    /// Narrowed or scrolled out of sight.
    func drawingLost() {
        guard shown != nil else { return }
        typedText = nil
        hide()
    }

    /// Rows still on their way bring none back; typing at the end again does.
    func selectionDidChange() {
        guard let field, !field.isCaretAtEnd || field.hasMarkedText else { return }
        typedText = nil
        hide()
    }

    /// The field closed, was cleared or Plain changed its text.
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
