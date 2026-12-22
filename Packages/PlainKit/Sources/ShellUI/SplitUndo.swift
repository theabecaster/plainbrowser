import Foundation

/// The undo of a change to a split from the list (combine, separate), with its redo: undoing runs
/// `back` and registers `forth` as the redo; redoing runs `forth` and registers `back` again, under
/// the same name, for as long as the user goes back and forth (⌘Z, ⇧⌘Z, a shake). A step that could
/// change nothing (it returns false: the window no longer fits a split, the pair is another now)
/// registers no opposite.
@MainActor
enum SplitUndo {
    static func register<Target: AnyObject>(
        on undo: UndoManager, target: Target, name: String,
        back: @escaping @MainActor (Target) -> Bool, forth: @escaping @MainActor (Target) -> Bool
    ) {
        // A new change starts the history over (one step, as a close's); an undo or a redo only
        // registers its opposite, which UndoManager files on the other stack.
        if !undo.isUndoing, !undo.isRedoing { undo.removeAllActions() }
        // Weakly: the manager keeps this handler, so a strong hold would keep the manager alive.
        undo.registerUndo(withTarget: target) { [weak undo] target in
            MainActor.assumeIsolated {
                guard back(target), let undo else { return }
                register(on: undo, target: target, name: name, back: forth, forth: back)
            }
        }
        undo.setActionName(name)
    }
}
