import Foundation

// AutoFill for addresses and cards (docs/decisions.md, "AutoFill"; docs/research/autofill.md). In
// a file of its own so the lanes that edit FixedChoices.swift never meet here.
extension FixedChoices {
    /// AutoFill has no switch: with nothing saved it shows nothing, and it never fills without a
    /// tap. Saved addresses and cards are in Settings > AutoFill, where deleting them turns it off.
    public static let autoFillHasNoSwitch = true
    /// The card's security code is never stored and never filled: the user types it. PCI DSS
    /// forbids keeping it after a payment is authorized, and a card that is stolen from a phone
    /// without it is worth far less. After a card fill the keyboard moves to that field.
    public static let autoFillNeverStoresSecurityCode = true
    /// A card fills only after Face ID, Touch ID or the passcode, every time: the Keychain itself
    /// asks (`SecAccessControl`, `.userPresence`), so no code path of Plain's reads a number
    /// without it. Safari and Chrome ask the same.
    public static let autoFillCardsNeedUserPresence = true
    /// Cards stay on this device (`kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`): never in a
    /// backup, never in iCloud. The Keychain can guard an item with Face ID or sync it, not both,
    /// and a card is where the guard matters more. Addresses, which need no guard, follow the
    /// user through iCloud Keychain (end-to-end encrypted).
    public static let autoFillCardsStayOnDevice = true
    public static let autoFillAddressesSyncWithKeychain = true
    /// Addresses and cards live in the app's own Keychain group (`<team>.<bundle id>`), which the
    /// Share and notification extensions don't hold: they never need them, and they handle what
    /// other apps and the network send. Items an earlier build put in the group the app shares
    /// with them move once (docs/decisions.md, "AutoFill: the app's own Keychain group").
    public static let autoFillKeychainAppOnly = true
    /// The move runs this long after launch, so it never competes with the first frame or the
    /// first page; any AutoFill call before then runs it first.
    public static let autoFillMoveDelay = Duration.seconds(10)
    /// Passes a launch may fail (an add or a delete the Keychain refused) before the move waits for
    /// the next launch: a fault that lasts would otherwise be retried, and logged, on every
    /// AutoFill call. A locked phone is not a failure; it tries again once unlocked.
    public static let autoFillMoveTries = 3
    /// Cards fill only on HTTPS pages, in HTTPS frames: on HTTP anyone on the network reads them.
    public static let autoFillCardsNeedHTTPS = true
    /// A frame from another site than the page's (a payment provider's card fields) gets a card
    /// only, never an address, and the suggestion names that site before the tap.
    public static let autoFillOtherSiteFramesGetCardsOnly = true
    /// Private tabs fill and never offer to save.
    public static let autoFillSavesInPrivate = false

    /// Words alone make a contact field only beside two other kinds of contact field
    /// (Chromium's rule), so a search box named "name" is never offered an address.
    public static let autoFillContactFieldsNeeded = 3
    /// A frame with this many fields or fewer can hold one part of a card (a payment provider
    /// puts the expiry or the code in a frame of its own), so its words need no card number.
    public static let autoFillCardFrameFields = 3
    /// The most fields read from one form: a checkout has 10 to 30; past this it is a
    /// spreadsheet, and reading it on every focus would cost the page.
    public static let autoFillFieldsRead = 80
    /// The most characters kept of anything a page wrote about a field, and of a submitted value.
    public static let autoFillTextLimit = 200
    /// A list's first options are read to tell months from years and two digits from four.
    public static let autoFillOptionsRead = 24
    /// Addresses and cards kept at most: a person has a handful, and the bar shows them in a row.
    public static let autoFillAddressLimit = 10
    public static let autoFillCardLimit = 10
    /// The offer to save stays this long, twice a toast's: it asks for a decision, and it comes
    /// as a page loads, when the eye is on the page. Then it goes for good; no second ask for
    /// the same details this launch.
    public static let autoFillSaveOfferDuration = Duration.seconds(8)
    /// How long an offer to save may wait behind a sheet or the tab switcher before it is
    /// dropped: half a minute. Later it would be about a page the user has left behind, and what
    /// the form held (a card's number) should not sit in memory waiting.
    public static let autoFillSaveOfferWait = Duration.seconds(30)
    /// Save offers the user let pass before Plain stops offering to save that kind: three in a
    /// row with no Save is a no. Settings > AutoFill still adds one by hand, and a save there
    /// starts the offers again.
    public static let autoFillSaveOffersBeforeQuiet = 3
    /// A submitted form waits this long for its page to move on (a new page, or the form gone)
    /// before the offer to save is dropped: a form that stays put was not accepted.
    public static let autoFillSubmitWait = Duration.seconds(20)
    /// A tapped suggestion's form is kept this long while the system asks who holds the phone
    /// (Face ID, or a passcode typed in, which takes the keyboard from the page): long enough to
    /// type a passcode twice, short enough that a fill never lands on a page the user has
    /// stopped thinking about. A new page drops it at once.
    public static let autoFillHold = Duration.seconds(90)
    /// The longest the suggestion bar waits for the keyboard to come to rest before it measures
    /// the page and arrives. Until then WebKit's own scroll to the field and the page's visible
    /// area are still moving, and a bar placed then sat on the next field or the Pay button. The
    /// keyboard's rest ends the wait at once (about 0.35 s after the tap); this bound is for a
    /// hardware keyboard, which may show none.
    public static let autoFillKeyboardWait = Duration.milliseconds(600)
}
