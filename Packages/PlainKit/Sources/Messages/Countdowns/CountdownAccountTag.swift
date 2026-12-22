import Foundation
import MessagesCore

/// Per-install 32-byte secret that keys `CountdownAccountTag`, stored in the shared Keychain
/// group (`SecretItem.countdownTagKey`, `afterFirstUnlockThisDeviceOnly`, never synced).
///
/// Keyed per install so two devices of the same account produce distinct tags and Apple cannot
/// link an account's devices through push-to-start `attributes.a`. Sign Out deletes it with the
/// device items (`SecretStore.deleteDeviceItems()`), so a new sign-in creates a fresh secret and
/// a new tag.
public enum CountdownTagKey {
    /// Returns the existing 32-byte secret, or creates and stores a new 32-byte random secret once
    /// (app path only, mirroring `PushSecret.ensure(in:)`). Throws if the store refuses read/write
    /// or holds wrong-length data.
    public static func ensure(in secrets: any SecretStore) throws -> Data {
        if let existing = try secrets.read(.countdownTagKey) {
            guard existing.count == 32 else { throw SecretStoreError.badLength }
            return existing
        }
        let made = Crypto.random32()
        try secrets.write(.countdownTagKey, made)
        guard let verified = try secrets.read(.countdownTagKey), verified.count == 32 else {
            throw SecretStoreError.badLength
        }
        return verified
    }

    /// Reads the 32-byte secret without ever creating one (extension / fail-closed read path).
    /// Returns `nil` when the secret is missing, unreadable, or not 32 bytes.
    public static func read(from secrets: any SecretStore) -> Data? {
        guard let existing = try? secrets.read(.countdownTagKey), existing.count == 32 else { return nil }
        return existing
    }
}

/// Computes the install's opaque `accountTag` for a signed-in account (docs/research/chat-timer-plan.md
/// §5.3, §13.3; lead ruling 2026-12-13): `HMAC-SHA256(key: per-install 32-byte secret, message:
/// accountTagDomain || account.bytes)`, truncated to `CountdownChoices.accountTagBytes` (16 bytes)
/// and encoded as 22 unpadded base64url characters (`[A-Za-z0-9_-]`, within the server's 64-byte
/// limit).
///
/// Keyed per install (`SecretItem.countdownTagKey`) so one account's devices are unlinkable across
/// APNs push-to-start payloads, and erased at Sign Out so a new sign-in makes a new tag.
///
/// Callers must fail closed whenever the secret cannot be read (`nil`): omit both `activity_token`
/// and `activity_tag` from push registration (leaving stored server values untouched), start no
/// Live Activity card, and arm no reminder. Step D's card start and reminder IDs must use these
/// same helpers and fail closed the same way.
public enum CountdownAccountTag {
    public static func make(account: ID16, key: Data) -> String {
        var message = Data(CountdownChoices.accountTagDomain.utf8)
        message.append(account.bytes)
        let digest = Crypto.hmacSHA256(key: key, message)
        return Base64URL.encode(digest.raw.prefix(CountdownChoices.accountTagBytes))
    }

    /// Reads the per-install secret from `secrets` without creating it and returns the tag for
    /// `account`, or `nil` when the secret is missing, unreadable, or not 32 bytes (extension and
    /// fail-closed read paths).
    public static func make(account: ID16, readingFrom secrets: any SecretStore) -> String? {
        guard let key = CountdownTagKey.read(from: secrets) else { return nil }
        return make(account: account, key: key)
    }

    /// Ensures the per-install secret exists in `secrets` (app path only) and returns the tag for
    /// `account`, or `nil` when the secret cannot be read, created, or is not 32 bytes.
    public static func make(account: ID16, ensuringIn secrets: any SecretStore) -> String? {
        guard let key = try? CountdownTagKey.ensure(in: secrets), key.count == 32 else { return nil }
        return make(account: account, key: key)
    }
}
