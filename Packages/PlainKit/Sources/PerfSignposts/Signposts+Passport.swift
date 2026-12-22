/// Passport's signposts (docs/research/messages-share-profile.md §11, and the account screens).
extension Signposts {
    /// Interval: Passport asked for, until its first frame.
    public static let passportOpen: StaticString = "passport.open"
    /// Interval: Continue with Apple or the test sign-in tapped, until the account
    /// state is known (message: the method and the outcome).
    public static let passportSignIn: StaticString = "passport.signIn"
    /// Interval: a handle typed, until its availability shows.
    public static let passportHandleCheck: StaticString = "passport.handleCheck"
    /// Interval: Continue on the handle step, until the handle is set.
    public static let passportHandleSet: StaticString = "passport.handleSet"
    /// Animation interval: the print, from the card's rise to the stamp.
    public static let passportPrint: StaticString = "passport.print"
    /// Animation interval: a tap or a drag's release, until the card is at rest.
    public static let passportFlip: StaticString = "passport.flip"
    /// The Passport card is shown live, not by its renderer (an event; the reason is logged).
    public static let passportCardLive: StaticString = "passport.cardLive"
    /// Interval: My Code tapped, until the card's first frame.
    public static let passportMyCode: StaticString = "passport.myCode"
    /// Interval: one QR render, on a utility queue.
    public static let passportCodeRender: StaticString = "passport.codeRender"
    /// Event: Share My Link, Share Plain or Invite a Friend opened the share sheet (message: which).
    public static let passportShare: StaticString = "passport.share"
    /// Event: the sign-in opened its next part in place (message: email, code, profile, or
    /// change for the address again).
    public static let passportReveal: StaticString = "passport.reveal"
    /// Event: Open Mail opened a mail app from the email code step.
    public static let passportOpenMail: StaticString = "passport.openMail"
    /// Interval: the profile saved.
    public static let passportProfileSave: StaticString = "passport.profileSave"
    /// Interval: a photo picked or taken, until it shows in the crop circle (decoded off the
    /// main thread).
    public static let passportPhotoLoad: StaticString = "passport.photoLoad"
    /// Interval: Choose in the crop circle, until the square shows on the profile.
    public static let passportPhotoCrop: StaticString = "passport.photoCrop"
    /// Event: the photo menu's Choose Photo, Take Photo or Remove Photo (message: which).
    public static let passportPhotoMenu: StaticString = "passport.photoMenu"
    /// Interval: Sign Out or Delete Account confirmed, until the signed-out screen.
    public static let passportLeave: StaticString = "passport.leave"
    /// Event: the fresh sign-in's code alert answered (message: code or cancel), or Delete
    /// Account stopped by Cancel or closing the Passport (message: cancel).
    public static let passportCode: StaticString = "passport.code"
    /// Setting up a phone without the account key (review B3): Keep Waiting (event) and Set Up
    /// on This iPhone (interval, the fresh sign-in included).
    public static let passportSetUp: StaticString = "passport.setUp"
    /// Event: Update Plain under "Update Plain to use Messages.".
    public static let passportUpdate: StaticString = "passport.update"
    /// Event: the Messages list's setup banner tapped (review N4): the Passport opens on it.
    public static let messagesSetupBanner: StaticString = "messages.setupBanner"
    /// Event: a request accepted or deleted from the Passport (message: which).
    public static let passportRequest: StaticString = "passport.request"
    /// Event: a Plain link arrived (message: add or join).
    public static let passportLink: StaticString = "passport.link"
    /// Event: the notifications ask (message: turnOn or notNow on the card after sign-up; line,
    /// lineTurnOn or lineClose for the conversation's second chance).
    public static let passportNotifications: StaticString = "passport.notifications"
    /// Interval: Scan a Code tapped, until the first camera frame shows.
    public static let scannerOpen: StaticString = "scanner.open"
    /// Interval: a code decoded, until the found card's first frame.
    public static let scannerFound: StaticString = "scanner.found"
    /// Interval: found, until the verdict.
    public static let scannerCheck: StaticString = "scanner.check"
    /// Interval: Add, Message or Accept tapped, until the scanner has gone.
    public static let scannerAction: StaticString = "scanner.action"
    /// Interval: Done, until the camera runs again or the scanner has gone.
    public static let scannerDismiss: StaticString = "scanner.dismiss"
    /// Event: this phone matched a one-time number someone's scan sent back.
    public static let metMatched: StaticString = "met.matched"
}
