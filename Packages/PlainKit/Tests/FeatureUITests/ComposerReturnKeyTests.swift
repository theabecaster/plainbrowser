#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Return on a hardware keyboard in the chat's composer (docs/ui-reference.md, "Composers"):
/// Return sends, Shift-Return and Option-Return make a new line, and text still being composed
/// keeps Return to confirm it. The key commands are read and performed as UIKit does when a
/// hardware key matches them. `KeyboardReturnTests/testComposerReturn` types the keys on a
/// simulator, but the test Macs' simulators often hand them to no text view and it skips; this
/// suite always runs.
@MainActor
@Suite struct ComposerReturnKeyTests {
    private func command(_ view: ComposerTextView, _ flags: UIKeyModifierFlags) throws -> UIKeyCommand {
        try #require(view.keyCommands?.first { $0.input == "\r" && $0.modifierFlags == flags })
    }

    private func press(_ command: UIKeyCommand, on view: ComposerTextView) throws -> Bool {
        let action = try #require(command.action)
        guard view.canPerformAction(action, withSender: command) else { return false }
        view.perform(action, with: command)
        return true
    }

    @Test func returnSendsAndShiftOrOptionReturnMakeANewLine() throws {
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        var sent: [String] = []
        composer.onSend = { message, _ in sent.append(message.text) }
        let view = composer.textView
        let send = try command(view, [])
        let shift = try command(view, .shift)
        let option = try command(view, .alternate)
        for command in [send, shift, option] {
            #expect(command.wantsPriorityOverSystemBehavior, "ahead of the text system's own Return")
        }

        composer.text = "One"
        view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
        #expect(try press(shift, on: view))
        #expect(view.text == "One\n", "Shift-Return makes a new line")
        #expect(try press(option, on: view))
        #expect(view.text == "One\n\n", "Option-Return makes a new line")
        #expect(sent.isEmpty, "neither sends")

        composer.text = "One\nTwo"
        #expect(try press(send, on: view))
        #expect(sent == ["One\nTwo"], "Return sends the whole message, its new lines kept")
    }

    @Test func composedTextKeepsReturn() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        window.addSubview(composer)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var sent = 0
        composer.onSend = { _, _ in sent += 1 }
        let view = composer.textView
        _ = view.becomeFirstResponder()
        composer.text = "Hello"
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        try #require(view.markedTextRange != nil, "the text view holds composed text")
        #expect(try !press(command(view, []), on: view), "Return confirms the composed text")
        #expect(try !press(command(view, .shift), on: view))
        #expect(sent == 0)
        view.unmarkText()
        #expect(try press(command(view, []), on: view))
        #expect(sent == 1, "once confirmed, Return sends")
    }

    @Test func aReadOnlyComposerTakesNoReturn() throws {
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        var sent = 0
        composer.onSend = { _, _ in sent += 1 }
        composer.setReadOnly(true, reason: .removed)
        _ = try press(command(composer.textView, []), on: composer.textView)
        _ = try press(command(composer.textView, .shift), on: composer.textView)
        #expect(sent == 0)
        #expect(composer.text.isEmpty)
    }
}
#endif
