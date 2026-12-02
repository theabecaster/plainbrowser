import Foundation
@testable import ShellUI
import Testing

/// Undo Split and Undo Separate register their redo, and each redo its undo again
/// (`SplitUndo`), under the change's own name.
@MainActor
struct SplitUndoTests {
    final class Splits {
        var isSplit = true
        var steps: [String] = []
    }

    /// As the app's manager: one level, grouped by event, so each registration opens its own group.
    private func manager() -> UndoManager {
        let undo = UndoManager()
        undo.levelsOfUndo = 1
        return undo
    }

    @Test func undoRegistersTheRedoAndTheRedoTheUndo() {
        let undo = manager()
        let splits = Splits()
        SplitUndo.register(
            on: undo, target: splits, name: "Split Tabs",
            back: { $0.isSplit = false; $0.steps.append("separate") },
            forth: { $0.isSplit = true; $0.steps.append("combine") }
        )
        #expect(undo.canUndo && !undo.canRedo)
        #expect(undo.undoActionName == "Split Tabs")

        undo.undo()
        #expect(!splits.isSplit)
        #expect(undo.canRedo, "Undo Split leaves a redo")
        #expect(undo.redoActionName == "Split Tabs")

        undo.redo()
        #expect(splits.isSplit)
        #expect(undo.canUndo, "the redo leaves its undo")
        #expect(undo.undoActionName == "Split Tabs")

        undo.undo()
        #expect(!splits.isSplit)
        #expect(splits.steps == ["separate", "combine", "separate"])
    }

    @Test func aNewChangeStartsTheHistoryOver() {
        let undo = manager()
        let splits = Splits()
        for name in ["Split Tabs", "Separate Tabs"] {
            SplitUndo.register(on: undo, target: splits, name: name, back: { $0.steps.append("back") }, forth: { $0.steps.append("forth") })
        }
        #expect(undo.undoActionName == "Separate Tabs")
        undo.undo()
        #expect(splits.steps == ["back"], "only the last change")
        #expect(!undo.canUndo)
        #expect(undo.redoActionName == "Separate Tabs")
    }
}
