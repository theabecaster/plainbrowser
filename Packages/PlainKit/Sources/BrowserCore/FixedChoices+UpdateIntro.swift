import Foundation

// Update intros and the intro's Messages step (lane msg-update-intro): docs/research/update-intro.md,
// docs/research/messages-update-intro.md, docs/research/messages-placement.md §7.
extension FixedChoices {
    /// The Messages update intro, and the Messages step in onboarding, ship in every build. They
    /// were Plain Dev only while Messages waited for the owner's approval of the chat design (lead,
    /// 2026-12-05: "the flag flips with that"). The owner approved the Messages TestFlight release
    /// on 2026-12-06, and the invite gate is off since 2026-12-05, so anyone can sign up from them.
    /// Onboarding marks the update intro seen either way, so nobody who onboards meets it later.
    public static let updateIntroMessagesShips = true

    /// How long an update intro waits for its check once the splash has ended. The check (two
    /// Keychain reads, one network path answer) takes milliseconds, and the splash's dive gives it
    /// most of a second; only a `missed` splash ends before it starts. Past this the keyboard is
    /// given back and the attempt waits on: a late answer still shows it while the browser is as
    /// the launch left it, else the next return to Plain tries again (owner bug, build
    /// 2612191358: the first launch after an update is the slow one).
    public static let updateIntroCheckWait: Duration = .seconds(1)

    /// A touch reached the app during the splash's fade: once every finger is up, this long for
    /// what it started to show (a tapped link's load is decided in the page's process, a few
    /// frames later) before the update intro judges the launch screen.
    public static let updateIntroTouchSettle: Duration = .milliseconds(300)
}
