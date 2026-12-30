#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// Favorites dismissed for a notification's sheet must not reopen the search when that other sheet
/// closes.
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
        close.take(for: favorites)?()
        #expect(!ran)
        close.take(for: nil)?()
        #expect(!ran)
    }
}
#endif
