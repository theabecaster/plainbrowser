import Foundation

/// What hidden messages decide (docs/decisions.md, "Hidden messages").
extension FixedChoices {
    /// A shown hidden message covers again the moment its chat leaves the screen, its window goes
    /// to the background or the device locks: the phone may be handed over next.
    public static let messagesHiddenCoverOnLeave = true
    /// No grace period after leaving: coming back asks again, as the private lock does. A few
    /// seconds is all an onlooker needs.
    public static let messagesHiddenGraceSeconds: TimeInterval = 0
    /// As the app stops being active with a hidden message on show, a cover goes over the window
    /// so the app switcher's snapshot never shows it (as `privateCoverInSwitcher`).
    public static let messagesHiddenCoverInSwitcher = true
    /// A tap on a cover shows that message alone; Show All shows the rest: someone may be looking
    /// over the shoulder. True would make a tap show every hidden message in the chat.
    public static let messagesHiddenTapShowsAll = false
    /// The most hidden marks the account's settings record carries, which is capped at 64 KiB: 500
    /// stay near 40 KB. Past it a mark stays on the phone that made it, never dropped.
    public static let messagesHiddenSyncedMarks = 500
    /// The cover's width as a multiple of its height (a one-line bubble's at the text size in
    /// use): wide enough to read as a bubble, not a dot, and the same for every covered message,
    /// so its size says nothing of what it holds.
    public static let messagesHiddenCoverAspect = 2.2
    /// How often a Hide set on this device checks whether the published list and the open thread
    /// show it yet (`MessagesService.settle`). It ends on what they show, never on time.
    public static let messagesHiddenAheadSeconds: TimeInterval = 0.5
    /// Checks an Unhide waits for the published state before the store's word wins (10 s): an
    /// Unhide another phone undid must not keep showing here. A Hide has no limit.
    public static let messagesHiddenUnhideWaits = 20
}
