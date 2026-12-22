import Foundation

/// Whether this build signs with Apple's web-browser entitlement (`com.apple.developer.web-browser`):
/// passkeys and AutoFill in web pages, and Plain as a choice of default browser.
///
/// Apple granted it to one app id (2026-12-02): the TestFlight and App Store app. Plain Dev
/// (`PLAIN_BUNDLE_SUFFIX=.dev`) signs with `Plain/Plain.dev.entitlements`, without it, so there
/// the passkey fallback stays on and the default-browser prompts stay away. Read from the bundle
/// id because iOS gives an app no public way to read its own entitlements.
public nonisolated enum WebBrowserEntitlement {
    /// The app id Apple granted the entitlement to.
    public static let grantedBundleID = "dev.abrahamgonzalez.plainbrowser"

    /// True in the app Apple granted it to (and its simulator builds, which sign with the same file).
    public static let isPresent = isGranted(bundleID: Bundle.main.bundleIdentifier)

    public static func isGranted(bundleID: String?) -> Bool { bundleID == grantedBundleID }

    /// True in Plain Dev only: it can't be the default browser, so the intro's default page plays
    /// its answered state there without opening Settings, for the owner to judge. The exact id,
    /// never "not entitled": a wrongly signed build must never say Plain is the default.
    public static let isRehearsal = isRehearsal(bundleID: Bundle.main.bundleIdentifier)

    public static func isRehearsal(bundleID: String?) -> Bool { bundleID == grantedBundleID + ".dev" }
}
