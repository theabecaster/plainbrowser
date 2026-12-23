import Foundation

// The card for a message that arrives while Plain is in front (docs/research/in-app-notices.md).
extension FixedChoices {
    /// How long the card stays: a name and a short line are read in about 4 s (a toast's time).
    public static let inAppNoticeDuration: TimeInterval = 4
    /// A second line of words gets 2 s more.
    public static let inAppNoticeLongDuration: TimeInterval = 6
    /// Words past this many characters take the second line on a phone.
    public static let inAppNoticeLongText = 40
    /// With VoiceOver on, time to hear the announcement and move to the card.
    public static let inAppNoticeVoiceOverDuration: TimeInterval = 12
    /// With another chat waiting, the card gives way after this: long enough to read a name.
    public static let inAppNoticeMinimum: TimeInterval = 2.5
    /// The next chat's sticker waits for the last corner of the one before it, at most this long:
    /// with the look that finds it free, a message is never held a second by a falling one.
    public static let inAppNoticeNextWait: TimeInterval = 0.7
    /// Chats that may wait behind the card. More than two would keep the top of the page busy for
    /// half a minute; the unread mark has the rest.
    public static let inAppNoticeWaiting = 2
    /// How long a card waits for the caret to leave its place before the unread mark is enough.
    public static let inAppNoticeTypingWait: TimeInterval = 20
    /// How often the card looks at the screen under it, only while one is up or waiting.
    public static let inAppNoticeCheck: TimeInterval = 0.25
    /// How long an unopened push waits for the app to have its message.
    public static let inAppNoticeMessageWait: TimeInterval = 2
    /// How long its message is followed after that, for its late words, a read or an unsend: as
    /// long as one that waited for its turn or the caret can be up.
    public static let inAppNoticeFollowed: TimeInterval = 40
    /// The widest the card gets: a phone's width, so it reads the same on an iPad.
    public static let inAppNoticeMaxWidth: Double = 420
    /// The first notice waits this long for the sticker's pipelines, out of sight: a second's
    /// delay is not seen. Past it, the same sticker shows as a still view.
    public static let inAppNoticeKitWait: TimeInterval = 2
    /// And each one this long for its words to be on their paper.
    public static let inAppNoticePictureWait: TimeInterval = 1
    /// The sticker's first edge touching the page, soft: a thumb on paper, firm but not a click.
    public static let inAppNoticeStickerTouch: Double = 0.8
    /// Its last corner sticking, rigid: lighter and crisper, so the two read as one press.
    public static let inAppNoticeStickerEdge: Double = 0.45
}
