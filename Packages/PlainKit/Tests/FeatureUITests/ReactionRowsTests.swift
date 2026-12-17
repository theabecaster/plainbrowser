#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
import Testing

/// A message menu's six quick reactions: one row where the menu holds six, two rows of three in
/// the same order where the conversation is narrower (`messagesReactionsOneRowMinWidth`).
@MainActor @Suite struct ReactionRowsTests {
    @Test func sixInOneRowWhereTheyFitThreeAndThreeWhereNot() {
        let six = FixedChoices.messagesQuickReactions
        let line = CGFloat(FixedChoices.messagesReactionsOneRowMinWidth)
        #expect(ConversationViewController.reactionRows(six, width: 402) == [six], "a phone: one row")
        #expect(ConversationViewController.reactionRows(six, width: line) == [six], "at the line: one row")
        let narrow = ConversationViewController.reactionRows(six, width: 250)
        #expect(narrow == [Array(six.prefix(3)), Array(six.suffix(3))], "a narrow pane: three and three, same order")
        #expect(narrow.flatMap { $0 } == six)
        // The line itself, in points: 300 holds six, anything narrower splits.
        #expect(ConversationViewController.reactionRows(six, width: 300).count == 1)
        #expect(ConversationViewController.reactionRows(six, width: 299.5).count == 2)
    }
}
#endif
