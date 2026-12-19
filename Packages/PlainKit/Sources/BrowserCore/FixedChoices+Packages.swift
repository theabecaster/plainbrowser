import Foundation

/// What Plain decides about package tracking codes (docs/research/tracking-codes.md).
extension FixedChoices {
    /// Words that make a digits-only code believable (§2.3): a 10, 12 or 15 digit run is also a
    /// phone, order or account number, so it counts as a code only when Apple's detector found it
    /// too **and** one of these words is in the same message (or on the page). English and Spanish,
    /// Plain's two languages; compared without case or accents.
    public static let packageCueWords = [
        "tracking", "track", "shipment", "shipping", "package", "parcel", "delivery",
        "guia", "rastreo", "rastrear", "seguimiento", "envio", "paquete", "pedido", "entrega",
    ]
    /// Strips under one message, at most: a third code and more go to the long-press menu ("+1
    /// more"), so a pasted list never turns a bubble into a table.
    public static let packageStripsPerMessage = 2
    /// A received package stays in Packages' Received section this long, then goes: a delivered
    /// package is clutter, and the chat still has the code.
    public static let packageReceivedKeep: TimeInterval = 30 * 24 * 60 * 60
    /// Digits a text needs before any rule runs (the prefilter): every code Plain knows has at
    /// least nine (an S10 code), so a message with fewer skips recognition at once.
    public static let packageMinimumDigits = 9
    /// Saved packages a list reads at most: years of parcels, one cheap indexed read.
    public static let packagesLimit = 1_000

    /// Apple's answers on weak package codes kept by message text, at most: a chat's worth and
    /// more, small next to the measure cache; past it the cache starts over (a re-ask is cheap).
    public static let packageAgreementsKept = 512

    /// Pieces of a page's text (each with six digits in a row) read for its package codes, at
    /// most: an order page lists a few shipments; a long table is not a shipping page.
    public static let packagePagePieces = 30
    /// Characters of a page's text walked for those pieces, at most: an order page's whole text,
    /// a long article's first part, in the page's own process at load.
    public static let packagePageReadLength = 200_000

    // Live status (docs/messages-api.md §16b).

    /// Codes in one status request: the server's cap; more go in sequence.
    public static let packageStatusBatch = 20
    /// Codes in one forget: the server's cap.
    public static let packageStatusForgetBatch = 100
    /// The first wait after a failed ask when the server named none (or less): long enough not to
    /// hammer a service that just failed, short enough that the next open usually gets an answer.
    public static let packageStatusFirstBackoff: TimeInterval = 60
    /// The longest `unavailable` back-off (§16b: doubling up to an hour): a parcel's status is
    /// still worth having the same day. `quota` waits the server's time, which may be longer.
    public static let packageStatusMaxBackoff: TimeInterval = 60 * 60
    /// The wait when an answer carries no `refresh_after_s`: the server's usual freshness for a
    /// moving parcel (30 minutes).
    public static let packageStatusDefaultRefresh: TimeInterval = 30 * 60
    /// Strips in a chat ask at most this often: a chat redraws its strips on every save and
    /// scroll, and nothing a strip shows changes faster than the server's shortest freshness.
    public static let packageStatusStripInterval: TimeInterval = 60
}
