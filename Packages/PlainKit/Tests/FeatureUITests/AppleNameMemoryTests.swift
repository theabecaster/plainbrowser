import Foundation
@testable import FeatureUI
import Testing

/// Apple sends the name once: it is kept until a sign-in carries it to the engine.
struct AppleNameMemoryTests {
    private func defaults() -> UserDefaults {
        let name = "AppleNameMemoryTests.\(UUID().uuidString)"
        let made = UserDefaults(suiteName: name)!
        made.removePersistentDomain(forName: name)
        return made
    }

    private func credential(_ given: String?, _ family: String?, user: String = "001.abc") -> AppleCredential {
        var made = AppleCredential(identityToken: "t", authorizationCode: "c", nonce: "n", givenName: given, familyName: family)
        made.user = user
        return made
    }

    @Test func aLaterSignInGetsTheFirstOnesName() {
        let defaults = defaults()
        _ = AppleNameMemory.fill(credential("Abe", "Gonzalez"), defaults: defaults)
        let later = AppleNameMemory.fill(credential(nil, nil), defaults: defaults)
        #expect(later.givenName == "Abe")
        #expect(later.familyName == "Gonzalez")
        // Another person's sign-in never gets it.
        #expect(AppleNameMemory.fill(credential(nil, nil, user: "002.xyz"), defaults: defaults).givenName == nil)
    }

    @Test func forgottenOnceSaved() {
        let defaults = defaults()
        _ = AppleNameMemory.fill(credential("Abe", nil), defaults: defaults)
        AppleNameMemory.forget(user: "001.abc", defaults: defaults)
        #expect(AppleNameMemory.fill(credential(nil, nil), defaults: defaults).givenName == nil)
    }
}
