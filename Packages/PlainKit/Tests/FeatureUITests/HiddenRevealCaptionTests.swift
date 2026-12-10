#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The hidden moves as drawn, frame by frame at a tenth of the speed. A photo's caption under an
/// opening cover: its words show only once the outline holds them, never as letters cut by the
/// outline's moving edge (Codex design rounds 1 and 2; the 17 row's reveal strip at the final
/// code still showed them cut, 2026-12-10). Hide Again: no message is drawn twice.
@MainActor
@Suite(.serialized)
struct HiddenRevealCaptionTests {
    @Test func aCaptionsWordsShowOnlyInsideTheOpeningOutline() async throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the reveal runs as it does in the app, Reduce Motion off")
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

    /// Hide Again at the end of a short pane: every row that moves is drawn once. The Duo inner
    /// screen's strip showed a message twice on its way (2026-12-10): the history was laid out at
    /// its old place, where that row was off screen, so its cell left and a second one slid in.
    @Test(arguments: [CGSize(width: 323, height: 620), CGSize(width: 402, height: 874)])
    func hideAgainDrawsEachMovingRowOnce(_ size: CGSize) async throws {
        // Reduce Motion covers in one frame: the 17-motion matrix row captures that path.
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the move runs as it does in the app, Reduce Motion off")
        let model = MessagesFixtureModel(.hidden)
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let controller = ConversationViewController(conversation: conversation, model: model, host: CaptionHost())
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        controller.view.layoutIfNeeded()
        let history = controller.collectionView
        try await until("covers on screen") { cells(controller).contains { $0.message?.isCovered == true } }
        // The simulator has no passcode to ask with; confirmed, as after Face ID.
        controller.hiddenVisit.confirm()
        controller.showAllHidden()
        try await until("Show All settled") { controller.coverMovesRunning == 0 && !cells(controller).contains { $0.message?.isCovered == true } && !moving(history) }
        // At the end, as in the strip: Hide Again shortens the history above where it is read.
        history.contentOffset.y = max(0, history.contentSize.height - history.bounds.height)
        history.layoutIfNeeded()
        // A tenth of the speed: many drawn frames of the 0.32 s move.
        window.layer.speed = 0.1
        controller.endHiddenVisit("hideAgain")

        var twice: [String] = [], places: [UUID: Set<Int>] = [:], started = false
        let clock = ContinuousClock(), start = clock.now, end = start.advanced(by: .seconds(30))
        while true {
            guard clock.now < end else { Issue.record("the move never ended"); break }
            let running = controller.coverMovesRunning > 0 || moving(history)
            started = started || running
            if let shown = history.layer.presentation()?.bounds {
                var drawn: [UUID: [CGRect]] = [:]
                for cell in history.subviews.compactMap({ $0 as? ChatMessageCell }) where !cell.isHidden {
                    guard let id = cell.message?.id, let layer = cell.layer.presentation(), layer.opacity > 0.02,
                          layer.frame.intersects(shown) else { continue }
                    drawn[id, default: []].append(layer.frame)
                    if running { places[id, default: []].insert(Int(layer.frame.minY - shown.minY)) }
                }
                for (id, frames) in drawn where frames.count > 1 {
                    // Two cells in one place draw as one; apart, the message shows twice.
                    let tops = frames.map(\.minY)
                    if (tops.max() ?? 0) - (tops.min() ?? 0) > 1 {
                        twice.append("at \(clock.now - start): \(id) at \(frames)")
                    }
                }
            }
            if started, !running { break }
            // The poll's interval: a few drawn frames at a tenth of the speed.
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(started, "the move was seen running")
        // One row seen in many places on its way: the move was sampled, not only its ends.
        let mostPlaces = places.values.map(\.count).max() ?? 0
        #expect(mostPlaces > 5, "a row was sampled moving: \(mostPlaces) drawn places")
        #expect(twice.isEmpty, "a message drawn twice:\n\(twice.prefix(6).joined(separator: "\n"))")
    }

    private func cells(_ controller: ConversationViewController) -> [ChatMessageCell] {
        controller.collectionView.visibleCells.compactMap { $0 as? ChatMessageCell }
    }

    /// Any row of the history still on its way.
    private func moving(_ history: UICollectionView) -> Bool {
        history.subviews.contains { !($0.layer.animationKeys() ?? []).isEmpty } || !(history.layer.animationKeys() ?? []).isEmpty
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
