import Foundation
@testable import ShellUI
import Testing

/// ⇧⌘Z and a shake redo an undone split while a page holds the keys: the page's own empty undo
/// manager never hides the browser's, and a form's typing always comes first (`TabUndoOffer`).
@MainActor
struct TabUndoOfferTests {
    final class Target {}
    private let target = Target()

    /// A manager with a split change to undo.
    private func split() -> UndoManager {
        let undo = UndoManager()
        undo.levelsOfUndo = 1
        SplitUndo.register(on: undo, target: target, name: "Split Tabs", back: { _ in true }, forth: { _ in true })
        return undo
    }

    @Test func anUndoneSplitIsRedoneWhileAPageHoldsTheKeys() {
        let own = split(), page = UndoManager()
        #expect(!TabUndoOffer.redoes(own: own, focused: page), "nothing undone yet")
        #expect(TabUndoOffer.onShake(own: own, focused: page) == .undo)
        own.undo()
        #expect(TabUndoOffer.redoes(own: own, focused: page))
        #expect(TabUndoOffer.redoes(own: own, focused: nil), "nothing holds the keys")
        #expect(TabUndoOffer.redoes(own: own, focused: own), "the browser holds them")
        #expect(TabUndoOffer.onShake(own: own, focused: page) == .redo)
        own.redo()
        #expect(!TabUndoOffer.redoes(own: own, focused: page))
        #expect(TabUndoOffer.onShake(own: own, focused: page) == .undo)
    }

    @Test func aFormsTypingComesFirst() {
        let own = split(), form = split(), undoneForm = split()
        undoneForm.undo()
        #expect(TabUndoOffer.onShake(own: own, focused: undoneForm) == nil, "typing to redo, a change to undo")
        own.undo()
        #expect(!TabUndoOffer.redoes(own: own, focused: form), "typing to undo")
        #expect(TabUndoOffer.onShake(own: own, focused: form) == nil)
        form.undo()
        #expect(!TabUndoOffer.redoes(own: own, focused: form), "typing to redo")
        #expect(TabUndoOffer.onShake(own: own, focused: form) == nil)
    }

    /// The shake's words: the system's, with and without the change's name.
    @Test func theRedoIsNamedInTheSystemsWords() {
        let own = split()
        own.undo()
        #expect(own.redoMenuItemTitle == "Redo Split Tabs")
        #expect(own.redoMenuTitle(forUndoActionName: "") == "Redo")
    }

    @Test func theSystemsAlertCoversTheBrowsersOwn() {
        let own = split()
        #expect(TabUndoOffer.onShake(own: own, focused: own) == nil)
        #expect(TabUndoOffer.onShake(own: own, focused: nil) == nil)
    }
}
