import Foundation

/// What the Messages interface decides (lane `msg-ui`). Sizes are points.
extension FixedChoices {
    /// A bubble takes at most this share of the conversation's width: lines stay a comfortable
    /// length and the side a message is on reads at a glance (iMessage and Signal sit near 75%).
    public static let messagesBubbleWidthShare = 0.76
    /// A bubble never grows wider than this on a wide screen: a line of text past about 60
    /// characters is hard to read.
    public static let messagesBubbleMaxWidth = 420.0
    /// A card's width on wide screens: a post reads at the size it has in a phone's conversation.
    public static let messagesCardMaxWidth = 300.0
    /// A card's picture is never taller than this: a tall video narrows its card instead, so one
    /// post does not take the whole conversation and what was said about it stays on screen.
    public static let messagesCardPictureMaxHeight = 340.0
    /// A profile's picture on its card (a person's or a page's address, not a post): a small
    /// square beside the words, so a face does not take the room a post's picture does
    /// (design round, 2026-12-07).
    public static let messagesCardProfilePictureSide = 64.0
    /// A friend request's card picture in Add Friends is a preview beside other rows: about a
    /// third of a phone screen at most, so the request's Accept and the next request stay near.
    public static let messagesRequestCardPictureMaxHeight = 220.0
    /// The conversation's column on a wide screen: messages and the composer share its edges,
    /// centered, so neither side's messages sit a screen away from the other's.
    public static let messagesColumnMaxWidth = 680.0
    /// The bubble's corner. Rounder than Plain's controls (6 to 10 pt), as every messenger's
    /// bubbles are: the shape says "a message", not "a button".
    public static let messagesBubbleRadius = 18.0
    /// Messages from one person less than this apart read as one run: one name, one tail of
    /// space, one time.
    public static let messagesGroupingSeconds = 120.0
    /// Past this long with no message, the next one gets a time line above it, as a day does.
    public static let messagesTimeBreakSeconds = 3600.0
    /// The composer grows to this many lines, then scrolls (placement §3, "a field that grows to
    /// 5 lines").
    public static let messagesComposerMaxLines = 5
    /// The composer shows how many characters are left once this few remain of the 4,000 a
    /// message holds (protocol §9): early enough to trim before Send turns off, late enough that
    /// nobody writing a normal message ever sees a number.
    public static let messagesComposerCountdownFrom = 200
    /// A swipe on a bubble arms Reply after this travel; it follows the finger at half speed past it.
    public static let messagesReplySwipeArm = 56.0
    /// A reply swipe begins only when the finger comes down on the message itself (bubble, card,
    /// photos, quote), grown by this much on every side: a thumb on a one-word bubble's rounded
    /// corner still catches it, and the empty row beside it stays Back's (owner, 2026-12-07:
    /// "only if I swipe the bubble of that message").
    public static let messagesReplySwipeSlop = 4.0
    /// From the press that lifts a message until its menu has closed, no row of the conversation
    /// comes or goes, so the message lands in the row it left; rows that waited show when the
    /// system reports the close over (about 1 s after it begins: `messages.menu.drop`, 0.97 s on
    /// the iPhone 17 simulator, 2026-12-09). Should the system never report it, they show this
    /// long after the close began.
    public static let messagesMenuRowsHold: TimeInterval = 3
    /// A press let go before its menu shows is never reported: the rows stop waiting this long
    /// after the press began, unless the menu is up by then (it shows about 0.5 s into a press).
    public static let messagesMenuPressWait: TimeInterval = 1.5
    /// How far the conversation slides to show its times.
    public static let messagesTimestampReveal = 64.0
    /// Jump to Latest shows once the newest message is further below than this.
    public static let messagesJumpThreshold = 320.0
    /// A scroll that comes to rest this close to the newest message (in points of history below
    /// the view) leaves the conversation following it: what arrives next shows over the composer.
    /// About a line and its footer, so a finger that stops a hair short of the end still follows,
    /// and a person reading the message before the last does not have it pulled away.
    public static let messagesFollowDistance = 60.0
    /// Upward movement during a drag up to this many points counts as a still press rather than a
    /// scroll away from the newest message: a resting thumb jitters a few points, so the chat keeps
    /// following through it; past this, the person meant to scroll up and the history rests where
    /// they let go, even within `messagesFollowDistance` of the end. Around UIKit's own pan slop,
    /// so a drag the scroll view recognizes as one is honoured.
    public static let messagesDragSlop = 8.0
    /// The @ suggestions order members by who wrote last among this many of the newest messages:
    /// two pages, enough for any active group's recent voices, and a member who never wrote does
    /// not make a 3,000-message history be walked to its start on every message that comes in.
    public static let messagesMentionRecentMessages = 120
    /// A long history let go of is held this long on a background task before its last reference
    /// goes, so the main thread's own reference, still in use when it was handed over, goes first
    /// and the freeing (thousands of rows) never lands on it. A quarter second is many frames of
    /// margin and keeps no history alive long.
    public static let messagesRetireDelay: Duration = .milliseconds(250)
    /// A quote looked for further back waits for a page the scroll asked for this often: short
    /// enough to start the moment that page is in, long enough to cost nothing while it waits.
    public static let messagesSearchWaitStep: Duration = .milliseconds(50)
    /// A draft is written this long after the last keystroke, not on every one.
    public static let messagesDraftSaveDelay: Duration = .milliseconds(400)
    /// A link must sit unchanged in the composer this long before its card is built: no fetch
    /// for half-typed addresses.
    public static let messagesLinkSettle: Duration = .milliseconds(350)
    /// Send, tapped while a link's card is still being read, waits this long for it and then
    /// sends what is ready. 1.5 s is the card build's own budget for its text (plan §14) and the
    /// longest a tap on Send can go unanswered without reading as stuck; a slow site never
    /// holds a message longer (owner, 2026-12-07).
    public static let messagesCardSendWait: Duration = .milliseconds(1500)
    /// A link shared from another app: the Share extension reads its card within this long (it
    /// starts while the person picks, so Send rarely waits), and so does the app for a record it
    /// sends later. Longer than the composer's Send wait: the
    /// share's title and picture from the other app fill a card the page did not give in time.
    public static let messagesShareCardWait: Double = 4
    /// The quick reactions in a message's menu (`messages.md` §5: "six quick ones").
    /// They are the row's defaults: a new account starts with them, and they give way, one slot
    /// at a time from the right, to the emoji the person reacts with (`ReactionUses.quickRow`).
    public static let messagesQuickReactions = ["❤️", "👍", "👎", "😂", "‼️", "❓"]
    /// The quick row's rule (any-emoji-reactions, owner 2026-12-19: "a default few ... and replace
    /// as users get usages"). The row always holds `messagesQuickReactions.count` emoji, then the
    /// emoji button. Each emoji scores the sum of its recent uses, each worth 1 when new and half
    /// that every `messagesReactionHalfLife` (frecency: what the person uses often and lately,
    /// as the system keyboard's Frequently Used and Firefox's address bar rank). A default also
    /// scores `messagesReactionDefaultWeight`, less `messagesReactionDefaultStep` for each place
    /// to its right, so the rightmost default (❓) gives way first and one fresh use is enough to
    /// take its slot. The six best stay; a default that stays keeps its own slot and a newcomer
    /// takes the slot of the default it beat, the best newcomer the leftmost free slot. So the
    /// row changes only between opens, a slot at a time, and never reorders what stays.
    /// 14 days: one use stays 16 days (0.5^(17/14) = 0.43, below ❓'s 0.45, on the 17th); daily use
    /// keeps an emoji for good; a phase of a week fades within a month.
    public static let messagesReactionHalfLife: Double = 14 * 24 * 3600
    /// The message menu's quick reactions at most: five, then the emoji button, in the six slots the menu
    /// held before (UIKit's menu is about 250 pt wide; a seventh was cut off, first capture
    /// 2026-12-19). The same rule as the six, with the six's lowest-ranked left out (❓ at first).
    public static let messagesMenuQuickReactions = 5
    /// A default's head start: under one fresh use (1), so a single reaction with a new emoji
    /// enters the row, as iMessage's suggestions take the emoji used last.
    public static let messagesReactionDefaultWeight: Double = 0.5
    /// How much less each default to the right starts with: below any one use's decay between
    /// two reactions, so it only breaks ties among unused defaults.
    public static let messagesReactionDefaultStep: Double = 0.01
    /// The uses kept per emoji (the newest): eight recent uses rank daily favourites above a
    /// one-off, and an emoji used more often than that scores the same as one used eight times
    /// lately. Kept in the account's settings record (`reaction_uses`, protocol §9B).
    public static let messagesReactionUsesPerEmoji = 8
    /// The emoji kept in the record, those used last: four rows' worth, more than any row
    /// needs, and about 2.5 KB of the record's 64 KB at most.
    public static let messagesReactionEmojiKept = 24
    /// A message menu's quick reactions stay in one row, the emoji button always last (lead,
    /// any-emoji-reactions 2026-12-19; they wrapped into two rows of three in the Duo's side pane):
    /// as many as fit the menu's width, up to `messagesMenuQuickReactions`. UIKit's menu is at
    /// most `messagesMenuMaxWidth` wide and narrower in a narrow pane (its side margins,
    /// `messagesMenuSideMargin`), and a small palette element takes `messagesMenuPaletteSlot`
    /// inside the palette's insets (`messagesMenuPaletteInset`), measured on the iPhone 17 and the
    /// Duo's side pane.
    public static func messagesMenuReactionCount(width: Double) -> Int {
        let menu = min(messagesMenuMaxWidth, width - 2 * messagesMenuSideMargin)
        let slots = Int(((menu - 2 * messagesMenuPaletteInset) / messagesMenuPaletteSlot).rounded(.down))
        return max(1, min(messagesMenuQuickReactions, slots - 1))
    }
    public static let messagesMenuMaxWidth: Double = 250
    public static let messagesMenuSideMargin: Double = 16
    public static let messagesMenuPaletteInset: Double = 8
    public static let messagesMenuPaletteSlot: Double = 38
    /// How often the Messages list looks again at an order that waits for the person's hands
    /// (a finger resting on the list ends with no scroll callback): a third of a second, soon
    /// enough that the move reads as an answer to letting go, rare enough to cost nothing.
    public static let messagesReorderRecheck: TimeInterval = 0.33
    /// How many conversations may be pinned (`messages.md` §5).
    public static let messagesMaxPinned = 9
    /// How long the pinned grid keeps the order a drop made over a model that still shows the old
    /// one (seconds). The move reaches the store and comes back within a frame or two; a list
    /// published in between must not put the tiles back and forth. Past this the model's order is
    /// the truth again (a move the account refused, such as one made while signed out).
    public static let messagesPinMoveHold: Double = 2
    /// A pinned chat's tile under a finger: dimmed as a press. Undimmed again once the hold lifts
    /// its face (the menu, a drag), so the face carried is the face that lands.
    public static let messagesPinnedPressAlpha: CGFloat = 0.55
    /// A carried pinned face's size against its resting size: up enough to read as lifted off the
    /// grid under the finger, as the menu lifted it, not so much that it covers its neighbours.
    public static let messagesPinCarryScale: CGFloat = 1.1
    /// The carried face's shadow (opacity, blur radius and drop, points): a soft lift off the
    /// paper, as a dragged item's, gone when it lands.
    public static let messagesPinCarryShadowOpacity: Float = 0.22
    public static let messagesPinCarryShadowRadius: CGFloat = 10
    public static let messagesPinCarryShadowOffset: CGFloat = 6
    /// An avatar up to this wide (points) is a row's: its photo is decoded at
    /// `messagesRowAvatarPixels`; a wider one (a pinned face, Info's header) at the photo's own
    /// size (`profilePhotoSide`). Two sizes cover every place.
    public static let messagesRowAvatarMaxSide: CGFloat = 48
    /// A row's avatar photo, in pixels: 48 points at 3x.
    public static let messagesRowAvatarPixels = 144
    /// The most a conversation's window holds, in stored rows, however far up its screens read
    /// (lead, 2026-12-11, class C of chat-send-scroll). Screens on one chat share one window, so
    /// this bounds the chat whatever the number of windows: 6,000 messages are about 10-25 MB with
    /// their bubbles' rows, and 100 pages of scrolling back, past which search finds a message
    /// faster. At the cap with messages still coming, the oldest goes and a screen reading there
    /// sees its top rows leave, as when any window slides.
    public static let messagesThreadCap = 6000
    /// How many times a read is made again, a page larger each time, when a message a screen
    /// shows slid out of it (messages came in meanwhile): past that, the screen's anchor gives
    /// way to the oldest message read, so a burst never keeps the window reading.
    public static let messagesLeaseRereads = 2
    /// How many newest messages the first rows measure on the main thread when a conversation
    /// opens (`messages.md` §8: "windows of about 200 messages"), so a chat never opens blank;
    /// longer histories measure whole off the main thread right after.
    public static let messagesMeasureWindow = 200
    /// Largest history whose arrivals measure on the main thread (lead, 2026-12-13: <= 4 ms on
    /// test Mac 1; mac1 at 9141cbd53, on vs off: 10: 5.39/2.74, 60: 5.44/3.04, 180: 9.46/3.63 ms),
    /// so every arrival measures off the main thread; the first rows on open still measure on it,
    /// `messagesMeasureWindow`.
    public static let messagesMeasureOnMainLimit = 0
    /// Most messages in the trailing suffix measured on the main thread when the user sends
    /// (`ConversationViewController.measureSendTail`), so the user's own bubble shows in the same
    /// frame at any history size while keeping main-thread work bounded and flat in history size
    /// (lead, 2026-12-13). Twelve covers a send (or a full attachment batch), the last shown
    /// message (and any nearby own footer that clears), and one message of grouping/separator
    /// context before them.
    public static let messagesSendTailLimit = 12
    /// A tap on a quote of a message older than what is loaded reads back this many pages
    /// (`MessagesThread.pageSize` each, about 600 messages) looking for it before it says the
    /// original is not available: weeks of a busy chat, without reading a whole history.
    public static let messagesQuoteSearchPages = 10
    /// Review under "Not delivered to Leo" reads back this many pages (about 6,000 messages) for
    /// the key change row that holds the message (review N6). Unlike a quote, the row must be
    /// found, or Accept is nowhere on screen. Further back than this (months of a busy chat
    /// without an Accept), one line says to scroll up for it.
    public static let messagesKeyChangeSearchPages = 100
    /// Older messages are asked for when the top of the history is this close.
    public static let messagesLoadEarlierDistance = 800.0
    /// Decoded card pictures kept in memory, in bytes: about a screen and a half of cards at 3x.
    /// The rest decode again when scrolled back to (off the main thread).
    public static let messagesPictureCacheBytes = 48 * 1024 * 1024
    /// Decoded avatars kept in memory: a long list's rows and a few headers (about 8 MB at
    /// row size). The rest decode again when they show (off the main thread).
    public static let messagesAvatarCacheCount = 120
    /// Plain Team's picture is the app icon (owner, 2026-12-16), drawn as an icon: a rounded
    /// square with continuous corners at this share of its side, the corner Settings > App Icon
    /// gives its 48 pt tiles (11 pt) and close to the Home Screen's. A circle would cut the icon's
    /// corners and read as a person's photo; the square says "Plain itself" beside friends' round
    /// faces, in the same frame, so rows stay lined up.
    public static let plainTeamAvatarCornerShare = 11.0 / 48.0
    /// Send in Plain says "Sent" once its messages have left; this long without that (no
    /// network), it says "Waiting to send" instead. A send online takes well under a second.
    public static let messagesSendConfirmWait: Duration = .seconds(4)
    /// After Retry, how long "Sending…" shows at the least before a message still "Not sent" is
    /// shown as failed again ("Couldn't send · Try Again"). A refusal on the phone comes back
    /// within milliseconds; this keeps "Sending…" readable, never a flicker, and never leaves the
    /// tap without an answer (owner 2026-12-07). A send that goes shows Sent at once.
    public static let messagesRetrySettle: Double = 1.2
    /// Between a footer's clock ("Sends when Ana accepts") and its words: a caption's word space,
    /// so the clock reads as the line's first word, not a mark beside it.
    public static let messagesFooterGlyphGap: Double = 3
    /// The page sheet's Send row shows this many recent people (placement, "up to four").
    public static let messagesSendRowPeople = 4
    /// A key change row's card ("Ana's identity changed." with Accept) on a wide screen: about a
    /// phone's width, so its two lines and buttons stay together in the middle of the column.
    public static let messagesKeyChangeMaxWidth = 360.0
    /// Info opens at full height in a window shorter than this, in points: half of a short window
    /// (the iPhone SE, the Duo's two screens) held only the avatar, with the group's name and its
    /// members under the fold (final batch, 2026-12-06). Taller windows open it at half height,
    /// where the name and the first rows show, and it can be pulled up.
    public static let messagesInfoTallBelowHeight = 800.0
}

