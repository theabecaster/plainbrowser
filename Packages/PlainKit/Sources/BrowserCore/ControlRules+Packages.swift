import Foundation

/// The pill's package glyph on a carrier's tracking page (packages-from-page, owner 2026-12-19).
public enum PagePackageFace: Equatable, Sendable {
    /// Not a carrier's tracking page with a code (`PackagePages.code(in:)`), or not read yet.
    case hidden
    /// The page's code is not in Packages: outline, a tap opens Add Package with it filled in.
    case unsaved
    /// The page's code is saved: filled, a tap opens that package.
    case saved
}

extension ControlRules {
    /// The package glyph in the resting pill (docs/state-rules.md §3, "Package glyph in the
    /// pill"): `face` is the page's answer, worked out off the main thread from its address. It
    /// shows on a page that is loading or loaded, and in the reader over it; never in a private
    /// tab (Packages are the profile's data, as More's Save Package is never offered there), on
    /// the start screen, on failed and crashed pages, while the field is open and while Hide
    /// Items picks.
    public func pillPackage(_ face: PagePackageFace) -> PagePackageFace {
        guard face != .hidden, state.hasPage, !state.isPrivate, !state.isEditing, !state.isHidingItems else { return .hidden }
        switch state.condition {
        case .loaded, .loading: return face
        case .failed, .crashed, .awaitingResubmit: return state.isReaderOpen ? face : .hidden
        }
    }
}
