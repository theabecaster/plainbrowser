import Foundation

// Use Another Device (docs/research/key-recovery-design.md §4.2, §4.4). Each value with its reason.
extension FixedChoices {
    /// Reset proofs a phone keeps (docs/messages-auth.md §7.8), all accounts together, the newest
    /// by the server's time: only the newest run's first matters, and eight covers a phone signed
    /// out by several runs in a row.
    public static let messagesResetProofLimit = 8
    /// Tokens a Start Fresh sends: the proofs (at most `messagesResetProofLimit`), then the
    /// newest not asked about yet, so the current run's token, asked about or not, is always
    /// among them. The server reads no more.
    public static let messagesResetProofSendLimit = 16
    /// How often the new device asks for its answer while the code shows, and the old device
    /// looks for the new device in the account's list. Matches the iCloud Keychain search's 2 s,
    /// so both ways in feel equally quick; the server allows 40 reads a minute.
    public static let messagesJoinPoll: TimeInterval = 2
    /// A new code is shown this long before the server's 10 minutes end, so the code on screen is
    /// always live; the one it replaced stays readable, so a scan made just before still lands.
    public static let messagesJoinRenewEarly: TimeInterval = 30
    /// A code's life as the server states it is held to this range: never past the protocol's
    /// 10 minutes (a server answering a longer life, or one the arithmetic cannot hold, gets
    /// the 10), and never under a minute, so renewing early still leaves a code to scan.
    public static let messagesJoinLifeRange: ClosedRange<Int> = 60...600
    /// Enrollment tries after the key arrived (network, server): the key is already here, so a
    /// failure retries instead of asking the person to scan again.
    public static let messagesJoinEnrollTries = 3
    /// How long the old device waits, after Allow, for the new device to join the list before it
    /// says the new device did not finish. Enrollment takes seconds; two minutes covers a slow
    /// network without leaving the person watching a spinner for long.
    public static let messagesJoinAllowWait: TimeInterval = 120
    /// The narrowest the Messages list's empty and setup words get (points) while there is room:
    /// beside the page (a column of about 230 on an iPad mini or a Duo opened) the margins give
    /// way down to 16 before the words go under this, so "Use Another Device" wraps between
    /// words. Every iPhone keeps its 48-point margins (375 - 96 is still wider).
    public static let messagesSetupMinColumn: CGFloat = 200
}
