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
    /// Codes drawn as chips inside one message's text, at most (packages-polish, owner
    /// 2026-12-19): a chip replaces the code where it is written, so a message with a few codes
    /// reads as written; past this a pasted list keeps its codes as underlined text (a tap still
    /// tracks, the long-press menu still has every one), and a long list never costs a view per
    /// code.
    public static let packageChipsPerMessage = 8
    /// What Packages takes as a code typed or pasted by hand that none of Plain's rules know
    /// (`PackageCodes.typed`): one run of letters and digits this long, with at least
    /// `packageTypedMinimumDigits` digits. Carriers Plain has no rule for (OnTrac, LaserShip,
    /// China Post, regional couriers) use 8 to 35 characters; a word or a sentence is not a code.
    public static let packageTypedLength = 8...40
    public static let packageTypedMinimumDigits = 4
    /// Captioned chips one row of More's page sheet holds on the narrowest phone (the SE): five
    /// places fit with each caption whole (`PageSheet`, "Five places chips: measured"); six do not,
    /// so with Packages always a place, New Tab takes a row of its own (packages-polish).
    public static let placesChipsPerRow = 5
    /// The most text Add Package reads for a code: a pasted message is a few lines; past this it
    /// is a page's text, and no code is looked for in it.
    public static let packageTypedInputLimit = 2_000
    /// A received package stays in Packages' Received section this long, then goes: a delivered
    /// package is clutter, and the chat still has the code.
    public static let packageReceivedKeep: TimeInterval = 30 * 24 * 60 * 60
    /// Digits a text needs before any rule runs (the prefilter): every code Plain knows has at
    /// least nine (an S10 code), so a message with fewer skips recognition at once.
    public static let packageMinimumDigits = 9
    /// The longest value a carrier's tracking address may hold for the pill's package glyph
    /// (`PackagePages`): a code is at most `packageTypedLength`'s 40 letters and digits, written
    /// with a few spaces or dashes; a longer value is something else and is not read.
    public static let packagePageValueLimit = 64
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
}
