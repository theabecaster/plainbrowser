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
    /// A notice's toast shown, after the server agreed to its acknowledgment.
    public static let noticesToast: StaticString = "notices.toast"
}
