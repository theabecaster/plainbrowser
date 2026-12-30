import Foundation

/// The pill's package glyph on a carrier's tracking page.
public enum PagePackageFace: Equatable, Sendable {
    /// Not a carrier's tracking page with a code (`PackagePages.code(in:)`), or not read yet.
    case hidden
    /// The page's code is not in Packages: outline, a tap opens Add Package with it filled in.
    case unsaved
    /// The page's code is saved: filled, a tap opens that package.
    case saved
}

extension ControlRules {
    /// docs/state-rules.md §3, "Package glyph in the pill". `face` is worked out off the main
    /// thread from the page's address. Never in a private tab: Packages are the profile's data.
    public func pillPackage(_ face: PagePackageFace) -> PagePackageFace {
        guard face != .hidden, state.hasPage, !state.isPrivate, !state.isEditing, !state.isHidingItems else { return .hidden }
        switch state.condition {
        case .loaded, .loading: return face
        case .failed, .crashed, .awaitingResubmit: return state.isReaderOpen ? face : .hidden
        }
    }
}
