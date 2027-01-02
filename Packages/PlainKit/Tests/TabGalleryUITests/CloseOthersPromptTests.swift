#if canImport(UIKit)
import CoreGraphics
@testable import TabGalleryUI
import Testing

/// Where Close Other Tabs' question points (docs/state-rules.md, "Close N Other Tabs").
@MainActor
struct CloseOthersPromptTests {
    /// An iPhone 17 on its side, and a card of its switcher.
    private let room = CGRect(x: 62, y: 0, width: 750, height: 382)
    private let card = CGRect(x: 189.5, y: 19, width: 495, height: 293)

    @Test func overTheCardWhereItHasNoRoomBesideIt() {
        // 70 pt under the card; the question and its arrow take 93.
        let middle = CloseOthersPrompt.middle(of: card, in: room, height: 80)
        #expect(middle == CGRect(x: 437, y: 165.5, width: 0, height: 0))
    }

    @Test func besideItWhereThereIsRoom() {
        #expect(CloseOthersPrompt.middle(of: card, in: room, height: 70 - CloseOthersPrompt.arrow) == nil, "just fits below")
        #expect(CloseOthersPrompt.middle(of: CGRect(x: 250, y: 334, width: 44, height: 44), in: room, height: 200) == nil, "above")
        #expect(CloseOthersPrompt.middle(of: CGRect(x: 100, y: 0, width: 200, height: 40), in: room, height: 200) == nil, "below")
    }

    /// A card that runs past the edge: the middle of what shows.
    @Test func theMiddleOfWhatShows() {
        let middle = CloseOthersPrompt.middle(of: CGRect(x: 612, y: -40, width: 495, height: 400), in: room, height: 80)
        #expect(middle == CGRect(x: 712, y: 180, width: 0, height: 0))
        #expect(CloseOthersPrompt.middle(of: CGRect(x: 900, y: 0, width: 100, height: 382), in: room, height: 80) == nil, "nothing shows")
    }
}
#endif
