#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// A sheet's close action runs only for its own sheet (ci-green-3, Codex review of the favorites
/// fix): Favorites dismissed for a notification's sheet must not reopen the search when that
/// other sheet closes.
@MainActor
struct SheetCloseActionTests {
    @Test func theActionRunsForItsOwnSheetOnce() {
        var close = SheetCloseAction()
        let sheet = UIViewController()
        var ran = 0
        close.set({ ran += 1 }, for: sheet)
        close.take(for: sheet)?()
        close.take(for: sheet)?()
        #expect(ran == 1)
    }

    @Test func anotherSheetsCloseRunsNothingAndDropsIt() {
        var close = SheetCloseAction()
        let favorites = UIViewController(), comments = UIViewController()
        var ran = false
        close.set({ ran = true }, for: favorites)
        // Favorites went another way; the comments sheet closes.
        close.take(for: comments)?()
        #expect(!ran, "the Favorites close ran for another sheet")
        // Nothing of it is left for a later close.
        close.take(for: favorites)?()
        #expect(!ran)
        close.take(for: nil)?()
        #expect(!ran)
    }
}
#endif
