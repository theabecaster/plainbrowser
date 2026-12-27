@testable import BrowserCore
import Foundation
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

    @Test func countSaysWhatIsHidden() {
        // One plural key: without the catalog (package tests) 1 reads "1 tabs hidden"; the
        // catalog words the one form ("1 tab hidden").
        let one = 1
        #expect(PrivateLockRules.hiddenTabs(one) == String(localized: "\(one) tabs hidden"))
        #expect(PrivateLockRules.hiddenTabs(3) == "3 tabs hidden")
    }

    /// Private tabs from the last launch come back off screen, at the end of their window's
    /// private list (the first window when theirs is gone), never into the regular list, and a
    /// tab already open stays as it is.
    @MainActor @Test func restoredPrivateTabsJoinTheirWindowOffScreen() {
        let store = TabStore(session: .empty, now: { Date(timeIntervalSince1970: 0) })
        let window = store.windows[0].id
        let regular = store.open(URL(string: "https://a.example/"))
        let early = store.open(URL(string: "https://b.example/"), isPrivate: true)
        store.select(regular)
        let kept = (0..<2).map { index in
            TabEntry(
                url: URL(string: "https://kept\(index).example/"), title: "Kept \(index)", isPrivate: true,
                createdAt: Date(timeIntervalSince1970: 1), lastActiveAt: Date(timeIntervalSince1970: 2)
            )
        }
        store.restorePrivateTabs(kept, in: WindowID())
        store.restorePrivateTabs([kept[0]], in: window)
        #expect(store.windows[0].privateTabIDs == [early] + kept.map(\.id))
        #expect(store.windows[0].tabIDs == [regular])
        #expect(store.selectedTabID(in: window) == regular, "a launch is never private")
        #expect(store.tabs[kept[1].id]?.lastActiveAt == Date(timeIntervalSince1970: 2))
    }
}
