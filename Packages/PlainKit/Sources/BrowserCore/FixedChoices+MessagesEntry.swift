import Foundation

/// Messages' entry points (docs/decisions.md, "Messages, easy to find"). Sizes are points.
extension FixedChoices {
    /// The start screen's count stops at this and reads "99+": a badge stays one short capsule,
    /// as the system's do.
    public static let messagesBadgeCap = 99
    /// The red dot on the pill's glyph and on More: the size of the system's indicator badge on a
    /// bar button (`UIBarButtonItem.Badge.indicator()`), so it reads as the iOS dot it is.
    public static let messagesDotDiameter = 8.0
    /// A post opened from a thread while the side pane is wider than Narrow steps the pane down to
    /// Narrow, so the post that just opened is plainly in sight. The user's own resize is the undo.
    public static let messagesLinkNarrowsPane = true
    /// Already Narrow, the page that opened comes out from under the pane by this much, from
    /// this opacity: enough to catch the eye beside a thread, short of a page change's motion.
    public static let messagesPageArrivalTravel = 28.0
    public static let messagesPageArrivalDim = 0.6
}

// Plain Team's places.
extension FixedChoices {
    /// How long a place's screen takes to come to rest before its mark goes out:
    /// `Motion.surfaceArrive` and a few frames. A mark that pulses under a screen still moving is
    /// lost in the motion.
    public static let helpPlaceSettle: Double = 0.45
    /// A mark's target wider than this share of the window keeps the tint and does not scale:
    /// a full-width row grown by `Motion.pulseScale` would push past its card's margins.
    public static let helpPlaceMarkScalesBelow = 0.6
    /// How long an Open to a sheet's row (Settings, the Passport) may take before it ends as
    /// missing: past this the sheet refused or never built the row, and a later mark would land on
    /// a screen the person has moved on from.
    public static let helpPlaceGivesUpAfter: Double = 8
}
