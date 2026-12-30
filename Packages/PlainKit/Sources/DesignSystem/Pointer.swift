#if canImport(UIKit)
import UIKit

/// How Plain's controls answer a trackpad or mouse pointer (docs/ui-reference.md, "iPad"): the
/// system's hover effects. Buttons and rows highlight; cards and tiles lift.
public enum Pointer {
    /// The shape the effect takes: the control's own outline.
    public enum Outline {
        case capsule
        case circle
        case rounded(CGFloat)

        var shape: UIShape {
            switch self {
            case .capsule: .capsule
            case .circle: .circle
            case .rounded(let radius): .rect(cornerRadius: radius)
            }
        }
    }

    public static func highlight(_ view: UIView, _ outline: Outline = .capsule) {
        view.hoverStyle = UIHoverStyle(effect: .highlight, shape: outline.shape)
    }

    public static func lift(_ view: UIView, _ outline: Outline) {
        view.hoverStyle = UIHoverStyle(effect: .lift, shape: outline.shape)
    }
}
#endif
