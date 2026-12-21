import Foundation

/// Package tracking codes (docs/research/tracking-codes.md).
extension Signposts {
    /// Interval: Plain's rules over one message's text, in the measurer (off the main thread).
    public static let packageRecognize: StaticString = "package.recognize"
    /// Interval: Apple's detector asked about the texts that need its agreement (weak codes).
    public static let packageAgreement: StaticString = "package.agreement"
    /// A code tapped, or Track from a menu, the strip or the detail (event; where).
    public static let packageTrack: StaticString = "package.track"
    /// The strip's save glyph tapped, to the naming card on screen (interval).
    public static let packageSaveCard: StaticString = "package.saveCard"
    /// Interval: a save written and the list read again.
    public static let packageSave: StaticString = "package.save"
    /// Copy Tracking Number (event; where).
    public static let packageCopy: StaticString = "package.copy"
    /// A package renamed, marked received or not, deleted (events).
    public static let packageRename: StaticString = "package.rename"
    public static let packageReceived: StaticString = "package.received"
    public static let packageDelete: StaticString = "package.delete"
    /// Interval: Packages opened, to its list on screen.
    public static let packagesShow: StaticString = "packages.show"
    /// A package's detail opened (event; from where).
    public static let packageDetail: StaticString = "package.detail"
    /// Interval: Add Package opened from Packages (the empty list's button or the list's "+"),
    /// to its field on screen.
    public static let packageAddShow: StaticString = "package.addShow"
    /// Interval: a typed or pasted code read by Plain's rules (off the main thread).
    public static let packageAddRecognize: StaticString = "package.addRecognize"
    /// Event: the system Paste button handed Add Package the clipboard's text.
    public static let packageAddPaste: StaticString = "package.addPaste"
    /// Event: Add Package saved a code (carrier, or "other" for a code with no carrier).
    public static let packageAddSave: StaticString = "package.addSave"
    /// Interval: the mentions of one key read for the detail.
    public static let packageMentions: StaticString = "package.mentions"
    /// A mention tapped: the chat opens at its message (event).
    public static let packageMentionOpen: StaticString = "package.mentionOpen"
    /// Interval: a page's address read for a carrier's tracking code (`PackagePages`, off the
    /// main thread; the carrier found, or "none").
    public static let packagePageRead: StaticString = "package.pageRead"
    /// The pill's package glyph tapped (event): "add" opens Add Package with the page's code,
    /// "saved" opens the saved package.
    public static let packagePagePill: StaticString = "package.pagePill"
    /// Interval: one status request to Plain's server.
    public static let packageStatus: StaticString = "package.status"
}
