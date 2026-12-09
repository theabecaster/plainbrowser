#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// A text field as the completion sees it: text, a selection (UTF-16 offsets), marked text.
@MainActor
private final class FakeField: InlineCompletionField {
    var text: String? = ""
    var selection = NSRange(location: 0, length: 0)
    var marked: NSRange?
    var drawable = true
    private(set) var drawn: String?
    private(set) var draws = 0

    var hasMarkedText: Bool { marked != nil }
    var isCaretAtEnd: Bool { selection.length == 0 && selection.location == length }
    var canDrawCompletion: Bool { drawable }
    var length: Int { ((text ?? "") as NSString).length }

    func drawCompletion(_ suffix: String?) {
        drawn = suffix
        draws += 1
    }

    func moveCaretToEnd() { selection = NSRange(location: length, length: 0) }
}

@MainActor
@Suite struct InlineCompletionControllerTests {
    private let field = FakeField()
    private let controller: InlineCompletionController
    private let heard = Heard()

    final class Heard { var lines: [String] = [] }

    init() {
        let heard = heard
        controller = InlineCompletionController(field: field) { heard.lines.append($0) }
    }

    static let github = URL(string: "https://github.com/")!

    /// What the address bar's rows give for `text`.
    private func rows(for text: String, pages: [URL] = [github]) {
        controller.offer(InlineCompletion.make(typed: text, pages: pages), for: text)
    }

    /// One change as UIKit makes it: the delegate asked first, then the text and caret change,
    /// then `.editingChanged`.
    private func change(_ range: NSRange, to replacement: String, keystroke: Bool = true) {
        let text = field.text ?? ""
        controller.willChange(text, range: range, replacement: replacement, isKeystroke: keystroke)
        field.text = (text as NSString).replacingCharacters(in: range, with: replacement)
        field.selection = NSRange(location: range.location + (replacement as NSString).length, length: 0)
        controller.textDidChange()
    }

    /// Typed at the caret (or over the selection), with the rows arriving after.
    private func type(_ characters: String, rowsAfterEach: Bool = true, pages: [URL] = [github]) {
        for character in characters {
            change(field.selection, to: String(character))
            if rowsAfterEach { rows(for: field.text ?? "", pages: pages) }
        }
    }

    /// Backspace as the field sees it: the completion first, else the character before the caret.
    private func backspace() {
        guard !controller.deleteBackward() else { return }
        let range = field.selection.length > 0 ? field.selection : NSRange(location: max(0, field.selection.location - 1), length: min(1, field.selection.location))
        change(range, to: "")
        rows(for: field.text ?? "")
    }

    // MARK: Typing

    @Test func typingDrawsTheCompletionWithoutChangingTheText() {
        type("git")
        #expect(field.text == "git")
        #expect(field.drawn == "hub.com")
        #expect(field.selection == NSRange(location: 3, length: 0))
        #expect(controller.current?.url == Self.github)
    }

    @Test func typingAlongItNarrowsItBeforeTheRowsCome() {
        type("git")
        type("h", rowsAfterEach: false)
        #expect(field.drawn == "ub.com")
        #expect(controller.current?.text == "github.com")
        type("U", rowsAfterEach: false)
        #expect(field.drawn == "b.com")
        #expect(controller.current?.text == "githUb.com")
    }

    @Test func typingOffItTakesItAwayAtOnce() {
        type("git")
        type("x", rowsAfterEach: false)
        #expect(field.drawn == nil)
        #expect(controller.current == nil)
    }

    @Test func typingToItsEndLeavesNothingDrawn() {
        type("github.co")
        type("m")
        #expect(field.drawn == nil)
        #expect(controller.current == nil)
    }

    @Test func rowsWithoutACompletionTakeItAway() {
        type("git")
        rows(for: "git", pages: [])
        #expect(field.drawn == nil)
    }

    @Test func rowsForAnOlderTextChangeNothing() {
        type("git")
        type("h", rowsAfterEach: false)
        rows(for: "git", pages: [URL(string: "https://gitlab.com/")!])
        #expect(field.drawn == "ub.com")
        #expect(controller.current?.url == Self.github)
    }

    @Test func typingOverASelectionThatRunsToTheEndCompletes() {
        // The pill opens with the page's address selected; the first letter replaces it.
        field.text = "https://example.org/page"
        field.selection = NSRange(location: 0, length: field.length)
        type("g")
        #expect(field.text == "g")
        #expect(field.drawn == "ithub.com")
    }

