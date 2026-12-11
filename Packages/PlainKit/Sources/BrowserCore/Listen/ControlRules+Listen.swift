import Foundation

/// What Listen to Page is doing, as the chrome shows it: the pill's glyph and the page sheet's row.
public enum ListenFace: Sendable, Equatable {
    case off
    /// Speaking, or reading the page's text before the first word: the glyph in the accent.
    case playing
    /// Paused (by the user, a call, headphones pulled): the glyph in the ink.
    case paused
}

extension ControlRules {
    /// The page sheet's Listen to Page row: the same pages as Reader and Summarize, an article
    /// Reader can read (it is what is read aloud), loaded, or the reader's own article. Not on
    /// the start screen, while loading (the text is not all there), on errors, PDFs or a post
    /// frame. Private tabs too: nothing about the page leaves the phone (the system's voices are
    /// on it), and the lock screen shows only "Private Page".
    public var listenToPage: Bool {
        guard state.hasPage, !state.isPostFrame else { return false }
        if state.isReaderOpen { return true }
        return state.isWebPage && state.condition == .loaded && state.isReaderAvailable && !state.isPDF
    }

    /// The pill's Listen glyph: on every page of the window while Listen is on (it is the one
    /// control in Plain for a voice that goes on over every page, as Messages' glyph is for the
    /// app), in the accent while speaking and the ink while paused. Not on the start screen
    /// (the pill is the search field's there), while the field is open or Hide Items picks.
    public func pillListen(_ face: ListenFace) -> ListenFace {
        guard face != .off, state.hasPage, !state.isEditing, !state.isHidingItems else { return .off }
        return face
    }
}
