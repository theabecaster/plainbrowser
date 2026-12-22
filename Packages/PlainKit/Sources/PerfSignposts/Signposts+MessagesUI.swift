import os

/// The Messages interface's signposts (lane `msg-ui`; docs/research/messages.md §8,
/// "Signposts"). One per user-visible interaction.
extension Signposts {
    /// Interval: the Messages chip tapped (or the pane's section picked), until the list has drawn.
    public static let messagesOpen: StaticString = "messages.open"
    /// Interval: the one-time repair of every conversation's list time from its messages
    /// (storage migration `m15.list-time`; docs/state-rules.md, "Messages: list order").
    public static let messagesListTimeRepair: StaticString = "messages.listTimeRepair"
    /// Event: the list's order changed under the person: a conversation moved up with new
    /// activity (message: how many rows moved), or the move waited for a scroll or swipe to end.
    public static let messagesListReorder: StaticString = "messages.listReorder"
    /// Event: a pinned chat held and moved among the pinned (owner, 2026-12-18): "lift", then
    /// "moved" (dropped in a new place), "home" (dropped where it was) or "cancel" (let go away
    /// from the grid); "voiceOver" for a VoiceOver Move Before or Move After.
    public static let messagesPinReorder: StaticString = "messages.pinReorder"
    /// Interval: a pinned chat carried, from the lift (the finger moved off the menu's hold) until
    /// it has landed in its place, or back home (fix-pinned-drop-fade, 2026-12-18).
    public static let messagesPinCarry: StaticString = "messages.pinCarry"
    /// Event: Messages closed (Done, or the pane left its section).
    public static let messagesClose: StaticString = "messages.close"
    /// Event: an entry point to Messages tapped ("pill", "start"); the open's own interval follows.
    public static let messagesEntry: StaticString = "messages.entry"
    /// Event: a link from a thread opened beside the pane, which made way for it ("narrowed",
    /// "arrival"; owner, 2026-12-07).
    public static let messagesLinkBeside: StaticString = "messages.linkBeside"
    /// Interval: a row tapped, until the conversation's bubbles have drawn.
    public static let messagesOpenConversation: StaticString = "messages.openConversation"
    /// Event: a conversation left (Back, the edge swipe).
    public static let messagesLeaveConversation: StaticString = "messages.leaveConversation"
    /// Interval: one window of a conversation measured off the main thread (message: the count),
    /// or a send's tail measured on the main thread ("tail N").
    public static let messagesMeasure: StaticString = "messages.measure"
    /// Interval: measured rows shown on the main thread (message: the row count): the diff, the
    /// layout's heights, the cells. What one arrival, a send or an earlier page costs a frame.
    public static let messagesApply: StaticString = "messages.apply"
    /// Interval: an earlier page asked for near the top of a conversation, until its rows show.
    public static let messagesLoadEarlier: StaticString = "messages.loadEarlier"
    /// Interval: Send tapped, until the new bubble is on screen.
    public static let messagesSend: StaticString = "messages.send"
    /// Event: Retry on a message that did not leave.
    public static let messagesRetry: StaticString = "messages.retry"
    /// A tap on a message that did not go: its menu (Retry, Delete) shows.
    public static let messagesFailedMenu: StaticString = "messages.failedMenu"
    /// Event: Delete on a message that never left (failed, or held for an accept).
    public static let messagesDiscard: StaticString = "messages.discard"
    /// Event: a reaction set or taken back (message: the emoji).
    public static let messagesReact: StaticString = "messages.react"
    /// Event: a reply started (message: "swipe" or "menu").
    public static let messagesReply: StaticString = "messages.reply"
    /// Event: an edit sent.
    public static let messagesEdit: StaticString = "messages.edit"
    /// Event: a message unsent.
    public static let messagesUnsend: StaticString = "messages.unsend"
    /// Event: Delete for Me on a message that left (message: "chat" or "gallery").
    public static let messagesDeleteForMe: StaticString = "messages.deleteForMe"
    /// Event: a message's text or link copied.
    public static let messagesCopy: StaticString = "messages.copy"
    /// Event: jump to the latest message.
    public static let messagesJumpToLatest: StaticString = "messages.jumpToLatest"
    /// Event: a conversation that follows its newest message found it below the view after a
    /// change (message: the change and how far below, in points). Never expected: a bug's trace.
    public static let messagesFollowBroken: StaticString = "messages.followBroken"
    /// Event: a quote tapped, the conversation jumps to the original.
    public static let messagesJumpToQuote: StaticString = "messages.jumpToQuote"
    /// Event: "Not delivered to … · Review" tapped, the conversation goes to the key change row.
    public static let messagesJumpToKeyChange: StaticString = "messages.jumpToKeyChange"
    /// Event: the timestamps pulled into view.
    public static let messagesTimestamps: StaticString = "messages.timestamps"
    /// Interval: a link in the composer, until its card's text shows.
    public static let messagesComposerCard: StaticString = "messages.composerCard"
    /// Event: a card's picture decoded and faded in.
    public static let messagesCardPicture: StaticString = "messages.cardPicture"
    /// Event: a conversation pinned or unpinned, muted or unmuted, marked unread, deleted
    /// (message: which).
    public static let messagesListAction: StaticString = "messages.listAction"
    /// Event: the list's search changed.
    public static let messagesSearch: StaticString = "messages.search"
    /// Event: New Message opened; a conversation or group started (message: which).
    public static let messagesNew: StaticString = "messages.new"
    /// Event: group or person info opened; a member added or removed; the group left
    /// (message: which).
    public static let messagesInfo: StaticString = "messages.info"
    /// Interval: a card tapped in a conversation, until its tab has grown out of the card and rests
    /// (the switcher's card-to-tab zoom).
    public static let messagesOpenPost: StaticString = "messages.openPost"
    /// Interval: the tap on a card, until the moving page first moves (dead time).
    public static let messagesOpenPostFirstFrame: StaticString = "messages.openPost.firstFrame"
    /// Interval: Back or the edge swipe on a post tab's first page, until the page rests in its
    /// card (or has faded, when the card is gone).
    public static let messagesBackToConversation: StaticString = "messages.backToConversation"
    /// Interval: Back on a post tab, until the page first moves.
    public static let messagesBackFirstFrame: StaticString = "messages.backToConversation.firstFrame"
    /// Event: Send in Plain opened from the page sheet (message: "row" or "share").
    public static let messagesSendPage: StaticString = "messages.sendPage"
    /// Event: the page sent from the Send in Plain composer.
    public static let messagesSendPageSent: StaticString = "messages.sendPage.sent"
    /// Event: Accept on a key change row ("Ana's identity changed.").
    public static let messagesAcceptKey: StaticString = "messages.acceptKey"
    /// Event: Check Code on a key change row (the Passport's scanner opens).
    public static let messagesCheckCode: StaticString = "messages.checkCode"

