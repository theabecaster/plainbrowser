import Foundation

/// The window a Plain Team card opens its place in. The shell implements it
/// (`BrowserViewController+HelpPlaces`); the chat never reaches into the browser any other way.
@MainActor
public protocol HelpPlaceOpening: AnyObject {
    func helpPlaceContext() -> HelpPlaceContext
    /// The read-only value the card shows beside the place's name ("Google" for Search Engine); nil
    /// when the place has none.
    func helpPlaceValue(_ place: HelpPlace) -> String?
    /// Opens the place with its mark. Availability is checked again here, at the tap.
    func openHelpPlace(_ place: HelpPlace)
}
