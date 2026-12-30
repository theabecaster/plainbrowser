import BrowserCore
import CoreGraphics
import Foundation

// The side tabs sidebar's states and drag rules as plain values, free of UIKit so `swift test`
// checks them on macOS.

/// Rail shows favicons only; Expanded shows favicons and titles.
public enum SidebarState: String, Sendable, CaseIterable, Comparable {
    case hidden
    case rail
    case expanded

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

/// How a drag on the sidebar's edge moves it between states: 1:1 between Hidden and the widest
/// allowed state, rubber-banding past it; on release it springs to the state nearest the width the
/// release velocity projects to.
public struct SidebarDrag: Equatable, Sendable {
    /// The widest state the sidebar may rest in now.
    public var widest: SidebarState

    /// How far ahead the release velocity projects, in seconds: a flick reaches the next state, a
    /// slow release stays where the finger left it.
    public static let projection: CGFloat = 0.18
    /// Past the widest state the edge moves at this fraction of the finger.
    public static let rubberBand: CGFloat = 0.25

    public init(widest: SidebarState) {
        self.widest = widest
    }

    public func trackedWidth(_ proposed: CGFloat) -> CGFloat {
        let maximum = widest.width
        if proposed > maximum { return maximum + (proposed - maximum) * Self.rubberBand }
        return max(0, proposed)
    }

    /// `velocity` in points per second (positive widens).
    public func restingState(width: CGFloat, velocity: CGFloat) -> SidebarState {
        let projected = width + velocity * Self.projection
        let candidates = SidebarState.allCases.filter { $0 <= widest }
        return candidates.min { abs($0.width - projected) < abs($1.width - projected) } ?? .hidden
    }
}

/// Where a tab dragged in the sidebar would go.
public enum SidebarDropIntent: Equatable, Sendable {
    case between
    /// Onto the row at `row`: the two become one split once the finger has rested there
    /// (`FixedChoices.sidebarCombineDwell`).
    case combine(row: Int)
    /// The row is a split, or the dragged row is one: no drop.
    case refuse(row: Int)

    public var row: Int? {
        switch self {
        case .between: nil
        case .combine(let row), .refuse(let row): row
        }
    }
}

public enum SidebarCombine {
    /// How far past its band a held row stays held, in points: a finger's tremor.
    public static let combineHysteresis = CGFloat(FixedChoices.sidePaneSnapTickHysteresis)

    /// What the finger at `y` (in the list's content) means over the row at `row`: its middle band
    /// (`FixedChoices.sidebarCombineBand`) is onto it, the rest is between rows. `splitsShow`: a
    /// split can show here; `isDragged`: the row is the dragged one's own; `pairs`: neither row is
    /// a split.
    /// `isHeld`: the finger is already onto this row, and stays onto it until it leaves the band by
    /// `combineHysteresis`.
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

    /// How far apart a split's two icons stand while a pinch spreads them by `travel` points: with
    /// the fingers until the pinch arms, then rubber-banding.
    public static func spread(travel: CGFloat) -> CGFloat {
        let arm = CGFloat(FixedChoices.sidebarSeparateTravel)
        let travel = max(0, travel)
        return travel <= arm ? travel : arm + (travel - arm) / 3
    }

    /// Arms at `sidebarSeparateTravel` and disarms `hapticThresholdHysteresis` back, so fingers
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
