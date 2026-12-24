import os

// AutoFill for addresses and cards (docs/decisions.md, "AutoFill").
extension Signposts {
    /// Event: a recognized field took the keyboard and the engine made an offer; the message is
    /// the group (address, card).
    public static let autoFillOffer: StaticString = "autoFill.offer"
    /// Event: the suggestion bar came on screen or left it (show, hide).
    public static let autoFillBar: StaticString = "autoFill.bar"
    /// Interval: from the tap on a suggestion to the fields filled, the Keychain's ask for a
    /// card included. Its end message is the group and how many fields took a value, or why not
    /// (cancelled, failed).
    public static let autoFillTap: StaticString = "autoFill.tap"
    /// Interval: the engine's part of a fill, from the plan to the page's answer.
    public static let autoFillFill: StaticString = "autoFill.fill"
    /// Event: a sent form held something to keep; the message is how many.
    public static let autoFillSent: StaticString = "autoFill.sent"
    /// Event: the offer to save showed, and what became of it (shown, saved, passed).
    public static let autoFillSave: StaticString = "autoFill.save"
    /// Interval: a read or a write of the AutoFill store (the Keychain), off the main thread.
    public static let autoFillStore: StaticString = "autoFill.store"
    /// Event: Settings > AutoFill: a card opened behind Face ID, a row added, changed or deleted.
    public static let autoFillSettings: StaticString = "autoFill.settings"
    /// Interval: the card scanner, from the camera up to a card read or Cancel.
    public static let autoFillScan: StaticString = "autoFill.scan"
}
