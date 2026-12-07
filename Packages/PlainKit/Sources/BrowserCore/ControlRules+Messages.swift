import Foundation

/// Messages' place in the shell (lane `msg-ui`; `messages-placement.md`, "Option A rules").
extension ControlRules {
    /// Messages shows beside the page where the side pane can (the Duo's inner screen, iPad),
    /// and as a full-screen paper surface elsewhere.
    public var messagesInSidePane: Bool { state.canShowSidePane }

    /// Send in Plain: on a regular page that can be shared. Never in a private tab: a private
    /// page's address leaves only through the system's Share, by the user's own hand. The shell
    /// adds what the rules cannot see: signed in, with someone to send to.
    public var sendInPlain: Bool { shareAndCopy && !state.isPrivate }
}
