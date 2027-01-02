import Foundation

/// Every value the Messages protocol fixes (docs/messages-protocol.md §16). Two implementations
/// that differ on any of them stop interoperating.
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
    /// How far ahead of the sender's clock a prekey window may start when the server's time is not
    /// known (protocol §7 rule 3): a phone a few minutes slow must still reach a device that
    /// enrolled moments ago. A small share of a week's window, so rotation holds.
    public static let prekeyClockAllowanceMs: UInt64 = 600_000
    public static let prekeyGraceMs: UInt64 = 600_000
    public static let maxPrekeyUpload = 10
    /// A key for a window that starts more than this ahead, and was stored this long ago, gives way
    /// to a new one (§7 rule 1). The server takes one from 14 days ahead: the day between is for an
    /// upload that waits.
    public static let prekeyReplaceAheadMs: UInt64 = 15 * dayMs
    public static let prekeyReplaceAgeMs: UInt64 = 7 * dayMs
    public static let clockSkewAheadMs: UInt64 = 600_000
    public static let submitMaxAgeMs: UInt64 = 30 * dayMs
    public static let queueTTLMs: UInt64 = 30 * dayMs
    /// For a device that asked and was told so (`Keeping`).
    public static let longQueueTTLMs: UInt64 = 182 * dayMs
    /// The longest any device takes an envelope, whatever it was promised, so no record of one ends
    /// before the last time it could come.
    public static let replayRecordTTLMs: UInt64 = Keeping.long.recipientMaxAgeMs
    /// A removal learned out of band becomes final this long after it was learned (§5;
    /// `Keeping.removalClockMs`).
    public static let pendingRemovalFinalMs: UInt64 = 30 * dayMs
    public static let resendRequestTargets = 20
    public static let resendRequestsPerMessage = 3
    public static let resendRequestSpacingMs: UInt64 = dayMs
    public static let resendRequestWindowMs: UInt64 = 7 * dayMs
    public static let resendAnswersPerDevice = 3
    public static let sentAudienceTTLMs: UInt64 = 7 * dayMs
    public static let editWindowMs: UInt64 = 15 * 60_000
    public static let maxEdits = 5
    public static let cardDataWindowMs: UInt64 = dayMs
    /// The sender's window.
    public static let unsendWindowMs: UInt64 = 2 * 60_000
    /// The recipient's window (§9 `unsend`), longer than the sender's: an unsend from an old build
    /// that offers 24 hours still lands.
    public static let unsendAcceptWindowMs: UInt64 = dayMs
    public static let maxFileNameScalars = 255
    public static let maxMimeTypeBytes = 127
    public static let typingMaxAgeMs: UInt64 = 30_000
    /// The NSE shows nothing older (alerts expire after 7 days, §8 "Opening in the NSE" rule 7).
    public static let nseMaxAgeMs: UInt64 = 7 * dayMs
    public static let snapshotMaxBytes = 1 << 20
    public static let snapshotAvatarMaxBytes = 64 << 10
    /// Small enough that the same file serves the extensions' avatars (§14).
    public static let profilePhotoMaxBytes = snapshotAvatarMaxBytes
    public static let maxMediaItems: UInt64 = 10
    /// The highest `n` of an `edit` `object`: it counts one photo's objects, and a resend makes few.
    public static let maxObjectEdits: UInt64 = 1000
    /// What a device says it takes (§9 `receipt`, `can`): room for other words, never for a flood.
    public static let maxAbilities = 16
    public static let maxAbilityScalars = 32
    /// The word: it shows a photo's message before the photo's object is up.
    public static let canLater = "later"
    public static let attachmentChunkBytes = 65536
    public static let attachmentTagBytes = 16
    /// The server's cap, and the plaintext's padding, which hides the name's length.
    public static let profileBlobMaxBytes = 163_840
    public static let profilePadding = 1024

    public static let hourMs: UInt64 = 3_600_000
    public static let dayMs: UInt64 = 86_400_000
}
