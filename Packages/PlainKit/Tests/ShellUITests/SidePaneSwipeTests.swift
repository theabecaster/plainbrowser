#if os(iOS)
@testable import ShellUI
import Testing
import UIKit

/// The pane's swipe toward the edge leaves a list's rows alone: their swipe toward the edge shows
/// the row's leading actions (Messages' Pin and Read). It closed the whole pane instead (final
/// batch, 2026-12-06, the Duo's inner screen).
@MainActor
struct SidePaneSwipeTests {
    @Test func aRowsContentIsTheRows() {
        let cell = UICollectionViewListCell()
        let label = UILabel()
        cell.contentView.addSubview(label)
        #expect(SidePaneGestures.isOnListRow(label))
        #expect(SidePaneGestures.isOnListRow(cell))
        #expect(SidePaneGestures.isOnListRow(UITableViewCell()))
    }

    @Test func elsewhereThePaneSwipes() {
        let pane = UIView()
        let header = UIButton()
        pane.addSubview(header)
        #expect(!SidePaneGestures.isOnListRow(header))
        #expect(!SidePaneGestures.isOnListRow(nil))
        // A collection view's own cells that are not list rows (a chat's bubbles) keep the swipe.
        #expect(!SidePaneGestures.isOnListRow(UICollectionViewCell()))
    }
}
#endif
