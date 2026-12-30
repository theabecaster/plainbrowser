import Foundation

/// When the browser itself answers an undo or a redo of a tab change: a web view holding the keys has its own undo manager, empty
/// outside a form, and the system asks only that one.
@MainActor
enum TabUndoOffer {
    case undo, redo

    /// "Redo" in the system's words: the title of a redo with no name, less the space left for one.
    static var redoWord: String {
        UndoManager().redoMenuTitle(forUndoActionName: "").trimmingCharacters(in: .whitespaces)
    }

    /// There is one, and what holds the keys has no typing of its own to undo or redo.
    static func redoes(own: UndoManager, focused: UndoManager?) -> Bool {
        guard own.canRedo else { return false }
        guard let focused, focused !== own else { return true }
        return !focused.canUndo && !focused.canRedo
    }

    /// Nothing while the system's own alert covers it (the browser's manager is the one it asks) or a form has typing.
    static func onShake(own: UndoManager, focused: UndoManager?) -> TabUndoOffer? {
        guard let focused, focused !== own, !focused.canUndo, !focused.canRedo else { return nil }
        return own.canUndo ? .undo : own.canRedo ? .redo : nil
    }
}
