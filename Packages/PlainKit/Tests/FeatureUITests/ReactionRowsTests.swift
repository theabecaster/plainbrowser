#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
import Testing

/// A message menu's quick reactions are one row, never two: as many as fit the menu's width, then
/// the emoji button (`FixedChoices.messagesMenuReactionCount`; lead, any-emoji-reactions).
@MainActor @Suite struct ReactionRowsTests {
    @Test func asManyAsFitInOneRow() {
        func count(_ width: Double) -> Int { FixedChoices.messagesMenuReactionCount(width: width) }
        #expect(count(402) == 5, "a phone: five and the button")
        #expect(count(1_000) == 5, "never more than five")
        #expect(count(250) == 4, "the Duo's side pane at its narrowest: four and the button")
        #expect(count(100) >= 1, "always one at least")
        // Narrower never holds more.
        var last = Int.max
        for width in stride(from: 600.0, through: 120, by: -2) {
            #expect(count(width) <= last)
            last = count(width)
        }
    }
}
#endif
