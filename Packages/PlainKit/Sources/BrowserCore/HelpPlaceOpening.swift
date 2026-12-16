import Foundation

/// The window a Plain Team card opens its place in (docs/research/team-friend-design.md §6). The
/// shell implements it (`BrowserViewController+HelpPlaces`) and hands it to Messages, which hands
/// it to the conversation: the chat never reaches into the browser any other way.
@MainActor
public protocol HelpPlaceOpening: AnyObject {
    /// What the window knows now, for the card's availability (asked when the card is drawn).
    func helpPlaceContext() -> HelpPlaceContext
    /// The read-only value the card shows beside the place's name ("Google" for Search Engine,
    /// the Archive Tabs choice, the page's appearance); nil when the place has none.
    func helpPlaceValue(_ place: HelpPlace) -> String?
    /// Opens the place with its mark (§6.3). Availability is checked again here, at the tap.
    func openHelpPlace(_ place: HelpPlace)
}
