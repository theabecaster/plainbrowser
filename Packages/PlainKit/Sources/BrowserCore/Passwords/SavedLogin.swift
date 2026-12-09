import Foundation

/// What names one saved login: its site and its username. The same login saved on two devices
/// is the same login (docs/research/passwords-design.md, "Where a password lives").
public struct LoginID: Hashable, Sendable {
    public let site: PasswordSite
    /// As typed, without the spaces around it (a keyboard adds one after an address, and no
    /// site means it; a tab or a line break is not a space and is refused like any control
    /// character), and otherwise scalar for scalar: no case folding and no Unicode
    /// normalization, because what is filled must be what the site was given when the login
    /// was made. Empty for a site that asks for a password alone.
    public let username: String

    /// Nil when the username can't be kept: longer than `FixedChoices.passwordsUsernameMaxBytes`,
    /// with a control character in it (a line break, a tab, the separator the store uses), or
    /// with a direction override, which would let one name read as another where it is shown.
    public init?(site: PasswordSite, username: String) {
        let trimmed = username.trimmingCharacters(in: Self.spaces)
        guard trimmed.utf8.count <= FixedChoices.passwordsUsernameMaxBytes else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { Self.isControl($0) || Self.isDirectionOverride($0) }) else { return nil }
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
        // Cut at the scalar, not the character: a username may start with a combining mark,
        // which Swift would join to the separator and then find no separator at all.
        let scalars = account.unicodeScalars
        guard let cut = scalars.firstIndex(of: Self.separatorScalar) else { return nil }
        guard let site = PasswordSite(key: String(scalars[..<cut])) else { return nil }
        guard let id = LoginID(site: site, username: String(scalars[scalars.index(after: cut)...])),
              id.account.unicodeScalars.elementsEqual(scalars)
        else { return nil }
        self = id
    }

    static let separatorScalar: Unicode.Scalar = "\u{1F}"
    static let separator = String(separatorScalar)

    /// Spaces only (Unicode's space separators): a tab is a control character.
    private static let spaces: CharacterSet = {
        var set = CharacterSet.whitespaces
        set.remove(charactersIn: "\t")
        return set
    }()

    private static func isDirectionOverride(_ scalar: Unicode.Scalar) -> Bool {
        // The embeddings, overrides and isolates, the two marks, and the Arabic letter mark.
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
            || scalar.value == 0x200E || scalar.value == 0x200F || scalar.value == 0x061C
    }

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
    /// False for a login a newer Plain wrote in a form this build can't read: it is listed, and
    /// can be deleted, and nothing else.
    public let isReadable: Bool

    public init(id: LoginID, createdAt: Date, modifiedAt: Date, isReadable: Bool = true) {
        self.id = id
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.isReadable = isReadable
    }

    public var site: PasswordSite { id.site }
    public var username: String { id.username }
}

/// Whether a password may be kept at all: text (UTF-8), not empty, and no longer than
/// `FixedChoices.passwordsPasswordMaxBytes`. Nothing is ever cut to fit.
public enum PasswordRules {
    public static func canKeep(_ password: SecretText) -> Bool {
        !password.isEmpty && password.byteCount <= FixedChoices.passwordsPasswordMaxBytes && password.isValidUTF8
    }
}
