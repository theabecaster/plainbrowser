import Foundation

/// Which APNs host a device token belongs to. It follows how the build was signed, not its
/// configuration (docs/decisions.md, "Messages: push environments"): sandbox in the simulator and
/// with a development profile, production with a distribution profile. No profile in the bundle
/// means Apple re-signed the build (TestFlight, the App Store): production.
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

    /// The profile is a CMS envelope around a property list, found by its XML bounds. Nil when it
    /// names no push environment.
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
