import BrowserCore
import DesignSystem
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// A conversation's header gives its title the width there is: in the narrowest side pane a normal
/// name is whole, the back control stays a chevron, and a hidden trailing control leaves its room
/// (lead 2026-12-16: "Plain..." on the Duo's inner screen, a group's "R..." in the iPad mini's pane).
@Suite struct ChatHeaderTitleTests {
    #if os(iOS)
    /// The header as `ConversationViewController.viewDidLoad` builds it, laid out `width` wide.
    @MainActor
    private func header(
        width: CGFloat, summary: ChatSummary, helpLine: String? = nil, trailingShown: Bool = false
    ) -> (header: ChatHeaderView, title: ConversationTitleButton, window: UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 200))
        window.traitOverrides.preferredContentSizeCategory = .large
        let header = ChatHeaderView()
        let title = ConversationTitleButton()
        header.setLeading(symbol: "chevron.backward", label: MessagesWording.back, identifier: "chat.back") {}
        title.show(summary, helpLine: helpLine)
        header.setTitleView(title)
        header.setTrailing(title: MessagesWording.hideAgain, identifier: "chat.hideAgain") {}
        header.setTrailingShown(trailingShown, animated: false)
        window.addSubview(header)
        header.frame = CGRect(x: 0, y: 0, width: width, height: 120)
        window.layoutIfNeeded()
        header.layoutIfNeeded()
        return (header, title, window)
    }

    @MainActor
    private func isWhole(_ label: UILabel) -> Bool {
        label.bounds.width + 0.5 >= label.intrinsicContentSize.width
    }

    private static let narrowest = CGFloat(FixedChoices.sidePaneMinimumWidth)

    private static let team = ChatSummary(
        id: UUID(), title: "Plain Team", isGroup: false,
        people: [ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")], preview: "", date: Date()
    )
    private static let runClub = ChatSummary(
        id: UUID(), title: "Run club", isGroup: true,
        people: (0..<4).map { ChatPerson(id: UUID(), name: "Runner \($0)", handle: "runner\($0)") },
        preview: "", date: Date()
    )

    @Test @MainActor func aNormalNameIsWholeInTheNarrowestPane() {
        for (summary, line) in [(Self.team, "Automatic answers"), (Self.runClub, nil)] {
            let laid = header(width: Self.narrowest, summary: summary, helpLine: line)
            defer { withExtendedLifetime(laid.window) {} }
            let labels = laid.title.labelsForTest
            #expect(labels.name.text == summary.title)
            #expect(isWhole(labels.name), "\(summary.title): \(labels.name.bounds.width) of \(labels.name.intrinsicContentSize.width)")
            #expect(isWhole(labels.detail), "\(labels.detail.text ?? ""): \(labels.detail.bounds.width) of \(labels.detail.intrinsicContentSize.width)")
            let frame = laid.title.convert(laid.title.bounds, to: laid.header)
            #expect(frame.minX >= 0 && frame.maxX <= laid.header.bounds.width + 0.5, "inside: \(frame)")
        }
    }

    /// The trailing word takes its room while it shows, and gives it back once gone: hidden,
    /// shown, hidden again on one header. Shown, the title never runs under the word (at 250 pt
    /// a group's name is cut then: Hide Again takes most of the row); hidden, the name is whole
    /// again (Codex code round 1).
    @Test @MainActor func theTrailingWordsRoomIsTheTitlesWhileItIsGone() {
        let laid = header(width: Self.narrowest, summary: Self.runClub)
        defer { withExtendedLifetime(laid.window) {} }
        let name = laid.title.labelsForTest.name
        #expect(isWhole(name))

        laid.header.setTrailingShown(true, animated: false)
        laid.header.layoutIfNeeded()
        let title = laid.title.convert(laid.title.bounds, to: laid.header)
        let word = laid.header.trailingControl.convert(laid.header.trailingControl.bounds, to: laid.header)
        #expect(title.maxX <= word.minX + 0.5, "\(title) \(word)")
        #expect(title.width > 0)

        laid.header.setTrailingShown(false, animated: false)
        laid.header.layoutIfNeeded()
        #expect(isWhole(name))
    }

    /// A name no width can hold takes the whole row, the hidden word's room too, is cut at its
    /// end, and VoiceOver still reads it whole.
    @Test @MainActor func aLongNameIsCutAtItsEndAndReadWhole() {
        let long = "A name long enough to take the whole row and more besides"
        let summary = ChatSummary(id: UUID(), title: long, isGroup: false, people: [], preview: "", date: Date())
        let laid = header(width: Self.narrowest, summary: summary)
        defer { withExtendedLifetime(laid.window) {} }
        let name = laid.title.labelsForTest.name
        #expect(!isWhole(name))
        #expect(name.lineBreakMode == .byTruncatingTail)
        // It takes the whole row after the back control, the hidden word's room too.
        let frame = laid.title.convert(laid.title.bounds, to: laid.header)
        #expect(frame.maxX >= laid.header.bounds.width - Spacing.l - 1, "\(frame)")
        // A tap where the hidden word sits reaches the title, never the word.
        let word = laid.header.trailingControl.convert(laid.header.trailingControl.bounds, to: laid.header)
        let hit = laid.header.hitTest(CGPoint(x: word.midX, y: word.midY), with: nil)
        #expect(hit.map { $0 === laid.title || $0.isDescendant(of: laid.title) } == true, "\(String(describing: hit))")
        #expect(laid.title.accessibilityLabel?.hasPrefix(long) == true)
    }

    /// Wide (a full-screen phone, an iPad): the title stays centred, as before.
    @Test(arguments: [CGFloat(402), 1032])
    @MainActor func aWideHeaderKeepsTheTitleCentred(_ width: CGFloat) {
        let laid = header(width: width, summary: Self.team, helpLine: "Automatic answers")
        defer { withExtendedLifetime(laid.window) {} }
        let frame = laid.title.convert(laid.title.bounds, to: laid.header)
        #expect(abs(frame.midX - laid.header.bounds.midX) < 1, "\(frame) in \(laid.header.bounds)")
        #expect(isWhole(laid.title.labelsForTest.name))
    }
    #endif
}
