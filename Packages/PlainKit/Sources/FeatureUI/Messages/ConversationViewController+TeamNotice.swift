#if os(iOS)
import UIKit

// The chat keeps its questions for Abe only once Plain Team's welcome that says he can read it
// (notice 2) was on screen on this device (TeamChat+Log.swift): half of its cell, or 88 points of
// a tall one, in the visible area of an active scene's window, with nothing presented over it.
extension ConversationViewController {
    func teamNoticeWillDisplay(_ cell: UICollectionViewCell) {
        // Only a welcome with a notice: every other cell costs one optional read.
        guard let notice = (cell as? ChatMessageCell)?.message?.team?.notice, notice >= TeamChat.readingNotice else { return }
        DispatchQueue.main.async { [weak self] in self?.noteTeamNotice() }
    }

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
