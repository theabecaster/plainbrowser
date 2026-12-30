import Foundation

/// What the focused field means while it opened on a page's address (docs/decisions.md, "The page's
/// address in the field"). Replacing the whole text is a new query; changing part of the address
/// edits this page. Both load in the same tab; the intent decides only whether Copy and the field's
/// hint still stand for the page.
public enum AddressFieldIntent: Equatable, Sendable {
    /// Copy shows inside the field; Return loads the address again in the same tab.
    case pageAddress
    /// A new query replaced the address: a submit searches or goes there, in the same tab.
    case newQuery
    /// Part of the address changed: a submit loads in the same tab.
    case editAddress

    /// `range` and `length` are in UTF-16 units of the text before the change.
    public func after(replacing range: Range<Int>, of length: Int, result: String, pageAddress: String) -> Self {
        // Cleared, by the clear button or by deleting everything: what comes next is new.
        if result.isEmpty { return .newQuery }
        // Back to the address exactly (an undo): untouched again, Copy comes back.
        if result == pageAddress { return .pageAddress }
        // Over the whole text it is a new query, as clearing it would be.
        if range.lowerBound <= 0, range.upperBound >= length { return .newQuery }
        // The first change on the address is an edit; a query or an edit stays what it is.
        return self == .pageAddress ? .editAddress : self
    }
}
