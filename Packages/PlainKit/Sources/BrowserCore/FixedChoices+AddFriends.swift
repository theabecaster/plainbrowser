import Foundation

// Add Friends' fixed choices (docs/research/add-friends-redesign.md §3.9). In a file of its own so
// the Messages lanes never meet in FixedChoices.swift.
extension FixedChoices {
    /// A typed username is looked up after typing pauses this long: long enough that a word in
    /// the middle of typing is not looked up, short enough to feel like it answers.
    public static let addFriendsLookupPause: TimeInterval = 1
    /// Lookups without Return per Add Friends screen: the server allows 60 an hour (api §4), and
    /// Return still looks up after these are spent.
    public static let addFriendsAutoLookups = 10
    /// The shortest username looked up without Return: shorter prefixes are rarely whole names.
    public static let addFriendsLookupMinLength = 3
    /// Friend requests shown before Show All: enough to answer at a glance, few enough that
    /// Nearby and the in-person ways stay on the first screen.
    public static let addFriendsRequestsShown = 3
    /// People Nearby alone this long says what the other person needs to do: a first scan of the
    /// network finds a phone that is there within a few seconds.
    public static let addFriendsLookingHintDelay: TimeInterval = 5
    /// Add's spinner shows only when the wait is noticeable (the slow line's rule).
    public static let addFriendsSpinnerDelay: TimeInterval = 1
}