    @Test func typingInTheMiddleCompletesNothing() {
        type("gt", rowsAfterEach: false)
        field.selection = NSRange(location: 1, length: 0)
        type("i")
        #expect(field.text == "git")
        #expect(field.drawn == nil)
    }

    // MARK: Deleting

    @Test func oneBackspaceTakesOnlyTheCompletion() {
        type("git")
        backspace()
        #expect(field.text == "git")
        #expect(field.drawn == nil)
        #expect(field.selection == NSRange(location: 3, length: 0))
        #expect(controller.current == nil)
    }

    @Test func theSameTextIsNotCompletedAgainUntilTheUserTypes() {
        type("git")
        backspace()
        // Rows for the same text again (an open tab's words landing, the engine's answer).
        rows(for: "git")
        controller.textDidChange()
        rows(for: "git")
        #expect(field.drawn == nil)
        // The second Backspace deletes a letter, and deleting never completes.
        backspace()
        #expect(field.text == "gi")
        #expect(field.drawn == nil)
        // Typing again does.
        type("t")
        #expect(field.drawn == "hub.com")
    }

    @Test func backspaceWithNothingDrawnIsTheField() {
        type("x")
        #expect(!controller.deleteBackward())
    }

    // MARK: Where the text comes from

    @Test func aPasteNeverCompletes() {
        change(NSRange(location: 0, length: 0), to: "git", keystroke: false)
        rows(for: "git")
        #expect(field.drawn == nil)
        // Not even a one-letter paste.
        field.text = ""
        field.selection = NSRange(location: 0, length: 0)
        change(NSRange(location: 0, length: 0), to: "g", keystroke: false)
        rows(for: "g")
        #expect(field.drawn == nil)
    }

    @Test func dictationNeverCompletes() {
        change(NSRange(location: 0, length: 0), to: "g", keystroke: false)
        rows(for: "g")
        #expect(field.drawn == nil)
    }

    @Test func manyCharactersAtOnceNeverComplete() {
        // A drop, a QuickType word or anything else that is not one keystroke.
        change(NSRange(location: 0, length: 0), to: "git")
        rows(for: "git")
        #expect(field.drawn == nil)
    }

    @Test func textPlainSetItselfNeverCompletes() {
        type("gi")
        field.text = "git"
        field.selection = NSRange(location: 3, length: 0)
        controller.textDidChange()
        rows(for: "git")
        #expect(field.drawn == nil)
        #expect(controller.current == nil)
    }

    // MARK: Input methods

    @Test func nothingWhileAnInputMethodComposes() {
        // Japanese romaji: "g" goes in as marked text.
        controller.willChange("", range: NSRange(location: 0, length: 0), replacement: "g", isKeystroke: true)
        field.text = "g"
        field.marked = NSRange(location: 0, length: 1)
        field.selection = NSRange(location: 1, length: 0)
        controller.textDidChange()
        rows(for: "g")
        #expect(field.drawn == nil)
        #expect(field.draws == 0)
        // The next key while composing.
        controller.willChange("g", range: NSRange(location: 0, length: 1), replacement: "gi", isKeystroke: true)
        field.text = "gi"
        field.marked = NSRange(location: 0, length: 2)
        controller.textDidChange()
        rows(for: "gi")
        #expect(field.draws == 0)
        #expect(controller.current == nil)
    }

    @Test func compositionStartingTakesTheCompletionAway() {
        type("git")
        field.marked = NSRange(location: 3, length: 0)
        controller.selectionDidChange()
        #expect(field.drawn == nil)
        #expect(controller.current == nil)
    }

    @Test func aCompletionShownBeforeMarkedTextIsNeverTheReturnTarget() {
        type("git")
        field.marked = NSRange(location: 0, length: 3)
        #expect(controller.current == nil)
    }

    // MARK: Keys and the caret

    @Test func acceptingMakesItTextWithTheCaretAtTheEnd() {
        type("git")
        #expect(controller.handle(.accept))
        #expect(field.text == "github.com")
        #expect(field.selection == NSRange(location: 10, length: 0))
        #expect(field.drawn == nil)
        // The rows that follow the accepted text complete nothing more.
        controller.textDidChange()
        rows(for: "github.com")
        #expect(field.drawn == nil)
    }

