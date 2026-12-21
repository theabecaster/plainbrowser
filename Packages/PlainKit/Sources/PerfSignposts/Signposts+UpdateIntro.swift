import os

// Update intros (lane msg-update-intro, docs/research/update-intro.md §12.1). Every message
// starts with the intro's id.
extension Signposts {
    /// Event: before the first frame, an update intro might show (`UpdateIntroRules.mightShow`).
    public static let updateIntroEligible: StaticString = "updateIntro.eligible"
    /// Event: the browser took the update intro's keyboard hold beside the splash's.
    public static let updateIntroHold: StaticString = "updateIntro.hold"
    /// Interval (off the main thread): the intro's eligibility check, from start to its answer.
    public static let updateIntroChecks: StaticString = "updateIntro.checks"
    /// Event: the check missed its wait after the splash; the keyboard is given back and the
    /// attempt goes on waiting for the answer (`UpdateIntroAttempt.checkIsLate`).
    public static let updateIntroLate: StaticString = "updateIntro.late"
    /// Event: once per eligible attempt, `show` or the reason it was abandoned.
    public static let updateIntroDecide: StaticString = "updateIntro.decide"
    /// Interval: from the splash's end to the update intro's window on screen.
    public static let updateIntroBuild: StaticString = "updateIntro.build"
    /// Animation interval: the update intro arriving, until its last part settled.
    public static let updateIntroShow: StaticString = "updateIntro.show"
    /// Event: the update intro closed; the message names how (done, notNow, skip, command...).
    public static let updateIntroEnd: StaticString = "updateIntro.end"
    /// Event: a tap on the Messages step's sign-in buttons (onboarding or an update intro); the
    /// message names the button.
    public static let introMessagesAction: StaticString = "intro.messagesAction"
    /// Animation interval: the Packages slide's demo (the strip's glyph filling in, the status
    /// moving on), by itself on arrival.
    public static let introPackagesDemo: StaticString = "intro.packagesDemo"
}
