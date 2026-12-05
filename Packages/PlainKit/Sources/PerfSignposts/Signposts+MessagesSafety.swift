// Messages' safety interactions (docs/messages-moderation.md): every one is user-visible.
extension Signposts {
    /// The report sheet opened, to its first frame of candidates.
    public static let messagesReportOpen: StaticString = "messages.report.open"
    /// Send in the report sheet, to the engine's answer (sent or queued).
    public static let messagesReportSend: StaticString = "messages.report.send"
    /// Block confirmed, to the server's answer.
    public static let messagesBlock: StaticString = "messages.block"
    /// Unblock, to the server's answer.
    public static let messagesUnblock: StaticString = "messages.unblock"
    /// The Blocked list read.
    public static let messagesBlockedLoad: StaticString = "messages.blocked.load"
    /// Read Receipts switched.
    public static let messagesReadReceipts: StaticString = "messages.readReceipts"
    /// The ban notice shown.
    public static let messagesBanNotice: StaticString = "messages.banNotice"
}