    // Photos, videos and files (media-ui lane, 2026-12-07).
    /// Event: the composer's attach menu picked a source (message: photos, camera, files), or
    /// photos or videos were pasted into the field or dropped on it (message: paste, drop).
    public static let messagesAttach: StaticString = "messages.attach"
    /// Interval: picked items made ready for the tray (copies, small pictures), from the picker's close,
    /// the paste or the drop.
    public static let messagesPick: StaticString = "messages.pick"
    /// Event: photos, videos or files sent (message: how many).
    public static let messagesSendMedia: StaticString = "messages.sendMedia"
    /// Interval: a bubble's or a tile's picture decoded off the main thread.
    public static let messagesMediaDecode: StaticString = "messages.mediaDecode"
    /// Interval: a bubble's photo zooming into the viewer, from the tap to rest.
    public static let messagesViewerOpen: StaticString = "messages.viewer.open"
    /// Interval: the viewer closing back into its bubble (a tap or the swipe down's release).
    public static let messagesViewerClose: StaticString = "messages.viewer.close"
    /// Event: the viewer moved to another photo (the carousel).
    public static let messagesViewerPage: StaticString = "messages.viewer.page"
    /// Event: Share or Save in the viewer (message: which).
    public static let messagesViewerAction: StaticString = "messages.viewer.action"
    /// Event: a stack's top card sent to the back by a swipe, or the stack opened as a grid.
    public static let messagesStack: StaticString = "messages.stack"
    /// Event: a download asked for by a tap (a large video, a file), or a file opened in Quick Look.
    public static let messagesLoadMedia: StaticString = "messages.loadMedia"
    /// Event: Cancel on an upload in progress.
    public static let messagesCancelUpload: StaticString = "messages.cancelUpload"
    /// Event: a double tap opened the quick reactions.
    public static let messagesTapback: StaticString = "messages.tapback"
    /// Interval: a hold on a message, from the press that lifts it until its menu is up.
    public static let messagesMenuLift: StaticString = "messages.menu.lift"
    /// Interval: a message's menu closing, until the message is back in its row.
    public static let messagesMenuDrop: StaticString = "messages.menu.drop"
    /// Event: "Edited" opened or closed a message's earlier versions.
    public static let messagesEditHistory: StaticString = "messages.editHistory"
    /// Interval: the conversation scrolled in the media scroll test (UI tests read it).
    public static let messagesMediaScroll: StaticString = "messages.mediaScroll"

    // The card builder (`Messages.CardBuilder`). The names keep the proofs' prefix: the proofs'
    // drivers and their results read them.
    /// Interval: one card build, fetches and image included (message: host).
    public static let proofCardBuild: StaticString = "proof.cardBuild"
    /// Interval: a card build's fetch (the page's head or the oEmbed JSON).
    public static let proofCardFetch: StaticString = "proof.cardFetch"
    /// Interval: a card build's parse.
    public static let proofCardParse: StaticString = "proof.cardParse"
    /// Interval: a card build's image fetch and decode.
    public static let proofCardImage: StaticString = "proof.cardImage"
    /// Event: a card's text is ready to show (the picture follows).
    public static let proofCardText: StaticString = "proof.cardText"
    /// Interval: one typing signal sealed and posted (off the main thread).
    public static let messagesTypingSend: StaticString = "messages.typingSend"
    /// Event: a typing signal from someone else opened and applied.
    public static let messagesTypingReceive: StaticString = "messages.typingReceive"
    /// Interval: the typing bubble arriving in the conversation on screen, or leaving it
    /// (message: "in", "out", or "message" when the person's message takes its place).
    public static let messagesTypingBubble: StaticString = "messages.typingBubble"
}