    @Test func returnAfterAcceptingOpensTheSamePage() {
        // The text "example.com" alone would open https://example.com; the page is http://www.
        let page = URL(string: "http://www.example.com/")!
        type("exa", pages: [page])
        #expect(controller.returnTarget?.url == page)
        #expect(controller.handle(.accept))
        controller.textDidChange()
        rows(for: "example.com", pages: [page])
        #expect(controller.returnTarget?.url == page)
        // Changed after that: the text is the user's again.
        type("/")
        #expect(controller.returnTarget == nil)
    }

    @Test func dismissingLeavesTheTypedTextAndCaret() {
        type("git")
        #expect(controller.handle(.dismiss))
        #expect(field.text == "git")
        #expect(field.selection == NSRange(location: 3, length: 0))
        #expect(field.drawn == nil)
        rows(for: "git")
        #expect(field.drawn == nil)
    }

    @Test func keysDoNothingWithoutACompletion() {
        type("x")
        #expect(!controller.handle(.accept))
        #expect(!controller.handle(.dismiss))
        #expect(field.text == "x")
    }

    @Test func movingTheCaretTakesItAwayAndLeavesTheCaretWhereItWent() {
        type("git")
        field.selection = NSRange(location: 1, length: 0)
        controller.selectionDidChange()
        #expect(field.drawn == nil)
        #expect(field.selection == NSRange(location: 1, length: 0))
        field.selection = NSRange(location: 3, length: 0)
        controller.selectionDidChange()
        rows(for: "git")
        #expect(field.drawn == nil)
    }

    @Test func aCaretMovedAwayWhileRowsAreOnTheirWayBringsNoneBack() {
        type("git", rowsAfterEach: false)
        field.selection = NSRange(location: 1, length: 0)
        controller.selectionDidChange()
        field.selection = NSRange(location: 3, length: 0)
        controller.selectionDidChange()
        rows(for: "git")
        #expect(field.drawn == nil)
    }

    @Test func aCaretStillAtTheEndKeepsIt() {
        type("git")
        controller.selectionDidChange()
        #expect(field.drawn == "hub.com")
    }

    @Test func aSelectionTakesItAway() {
        type("git")
        field.selection = NSRange(location: 0, length: 3)
        controller.selectionDidChange()
        #expect(field.drawn == nil)
    }

    @Test func theHardwareKeys() {
        typealias Key = InlineCompletionKey
        #expect(Key.action(for: .keyboardRightArrow, modifiers: []) == .accept)
        #expect(Key.action(for: .keyboardRightArrow, modifiers: .command) == .accept)
        #expect(Key.action(for: .keyboardRightArrow, modifiers: .numericPad) == .accept)
        #expect(Key.action(for: .keyboardRightArrow, modifiers: .shift) == nil)
        #expect(Key.action(for: .keyboardRightArrow, modifiers: .alternate) == nil)
        #expect(Key.action(for: .keyboardEnd, modifiers: []) == .accept)
        #expect(Key.action(for: .keyboardTab, modifiers: []) == .accept)
        #expect(Key.action(for: .keyboardTab, modifiers: .shift) == nil)
        #expect(Key.action(for: .keyboardEscape, modifiers: []) == .dismiss)
        #expect(Key.action(for: .keyboardDeleteForward, modifiers: []) == .dismiss)
        #expect(Key.action(for: .keyboardLeftArrow, modifiers: []) == nil)
        #expect(Key.action(for: .keyboardReturnOrEnter, modifiers: []) == nil)
        #expect(Key.action(for: .keyboardH, modifiers: []) == nil)
    }

    // MARK: Drawing and VoiceOver

    @Test func aFieldThatCannotDrawItShowsNothing() {
        // Right-to-left, scrolled, or no room left after the text.
        field.drawable = false
        type("git")
        #expect(field.drawn == nil)
        #expect(controller.current == nil)
    }

    @Test func voiceOverHearsEachNewAddressOnce() {
        type("git")
        type("hub", rowsAfterEach: true)
        #expect(heard.lines == ["github.com"])
        type("x", rowsAfterEach: true)
        backspace()
        #expect(field.text == "github")
        type(".", pages: [URL(string: "https://github.blog/")!])
        #expect(heard.lines == ["github.com", "github.blog"])
    }

    @Test func aCompletionThatCanNoLongerBeSeenIsGone() {
        type("git")
        field.drawable = false
        // Return and Backspace never act on it.
        #expect(controller.current == nil)
        #expect(!controller.deleteBackward())
        #expect(field.drawn == nil)
        field.drawable = true
        rows(for: "git")
        #expect(field.drawn == nil, "not back until the user types again")
    }

