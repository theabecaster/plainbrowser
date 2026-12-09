#if canImport(UIKit)
@testable import DesignSystem
import Testing
import UIKit

/// The fold, occlusion and vertical bar readings: on iOS 27.1 and later they are UIKit's own,
/// unchanged; on 27.0 (no phone that folds) they read "none".
@MainActor @Suite struct FoldTraitsTests {
    private func viewInWindow() -> (UIWindow, UIView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let view = UIView(frame: window.bounds)
        window.addSubview(view)
        return (window, view)
    }

    @Test func theReadingsAreUIKitsOwn() {
        let (window, view) = viewInWindow()
        defer { window.isHidden = true }
        if #available(iOS 27.1, *) {
            let division = view.reservedRegions(kind: .division, options: .includeInactive).first
            #expect(view.foldRegion?.frame == division?.frame)
            #expect(view.foldRegion?.isActive == division?.isActive)
            let all = view.reservedRegions(kind: .occlusion, options: .includeInactive)
            #expect(view.occlusionRegions(includeInactive: true).map(\.frame) == all.map(\.frame))
            #expect(view.occlusionRegions(includeInactive: true).map(\.margins) == all.map(\.margins))
            #expect(view.occlusionRegions(includeInactive: true).map(\.isActive) == all.map(\.isActive))
            #expect(view.occlusionRegions().map(\.frame) == view.reservedRegions(kind: .occlusion).map(\.frame))
            let edge = view.traitCollection.verticalBarEdge
            let expected: VerticalBarSide = edge == .leading ? .leading : edge == .trailing ? .trailing : .none
            #expect(view.traitCollection.verticalBarSide == expected)
        } else {
            #expect(view.foldRegion == nil)
            #expect(view.occlusionRegions(includeInactive: true).isEmpty)
            #expect(view.traitCollection.verticalBarSide == .none)
        }
    }

    @Test func regionsCompareByValue() {
        let region = ScreenRegion(frame: CGRect(x: 455.5, y: 0, width: 40, height: 669), isActive: false)
        #expect(region == ScreenRegion(frame: region.frame, margins: .zero, isActive: false))
        #expect(region != ScreenRegion(frame: region.frame, isActive: true))
    }
}
#endif
