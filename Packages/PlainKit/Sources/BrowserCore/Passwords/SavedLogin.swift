import Foundation

/// What names one saved login: its site and its username. The same login saved on two devices
/// is the same login (docs/research/passwords-design.md, "Where a password lives").
public struct LoginID: Hashable, Sendable {
    public let site: PasswordSite
    /// As typed, without the spaces around it (a keyboard adds one after an address, and no
    /// site means it), and otherwise scalar for scalar: no case folding and no Unicode
    /// normalization, because what is filled must be what the site was given when the login
    /// was made. Empty for a site that asks for a password alone.
    public let username: String

    /// Nil when the username can't be kept: longer than `FixedChoices.passwordsUsernameMaxBytes`,
    /// or with a control character in it (a line break, a tab, the separator the store uses).
    public init?(site: PasswordSite, username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= FixedChoices.passwordsUsernameMaxBytes else { return nil }
        guard !trimmed.unicodeScalars.contains(where: Self.isControl) else { return nil }
        self.site = site
        self.username = trimmed
    }

    /// The Keychain account: the site's key, U+001F, the username. The site's key has no control
    /// character in it and neither has the username, so the first U+001F is the only one.
    public var account: String { site.key + Self.separator + username }

    /// Two logins are the same when their accounts are the same scalars. Swift's own string
    /// equality would call a composed and a decomposed "é" equal; the Keychain does not, and a
    /// site may not.
    public static func == (left: LoginID, right: LoginID) -> Bool {
        left.site == right.site && left.username.unicodeScalars.elementsEqual(right.username.unicodeScalars)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(site)
        for scalar in username.unicodeScalars { hasher.combine(scalar.value) }
    }

    /// The login an account names, or nil for anything this type did not write.
    public init?(account: String) {
        guard let cut = account.range(of: Self.separator) else { return nil }
        guard let site = PasswordSite(key: String(account[..<cut.lowerBound])) else { return nil }
        guard let id = LoginID(site: site, username: String(account[cut.upperBound...])),
              id.account.unicodeScalars.elementsEqual(account.unicodeScalars)
        else { return nil }
        self = id
    }

    static let separator = "\u{1F}"

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        // C0, DEL, C1, and the line and paragraph separators.
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || scalar.value == 0x2028 || scalar.value == 0x2029
    }
}

/// What lists and the suggestion show of a login: never its password.
public struct SavedLoginSummary: Hashable, Sendable, Identifiable {
    public let id: LoginID
    public let createdAt: Date
    public let modifiedAt: Date

    public init(id: LoginID, createdAt: Date, modifiedAt: Date) {
        self.id = id
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    public var site: PasswordSite { id.site }
    public var username: String { id.username }
}

/// Whether a password may be kept at all: not empty, and no longer than
/// `FixedChoices.passwordsPasswordMaxBytes`. Nothing is ever cut to fit.
public enum PasswordRules {
    public static func canKeep(_ password: SecretText) -> Bool {
        !password.isEmpty && password.byteCount <= FixedChoices.passwordsPasswordMaxBytes
    }
}
