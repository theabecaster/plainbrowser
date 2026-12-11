import Foundation

/// What Read Later and Add to Favorites in the Share extension decide (docs/decisions.md, "Share
/// sheet: Read Later and Add to Favorites").
extension FixedChoices {
    /// A `.tmp-` save older than this was left by an extension iOS ended mid-write: it is never
    /// renamed into place, so it goes. A write takes milliseconds; an hour leaves room for a phone
    /// whose clock moved, as Messages' handoff folder does.
    public static let shareSaveTempLife: TimeInterval = 60 * 60
    /// After the app opens its database, how long the first import of the extension's saves waits:
    /// none. It is one folder listing when nothing waits, and a page someone just shared should be
    /// in the reading list when they open it seconds later.
    public static let shareSaveImportDelay: Duration = .zero
}
