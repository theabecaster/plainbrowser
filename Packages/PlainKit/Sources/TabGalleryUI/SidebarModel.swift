import BrowserCore
import CoreGraphics
import Foundation

// The side tabs sidebar's states and drag rules as plain values, free of UIKit so `swift test`
// checks them on macOS (docs/plan.md, section 6, "Side tabs design").

/// The sidebar's resting states. Hidden shows no sidebar; Rail shows favicons only; Expanded shows
/// favicons and titles.
public enum SidebarState: String, Sendable, CaseIterable, Comparable {
    case hidden
    case rail
    case expanded

    /// The sidebar's width at rest.
    public var width: CGFloat {
        switch self {
        case .hidden: 0
        case .rail: CGFloat(FixedChoices.sidebarRailWidth)
        case .expanded: CGFloat(FixedChoices.sidebarExpandedWidth)
        }
    }

    private var order: Int {
        switch self {
        case .hidden: 0
        case .rail: 1
        case .expanded: 2
        }
    }

    public static func < (lhs: SidebarState, rhs: SidebarState) -> Bool { lhs.order < rhs.order }
}

/// How a drag on the sidebar's edge moves it between states: the edge follows the finger 1:1
/// between Hidden and the widest allowed state and rubber-bands past it; on release it springs to
/// the state nearest the width the release velocity projects to.
public struct SidebarDrag: Equatable, Sendable {
    /// The widest state the sidebar may rest in now (Rail while a split shows or the screen is
    /// partly folded).
    public var widest: SidebarState

    /// How far ahead the release velocity projects, in seconds: about a spring's quarter period,
    /// so a flick reaches the next state but a slow release stays where the finger left it.
    public static let projection: CGFloat = 0.18
    /// Past the widest state the edge moves at this fraction of the finger.
    public static let rubberBand: CGFloat = 0.25

    public init(widest: SidebarState) {
        self.widest = widest
    }

    /// The sidebar's width while the finger has moved it to `proposed`.
    public func trackedWidth(_ proposed: CGFloat) -> CGFloat {
        let maximum = widest.width
        if proposed > maximum { return maximum + (proposed - maximum) * Self.rubberBand }
        return max(0, proposed)
    }

    /// Where the sidebar rests when the finger lifts at `width` moving at `velocity` points per
    /// second (positive widens).
    public func restingState(width: CGFloat, velocity: CGFloat) -> SidebarState {
        let projected = width + velocity * Self.projection
        let candidates = SidebarState.allCases.filter { $0 <= widest }
        return candidates.min { abs($0.width - projected) < abs($1.width - projected) } ?? .hidden
    }
}

/// Where a tab dragged in the sidebar would go: between two rows (the reorder), onto a row (a
/// split with it), or onto a row it can't pair with (owner, 2026-12-02: "hover a tab over
/// another one and make them one split").
public enum SidebarDropIntent: Equatable, Sendable {
    /// Between rows: the drag reorders, as before.
    case between
    /// Onto the row at `row`: the two become one split once the finger has rested there
    /// (`FixedChoices.sidebarCombineDwell`).
    case combine(row: Int)
    /// Onto a row that can't take it (a split, or the dragged row is a split): no drop.
    case refuse(row: Int)

    /// The row the finger is on, when it is onto one.
    public var row: Int? {
        switch self {
        case .between: nil
        case .combine(let row), .refuse(let row): row
        }
    }
}

/// The rule behind `SidebarDropIntent`, free of UIKit so `swift test` checks it.
public enum SidebarCombine {
    /// How far past its band a held row stays held, in points: a finger's tremor, the side pane's
    /// snap hysteresis.
    public static let combineHysteresis = CGFloat(FixedChoices.sidePaneSnapTickHysteresis)

    /// What the finger at `y` (in the list's content) means over the row at `row`, whose frame
    /// runs from `rowMinY` for `rowHeight`: its middle band (`FixedChoices.sidebarCombineBand`)
    /// is onto it, the rest is between rows. `splitsShow`: a split can show here (elsewhere every
    /// place is between rows); `isDragged`: the row is the dragged one's own; `pairs`: neither
    /// row is a split, so the two can become one. `isHeld`: the finger is already onto this row:
    /// it stays onto it until it leaves the band by `combineHysteresis`, so a finger resting on the
    /// band's edge never flips between the two, and the gaps above and below still reorder.
    public static func intent(
        y: CGFloat, row: Int, rowMinY: CGFloat, rowHeight: CGFloat, isDragged: Bool, splitsShow: Bool, pairs: Bool,
        isHeld: Bool = false
    ) -> SidebarDropIntent {
        guard splitsShow, !isDragged, rowHeight > 0 else { return .between }
        let base = rowHeight * CGFloat(FixedChoices.sidebarCombineBand)
        let band = isHeld ? min(rowHeight, base + 2 * combineHysteresis) : base
        let top = rowMinY + (rowHeight - band) / 2
        guard y >= top, y <= top + band else { return .between }
        return pairs ? .combine(row: row) : .refuse(row: row)
    }

    /// How far apart a split's two icons stand while a pinch spreads them by `travel` points:
    /// they follow the fingers until the pinch arms, then rubber-band (a third of the finger).
    public static func spread(travel: CGFloat) -> CGFloat {
        let arm = CGFloat(FixedChoices.sidebarSeparateTravel)
        let travel = max(0, travel)
        return travel <= arm ? travel : arm + (travel - arm) / 3
    }

    /// Whether a pinch that has spread `travel` points is armed to separate, given whether it was:
    /// it arms at `sidebarSeparateTravel` and disarms `hapticThresholdHysteresis` back, so fingers
    /// resting on the line never chatter.
    public static func separateArmed(travel: CGFloat, wasArmed: Bool) -> Bool {
        let arm = CGFloat(FixedChoices.sidebarSeparateTravel)
        return wasArmed ? travel > arm - FixedChoices.hapticThresholdHysteresis : travel >= arm
    }

    /// The same for a trackpad's pinch, which reports only a scale.
    public static func separateArmed(scale: CGFloat, wasArmed: Bool) -> Bool {
        let arm = CGFloat(FixedChoices.sidebarSeparateTrackpadScale)
        return wasArmed ? scale > arm - 0.1 : scale >= arm
    }
}
