import os

// Passwords (docs/research/passwords-design.md).
extension Signposts {
    /// Interval: a read or a write of the password store (the Keychain), off the main thread.
    /// The message is the operation's fixed name only: never a site, a username or a count.
    public static let passwordsStore: StaticString = "passwords.store"
}
