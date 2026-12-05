import Foundation

extension ControlRules {
    /// The page sheet's Site Comments row (docs/research/site-comments.md, section 8): a regular
    /// tab whose page is loaded, or whose Reader is open, and whose address has a thread
    /// (`CommentHost.key`). Hidden in private tabs, on the start screen, while loading, and on
    /// failed and crashed pages. The key is passed in: it is worked out when the sheet opens,
    /// never with the chrome's state on navigation.
    public func siteComments(hostKey: String?) -> Bool {
        guard hostKey != nil, state.hasPage, !state.isPrivate else { return false }
        return state.condition == .loaded || state.isReaderOpen
    }
}
