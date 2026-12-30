import Foundation

// Countdowns on messages. The protocol's own bounds (60 s to 4 h, +5 min three times, 4 an hour per
// chat) are `MessagesRules` in MessagesCore. The cap of 4 an hour stays although only one runs per
// chat: without it, Cancel then start again would push a new Live Activity card to every member
// each time.
extension FixedChoices {
    /// The times offered when Send is held or under + › Countdown: game nights are minutes away. No
    /// custom time and no date picker.
    public static let messagesCountdownPresets: [Int] = [300, 600, 1200, 1800, 3600]
    /// "Now" becomes the quiet record 15 minutes after zero (§4.1), long enough to see who came.
    public static let messagesCountdownSettle = 15 * 60
    /// A card's longest life, from its start: a Live Activity's 8 hours (server `countdowns.Life`).
    /// A record with no end of its own (written before ends were kept) is over after this.
    public static let messagesCountdownCardLife = 8 * 60 * 60
    /// One +5 Min (server `countdowns.ExtendStep`): an extension push moves a record's end by it.
    public static let messagesCountdownExtendStep = 300
    /// The +5s one countdown takes (server `countdowns.MaxExtensions`).
    public static let messagesCountdownMaxExtensions = 3
    /// The ring's line, as a share of its side: thin, the bubble's text leads (§4.1).
    public static let messagesCountdownRingLine = 0.14
    /// How many frames a second the ring's fill may ask for: it moves a fraction of a point a
    /// second, so the picture is the same as at the full rate and the screen may rest.
    public static let messagesCountdownRingRate = (minimum: 8, maximum: 15)
    /// The most characters of a countdown's message the Live Activity shows: one line of the
    /// expanded Dynamic Island's title on the narrowest iPhone. A longer message is shortened on
    /// the device, or cut at a word.
    public static let messagesCountdownCardLabelMax = 32
    /// The on-device model's answer cap for that short text: 32 characters are about 8 to 12
    /// tokens in the languages Plain ships; 24 leaves room without letting it ramble.
    public static let messagesCountdownShortenTokens = 24
    /// A Live Activity answer button sinks to this at touch-down, before the answer's own slower
    /// change: it reads as a press on a 36 pt capsule without the row shifting.
    public static let messagesCountdownCardPressScale = 0.94
    /// How long that press takes to show: the system's own quick press.
    public static let messagesCountdownCardPressSeconds = 0.15
    /// An answer waiting for Plain: the tapped answer's bar fills over this many seconds by itself,
    /// since a Live Activity draws nothing new between updates. An answer usually settles in 1 to 3
    /// s; 6 s keeps the bar moving the whole time without filling first.
    public static let messagesCountdownAnswerPendingSeconds = 6.0
    /// How long a refused answer shows its Coral mark before the card goes back to how it was: long
    /// enough to be seen on a glance at the Lock Screen, short of reading as a lasting state.
    public static let messagesCountdownAnswerFailedSeconds = 2.5
    /// In the chat: an answer the bubble has not shown after this long goes back with the failed
    /// cue.
    public static let messagesCountdownAnswerPendingLimit = 8.0
    /// The first countdown a person can answer: one sweep of light crosses its three buttons once,
    /// slow enough to follow with the eye, so it reads as "these are for you" and never as loading.
    public static let messagesCountdownIntroSweepSeconds = 0.9
    public static let messagesCountdownIntroSweepDelay = 0.5
    /// What the one-time moment is remembered as, in the account's settings record (`taught`):
    /// once per account, on every phone of it.
    public static let messagesCountdownIntroTopic = "countdown-answers"
    /// While the line may show, how often a chat asks again whether the account has had it (another
    /// phone may have): 30 s, a store read, never a network call.
    public static let messagesCountdownIntroRecheck: TimeInterval = 30
    /// The Lock Screen card's ring, which holds the sender's photo: large enough that the photo is
    /// a face at a glance and the ring still reads as the time going.
    public static let messagesCountdownCardRingSide = 48.0
    /// The expanded Dynamic Island's ring: 44 pt, the most its leading region gives without
    /// pushing the name and message into fewer characters.
    public static let messagesCountdownCardIslandRingSide = 44.0
    /// The compact and minimal island's ring: 24 pt, the region's own height less its margins;
    /// the photo inside it is 16 pt, the smallest a face still reads as a person.
    public static let messagesCountdownCardCompactRingSide = 24.0
    /// The ring's line on the card, points: 3 pt reads on the Lock Screen and the island alike;
    /// 2 pt on the compact ring, where 3 would cover a third of the photo.
    public static let messagesCountdownCardRingLine = 3.0
    public static let messagesCountdownCardCompactRingLine = 2.0
    /// The gap between the ring and the photo inside it: 1.5 pt keeps the photo off the moving
    /// line, so the ring still reads as progress, not a frame.
    public static let messagesCountdownCardPhotoGap = 1.5
    /// The card's outline, points: the address bar's focus rim, so the two read as one mark.
    public static let messagesCountdownCardOutlineLine = 2.0
    /// The card's photo, a square thumbnail in the App Group: the 39 pt it is drawn at, at 3x,
    /// rounded up. Nothing larger: ActivityKit may refuse a Live Activity whose image is bigger
    /// than its presentation, and the widget's process has little memory.
    public static let messagesCountdownCardPhotoPixels = 120
    /// The thumbnail's JPEG quality: 0.8 keeps a face clean at 120 px in about 5 KB.
    public static let messagesCountdownCardPhotoQuality = 0.8
    /// A group's name after the sender's on the card's first line, only when both fit in this many
    /// characters: one headline line of the narrowest Lock Screen card, and fewer on the island.
    /// Counted, not measured: a measuring layout can draw a blank card on a device.
    public static let messagesCountdownCardGroupLineChars = 30
    public static let messagesCountdownCardIslandGroupLineChars = 22
}
