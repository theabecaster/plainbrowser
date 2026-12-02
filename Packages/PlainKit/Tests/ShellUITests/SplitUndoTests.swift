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

    @Test func undoRegistersTheRedoAndTheRedoTheUndo() {
        let undo = UndoManager()
        undo.levelsOfUndo = 1
        undo.groupsByEvent = false
        let splits = Splits()
        func change(_ name: String, _ body: () -> Void) {
            undo.beginUndoGrouping()
            body()
            undo.endUndoGrouping()
        }
        change("split") {
            SplitUndo.register(
                on: undo, target: splits, name: "Split Tabs",
                back: { $0.isSplit = false; $0.steps.append("separate") },
                forth: { $0.isSplit = true; $0.steps.append("combine") }
            )
        }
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
        let undo = UndoManager()
        undo.levelsOfUndo = 1
        undo.groupsByEvent = false
        let splits = Splits()
        for name in ["Split Tabs", "Separate Tabs"] {
            undo.beginUndoGrouping()
            SplitUndo.register(on: undo, target: splits, name: name, back: { $0.steps.append("back") }, forth: { $0.steps.append("forth") })
            undo.endUndoGrouping()
        }
        #expect(undo.undoActionName == "Separate Tabs")
        undo.undo()
        #expect(!undo.canUndo, "one step, the last change")
        #expect(undo.redoActionName == "Separate Tabs")
    }
}
