import Foundation

/// What hidden messages decide (docs/decisions.md, "Hidden messages"; lane `hidden-media`).
extension FixedChoices {
    /// A shown hidden message covers again the moment its chat leaves the screen, its window goes
    /// to the background or the device locks: the case is a phone handed over or seen over a
    /// shoulder, and a visit is the one stretch the owner chose to look.
    public static let messagesHiddenCoverOnLeave = true
    /// No grace period after leaving: coming back asks again, as the private lock does. A few
    /// seconds is all an onlooker needs.
    public static let messagesHiddenGraceSeconds: TimeInterval = 0
    /// As the app stops being active with a hidden message on show, a cover goes over the window
    /// so the app switcher's snapshot never shows it (as `privateCoverInSwitcher`).
    public static let messagesHiddenCoverInSwitcher = true
    /// The most hidden marks the account's settings record carries. The record is sealed and
    /// capped at 64 KiB; a mark is about 40 bytes and its chat's id 40 more, so 500 marks stay near
    /// 40 KB even when each is in a chat of its own. Past it a mark stays on the phone that made it,
    /// never dropped. Hide Media covers a whole chat for anyone who needs more.
    public static let messagesHiddenSyncedMarks = 500
    /// The cover's width as a multiple of its height (a one-line bubble's at the text size in
    /// use): wide enough to read as a bubble, not a dot, and the same for every covered message,
    /// so its size says nothing of what it holds.
    public static let messagesHiddenCoverAspect = 2.2
    /// How often a Hide set on this device checks whether the published list and the open
    /// thread show it yet (`MessagesService.settle`). It ends on what they show, never on time
    /// (Codex code round 5); the list and a thread usually publish within a frame or two, so the
    /// first check, right after the store took it, mostly ends it, and this only paces a slow one.
    public static let messagesHiddenAheadSeconds: TimeInterval = 0.5
    /// Checks an Unhide waits for the published state before the store's word wins (10 s): an
    /// Unhide another phone undid meanwhile must not keep showing here. A Hide has no limit: it
    /// stays covered until the published state shows it.
    public static let messagesHiddenUnhideWaits = 20
    /// After the extension's snapshot is seen to hold a chat's new hiding, delivered rows of it up
    /// to this long after go too: the extension may have been building a push with the snapshot
    /// from before (it has 30 s), and the sweep sees the snapshot a moment after it is written.
    public static let messagesHiddenSweepSeconds: TimeInterval = 60
    /// How soon a sweep runs again while the extension's snapshot is not yet seen to hold the
    /// change, or the sweep could not run: short, as rows keep going until then.
    public static let messagesHiddenSweepRetrySeconds: TimeInterval = 5
}
