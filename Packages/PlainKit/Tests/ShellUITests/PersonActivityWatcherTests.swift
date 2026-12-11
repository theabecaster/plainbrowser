#if canImport(UIKit)
import FeatureUI
@testable import ShellUI
import Testing
import UIKit

/// A hardware key's event as UIKit hands it to a window: one key, going down or coming up.
final class KeyEvent: UIPressesEvent {
    final class Key: UIPress {
        private let keyPhase: UIPress.Phase
        init(_ phase: UIPress.Phase) {
            keyPhase = phase
            super.init()
        }
        override var phase: UIPress.Phase { keyPhase }
    }

    private let presses: Set<UIPress>
    init(_ phase: UIPress.Phase) {
        presses = [Key(phase)]
        super.init()
    }
    override var allPresses: Set<UIPress> { presses }
    override var type: UIEvent.EventType { .presses }
}

/// The browser's window on screen, its watcher wired as the browser wires it
/// (`BrowserViewController.watchPersonActivity`), and the address field already focused in it.
@MainActor final class LiveActivityWindow {
    let window = BrowserWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let watcher = PersonActivityWatcher()
    let pill = AddressPill()
    var field: UITextField { pill.textField }
    /// What the watcher counted (the browser's `notePersonAction`).
    private(set) var count = 0
    /// Each count, as it comes.
    var onAction: (() -> Void)?

    init() {
        watcher.onAction = { [weak self] in
            guard let self else { return }
            count += 1
            onAction?()
        }
        watcher.watch(window)
        pill.frame = CGRect(x: 16, y: 100, width: 358, height: 50)
        window.addSubview(pill)
        window.makeKeyAndVisible()
        pill.setEditing(true)
        _ = pill.textField.becomeFirstResponder()
    }

    /// A hardware key reaching the window, as UIKit sends it, before anything in the window has it.
    func press(_ phase: UIPress.Phase) {
        window.sendEvent(KeyEvent(phase))
    }

    func close() {
        window.endEditing(true)
        window.isHidden = true
    }
}

/// What the person starts in a window counts, whatever has the keys (docs/research/
/// comment-mentions-design.md §3): Codex code round 7, item 3, and independent round 4, item 1.
/// The watcher counted touches only, so typing in a field already focused counted as nothing.
@MainActor @Suite(.serialized) struct PersonActivityWatcherTests {
    @Test func aKeyInTheFocusedAddressFieldCounts() throws {
        let live = LiveActivityWindow()
        defer { live.close() }
        try #require(live.field.isFirstResponder, "the address field has the keys")
        live.press(.began)
        #expect(live.count == 1)
        // Its release is the same key: the key that made a tap lifts after it.
        live.press(.ended)
        #expect(live.count == 1)
    }

    @Test func typingInTheFocusedAddressFieldCounts() throws {
        let live = LiveActivityWindow()
        defer { live.close() }
        try #require(live.field.isFirstResponder, "the address field has the keys")
        // The text system's path for a keystroke on either keyboard.
        live.field.insertText("n")
        live.field.insertText("y")
        #expect(live.count == 2)
        live.field.deleteBackward()
        #expect(live.count == 3)
    }

    @Test func plainsOwnTextChangesDoNotCount() throws {
        let live = LiveActivityWindow()
        defer { live.close() }
        try #require(live.field.isFirstResponder, "the address field has the keys")
        // The field's text set in code (a page's address, a completion taken back).
        live.field.text = "nytimes.com"
        #expect(live.count == 0)
        // A text view's change made by Plain itself (a name that could not stay becoming `@handle`).
        let view = UITextView(frame: CGRect(x: 16, y: 200, width: 358, height: 80))
        live.window.addSubview(view)
        _ = view.becomeFirstResponder()
        try #require(view.isFirstResponder, "the text view has the keys")
        OwnTextEdit.run { view.insertText("@sam") }
        #expect(live.count == 0)
        // The same change typed by the person counts.
        view.insertText("!")
        #expect(live.count == 1)
    }

    @Test func typingInAnotherWindowDoesNotCount() throws {
        let live = LiveActivityWindow()
        defer { live.close() }
        let other = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { other.isHidden = true }
        let field = UITextField(frame: CGRect(x: 16, y: 100, width: 358, height: 44))
        other.addSubview(field)
        other.makeKeyAndVisible()
        _ = field.becomeFirstResponder()
        try #require(field.isFirstResponder, "the other window's field has the keys")
        field.insertText("a")
        #expect(live.count == 0)
    }
}
#endif
