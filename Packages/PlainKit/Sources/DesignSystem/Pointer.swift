#if canImport(UIKit)
import UIKit

/// How Plain's controls answer a trackpad or mouse pointer (iPad, docs/ui-reference.md, "iPad"):
/// the system's hover effects, set once on the view, never drawn by Plain. Buttons and rows
/// highlight under the pointer; cards and tiles lift. Touch and the iPhone see nothing of it:
/// `hoverStyle` acts only while a pointer hovers. Hover makes no haptics (the app-wide haptics
/// plan).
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

    /// A button or row: a highlight in its outline.
    public static func highlight(_ view: UIView, _ outline: Outline = .capsule) {
        view.hoverStyle = UIHoverStyle(effect: .highlight, shape: outline.shape)
    }

    /// A card or tile: it lifts toward the pointer.
    public static func lift(_ view: UIView, _ outline: Outline) {
        view.hoverStyle = UIHoverStyle(effect: .lift, shape: outline.shape)
    }
}
#endif
