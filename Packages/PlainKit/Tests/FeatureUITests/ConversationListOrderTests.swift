#if canImport(UIKit)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The Messages list's order (docs/state-rules.md, "Messages: list order") and its search
/// field's shape (owner, 2026-12-09).
@MainActor
@Suite struct ConversationListOrderTests {
    private static let noon = Date(timeIntervalSince1970: 1_796_472_000)

    private static func row(_ number: Int, at minutes: Double, pinned: Bool = false, draft: String? = nil) -> ChatSummary {
        ChatSummary(
            id: MessagesFixtureModel.id(900 + number), title: "c\(number)", isGroup: false, people: [], preview: "",
            date: noon.addingTimeInterval(minutes * 60), isPinned: pinned, draft: draft
        )
    }

    private static func ids(_ rows: [ChatSummary]) -> [Int] {
        rows.map { row in Int(row.title.dropFirst())! }
    }

    @Test func newestActivityLeads() {
        let rows = [Self.row(1, at: 0), Self.row(2, at: 30), Self.row(3, at: 10)]
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: rows.map(\.id))) == [2, 3, 1])
    }

    /// A pinned person past the grid's room leads the rows, whatever its time; a draft changes
    /// nothing (it is not a message).
    @Test func pinnedOverflowLeadsAndADraftDoesNotMove() {
        let rows = [Self.row(1, at: 0, pinned: true), Self.row(2, at: 30), Self.row(3, at: 10, draft: "later")]
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: rows.map(\.id))) == [1, 2, 3])
    }

    /// Equal times keep the engine's order (its own tie-break), never a shuffle from draw to draw.
    @Test func equalTimesKeepTheEnginesOrder() {
        let rows = [Self.row(1, at: 5), Self.row(2, at: 5), Self.row(3, at: 5)]
        let engine = [rows[2].id, rows[0].id, rows[1].id]
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: engine)) == [3, 1, 2])
        #expect(Self.ids(ConversationListViewController.ordered(rows.reversed(), engineOrder: engine)) == [3, 1, 2])
    }

    @Test func aMoveIsOnlyAChangedOrder() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        #expect(!ConversationListViewController.moves([a, b, c], from: [a, b, c]))
        #expect(ConversationListViewController.moves([c, a, b], from: [a, b, c]))
        // A row new to the list, or one gone, is no move of the others.
        #expect(!ConversationListViewController.moves([d, a, b, c], from: [a, b, c]))
        #expect(!ConversationListViewController.moves([a, c], from: [a, b, c]))
    }

    /// While the person scrolls or swipes, the rows keep their places; a new one leads.
    @Test func handsOnTheListHoldTheOrder() {
        let rows = [Self.row(3, at: 30), Self.row(4, at: 40), Self.row(1, at: 0), Self.row(2, at: 10)]
        let ordered = ConversationListViewController.ordered(rows, engineOrder: [])
        let shown = [rows[2].id, rows[3].id, rows[0].id]
        #expect(Self.ids(ConversationListViewController.held(ordered, places: shown)) == [4, 1, 2, 3])
    }

    /// The search field is a capsule from its first layout pass: its shape needs no height read
    /// at the wrong moment (it drew square once, until the app came back; owner, 2026-12-09).
    /// One pass, then a taller text size, then reuse.
    @Test func theSearchFieldIsACapsuleFromItsFirstLayout() throws {
        let cell = ListSearchCell(frame: CGRect(x: 0, y: 0, width: 390, height: 52))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(cell)
        cell.layoutIfNeeded()
        func isCapsule() -> Bool {
            // Either way of rounding draws it: the view's corner configuration, or its layer's.
            let height = cell.field.bounds.height
            let drawn = max(cell.field.effectiveRadius(corner: .topLeft), cell.field.layer.cornerRadius)
            return height > 0 && abs(drawn - height / 2) < 0.5
        }
        #expect(isCapsule(), "first pass: radius \(cell.field.effectiveRadius(corner: .topLeft))/\(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
        cell.frame.size.height = 76
        cell.layoutIfNeeded()
        #expect(isCapsule(), "taller: radius \(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
        cell.prepareForReuse()
        cell.frame.size.height = 52
        cell.layoutIfNeeded()
        #expect(isCapsule(), "reused: radius \(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
        cell.overrideUserInterfaceStyle = .dark
        cell.layoutIfNeeded()
        #expect(isCapsule(), "dark: radius \(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
    }
}
#endif
