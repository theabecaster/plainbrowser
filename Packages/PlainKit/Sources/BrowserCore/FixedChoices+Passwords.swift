import Foundation

// Passwords (docs/research/passwords-design.md). In a file of its own so the lanes that edit
// FixedChoices.swift never meet here. The store these describe is built and not yet wired into
// the app: `passwordsFromSystemAutoFill` stays true until the owner's decision D1.
extension FixedChoices {
    /// A saved login belongs to one exact site: `https`, this host, this port. Not the
    /// registrable domain: a sibling host (a user-content or taken-over subdomain) must never be
    /// offered a parent site's password, and exact match fails closed. The cost is typing the
    /// password once more on a second host of the same site.
    public static let passwordsMatchExactSite = true
    /// Passwords are kept and filled on HTTPS sites only: on HTTP anyone on the network reads them.
    public static let passwordsNeedHTTPS = true
    /// Saved logins follow the user through iCloud Keychain (end-to-end encrypted), as AutoFill's
    /// addresses do. A synced Keychain item can't also be guarded by the Keychain's own Face ID
    /// ask (that guard is this-device-only), so the ask is the store's (`PasswordUnlock`).
    public static let passwordsSyncWithKeychain = true
    /// No passcode, no passwords: nothing is saved, listed or filled on a device where iOS can't
    /// ask who is holding it.
    public static let passwordsNeedPasscode = true
    /// As many logins as Plain keeps. A heavy user's export from another browser is a few
    /// hundred; past this a list read on every login field would cost.
    public static let passwordsLimit = 2000
    /// The longest username and password kept, in UTF-8 bytes. Sites cap passwords well below
    /// this; anything longer is a file pasted by mistake or an attack on the import. Nothing is
    /// ever cut short: a longer one is refused.
    public static let passwordsUsernameMaxBytes = 512
    public static let passwordsPasswordMaxBytes = 1024
    /// A fill's or a change's unlock is for one login, used once, and dies after this long. It
    /// is made after the system's yes, so it only has to outlive the hop from that answer to
    /// the read: seconds, not the time the passcode sheet was up.
    public static let passwordsFillUnlockLifetime: TimeInterval = 10
    /// The Passwords screen's unlock dies after this long without a call, and at once when the
    /// screen locks. Long enough to edit one login, short enough that a phone left open on the
    /// list locks by itself.
    public static let passwordsManageUnlockLifetime: TimeInterval = 300
    /// However often it is used, the Passwords screen's unlock never outlives this: the screen
    /// asks again. Fifteen minutes is longer than looking up or tidying a few logins takes, and
    /// short enough that code calling the store in a loop can't hold one unlock open for good.
    public static let passwordsManageUnlockCeiling: TimeInterval = 900
    /// A copied password leaves the clipboard after this long, and never goes to other devices.
    /// A minute is enough to switch to the app that needs it and paste; iOS's own Passwords
    /// app and the common managers clear theirs within a minute or two.
    public static let passwordsClipboardLifetime: TimeInterval = 60
}
