import Foundation

extension ControlRules {
    /// The page sheet's Site Comments row: a regular tab whose page is loaded, or whose Reader is
    /// open, and whose address has a thread (`CommentHost.key`). The key is passed in: it is worked
    /// out when the sheet opens.
    public func siteComments(hostKey: String?) -> Bool {
        guard hostKey != nil, state.hasPage, !state.isPrivate else { return false }
        return state.condition == .loaded || state.isReaderOpen
    }

    /// The Site Comments glyph in the resting pill: on every web page whose address has a thread
    /// (`hasCommentThread`), but in private tabs, where the page's address never leaves the phone.
    /// A loading page keeps it, so a navigation between sites never takes it away and brings it
    /// back. The reader keeps it: the article's site has its thread.
    public var pillComments: Bool {
        guard state.offersMessages, state.hasCommentThread, state.hasPage, !state.isPrivate,
              !state.isEditing, !state.isHidingItems else { return false }
        switch state.condition {
        case .loaded, .loading: return true
        case .failed, .crashed, .awaitingResubmit: return state.isReaderOpen
        }
    }
}
