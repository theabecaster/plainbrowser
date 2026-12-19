import Foundation

// Update intros (docs/research/update-intro.md). No per-intro ships flag: the owner forbids off
// switches (2026-12-11), so each intro passes `ships: true` (update-intro.md §13 item 8). The
// Messages flag (`updateIntroMessagesShips`) went with Messages' intro (2026-12-18).
extension FixedChoices {
    /// How long an update intro waits for its check once the splash has ended. The check (one
    /// read of the database the launch already opens) takes milliseconds, and the splash's dive
    /// gives it most of a second; only a `missed` splash ends before it starts. Past this the
    /// person is already in the page or the search, and the intro waits for the next cold launch.
    public static let updateIntroCheckWait: Duration = .seconds(1)

    /// A touch reached the app during the splash's fade: once every finger is up, this long for
    /// what it started to show (a tapped link's load is decided in the page's process, a few
    /// frames later) before the update intro judges the launch screen.
    public static let updateIntroTouchSettle: Duration = .milliseconds(300)
}
