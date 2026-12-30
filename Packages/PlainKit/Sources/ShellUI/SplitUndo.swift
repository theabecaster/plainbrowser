import Foundation

/// The undo of a change to a split from the list (combine, separate), with its redo: `back` and `forth`
/// each register the other, under the same name.
@MainActor
enum SplitUndo {
    static func register<Target: AnyObject>(
        on undo: UndoManager, target: Target, name: String,
        back: @escaping @MainActor (Target) -> Void, forth: @escaping @MainActor (Target) -> Void
    ) {
        // A new change starts the history over; an undo or a redo only registers its opposite.
        if !undo.isUndoing, !undo.isRedoing { undo.removeAllActions() }
        // Weak: the manager keeps this handler.
        undo.registerUndo(withTarget: target) { [weak undo] target in
            MainActor.assumeIsolated {
                back(target)
                guard let undo else { return }
                register(on: undo, target: target, name: name, back: forth, forth: back)
            }
        }
        undo.setActionName(name)
    }
}
