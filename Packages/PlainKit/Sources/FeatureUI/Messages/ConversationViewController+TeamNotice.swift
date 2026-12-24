#if os(iOS)
import UIKit

// Plain Team's welcome that says Abe can read the chat (its mark's notice 2): the chat keeps its
// questions for him only once that welcome was on screen on this device (TeamChat+Log.swift).
// "On screen": its cell in the chat's visible area, at least half of it (or 88 points of a tall
// one), while the chat shows in a window of an active scene with nothing presented over it. A
// welcome seen while something covered the chat is noted at the next check (a scroll, the chat
// appearing, a question sent): never early.
extension ConversationViewController {
    /// A cell coming on screen (`collectionView(_:willDisplay:forItemAt:)`): a welcome with a notice
    /// is checked once laid out.
    func teamNoticeWillDisplay(_ cell: UICollectionViewCell) {
        // Only a welcome with a notice: every other cell costs one optional read.
        guard let notice = (cell as? ChatMessageCell)?.message?.team?.notice, notice >= TeamChat.readingNotice else { return }
        // Once laid out where it shows.
        DispatchQueue.main.async { [weak self] in self?.noteTeamNotice() }
    }

    /// Records the highest notice whose welcome is on screen now, if the chat has not seen it yet.
    func noteTeamNotice() {
        guard isViewLoaded, let window = view.window, window.windowScene?.activationState == .foregroundActive, isSurfaceShown,
              presentedViewController == nil, !view.isHidden
        else { return }
        let shown = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        var level = 0
        for case let cell as ChatMessageCell in collectionView.visibleCells {
            guard let notice = cell.message?.team?.notice, notice > level, !cell.isHidden, cell.alpha > 0 else { continue }
            let seen = cell.frame.intersection(shown)
            if !seen.isNull, seen.height >= min(cell.frame.height / 2, 88) { level = notice }
        }
        guard level >= TeamChat.readingNotice, let team, team.notice < level else { return }
        team.noticeShown(level)
    }
}
#endif
