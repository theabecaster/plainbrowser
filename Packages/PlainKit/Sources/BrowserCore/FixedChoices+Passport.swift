import Foundation

// Passport's fixed choices (docs/research/messages-share-profile.md §10, docs/research/share-plain.md,
// docs/messages-auth.md). In a file of its own so the Messages lanes never meet in FixedChoices.swift.
extension FixedChoices {
    // MARK: The code

    /// A fresh sign-in's code alert asked again (a code that didn't match) waits this long after
    /// the last one: the system alert's dismissal takes about 0.3 s, and an alert asked for while
    /// the last is still leaving is not shown.
    public static let passportCodeAskAgainAfter: Duration = .milliseconds(450)

    /// How long a card's one-time number stays live, from the moment it was drawn: long enough
    /// for a slow check, short enough that a posted screenshot soon does nothing.
    public static let metCodeLife: TimeInterval = 600
    /// Live one-time numbers kept at once: few codes are shown in ten minutes, and it bounds memory.
    public static let metCodesMax = 4
    /// The QR's error correction: 25 % recovery for glare and scratched protectors, at version 8.
    public static let qrCorrectionLevel = "Q"
    /// The QR standard's quiet zone, in modules, on every side.
    public static let qrQuietZoneModules = 4
    /// The check after a scan gives up after this long.
    public static let scanCheckTimeout: TimeInterval = 10
    /// Try Again after a failed check, per scanner session: enough for a signal gap, bounded
    /// against the 60-an-hour lookup limit.
    public static let scanRetryMax = 3
    /// "Checking…" shows only when the wait is noticeable.
    public static let slowLineDelay: TimeInterval = 1
    /// A scanner line stays this long: enough to read four words.
    public static let scanLineDuration: TimeInterval = 2
    /// A code is handled again only after it has been out of the viewfinder this long, so a code
    /// dismissed with Done can be scanned again by moving away and back.
    public static let scanRearmDelay: TimeInterval = 0.5
    /// The Passport card's widest: the Duo's outer screen at full width; larger reads as a poster.
    public static let passportCardMaxWidth: Double = 400
    /// The card's shape: ID-1, a bank card's, so it reads as a card to carry.
    public static let passportCardAspect: Double = 1.586

    // MARK: The handle

    /// Resend Code turns on this long after a code is sent: the server's own wait (auth §4A),
    /// long enough for a slow email to arrive first.
    public static let emailResendDelay: TimeInterval = 30
    /// A sign-in code works this long (the server's, auth §4A): a closed Passport reopens on its
    /// code step only within it.
    public static let emailCodeLife: TimeInterval = 600
    /// The new account's card stays on screen this long after its stamp lands, then the sheet
    /// goes on to Messages by itself: the moment is seen, and costs no tap.
    public static let passportPrintHold: TimeInterval = 0.9
    /// The sign-in page scrolls the field that took the keyboard clear of it this long after the
    /// focus moved: the keyboard's own rise (about 0.25 to 0.3 s) is over, so the room it left is
    /// known and the scroll runs once, not against the rise.
    public static let passportKeyboardSettle: TimeInterval = 0.3

    /// A handle's length (docs/messages-auth.md §6.4, rule 1).
    public static let handleLength = 3...20
    /// The handle field asks the server this long after the last keystroke: one request per
    /// pause, not per letter (the server allows 30 checks a minute).
    public static let handleCheckDelay: TimeInterval = 0.35

    // MARK: Invites and sharing

    /// Share Plain's link: one fixed address on Plain's own host; the server sends it on to
    /// TestFlight or the App Store, so the app never names the destination.
    public static func sharePlainURL(webHost: String) -> URL { URL(string: "https://\(webHost)/get")! }

    // MARK: Hosts (docs/messages-auth.md §3)

    /// The link scheme of Plain Dev. A build with this scheme talks to the `dev` service; every
    /// other build to `prod`. The scheme follows the bundle suffix, so no runtime switch exists.
    public static let messagesDevScheme = "plainbrowser.dev"
    public static let messagesDevWebHost = "dev.plainbrowser.com"
    public static let messagesProdWebHost = "plainbrowser.com"

    // MARK: The print

