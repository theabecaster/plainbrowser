#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A photo's caption under an opening cover: its words show only once the outline holds them,
/// never as letters cut by the outline's moving edge (Codex design rounds 1 and 2; the 17 row's
/// reveal strip at the final code still showed them cut, 2026-12-10). Drawn frames are sampled.
@MainActor
@Suite(.serialized)
struct HiddenRevealCaptionTests {
    @Test func aCaptionsWordsShowOnlyInsideTheOpeningOutline() async throws {
        try #require(UIView.areAnimationsEnabled, "the reveal runs as it does in the app")
        let model = MessagesFixtureModel(.hidden)
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let controller = ConversationViewController(conversation: conversation, model: model, host: CaptionHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        controller.view.layoutIfNeeded()
        let photo = try #require(model.messages(in: conversation).first { !$0.text.isEmpty && !$0.media.isEmpty })
        try await until("the captioned photo is covered on screen") { cell(photo.id, controller)?.message?.isCovered == true }
        // The simulator has no passcode to ask with; confirmed, as after Face ID.
        controller.hiddenVisit.confirm()
        // A tenth of the speed: many drawn frames of the 0.32 s opening.
        window.layer.speed = 0.1
        controller.showHidden(photo.id)

        var outlines: Set<String> = [], cut: [String] = [], seenWhileOpening = 0
        let clock = ContinuousClock(), start = clock.now, end = start.advanced(by: .seconds(30))
        while true {
            guard clock.now < end else { Issue.record("the reveal never ended"); break }
            if let drawn = cell(photo.id, controller)?.debugCaptionClip() {
                if let outline = drawn.outline {
                    outlines.insert("\(outline)")
                    // One point of room: the outline's anti-aliased edge.
                    if drawn.opacity > 0.02, !outline.insetBy(dx: -1, dy: -1).contains(drawn.words) {
                        cut.append("at \(clock.now - start): words \(drawn.words) opacity \(drawn.opacity) outline \(outline)")
                    } else if drawn.opacity > 0.5 {
                        seenWhileOpening += 1
                    }
                } else if !outlines.isEmpty, drawn.opacity >= 0.999 {
                    break
                }
            }
            // The poll's interval: a few drawn frames at a tenth of the speed.
            try await Task.sleep(for: .milliseconds(5))
        }
        // Distinct drawn outlines, not polls: the opening was seen moving.
        #expect(outlines.count > 5, "the opening was sampled: \(outlines.count) drawn outlines")
        let holds = cell(photo.id, controller)?.debugCaptionHolds ?? []
        // The words come in during the opening, whole, not only once it has ended.
        #expect(seenWhileOpening > 0, "the words were seen while the outline opened\nholds:\n\(holds.joined(separator: "\n"))")
        #expect(cut.isEmpty, "words shown cut by the outline:\n\(cut.prefix(6).joined(separator: "\n"))\nholds:\n\(holds.joined(separator: "\n"))")
        print("caption holds:", holds)
    }

    private func cell(_ id: UUID, _ controller: ConversationViewController) -> ChatMessageCell? {
        controller.collectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.first { $0.message?.id == id }
    }

    /// Returns as soon as `condition` holds; the deadline only guards against a hang (our own
    /// pipeline: 30 s, docs/testing.md).
    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        while !condition() {
            guard clock.now < end else { Issue.record("timed out: \(what)"); return }
            // The poll's interval (a measure runs off the main thread).
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class CaptionHost: ConversationHost {
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {}
    func conversation(_ conversation: ConversationViewController, openLink url: URL) {}
    func conversationShowInfo(_ conversation: ConversationViewController) {}
    func conversationGoBack(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, say text: String) {}
    func conversationDidDeliverSend(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] { [] }
    var conversationCanCheckCode: Bool { false }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) {}
}
#endif
