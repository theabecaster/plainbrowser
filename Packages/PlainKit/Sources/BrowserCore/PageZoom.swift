import Foundation

/// The page menu's zoom: steps in or out of `FixedChoices.pageZoomSteps`.
public enum PageZoom {
    public static let actualSize = 1.0

    public static func zoomedIn(from zoom: Double) -> Double? {
        FixedChoices.pageZoomSteps.first { $0 > zoom + tolerance }
    }

    public static func zoomedOut(from zoom: Double) -> Double? {
        FixedChoices.pageZoomSteps.last { $0 < zoom - tolerance }
    }

    /// `zoom` as the whole percentage the page menu shows ("115%").
    public static func percent(_ zoom: Double) -> Int {
        Int((zoom * 100).rounded())
    }

    /// The nearest step, for a stored value that predates a change of steps.
    public static func nearestStep(to zoom: Double) -> Double {
        FixedChoices.pageZoomSteps.min { abs($0 - zoom) < abs($1 - zoom) } ?? actualSize
    }

    private static let tolerance = 0.001
}
