#if canImport(UIKit)
import UIKit

/// Whether what a view belongs to is private. The accent, its steps on glass and paper, a press
/// and a sheet's cards follow it (`Palette`): Coal's ink on Coal, Lagoon Blue on Paper, so a control
/// inside a private surface never brings the regular blue along. Set with `setPrivateLook` where
/// the surface turns private; a view asks for `Palette.accent` as ever. A view that resolves one
/// of those colors for a layer watches this trait beside light and dark: in the dark app, going
/// private changes only this one.
public nonisolated struct PrivateLook: UITraitDefinition {
    public static let defaultValue = false
    public static let affectsColorAppearance = true
    public static let identifier = "dev.abrahamgonzalez.plainbrowser.privateLook"
    public static let name = "PrivateLook"

    /// What a private surface resolves its colors with, for one resolved before it is on that surface.
    public static let traits = UITraitCollection {
        $0.userInterfaceStyle = .dark
        $0[PrivateLook.self] = true
    }
}

extension UIView {
    /// The private look for this view and all in it: drawn dark, with Coal's ink as the accent.
    public func setPrivateLook(_ isPrivate: Bool) {
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        setPrivateAccent(isPrivate)
    }

    /// Coal's ink as the accent alone, for a view whose light or dark is decided elsewhere.
    public func setPrivateAccent(_ isPrivate: Bool) {
        if isPrivate {
            traitOverrides[PrivateLook.self] = true
        } else if traitOverrides.contains(PrivateLook.self) {
            traitOverrides.remove(PrivateLook.self)
        }
    }
}

extension UIViewController {
    /// The private look for a controller presented on its own (a sheet, a popover).
    public func setPrivateLook(_ isPrivate: Bool) {
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        if isPrivate {
            traitOverrides[PrivateLook.self] = true
        } else if traitOverrides.contains(PrivateLook.self) {
            traitOverrides.remove(PrivateLook.self)
        }
    }
}
#endif
