import Foundation

/// Every value the Messages protocol fixes (docs/messages-protocol.md §16). The reason for each is
/// that table: two implementations that differ on any of them stop interoperating.
public enum MessagesRules {
    public static let protocolVersion: UInt8 = 1
    public static let maxDevicesPerAccount = 5
    public static let maxGroupMembers = 32
    public static let maxEnvelopesPerBundle = 160
    /// Plaintext sizes (§8). The last one is for a `resend` only.
    public static let paddingBuckets = [256, 512, 1024, 2048, 4096, 8192, 16384]
    public static let resendBucket = 32768
    public static let ephemeralBucket = 512
    public static let maxBodyBytes = 15000
    public static let maxResendBodyBytes = 21000
    public static let maxTextScalars = 4000
    public static let prekeyWindowMs: UInt64 = 604_800_000
    /// How far ahead of the sender's own clock a prekey window may start and still be sealed to,
    /// when the server's time is not known yet (protocol §7 rule 3): a phone a few minutes slow
    /// must still reach a device that enrolled moments ago (its first window starts at its own
    /// now). Ten minutes covers ordinary clock drift; it is a small share of a week's window, so
    /// rotation holds, and the recipient already keeps the keys of its windows ahead.
    public static let prekeyClockAllowanceMs: UInt64 = 600_000
    public static let prekeyWindowsAhead = 5
    public static let prekeyGraceMs: UInt64 = 600_000
    /// One `POST /v1/devices/me/prekeys` carries 1 to 10 prekeys (wire §4).
    public static let maxPrekeyUpload = 10
    /// A private prekey goes this long after its `not_after`, whatever the server says (§7 rule 6).
    public static let prekeyHardDeleteMs: UInt64 = 30 * dayMs + hourMs
    public static let clockSkewAheadMs: UInt64 = 600_000
    public static let submitMaxAgeMs: UInt64 = 30 * dayMs
    public static let queueTTLMs: UInt64 = 30 * dayMs
    public static let recipientMaxAgeMs: UInt64 = 61 * dayMs
    public static let replayRecordTTLMs: UInt64 = 61 * dayMs
    public static let pendingVerificationTTLMs: UInt64 = 7 * dayMs
    /// A removal learned out of band becomes final this long after it was learned (§5).
    public static let pendingRemovalFinalMs: UInt64 = 30 * dayMs
    public static let resendRequestsPerMessage = 3
    public static let resendRequestSpacingMs: UInt64 = dayMs
    public static let resendRequestWindowMs: UInt64 = 7 * dayMs
    public static let resendAnswersPerDevice = 3
    public static let sentAudienceTTLMs: UInt64 = 7 * dayMs
    public static let editWindowMs: UInt64 = 15 * 60_000
    public static let maxEdits = 5
    public static let cardDataWindowMs: UInt64 = dayMs
    /// The sender's window (owner, 2026-12-07, as in iMessage): Unsend shows for 2 minutes.
    public static let unsendWindowMs: UInt64 = 2 * 60_000
    /// The recipient's window (§9 `unsend`): 24 hours, the rule before 2026-12-07, so an unsend
    /// from a build that still offers 24 hours keeps landing. A newer sender never sends one past
    /// `unsendWindowMs`.
    public static let unsendAcceptWindowMs: UInt64 = dayMs
    /// A file's name and MIME type (§9 `file`).
    public static let maxFileNameScalars = 255
    public static let maxMimeTypeBytes = 127
    public static let typingMaxAgeMs: UInt64 = 30_000
    /// The NSE shows nothing older (alerts expire after 7 days, §8 "Opening in the NSE" rule 7).
    public static let nseMaxAgeMs: UInt64 = 7 * dayMs
    public static let snapshotMaxBytes = 1 << 20
    public static let snapshotAvatarMaxBytes = 64 << 10
    /// A profile photo as friends get it (protocol §9 `profile`): a JPEG of at most this many
    /// bytes, so the same file serves the extensions' avatars (§14).
    public static let profilePhotoMaxBytes = snapshotAvatarMaxBytes
    public static let attachmentChunkBytes = 65536
    public static let attachmentTagBytes = 16
    /// The account's own profile blob (§9A): the server's cap, and the plaintext's padding, which
    /// hides the name's length.
    public static let profileBlobMaxBytes = 163_840
    public static let profilePadding = 1024

    public static let hourMs: UInt64 = 3_600_000
    public static let dayMs: UInt64 = 86_400_000
}
