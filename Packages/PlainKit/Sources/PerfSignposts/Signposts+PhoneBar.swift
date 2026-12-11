import os

// The phone bar's grabber and the swipe up's teaching (owner, 2026-12-11; docs/decisions.md,
// "The phone bar's grabber").
extension Signposts {
    /// Interval: the swipe up's first points on the phone bar, from the finger crossing the start
    /// line to the pan taking over ("swipe") or the page going back to rest ("lift", "sideways",
    /// "bump", "state", "pan", "down").
    public static let barPreLift: StaticString = "bar.preLift"
    /// Event: a tap (or VoiceOver's activate) on the grabber opened the switcher. The switcher's
    /// own intervals (`gallery.open` with "grabber", `gallery.show`) follow.
    public static let barGrabberTap: StaticString = "bar.grabberTap"
    /// Interval: the taught motion, from the lift's start to the page at rest again. The message
    /// is how it ended: "shown", or what cut it short ("touch", "state").
    public static let switcherHint: StaticString = "tab.switcherHint"
    /// Event: the taught motion's moment came and passed without it ("window"), or it retired for
    /// good ("swiped", "count").
    public static let switcherHintSkip: StaticString = "tab.switcherHintSkip"
}
