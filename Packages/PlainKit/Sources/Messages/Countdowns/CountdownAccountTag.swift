import Foundation
import MessagesCore

/// Per-install 32-byte secret that keys `CountdownAccountTag`, in the shared Keychain group
/// (`afterFirstUnlockThisDeviceOnly`, never synced). Keyed per install so two devices of one
/// account have distinct tags and Apple cannot link them through push-to-start `attributes.a`. Sign
/// Out deletes it with the device items.
public enum CountdownTagKey {
    /// The secret, made and stored once (app only). Throws if the store refuses or holds
    /// wrong-length data.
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

    /// Never creates one. Nil when missing, unreadable, or not 32 bytes.
    public static func read(from secrets: any SecretStore) -> Data? {
        guard let existing = try? secrets.read(.countdownTagKey), existing.count == 32 else { return nil }
        return existing
    }
}

/// The install's opaque tag for a signed-in account: `HMAC-SHA256(per-install secret,
/// accountTagDomain || account.bytes)`, cut to `CountdownChoices.accountTagBytes` and encoded as 22
/// unpadded base64url characters (the server's limit is 64 bytes).
///
/// Callers must fail closed on nil: omit both `activity_token` and `activity_tag` from push
/// registration (the server keeps its stored values), start no Live Activity card, and arm no
/// reminder.
public enum CountdownAccountTag {
    public static func make(account: ID16, key: Data) -> String {
        var message = Data(CountdownChoices.accountTagDomain.utf8)
        message.append(account.bytes)
        let digest = Crypto.hmacSHA256(key: key, message)
        return Base64URL.encode(digest.raw.prefix(CountdownChoices.accountTagBytes))
    }

    /// Nil when the secret is missing, unreadable, or not 32 bytes. Never creates it (extension and
    /// fail-closed read paths).
    public static func make(account: ID16, readingFrom secrets: any SecretStore) -> String? {
        guard let key = CountdownTagKey.read(from: secrets) else { return nil }
        return make(account: account, key: key)
    }

    /// Creates the secret when there is none (app only). Nil when it cannot be read or created, or
    /// is not 32 bytes.
    public static func make(account: ID16, ensuringIn secrets: any SecretStore) -> String? {
        guard let key = try? CountdownTagKey.ensure(in: secrets), key.count == 32 else { return nil }
        return make(account: account, key: key)
    }
}
