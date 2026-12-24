import Foundation

extension ControlRules {
    /// The page sheet's Site Comments row (docs/research/site-comments.md, section 8): a regular
    /// tab whose page is loaded, or whose Reader is open, and whose address has a thread
    /// (`CommentHost.key`). Hidden in private tabs, on the start screen, while loading, and on
    /// failed and crashed pages. The key is passed in: it is worked out when the sheet opens.
    public func siteComments(hostKey: String?) -> Bool {
        guard hostKey != nil, state.hasPage, !state.isPrivate else { return false }
        return state.condition == .loaded || state.isReaderOpen
    }

    /// The Site Comments glyph in the resting pill (owner, 2026-12-07, build 2612070846: "add a
    /// site comments on there too that will always be there"): on every web page whose address
    /// has a thread (`hasCommentThread`), beside the Messages glyph opposite Reload. Hidden where
    /// there is no page to comment on (the start screen, a new tab), in private tabs (Site
    /// Comments has none: a private page's address never leaves the phone), on pages without a
    /// thread (not the web's schemes, a file, a local or private host), on failed and crashed
    /// pages, while the field is open and while Hide Items picks. A loading page keeps it, so a
    /// navigation between sites never takes it away and brings it back. The reader keeps it: the
    /// article's site has its thread. No count: Site Comments shows none anywhere.
    public var pillComments: Bool {
        guard state.offersMessages, state.hasCommentThread, state.hasPage, !state.isPrivate,
              !state.isEditing, !state.isHidingItems else { return false }
        switch state.condition {
        case .loaded, .loading: return true
        case .failed, .crashed, .awaitingResubmit: return state.isReaderOpen
        }
    }
}
