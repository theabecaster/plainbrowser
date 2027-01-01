import Foundation

/// What the Messages interface decides. Sizes are points.
extension FixedChoices {
    /// A bubble takes at most this share of the conversation's width: lines stay a comfortable
    /// length and the side a message is on reads at a glance.
    public static let messagesBubbleWidthShare = 0.76
    /// A bubble never grows wider than this on a wide screen: a line of text past about 60
    /// characters is hard to read.
    public static let messagesBubbleMaxWidth = 420.0
    /// A card's width on wide screens: a post reads at the size it has in a phone's conversation.
    public static let messagesCardMaxWidth = 300.0
    /// A card's picture is never taller than this: a tall video narrows its card instead, so one
    /// post does not take the whole conversation.
    public static let messagesCardPictureMaxHeight = 340.0
    /// A profile's picture on its card (a person's or a page's address, not a post): a small square
    /// beside the words, so a face does not take the room a post's picture does.
    public static let messagesCardProfilePictureSide = 64.0
    /// A friend request's card picture in Add Friends is a preview beside other rows, so the
    /// request's Accept and the next request stay near.
    public static let messagesRequestCardPictureMaxHeight = 220.0
    /// The conversation's column on a wide screen: messages and the composer share its edges,
    /// centered, so neither side's messages sit a screen away from the other's.
    public static let messagesColumnMaxWidth = 680.0
    /// The bubble's corner. Rounder than Plain's controls (6 to 10 pt): the shape says "a message",
    /// not "a button".
    public static let messagesBubbleRadius = 18.0
    /// Messages from one person less than this apart read as one run: one name, one tail of
    /// space, one time.
    public static let messagesGroupingSeconds = 120.0
    /// Past this long with no message, the next one gets a time line above it, as a day does.
    public static let messagesTimeBreakSeconds = 3600.0
    /// The composer grows to this many lines, then scrolls.
    public static let messagesComposerMaxLines = 5
    /// The composer shows how many characters are left once this few remain of the 4,000 a message
    /// holds (protocol §9): early enough to trim before Send turns off.
    public static let messagesComposerCountdownFrom = 200
    /// A swipe on a bubble arms Reply after this travel; it follows the finger at half speed past it.
    public static let messagesReplySwipeArm = 56.0
    /// A reply swipe begins only when the finger comes down on the message itself (bubble, card,
    /// photos, quote), grown by this much on every side: the empty row beside it stays Back's.
    public static let messagesReplySwipeSlop = 4.0
    /// From the press that lifts a message until its menu has closed, no row of the conversation
    /// comes or goes, so the message lands in the row it left. Should the system never report the
    /// close over, the rows that waited show this long after it began.
    public static let messagesMenuRowsHold: TimeInterval = 3
    /// A press let go before its menu shows is never reported: the rows stop waiting this long
    /// after the press began, unless the menu is up by then (it shows about 0.5 s into a press).
    public static let messagesMenuPressWait: TimeInterval = 1.5
    /// How far the conversation slides to show its times.
    public static let messagesTimestampReveal = 64.0
    /// Jump to Latest shows once the newest message is further below than this.
    public static let messagesJumpThreshold = 320.0
    /// A scroll that comes to rest this close to the newest message leaves the conversation
    /// following it. About a line and its footer: a finger that stops a hair short of the end still
    /// follows, and a person reading the message before the last does not have it pulled away.
    public static let messagesFollowDistance = 60.0
    /// Upward movement during a drag up to this many points counts as a still press, so the chat
    /// keeps following: a resting thumb jitters a few points. Past this the history rests where
    /// they let go, even within `messagesFollowDistance` of the end.
    public static let messagesDragSlop = 8.0
    /// The @ suggestions order members by who wrote last among this many of the newest messages, so
    /// a member who never wrote does not make the whole history be walked on every message that
    /// comes in.
    public static let messagesMentionRecentMessages = 120
    /// A long history let go of is held this long on a background task before its last reference
    /// goes, so the main thread's own reference goes first and freeing thousands of rows never
    /// lands on it.
    public static let messagesRetireDelay: Duration = .milliseconds(250)
    /// How often a quote looked for further back checks whether the page the scroll asked for is
    /// in.
    public static let messagesSearchWaitStep: Duration = .milliseconds(50)
    /// A draft is written this long after the last keystroke, not on every one.
    public static let messagesDraftSaveDelay: Duration = .milliseconds(400)
    /// A link must sit unchanged in the composer this long before its card is built: no fetch
    /// for half-typed addresses.
    public static let messagesLinkSettle: Duration = .milliseconds(350)
    /// Send, tapped while a link's card is still being read, waits this long for it and then sends
    /// what is ready: the longest a tap on Send can go unanswered without reading as stuck.
    public static let messagesCardSendWait: Duration = .milliseconds(1500)
    /// A link shared from another app: the Share extension reads its card within this long, and so
    /// does the app for a record it sends later. Longer than the composer's Send wait, since the
    /// reading starts while the person picks; the share's own title and picture fill a card that
    /// did not come in time.
    public static let messagesShareCardWait: Double = 4
    /// The quick row's defaults: they give way, one slot at a time from the right, to the emoji the
    /// person reacts with (`ReactionUses.quickRow`).
    public static let messagesQuickReactions = ["❤️", "👍", "👎", "😂", "‼️", "❓"]
    /// The quick row's rule. The row holds `messagesQuickReactions.count` emoji, then the emoji
    /// button. An emoji scores the sum of its recent uses, each worth 1 when new and half that
    /// every half-life. A default also scores `messagesReactionDefaultWeight`, less
    /// `messagesReactionDefaultStep` for each place to its right. The best stay: a default that
    /// stays keeps its slot, and the best newcomer takes the leftmost free one, so the row never
    /// reorders what stays.
    ///
    /// With 14 days one use keeps its slot for 16, and daily use keeps an emoji for good.
    public static let messagesReactionHalfLife: Double = 14 * 24 * 3600
    /// The message menu's quick reactions at most: five, then the emoji button. UIKit's menu is
    /// about 250 pt wide and cuts a seventh slot off. The same rule as the six, with the
    /// lowest-ranked left out.
    public static let messagesMenuQuickReactions = 5
    /// A default's head start: under one fresh use (1), so a single reaction with a new emoji
    /// enters the row.
    public static let messagesReactionDefaultWeight: Double = 0.5
    /// How much less each default to the right starts with: small enough that it only breaks ties
    /// among unused defaults.
    public static let messagesReactionDefaultStep: Double = 0.01
    /// The uses kept per emoji (the newest), in the account's settings record (`reaction_uses`,
    /// protocol §9B): enough to rank daily favourites above a one-off.
    public static let messagesReactionUsesPerEmoji = 8
    /// The emoji kept in the record, those used last: about 2.5 KB of the record's 64 KB at most.
    public static let messagesReactionEmojiKept = 24
    /// A message menu's quick reactions stay in one row, the emoji button always last: as many as
    /// fit the menu's width, up to `messagesMenuQuickReactions`. UIKit's menu is at most
    /// `messagesMenuMaxWidth` wide and narrower in a narrow pane; its sizes are measured.
    public static func messagesMenuReactionCount(width: Double) -> Int {
        let menu = min(messagesMenuMaxWidth, width - 2 * messagesMenuSideMargin)
        let slots = Int(((menu - 2 * messagesMenuPaletteInset) / messagesMenuPaletteSlot).rounded(.down))
        return max(1, min(messagesMenuQuickReactions, slots - 1))
    }
    public static let messagesMenuMaxWidth: Double = 250
    public static let messagesMenuSideMargin: Double = 16
    public static let messagesMenuPaletteInset: Double = 8
    public static let messagesMenuPaletteSlot: Double = 38
    /// How often the Messages list looks again at an order that waits for the person's hands: a
    /// finger resting on the list ends with no scroll callback.
    public static let messagesReorderRecheck: TimeInterval = 0.33
    /// How many conversations may be pinned.
    public static let messagesMaxPinned = 9
    /// How long the pinned grid keeps the order a drop made over a model that still shows the old
    /// one (seconds), so a list published in between does not put the tiles back and forth. Past
    /// this the model's order is the truth again (a move the account refused).
    public static let messagesPinMoveHold: Double = 2
    /// A pinned chat's tile under a finger: dimmed as a press, and undimmed once the hold lifts its
    /// face, so the face carried is the face that lands.
    public static let messagesPinnedPressAlpha: CGFloat = 0.55
    /// A carried pinned face's size against its resting size: lifted off the grid, without covering
    /// its neighbours.
    public static let messagesPinCarryScale: CGFloat = 1.1
    /// The carried face's shadow: opacity, blur radius and drop (points).
    public static let messagesPinCarryShadowOpacity: Float = 0.22
    public static let messagesPinCarryShadowRadius: CGFloat = 10
    public static let messagesPinCarryShadowOffset: CGFloat = 6
    /// An avatar up to this wide (points) is a row's, decoded at `messagesRowAvatarPixels`; a wider
    /// one is decoded at the photo's own size (`profilePhotoSide`).
    public static let messagesRowAvatarMaxSide: CGFloat = 48
    /// A row's avatar photo, in pixels: 48 points at 3x.
    public static let messagesRowAvatarPixels = 144
    /// The most a conversation's window holds, in stored rows, however far up its screens read:
    /// about 10 to 25 MB with their bubbles' rows, and 100 pages of scrolling back. Screens on one
    /// chat share one window. At the cap the oldest rows go as new messages come.
    public static let messagesThreadCap = 6000
    /// How many times a read is made again, a page larger each time, when a message a screen shows
    /// slid out of it. Past that the screen's anchor gives way to the oldest message read, so a
    /// burst never keeps the window reading.
    public static let messagesLeaseRereads = 2
    /// How many newest messages the first rows measure on the main thread when a conversation
    /// opens, so a chat never opens blank; the rest of a longer history measures off it right
    /// after.
    public static let messagesMeasureWindow = 200
    /// Largest history whose arrivals measure on the main thread: none, every arrival measures off
    /// it. The first rows on open still measure on it (`messagesMeasureWindow`).
    public static let messagesMeasureOnMainLimit = 0
    /// Most messages at the end of the history measured on the main thread when the user sends
    /// (`ConversationViewController.measureSendTail`), so their bubble shows in the same frame at
    /// any history size. Twelve covers a full attachment batch, the last shown message, and one
    /// message of grouping context before them.
    public static let messagesSendTailLimit = 12
    /// A tap on a quote of a message older than what is loaded reads back this many pages
    /// (`MessagesThread.pageSize` each) before it says the original is not available.
    public static let messagesQuoteSearchPages = 10
    /// Review under "Not delivered to Leo" reads back this many pages for the key change row that
    /// holds the message: unlike a quote, the row must be found, or Accept is nowhere on screen.
    /// Further back than this, one line says to scroll up for it.
    public static let messagesKeyChangeSearchPages = 100
    /// Older messages are asked for when the top of the history is this close.
    public static let messagesLoadEarlierDistance = 800.0
    /// Decoded card pictures kept in memory, in bytes: about a screen and a half of cards at 3x.
    public static let messagesPictureCacheBytes = 48 * 1024 * 1024
    /// Decoded avatars kept in memory: a long list's rows and a few headers (about 8 MB at row
    /// size).
    public static let messagesAvatarCacheCount = 120
    /// Plain Team's picture is the app icon, drawn as an icon: a rounded square with continuous
    /// corners at this share of its side. A circle would cut the icon's corners and read as a
    /// person's photo.
    public static let plainTeamAvatarCornerShare = 11.0 / 48.0
    /// Send in Plain says "Sent" once its messages have left; this long without that (no network),
    /// it says "Waiting to send" instead.
    public static let messagesSendConfirmWait: Duration = .seconds(4)
    /// After Retry, how long "Sending…" shows at the least before a message is shown as failed
    /// again: a refusal on the phone comes back within milliseconds, and the tap would seem to do
    /// nothing. A send that goes shows Sent at once.
    public static let messagesRetrySettle: Double = 1.2
    /// A reaction shows from the tap until the history holds it. Should the store keep something else (another
    /// phone's newer one), its word shows this long after the write: a read takes milliseconds.
    public static let messagesReactionSettle: Duration = .seconds(2)
    /// Between a footer's clock ("Sends when Ana accepts") and its words: a caption's word space.
    public static let messagesFooterGlyphGap: Double = 3
    /// The page sheet's Send row shows this many recent people.
    public static let messagesSendRowPeople = 4
    /// A key change row's card on a wide screen: about a phone's width, so its two lines and
    /// buttons stay together in the middle of the column.
    public static let messagesKeyChangeMaxWidth = 360.0
    /// Info opens at full height in a window shorter than this, in points: half of a short window
    /// (the iPhone SE, the Duo's two screens) would leave the group's members under the fold.
    public static let messagesInfoTallBelowHeight = 800.0
}

