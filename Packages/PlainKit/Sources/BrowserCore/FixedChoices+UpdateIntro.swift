import Foundation

// Update intros and the intro's Messages step.
extension FixedChoices {
    /// The Messages update intro, and the Messages step in onboarding, ship in every build.
    /// Onboarding marks the update intro seen, so nobody who onboards meets it later.
    public static let updateIntroMessagesShips = true

    /// How long an update intro waits for its check once the splash has ended. Past this the
    /// keyboard is given back and the attempt waits on: a late answer still shows it while the
    /// browser is as the launch left it, else the next return to Plain tries again.
    public static let updateIntroCheckWait: Duration = .seconds(1)

    /// A touch reached the app during the splash's fade: once every finger is up, this long for
    /// what it started to show (a tapped link's load is decided a few frames later) before the
    /// update intro judges the launch screen.
    public static let updateIntroTouchSettle: Duration = .milliseconds(300)
}
