@testable import BrowserCore
import Testing

/// docs/state-rules.md, "Private lock".
@Suite struct PrivateLockRulesTests {
    @Test func buttonNamesWhatAsks() {
        #expect(PrivateLockRules.unlockTitle(.faceID) == "Unlock with Face ID")
        #expect(PrivateLockRules.unlockTitle(.touchID) == "Unlock with Touch ID")
        #expect(PrivateLockRules.unlockTitle(.opticID) == "Unlock with Optic ID")
        #expect(PrivateLockRules.unlockTitle(.none) == "Unlock")
        #expect(PrivateLockRules.unlockSymbol(.none) == "lock.fill")
    }

    @Test func locksOnlyWithAPrivatePageAndAPasscode() {
        #expect(PrivateLockRules.locks(hasPrivatePages: true, canAuthenticate: true))
        // An empty private tab has nothing to hide (Safari leaves it unlocked).
        #expect(!PrivateLockRules.locks(hasPrivatePages: false, canAuthenticate: true))
        // No passcode: nothing could open it again.
        #expect(!PrivateLockRules.locks(hasPrivatePages: true, canAuthenticate: false))
    }

    @Test func titleIsSafaris() {
        #expect(PrivateLockRules.lockedTitle == "Private Browsing is Locked")
    }
}