    @Test func layoutThatLosesItTakesItAway() {
        type("git")
        controller.drawingLost()
        #expect(field.drawn == nil)
        #expect(controller.current == nil)
        #expect(!controller.handle(.accept))
    }

    @Test func resetForgetsEverything() {
        type("git")
        controller.reset()
        #expect(field.drawn == nil)
        rows(for: "git")
        #expect(field.drawn == nil)
    }

    @Test func drawsOnlyWhenWhatIsDrawnChanges() {
        type("git")
        let draws = field.draws
        rows(for: "git")
        rows(for: "git")
        #expect(field.draws == draws)
    }
}

/// The pill's own field: the completion is drawn after the text and never typed into it.
@MainActor
@Suite struct AddressFieldCompletionTests {
    private func editingPill(text: String) -> (AddressPill, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let pill = AddressPill()
        pill.frame = CGRect(x: 16, y: 100, width: 358, height: 50)
        window.addSubview(pill)
        window.isHidden = false
        pill.setEditing(true)
        pill.textField.text = text
        pill.layoutIfNeeded()
        pill.textField.layoutIfNeeded()
        return (pill, window)
    }

    @Test func drawnAfterTheTextWithTheCaretHidden() throws {
        let (pill, window) = editingPill(text: "git")
        defer { window.isHidden = true }
        let field = pill.completionField
        #expect(field.canDrawCompletion)
        field.drawCompletion("hub.com")
        pill.textField.layoutIfNeeded()
        #expect(pill.textField.text == "git")
        #expect(pill.textField.tintColor == .clear)
        // On the pill, over the glass, not inside the glass's content (one-tone colors there).
        let label = try #require(pill.subviews.compactMap { $0 as? UILabel }.first { $0.text == "hub.com" })
        #expect(!label.isHidden)
        let frame = pill.convert(label.frame, to: pill.textField)
        let end = pill.textField.caretRect(for: pill.textField.endOfDocument)
        #expect(abs(frame.minX - end.minX) < 1)
        #expect(frame.maxX <= pill.textField.editingRect(forBounds: pill.textField.bounds).maxX + 0.5)
        field.drawCompletion(nil)
        #expect(label.isHidden)
        #expect(pill.textField.tintColor != .clear)
    }

    /// Over the glass, the label is outside the morph's counter-scale: it steps out while the sheet
    /// morphs the pill and comes back at rest, still the completion.
    @Test func stepsOutWhileThePillMorphs() throws {
        let (pill, window) = editingPill(text: "git")
        defer { window.isHidden = true }
        pill.completionField.drawCompletion("hub.com")
        pill.layoutIfNeeded()
        let label = try #require(pill.subviews.compactMap { $0 as? UILabel }.first { $0.text == "hub.com" })
        #expect(!label.isHidden)
        pill.setMorphScale(x: 0.8, y: 0.9, restWidth: nil)
        #expect(label.isHidden)
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        #expect(!label.isHidden)
        pill.completionField.drawCompletion(nil)
        #expect(label.isHidden)
    }

    @Test func theCaretStaysHiddenWhileTheSheetHoldsItEvenAfterTheCompletionGoes() {
        let (pill, window) = editingPill(text: "git")
        defer { window.isHidden = true }
        pill.holdSelectionHighlight(true)
        pill.completionField.drawCompletion("hub.com")
        pill.completionField.drawCompletion(nil)
        #expect(pill.textField.tintColor == .clear)
        pill.holdSelectionHighlight(false)
        #expect(pill.textField.tintColor != .clear)
    }

    @Test func textLaidOutFromTheOtherEndIsNotDrawnAfter() {
        let (pill, window) = editingPill(text: "git")
        defer { window.isHidden = true }
        pill.textField.textAlignment = .right
        pill.textField.layoutIfNeeded()
        #expect(!pill.completionField.canDrawCompletion)
    }

    @Test func textThatFillsTheFieldIsNotDrawnAfter() {
        let (pill, window) = editingPill(text: String(repeating: "w", count: 80))
        defer { window.isHidden = true }
        #expect(!pill.completionField.canDrawCompletion)
    }

    @Test func emptyTextIsNotDrawnAfter() {
        let (pill, window) = editingPill(text: "")
        defer { window.isHidden = true }
        #expect(!pill.completionField.canDrawCompletion)
    }
}
#endif
