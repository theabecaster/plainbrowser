extension Signposts {
    /// Interval: the paper frame moving, from the call to rest. Begins with "in" or "back"; ends with
    /// what was drawn (frames, the first one's wait, the longest gap, the encoding's time).
    public static let framelessFold: StaticString = "frameless.fold"
    /// Interval: the main thread's own work to start it, in the tap's turn.
    public static let framelessFoldStart: StaticString = "frameless.foldStart"
    /// Interval, off the main thread: its pipelines and grain made, at a quiet moment before the push.
    public static let framelessFoldKit: StaticString = "frameless.foldKit"
}
