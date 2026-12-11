import Foundation

/// Which APNs host a device token belongs to. The token's environment follows how the build was
/// signed, not its configuration (docs/decisions.md, "Messages: push environments"):
///
/// | Build | Signed with | Token |
/// |---|---|---|
/// | Simulator | none | sandbox |
/// | Plain Dev, Debug or Release, installed from Xcode or the scripts | a development profile | sandbox |
/// | Plain Dev, ad hoc | a distribution profile | production |
/// | Plain from TestFlight or the App Store | re-signed by Apple, no embedded profile | production |
///
/// So the app reads the profile it was signed with: `aps-environment` in
/// `embedded.mobileprovision`. No profile in the bundle means Apple signed it: production.
public enum PushEnvironment {
    public static func isSandbox(bundle: Bundle = .main) -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url)
        else { return false }
        return isSandbox(profile: data) ?? false
        #endif
    }

    /// The profile is a CMS envelope around a property list; the list is found by its XML bounds.
    /// Nil when the profile names no push environment.
    public static func isSandbox(profile: Data) -> Bool? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: profile[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let value = entitlements["aps-environment"] as? String
        else { return nil }
        return value == "development"
    }
}