/// Photos, videos and files in a conversation. Sizes are points.
extension FixedChoices {
    /// One photo's bubble: at most this wide (a phone's bubble width caps it first) and this
    /// tall; a tall photo narrows to keep its shape, never under `messagesMediaMinWidth`.
    public static let messagesMediaMaxWidth = 260.0
    public static let messagesMediaMaxHeight = 320.0
    public static let messagesMediaMinWidth = 140.0
    /// Shapes a photo's bubble keeps, width over height; past these it crops (a panorama, a
    /// screenshot of a long page).
    public static let messagesMediaAspects: ClosedRange<Double> = 0.5...2.0
    /// Two or more photos stack as cards: the stack's box, and how far the cards behind turn and
    /// peek out, so it reads as a pile at a glance.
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
    /// The × that cancels a send, in the top left corner of the user's own photo or video: small,
    /// so the picture plays from its middle while the bar under it fills.
    public static let messagesSendingCancel = 24.0
    /// The darkness of that disc, and of the play sign's on every video: lighter, the play sign is
    /// lost on a busy picture.
    public static let messagesSendingCancelShade = 0.55
    /// How often, 0.1 s apart, a video that would not open looks for its file's new place before
    /// the viewer says so.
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
    /// widths, so its × and its play sign are each easy to hit.
    public static let messagesTrayHeight = 112.0
    public static let messagesTrayWidths = 84.0...150.0
    /// Where the chat has little room the tile goes down to this. The narrowest still keeps the ×'s
    /// 44 pt target off the play sign's middle.
    public static let messagesTrayShortHeight = 72.0
    public static let messagesTrayShortWidths = 76.0...112.0
    /// Lower still where the field would not fit under it: an iPhone 17 on its side has 120 pt from
    /// the header to the keyboard.
    public static let messagesTrayLeast = 40.0
    /// Under this height a tile has its low face: play at the leading end, × at the other, both in
    /// the middle of the height, and no length.
    public static let messagesTrayLowFace = 56.0
    /// The low tile's widths. The narrowest keeps its middle out of the ×'s 44 pt, so a tap there,
    /// VoiceOver's too, opens it.
    public static let messagesTrayLowWidths = 96.0...112.0
    /// The play sign's disc on a low tile, and from its leading edge.
    public static let messagesTrayLowPlay = 28.0
    /// From 112 down to 72 pt the height follows the room from the header's foot to the composer's,
    /// less the field's row and two messages of one line: these points, and this many lines of
    /// text.
    public static let messagesTrayLeaves = 96.0
    public static let messagesTrayLeavesLines = 2.5
    /// The play sign's disc on a picked video: as dark as the ×'s (`messagesSendingCancelShade`)
    /// and larger, so Play reads as the main one.
    public static let messagesTrayPlay = 34.0
    /// A picked item's small picture, in pixels on its long side: the widest tile at 3x.
    public static let messagesTrayPixels = 450
    /// Decoded media pictures kept in memory (bubbles and grid tiles), in bytes: two screens of
    /// photos at 3x.
    public static let messagesMediaCacheBytes = 64 * 1024 * 1024
    /// A bubble's picture is decoded at most this many pixels on its long side: a 260 pt bubble
    /// at 3x. The viewer decodes the full file itself.
    public static let messagesMediaBubblePixels = 800
    /// A photo on its way stands on its preview, blurred by these shares of its long side, softest
    /// first, and clears from one to the next as its bytes come. A preview has 32 pixels: at 0.035 its
    /// own pixels just stay out of sight, so nothing clearer is promised.
    public static let messagesSoftShares = [0.1, 0.07, 0.05, 0.035]
    /// Then the photo itself, from the same blur down to sharp, each half the one before: two
    /// neighbours fading over one another read as one blur between them.
    public static let messagesClearShares = [0.035, 0.0175, 0.00875, 0.0044]
    /// How many of its own pixels a blur is wide, which sets how small its picture is. 4 shows no
    /// lattice when it stands enlarged for a minute (114 pixels at most); 2 does for a glimpse.
    public static let messagesSoftTexels = 4.0
    public static let messagesClearTexels = 2.0
    /// A photo here sooner than this after its preview showed only fades in, as one from the disk: an
    /// effect would make a fast link look slow.
    public static let messagesUnblurAfter = 0.5
    /// The blur follows a report over the time the report took to come, within these seconds: never a
    /// step, and never still for long behind a slow one.
    public static let messagesSoftGlide: ClosedRange<Double> = 0.25...1.5
    /// The words under a photo on its way: none in the first second, so a quick one never shows them.
    public static let messagesComingAfter = 1.0
    /// From here a person asks how long: the words say how much is here too.
    public static let messagesComingShareAfter = 10.0
    /// The shares at which the words change.
    public static let messagesComingStages = [1.0 / 3, 2.0 / 3, 0.9]
    /// Long enough to read a line before the next one.
    public static let messagesComingHolds = 1.5
    /// Nothing has come for this long: "Waiting for signal". A phone on a poor cell is often still for
    /// 5 to 10 seconds and goes on; words that came and went with each of those would nag.
    public static let messagesComingSilence = 15.0
    /// The words' ink where the light is, on paper (dark: whole ink), and with Increase Contrast.
    public static let messagesComingLit = 0.34
    public static let messagesComingLitHighContrast = 0.6
    /// The soft pictures kept, in bytes: about a hundred bubbles'.
    public static let messagesSoftCacheBytes = 8 * 1024 * 1024
    /// The viewer's swipe down: past this share of the screen's height, or faster than
    /// `messagesViewerDismissFlick` points a second, it closes; the picture shrinks to at most this
    /// scale as it is pulled.
    public static let messagesViewerDismissShare = 0.28
    public static let messagesViewerDismissFlick = 500.0
    public static let messagesViewerMinScale = 0.8
    /// The viewer's deepest zoom, and a double tap's.
    public static let messagesViewerMaxZoom = 4.0
    public static let messagesViewerDoubleTapZoom = 2.5
    /// A typing bubble that ends holds its place this long for its person's message, and turns into
    /// it instead of closing its room and opening it again.
    public static let messagesTypingHandoff = 0.3
    /// A group's typing bubble shows at most this many faces beside it: more would push the bubble
    /// across the screen.
    public static let messagesTypingFaces = 3
}
