import Foundation
@testable import FeatureUI
import Testing

/// Apple sends the name once: it is kept until the profile has it.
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

    @Test func keptByAccountUntilForgotten() {
        let defaults = defaults()
        AppleNameMemory.remember("  Abe G ", account: "a1", defaults: defaults)
        #expect(AppleNameMemory.name(account: "a1", defaults: defaults) == "Abe G")
        #expect(AppleNameMemory.name(account: "a2", defaults: defaults) == nil)
        // An empty name clears it: a name cleared on purpose stays clear.
        AppleNameMemory.remember(" ", account: "a1", defaults: defaults)
        #expect(AppleNameMemory.name(account: "a1", defaults: defaults) == nil)
        AppleNameMemory.remember("Abe", account: "a1", defaults: defaults)
        AppleNameMemory.forget(account: "a1", defaults: defaults)
        #expect(AppleNameMemory.name(account: "a1", defaults: defaults) == nil)
    }

    @Test func thePendingNameIsTakenOnce_andNotWhenOld() {
        let defaults = defaults()
        let now = Date()
        AppleNameMemory.rememberPending("Abe", now: now, defaults: defaults)
        #expect(AppleNameMemory.takePending(for: "a1", now: now.addingTimeInterval(5), defaults: defaults) == "Abe")
        #expect(AppleNameMemory.name(account: "a1", defaults: defaults) == "Abe")
        #expect(AppleNameMemory.takePending(for: "a2", now: now, defaults: defaults) == nil)
        AppleNameMemory.rememberPending("Abe", now: now, defaults: defaults)
        #expect(AppleNameMemory.takePending(for: "a3", now: now.addingTimeInterval(AppleNameMemory.pendingLife + 1), defaults: defaults) == nil)
        #expect(AppleNameMemory.name(account: "a3", defaults: defaults) == nil)
    }
}
