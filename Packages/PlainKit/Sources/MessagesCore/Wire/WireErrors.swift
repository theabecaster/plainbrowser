import Foundation

/// Error bodies (wire §3, §14). Clients act on `error` only; `message` is English for logs.
extension Wire {
    /// `unknown` is any other code (a newer server, or auth's own).
    public enum ErrorCode: Hashable, Sendable, Codable {
        case malformed, badLength, badClassNotify, hashMismatch, badSignature, badVersion, badWindow, badRetract,
             badSeq, deviceIDReused, ackAhead, tooManyDevices, clockAhead
        case sessionInvalid
        case deviceRequired, forbidden, notAllowed, notMember, requestPending, reauthRequired, accountBanned
        /// Reserved; the server never returns it.
        case sendBanned
        case notFound
        case membershipStale, devicesChanged, prekeyStale, idReused, versionConflict, exists, identityExists,
             notUploaded, idempotencyInProgress, inviteLimit, idempotencyConflict, reportConflict
        case expired, gone, tooLarge, checksumMismatch, upgradeRequired, rateLimited, quota, `internal`, unavailable
        case unknown(String)

        private static let byName: [String: ErrorCode] = [
            "malformed": .malformed, "bad_length": .badLength, "bad_class_notify": .badClassNotify,
            "hash_mismatch": .hashMismatch, "bad_signature": .badSignature, "bad_version": .badVersion,
            "bad_window": .badWindow, "bad_retract": .badRetract, "bad_seq": .badSeq,
            "device_id_reused": .deviceIDReused, "ack_ahead": .ackAhead, "too_many_devices": .tooManyDevices,
            "clock_ahead": .clockAhead, "session_invalid": .sessionInvalid, "device_required": .deviceRequired,
            "forbidden": .forbidden, "not_allowed": .notAllowed, "not_member": .notMember,
            "request_pending": .requestPending, "reauth_required": .reauthRequired, "account_banned": .accountBanned,
            "send_banned": .sendBanned, "not_found": .notFound, "membership_stale": .membershipStale,
            "devices_changed": .devicesChanged, "prekey_stale": .prekeyStale, "id_reused": .idReused,
            "version_conflict": .versionConflict, "exists": .exists, "identity_exists": .identityExists,
            "not_uploaded": .notUploaded, "idempotency_in_progress": .idempotencyInProgress,
            "invite_limit": .inviteLimit, "idempotency_conflict": .idempotencyConflict,
            "report_conflict": .reportConflict, "expired": .expired, "gone": .gone, "too_large": .tooLarge,
            "checksum_mismatch": .checksumMismatch, "upgrade_required": .upgradeRequired,
            "rate_limited": .rateLimited, "quota": .quota, "internal": .`internal`, "unavailable": .unavailable,
        ]

        public init(wireName: String) { self = Self.byName[wireName] ?? .unknown(wireName) }

        public var wireName: String {
            if case .unknown(let name) = self { return name }
            return Self.byName.first { $0.value == self }!.key
        }

        public init(from decoder: Decoder) throws {
            self.init(wireName: try decoder.singleValueContainer().decode(String.self))
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(wireName)
        }
    }

    /// An account whose devices differ from a bundle's audience (`devices_changed`, wire §5 step
    /// 7).
    public struct ChangedAccount: Wire.Model {
        public let accountID: ID16
        public let list: SignedList
        public let devices: [DeviceEntry]

        enum CodingKeys: String, CodingKey { case accountID = "account_id", list, devices }
    }

    /// Each detail is present only with the codes that carry it (wire §14).
    public struct ErrorBody: Wire.Model, Error {
        public let error: ErrorCode
        public let message: String
        /// `membership_stale`: the head's version, and the commits above the bundle's.
        public let membershipVersion: UInt64?
        public let commits: [SeqCommit]?
        /// `devices_changed`: per differing account, its current list, devices and prekeys.
        public let accounts: [ChangedAccount]?
        /// `prekey_stale`: the named devices' current prekeys.
        public let devices: [DeviceEntry]?
        /// `id_reused`: the `seq` of the bundle first accepted with this client id.
        public let seq: UInt64?
        /// `rate_limited`, `quota`: also in the `Retry-After` header.
        public let retryAfterS: UInt64?
        /// `version_conflict`: the account's current list.
        public let list: SignedList?
        /// `exists`: the conversation's existing version 1 commit, as `commit` and `sig`.
        public let commit: B64?
        public let sig: B64?

        /// Nil when the body has none.
        public func existingCommit() throws -> SignedCommit? {
            guard let commit, let sig else { return nil }
            return try SignedCommit(c: commit.data, sig: sig.data)
        }

        enum CodingKeys: String, CodingKey {
            case error, message, membershipVersion = "membership_version", commits, accounts, devices, seq,
                 retryAfterS = "retry_after_s", list, commit, sig
        }
    }
}
