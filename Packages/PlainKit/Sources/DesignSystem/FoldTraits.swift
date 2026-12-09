#if canImport(UIKit)
import UIKit

/// The foldable-phone readings UIKit added in iOS 27.1 (the fold and the screen's cutouts as
/// reserved regions, the vertical bar's edge), as plain values that also exist on iOS 27.0.
///
/// iOS 27.1 shipped for the iPhone Duo only; every other iPhone went from 27.0 to 27.2. So a
/// phone on 27.0 never folds and has no vertical bar: these read "none" there, the same values
/// UIKit itself reports on a phone that doesn't fold on 27.2. From 27.1 on they pass UIKit's
/// answer through unchanged.
public struct ScreenRegion: Equatable, Sendable {
    public var frame: CGRect
    /// UIKit's margins around the region (`UIView.ReservedRegion.margins`).
    public var margins: UIEdgeInsets
    public var isActive: Bool

    public init(frame: CGRect, margins: UIEdgeInsets = .zero, isActive: Bool = true) {
        self.frame = frame
        self.margins = margins
        self.isActive = isActive
    }
}

/// Which side of the window the system's vertical bar takes (`UITraitCollection.verticalBarEdge`).
public enum VerticalBarSide: Equatable, Sendable {
    case none, leading, trailing
}

public extension UIView {
    /// The fold (`reservedRegions(kind: .division, options: .includeInactive).first`), active or
    /// not; nil where the phone doesn't fold, and always on iOS 27.0.
    var foldRegion: ScreenRegion? {
        guard #available(iOS 27.1, *) else { return nil }
        return reservedRegions(kind: .division, options: .includeInactive).first.map(ScreenRegion.init)
    }

    /// The screen's occluded regions (camera, status items: `reservedRegions(kind: .occlusion)`),
    /// with inactive ones when asked; none on iOS 27.0.
    func occlusionRegions(includeInactive: Bool = false) -> [ScreenRegion] {
        guard #available(iOS 27.1, *) else { return [] }
        let regions = includeInactive
            ? reservedRegions(kind: .occlusion, options: .includeInactive)
            : reservedRegions(kind: .occlusion)
        return regions.map(ScreenRegion.init)
    }
}

public extension UITraitCollection {
    /// The system's vertical bar edge; `.none` on iOS 27.0, which has no vertical bar.
    var verticalBarSide: VerticalBarSide {
        guard #available(iOS 27.1, *) else { return .none }
        switch verticalBarEdge {
        case .leading: return .leading
        case .trailing: return .trailing
        default: return .none
        }
    }
}

@available(iOS 27.1, *)
private extension ScreenRegion {
    init(_ region: UIView.ReservedRegion) {
        self.init(frame: region.frame, margins: region.margins, isActive: region.isActive)
    }
}
#endif
