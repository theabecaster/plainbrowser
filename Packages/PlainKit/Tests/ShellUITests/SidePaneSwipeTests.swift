#if os(iOS)
@testable import ShellUI
import Testing
import UIKit

/// A row's swipe toward the edge shows its leading actions (Messages' Pin and Read), and must not
/// close the pane.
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
        // A chat's bubbles keep the swipe.
        #expect(!SidePaneGestures.isOnListRow(UICollectionViewCell()))
    }
}
#endif
