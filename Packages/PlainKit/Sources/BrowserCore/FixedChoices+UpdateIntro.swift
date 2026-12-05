import Foundation

// Update intros and the intro's Messages step (lane msg-update-intro): docs/research/update-intro.md,
// docs/research/messages-update-intro.md, docs/research/messages-placement.md §7.
extension FixedChoices {
    /// The Messages update intro, and the Messages step in onboarding, ship in Plain Dev only: the
    /// owner sees them there (lead, 2026-12-05), while TestFlight, the App Store and a Release
    /// Plain build keep them off until the invite gate lifts, since someone without an invite code
    /// would meet a door they cannot open (messages.md §10; messages-update-intro.md §6). Read from
    /// the bundle id, as `WebBrowserEntitlement` is: Plain Dev is the `.dev` suffix. Onboarding
    /// marks the update intro seen whatever this says, so nobody who onboards now meets it later.
    public static let updateIntroMessagesShips = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
}
