// Moderation notices and appeals (docs/research/mod-notices-design.md §4): every one is
// user-visible.
extension Signposts {
    /// Notices opened (the Passport's row, the toast's Show, the account push), to the first frame
    /// with its entries acknowledged and drawn.
    public static let noticesOpen: StaticString = "notices.open"
    /// An appeal's send, to the server's answer (sent, or the line that says why not).
    public static let noticesAppeal: StaticString = "notices.appeal"
    /// The list read from the server (each activation with a session, at most every 30 s).
    public static let noticesLoad: StaticString = "notices.load"
    /// A notice's toast shown, after the server agreed to its acknowledgment (a claim of this
    /// open, or one owed from an earlier open), as the shell shows it.
    public static let noticesToast: StaticString = "notices.toast"
    /// Appeal (or "Ask for a Review") opened its field in place.
    public static let noticesAppealOpen: StaticString = "notices.appeal.open"
    /// Cancel closed an appeal's field.
    public static let noticesAppealCancel: StaticString = "notices.appeal.cancel"
    /// A removed comment's quote opened in full or closed again (a tap, or VoiceOver's action).
    public static let noticesQuote: StaticString = "notices.quote"
}