    /// The Passport's print, once after sign-up: the card rises, the handle types itself, the
    /// stamp lands. Short enough to watch, and a tap ends it at its end state.
    public static let passportPrintRise: TimeInterval = 0.5
    /// A new account's card waits this long after the username field opens before it shows, so
    /// it arrives once the keyboard has risen (a keyboard's rise is about 0.35 s) and only where
    /// it still fits: never for a moment only to step aside (owner, 2026-12-08).
    public static let passportCardSettle: TimeInterval = 0.45
    /// The longest the sign-in page stays blank for the keyboard when a new account's profile
    /// replaces the start (`PassportSignUpView.cross`): about a keyboard's rise; past it the page
    /// comes anyway (a hardware keyboard raises none).
    public static let passportKeyboardWait: TimeInterval = 0.6
    public static let passportPrintLetter: TimeInterval = 0.07
    public static let passportPrintStampDelay: TimeInterval = 0.25
    /// How long a sign-in tapped in the intro waits for the engine's first Keychain read
    /// (seconds). The read takes well under a second; past this the Keychain is not answering
    /// (locked, restoring) and the step says Messages can't be reached.
    public static let passportSessionWait = 5
    /// Start Fresh tapped on the Messages list opens the Passport with its confirmation up. The
    /// confirmation waits this long after the Passport's home appears: a dialog asked for while
    /// the sheet is still arriving is dropped by the system, and one that lands a beat after the
    /// sheet reads as its answer rather than a second thing at once.
    public static let passportStartFreshAskDelay: TimeInterval = 0.6
    /// From this accessibility text size (1 to 5) Sign Out's and Delete Account's questions are
    /// alerts, centered, instead of popovers from their controls. At the largest size the
    /// question is taller than the room beside its control on any iPhone, and the system laid the
    /// popover over the control it points at (iPhone SE and 17 at AX5, 2026-12-10); one size
    /// below it still fits beside it (docs/decisions.md, Passport dialogs). Start Fresh's longer
    /// question is an alert at every accessibility size.
    public static let passportLeaveAlertFromAccessibilitySize = 5
    /// The profile photo as stored and sent: a square this many pixels wide, JPEG at this quality.
    /// Avatars draw at 44 to 96 pt, so 320 px holds at 3x, and the file stays near 30 KB.
    public static let profilePhotoSide = 320
    /// Whether the profile offers a photo. On since friends receive it (a sealed attachment per
    /// conversation, sent again before the server's 30 days end, docs/decisions.md "Messages:
    /// profile photos"); off, only a photo already set could be removed.
    public static let profilePhotoToFriends = true
    public static let profilePhotoQuality = 0.8
    /// A picked or taken photo is decoded at most this many pixels on its long side for the
    /// crop circle: a 4x zoom still gives the 320-pixel square from real pixels, and the bitmap
    /// stays near 16 MB.
    public static let profilePhotoSourceMax = 2048
    /// How far the crop circle zooms in: a face in a group photo, not single pixels.
    public static let profilePhotoMaxZoom: CGFloat = 4
    /// The crop circle opens at least this long after a photo was picked or taken: the picker's
    /// or the camera's own dismissal (about 0.35 s) is over, so the two presentations never meet.
    public static let profilePhotoCoverSettle: TimeInterval = 0.45
    /// A profile name's longest, in characters: a full name fits, a paragraph does not.
    public static let profileNameMax = 40
    /// Update Plain, under "Update Plain to use Messages." (review §4): where this install gets
    /// its updates. An App Store install opens Plain's page in the App Store app, else on the
    /// web. A TestFlight install opens TestFlight, else TestFlight's App Store page. The button
    /// always leads somewhere, and an App Store install never meets TestFlight (store-1-0,
    /// 2026-12-09: it was TestFlight for everyone until the App Store release).
    public static func passportUpdateURLs(testFlight: Bool) -> (first: URL, fallback: URL) {
        testFlight
            ? (URL(string: "itms-beta://")!, URL(string: "https://apps.apple.com/app/testflight/id899247664")!)
            : (URL(string: "itms-apps://apps.apple.com/app/id\(appStoreID)")!, URL(string: "https://apps.apple.com/app/id\(appStoreID)")!)
    }
    /// Plain's App Store id (App Store Connect, public: it is in the app's store address).
    public static let appStoreID = "6839659861"
    /// The name iOS gives the receipt of a TestFlight install (an App Store install's is
    /// `receipt`): the one public sign of where an install came from.
    public static let testFlightReceiptName = "sandboxReceipt"
}
