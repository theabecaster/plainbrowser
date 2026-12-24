import os

// Short tab titles (docs/decisions.md, "Short tab titles").
extension Signposts {
    /// Interval: Apple's model shortening one title, off the main thread. The end message is
    /// `answered`, `unavailable` or `failed` (whether the answer passed the guard is not here).
    public static let shortTitleModel: StaticString = "shortTitle.model"
    /// Event: a cut title row changed to a short title (message: `rules` or `model`).
    public static let shortTitleShown: StaticString = "shortTitle.shown"
}