/// Photos, videos and files in a conversation (media-ui lane, owner 2026-12-07: "see how iOS
/// stacks multiple and how previews look"). Sizes are points.
extension FixedChoices {
    /// One photo's bubble: at most this wide (a phone's bubble width caps it first) and this
    /// tall; a tall photo narrows to keep its shape, never under `messagesMediaMinWidth`.
    public static let messagesMediaMaxWidth = 260.0
    public static let messagesMediaMaxHeight = 320.0
    public static let messagesMediaMinWidth = 140.0
    /// Shapes a photo's bubble keeps, width over height: past these it crops (a panorama, a
    /// screenshot of a long page), as Messages does.
    public static let messagesMediaAspects: ClosedRange<Double> = 0.5...2.0
    /// Two or more photos stack as cards, Messages' way since iOS 17: the stack's box, and how
    /// far the cards behind turn and peek out, so it reads as a pile at a glance.
    public static let messagesStackWidth = 220.0
    public static let messagesStackHeight = 250.0
    public static let messagesStackTurn = 4.0
    /// A sideways swipe of this many points on the stack's top card sends it to the back
    /// (or a flick faster than `messagesStackFlick` points a second).
    public static let messagesStackSwipe = 60.0
    public static let messagesStackFlick = 400.0
    /// The stack opened as a grid: two columns, the gap between tiles.
    public static let messagesGridColumns = 2
    public static let messagesGridGap = 3.0
    /// A file's bubble: at most this wide; its icon's side.
    public static let messagesFileMaxWidth = 280.0
    public static let messagesFileIcon = 40.0
    /// The × that cancels a send, in the top left corner of the user's own photo or video: a small
    /// disc, dark enough to read on a white picture, so the picture plays from its middle while
    /// the bar under it fills (owner, 2026-12-22).
    public static let messagesSendingCancel = 24.0
    /// The darkness of that disc, and of the play sign's on every video: sent, received and picked.
    /// At 0.38 the play sign was lost on a busy picture (2026-12-24).
    public static let messagesSendingCancelShade = 0.55
    /// How often, 0.1 s apart, a video that would not open looks for its file's new place before
    /// the viewer says so: the model has it well within a second of the move.
    public static let messagesViewerFileTries = 20
    /// A playing video's controls leave this long after the last touch, in seconds.
    public static let messagesVideoControlsStay = 3.0
    /// A double tap on a playing video's side, and VoiceOver's step on its time line, in seconds.
    public static let messagesVideoSkip = 10.0
    /// The video row at its widest: past this a time line on a wide screen is a long reach.
    public static let messagesVideoRowWidth = 520.0
    /// The composer's tray: a file's row, in points.
    public static let messagesTrayFile = 64.0
    /// A picked photo or video in the tray: this high, as wide as its shape makes it within these
    /// widths, so the picture is worth looking at, and its × and its play sign are each easy to hit
    /// (owner, 2026-12-23). An upright one stays upright; a panorama leaves room for the next.
    public static let messagesTrayHeight = 112.0
    public static let messagesTrayWidths = 84.0...150.0
    /// Where the chat has little room the tile goes down to this. The narrowest still
    /// keeps the ×'s 44 pt target off the play sign's middle.
    public static let messagesTrayShortHeight = 72.0
    public static let messagesTrayShortWidths = 76.0...112.0
    /// Lower still where the field would not fit under it: an iPhone 17 on its side has 120 pt from
    /// the header to the keyboard (measured 2026-12-23).
    public static let messagesTrayLeast = 40.0
    /// Under this height a tile has its low face (the lead, 2026-12-23): play at the leading end and
    /// × at the other, both in the middle of the height, and no length. ×, play and the length
    /// already nearly touch at 72 pt.
    public static let messagesTrayLowFace = 56.0
    /// The low tile's widths. The narrowest keeps its middle out of the ×'s 44 pt, so a tap there,
    /// VoiceOver's too, opens it.
    public static let messagesTrayLowWidths = 96.0...112.0
    /// The play sign's disc on a low tile, and from its leading edge.
    public static let messagesTrayLowPlay = 28.0
    /// From 112 down to 72 pt the height follows the room from the header's foot to the composer's, less
    /// the field's row and two messages of one line: these points, and this many lines of text.
    /// The closed Duo upright has 316 pt with the keyboard up and keeps the full tile, with over
    /// three lines of the chat above it (measured 2026-12-23).
    public static let messagesTrayLeaves = 96.0
    public static let messagesTrayLeavesLines = 2.5
    /// The play sign's disc on a picked video: as dark as the ×'s (`messagesSendingCancelShade`) and
    /// a size over its 24 pt, so the two read as one family and Play as the main one, on a busy
    /// picture and on a white one (2026-12-23). A share of the tile's width, as on a bubble, came
    /// out at 30 pt and too light to see.
    public static let messagesTrayPlay = 34.0
    /// A picked item's small picture, in pixels on its long side: the widest tile at 3x.
    public static let messagesTrayPixels = 450
    /// Decoded media pictures kept in memory (bubbles and grid tiles), in bytes: two screens of
    /// photos at 3x. The rest decode again off the main thread when scrolled back to.
    public static let messagesMediaCacheBytes = 64 * 1024 * 1024
    /// A bubble's picture is decoded at most this many pixels on its long side: a 260 pt bubble
    /// at 3x. The viewer decodes the full file itself.
    public static let messagesMediaBubblePixels = 800
    /// The viewer's swipe down: past this share of the screen's height, or faster than
    /// `messagesViewerDismissFlick` points a second, it closes; the picture shrinks to at most
    /// this scale as it is pulled (ui-motion §4.1, rule 7).
    public static let messagesViewerDismissShare = 0.28
    public static let messagesViewerDismissFlick = 500.0
    public static let messagesViewerMinScale = 0.8
    /// The viewer's deepest zoom, and a double tap's.
    public static let messagesViewerMaxZoom = 4.0
    public static let messagesViewerDoubleTapZoom = 2.5
    /// A typing bubble that ends holds its place this long for its person's message: the signal
    /// and the message come one after the other, and the bubble turns into the message instead
    /// of closing its room and opening it again. Under a third of a second, so a bubble that
    /// ends with no message (the field cleared) still leaves as it should.
    public static let messagesTypingHandoff = 0.3
    /// A group's typing bubble shows at most this many faces beside it: three read at a glance,
    /// and more would push the bubble across the screen.
    public static let messagesTypingFaces = 3
}
