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
    /// The page sheet's Listen to Page row: a loaded article Reader can read (it is what is read
    /// aloud). Private tabs too: the system's voices are on the phone, and the lock screen shows
    /// only "Private Page".
    public var listenToPage: Bool {
        guard state.hasPage, !state.isPostFrame else { return false }
        if state.isReaderOpen { return true }
        return state.isWebPage && state.condition == .loaded && state.isReaderAvailable && !state.isPDF
    }

    /// The pill's Listen glyph: on every page of the window while Listen is on, since it is the one
    /// control for a voice that goes on over every page. In the accent while speaking, the ink
    /// while paused.
    public func pillListen(_ face: ListenFace) -> ListenFace {
        guard face != .off, state.hasPage, !state.isEditing, !state.isHidingItems else { return .off }
        return face
    }
}
