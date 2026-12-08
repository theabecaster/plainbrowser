import os

// A typed address whose site can't be found (docs/decisions.md, "An address that can't be found:
// correct, suggest or search").
extension Signposts {
    /// Interval: from the failed load to what Plain does about it, the history read and the
    /// lookups off the main thread. Its end message is the outcome (go, suggest, search,
    /// showError) or `cancelled`.
    public static let addressCorrection: StaticString = "address.correction"
    /// Event: a tap on the "Did you mean" page; the message names the row (pick, search, retry).
    public static let didYouMeanAction: StaticString = "address.didYouMean"
    /// Event: the device came back online and the page that failed offline loads again.
    public static let reconnectRetry: StaticString = "page.reconnectRetry"
}
