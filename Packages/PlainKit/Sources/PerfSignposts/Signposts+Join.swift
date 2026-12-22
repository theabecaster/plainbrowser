// Use Another Device (docs/research/key-recovery-design.md §4): the signposts of its interactions.
extension Signposts {
    /// Interval: the new device's code is on screen, from Use Another Device to the screen
    /// closing or the key arriving.
    public static let joinCodeShown: StaticString = "join.codeShown"
    /// Event: a new code replaced the one on screen (every 9.5 minutes).
    public static let joinCodeRenewed: StaticString = "join.codeRenewed"
    /// Event: the answer did not open or check; the screen shows a new code.
    public static let joinFailed: StaticString = "join.failed"
    /// Event: the new device enrolled with the key the scan brought.
    public static let joinDone: StaticString = "join.done"
    /// Event: the old device scanned a join code (message: how it was answered).
    public static let joinScanned: StaticString = "join.scanned"
    /// Event: the old device's person allowed; the sealed key was sent.
    public static let joinAllowed: StaticString = "join.allowed"
    /// Event: the Use Another Device button was tapped.
    public static let joinOpen: StaticString = "join.open"
}
