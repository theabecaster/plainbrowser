import BrowserCore
import DesignSystem
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// In the narrowest side pane a normal name is whole, the back control stays a chevron, and a
/// hidden trailing control leaves its room.
@Suite struct ChatHeaderTitleTests {
    #if os(iOS)
    /// As `ConversationViewController.viewDidLoad` builds it.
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

    /// The title never runs under the word: at 250 pt a group's name is cut while Hide Again shows,
    /// and whole once it is hidden.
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

    /// It is cut at its end, and VoiceOver still reads it whole.
    @Test @MainActor func aLongNameIsCutAtItsEndAndReadWhole() {
        let long = "A name long enough to take the whole row and more besides"
        let summary = ChatSummary(id: UUID(), title: long, isGroup: false, people: [], preview: "", date: Date())
        let laid = header(width: Self.narrowest, summary: summary)
        defer { withExtendedLifetime(laid.window) {} }
        let name = laid.title.labelsForTest.name
        #expect(!isWhole(name))
        #expect(name.lineBreakMode == .byTruncatingTail)
        // The hidden word's room too.
        let frame = laid.title.convert(laid.title.bounds, to: laid.header)
        #expect(frame.maxX >= laid.header.bounds.width - Spacing.l - 1, "\(frame)")
        let word = laid.header.trailingControl.convert(laid.header.trailingControl.bounds, to: laid.header)
        let hit = laid.header.hitTest(CGPoint(x: word.midX, y: word.midY), with: nil)
        #expect(hit.map { $0 === laid.title || $0.isDescendant(of: laid.title) } == true, "\(String(describing: hit))")
        #expect(laid.title.accessibilityLabel?.hasPrefix(long) == true)
    }

    /// Never centred: one chevron and a hair from Back, on an iPad too.
    @Test(arguments: [Self.narrowest, 402, 1032])
    @MainActor func theTitleSitsRightAfterBack(_ width: CGFloat) throws {
        let laid = header(width: width, summary: Self.team, helpLine: "Automatic answers")
        defer { withExtendedLifetime(laid.window) {} }
        let back = try #require(laid.header.hitTest(CGPoint(x: Spacing.l + 4, y: laid.title.convert(laid.title.bounds, to: laid.header).midY), with: nil))
        let backFrame = back.convert(back.bounds, to: laid.header)
        let frame = laid.title.convert(laid.title.bounds, to: laid.header)
        #expect(back.accessibilityIdentifier == "chat.back")
        #expect(abs(frame.minX - (backFrame.maxX + Spacing.xs)) < 0.5, "\(frame) after \(backFrame)")
        #expect(frame.minX < Spacing.l + Metrics.tapTarget, "\(frame)")
        #expect(isWhole(laid.title.labelsForTest.name))
    }

    /// The target reaches into the margin before the chevron. A touch just past the chevron reaches
    /// the title.
    @Test @MainActor func backKeepsAFullTapTarget() throws {
        let laid = header(width: 402, summary: Self.runClub)
        defer { withExtendedLifetime(laid.window) {} }
        let title = laid.title.convert(laid.title.bounds, to: laid.header)
        let y = title.midY
        let back = try #require(laid.header.hitTest(CGPoint(x: Spacing.l + 2, y: y), with: nil))
        #expect(back.accessibilityIdentifier == "chat.back")
        let frame = back.convert(back.bounds, to: laid.header)
        // The leftmost touch that still reaches Back: 44 points before its end.
        let edge = frame.maxX - Metrics.tapTarget + 0.5
        #expect(edge >= 0, "the reach stays on screen: \(edge)")
        #expect(laid.header.hitTest(CGPoint(x: edge, y: y), with: nil) === back, "a touch \(Metrics.tapTarget) points before Back's end reaches it")
        let past = laid.header.hitTest(CGPoint(x: title.minX + 2, y: y), with: nil)
        #expect(past.map { $0 === laid.title || $0.isDescendant(of: laid.title) } == true, "\(String(describing: past))")
    }
    #endif
}
