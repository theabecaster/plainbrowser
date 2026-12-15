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
        // The main thread stays busy for half a second after each caption hold, before the
        // transaction commits, as a loaded phone or test Mac may: the words still wait for the
        // outline, whose spring starts at the commit (FLAKY in tier 1 of ci-green-2, 2026-12-15).
        // Each hold: a row is held again in the passes that follow, and the last one counts.
        ChatMessageCell.afterCaptionHoldForTests = {
            let clock = ContinuousClock(), end = clock.now.advanced(by: .milliseconds(500))
            while clock.now < end {}
        }
        defer { ChatMessageCell.afterCaptionHoldForTests = nil }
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
            try await tick()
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
    @Test(.timeLimit(.minutes(10)), arguments: [CGSize(width: 323, height: 620), CGSize(width: 402, height: 874)])
    func hideAgainDrawsEachMovingRowOnce(_ size: CGSize) async throws {
        // Reduce Motion covers in one frame: the 17-motion matrix row captures that path.
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the move runs as it does in the app, Reduce Motion off")
        let repeats = max(1, ProcessInfo.processInfo.environment["PLAIN_HIDEAGAIN_REPEATS"].flatMap(Int.init) ?? 1)
        for rep in 1...repeats {
            try await runHideAgainDrawsEachMovingRowOnce(size: size, rep: rep)
        }
    }

    private func runHideAgainDrawsEachMovingRowOnce(size: CGSize, rep: Int) async throws {
        let clock = ContinuousClock()
        let repStart = clock.now
        let model = MessagesFixtureModel(.hidden)
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let controller = ConversationViewController(conversation: conversation, model: model, host: CaptionHost())
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
            withExtendedLifetime(window) {}
        }
        controller.view.layoutIfNeeded()
        let history = controller.collectionView
        let coversReady = try await until("covers on screen", prefix: "rep \(rep): ") { cells(controller).contains { $0.message?.isCovered == true } }
        // The simulator has no passcode to ask with; confirmed, as after Face ID.
        controller.hiddenVisit.confirm()
        controller.showAllHidden()
        let showAllReady = try await until("Show All settled", prefix: "rep \(rep): ") { controller.coverMovesRunning == 0 && !cells(controller).contains { $0.message?.isCovered == true } && !moving(history) }
        // At the end, as in the strip: Hide Again shortens the history above where it is read.
        history.contentOffset.y = max(0, history.contentSize.height - history.bounds.height)
        history.layoutIfNeeded()
        // A tenth of the speed: many drawn frames of the 0.32 s move.
        window.layer.speed = 0.1

        let notShownBefore = controller.measuresNotShownForTests.count
        let onMainBefore = controller.onMainMeasuresForTests
        let offMainBefore = controller.offMainMeasuresForTests

        controller.endHiddenVisit("hideAgain")
        let visitCovered = controller.lastCovered.count

        func diag(_ phase: String) -> String {
            let visible = cells(controller)
            let visCovered = visible.filter { $0.message?.isCovered == true }.count
            let rowsCover = controller.rows.filter { $0.cover != nil }.count
            let visCoverPending = visible.filter { $0.coverPending }.count
            let visMoveID = visible.filter { $0.moveID != nil }.count
            let notShown = controller.measuresNotShownForTests.joined(separator: ",")
            let notShownDelta = Array(controller.measuresNotShownForTests.dropFirst(notShownBefore))
            let onMainDelta = controller.onMainMeasuresForTests - onMainBefore
            let offMainDelta = controller.offMainMeasuresForTests - offMainBefore
            let fields: [String] = [
                "HIDEAGAIN-DIAG",
                "rep=\(rep)",
                "size=\(Int(size.width))x\(Int(size.height))",
                "phase=\(phase)",
                "measureInFlight=\(controller.measureInFlight)",
                "measureQueued=\(controller.measureQueuedForTests)",
                "measuresNotShown=[\(notShown)]",
                "measuresNotShownDelta=\(notShownDelta.count)[\(notShownDelta.joined(separator: ","))]",
                "onMain=\(controller.onMainMeasuresForTests)",
                "onMainDelta=\(onMainDelta)",
                "offMain=\(controller.offMainMeasuresForTests)",
                "offMainDelta=\(offMainDelta)",
                "coverMovesRunning=\(controller.coverMovesRunning)",
                "layoutEpoch=\(controller.layoutEpochForTests)",
                "inputsVersion=\(controller.inputsVersion)",
                "mayShow=\(controller.hiddenVisit.mayShow)",
                "showsAny=\(controller.hiddenVisit.showsAny)",
                "visCovered=\(visCovered)",
                "rowsCover=\(rowsCover)",
                "visitCovered=\(visitCovered)",
                "visCoverPending=\(visCoverPending)",
                "visMoveID=\(visMoveID)",
                "isShowing=\(controller.isShowing)",
                "hasWindow=\(controller.view.window != nil)",
                "moving=\(moving(history))",
            ]
            return fields.joined(separator: " ")
        }

        var snapshots: [String] = [diag("afterEnd")]
        var dumpedSnapshots = false
        func dumpSnapshots() {
            guard !dumpedSnapshots else { return }
            dumpedSnapshots = true
            for line in snapshots { print(line) }
        }

        var twice: [String] = [], places: [UUID: Set<Int>] = [:], started = false, timedOut = false, tickedOnce = false, dumpedStuck = false
        let start = clock.now, stuckAt = start.advanced(by: .seconds(5)), end = start.advanced(by: .seconds(30))
        while true {
            guard clock.now < end else {
                timedOut = true
                dumpSnapshots()
                print(diag("timeout"))
                Issue.record("rep \(rep): the move never ended")
                break
            }
            let running = controller.coverMovesRunning > 0 || moving(history)
            started = started || running
            if !started, !dumpedStuck, clock.now >= stuckAt {
                dumpedStuck = true
                dumpSnapshots()
                print(diag("stuck5s"))
            }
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
            try await tick()
            if !tickedOnce {
                tickedOnce = true
                snapshots.append(diag("afterTick1"))
            }
        }
        // One row seen in many places on its way: the move was sampled, not only its ends.
        let mostPlaces = places.values.map(\.count).max() ?? 0
        let failed = !coversReady || !showAllReady || timedOut || !started || mostPlaces <= 5 || !twice.isEmpty
        if failed {
            dumpSnapshots()
            if !started, !timedOut {
                print(diag("end"))
            }
        }
        let elapsed = clock.now - repStart
        let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("HIDEAGAIN-REP rep=\(rep) size=\(Int(size.width))x\(Int(size.height)) ok=\(!failed) started=\(started) secs=\(String(format: "%.2f", secs))")
        #expect(started, "rep \(rep): the move was seen running")
        #expect(mostPlaces > 5, "rep \(rep): a row was sampled moving: \(mostPlaces) drawn places")
        #expect(twice.isEmpty, "rep \(rep): a message drawn twice:\n\(twice.prefix(6).joined(separator: "\n"))")
    }

    /// Hide Again, then the same message shown again while its cover is still closing: the
    /// outline opens from where the cover is drawn, never snapping to its closed size first
    /// (independent Codex review, round 29).
    @Test func aShowDuringHideAgainOpensFromWhereTheCoverIs() async throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the moves run as in the app, Reduce Motion off")
        let (controller, model, window) = try await open()
        defer { withExtendedLifetime(window) {} }
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let photo = try #require(model.messages(in: conversation).first { !$0.text.isEmpty && !$0.media.isEmpty })
        controller.hiddenVisit.confirm()
        controller.showHidden(photo.id)
        try await until("the photo shows, its move over") { cell(photo.id, controller)?.message?.isCovered == false && controller.coverMovesRunning == 0 }
        // A tenth of the speed: the 0.32 s close takes about 3 s.
        window.layer.speed = 0.1
        let open = try #require(cell(photo.id, controller)?.debugRevealOutline().content, "the photo shows")
        let closeBefore = controller.coverMoveCount
        controller.endHiddenVisit("hideAgain")
        try await until("the close starts") { controller.coverMoveCount > closeBefore }
        let closed = try #require(cell(photo.id, controller)?.layout?.cover, "the photo is covered")
        // A third of the way closed: well under way, far from its end.
        try await until("the cover is closing") {
            guard let drawn = cell(photo.id, controller)?.debugRevealOutline().cover else { return false }
            return drawn.height < open.height - (open.height - closed.height) / 3
        }
        // The drawn moves held still from the sample to the show: on a loaded Mac the close went
        // on for more frames than the room below allows before the show was applied (FLAKY in the
        // merge gate of 2026-12-15). The show still lands mid-close, where the cover is drawn.
        let held = holdTime(window)
        let closing = try #require(cell(photo.id, controller)?.debugRevealOutline().cover, "the cover is closing")
        try #require(closing.height > closed.height + 20, "sampled mid-close: drawn \(closing), closed \(closed)")
        // The visit ended with Hide Again; a phone with no passcode shows at once.
        let movesBefore = controller.coverMoveCount
        controller.hiddenVisit.confirm()
        controller.showHidden(photo.id)
        try await until("the reveal starts") { controller.coverMoveCount > movesBefore }
        resumeTime(window, from: held, speed: 0.1)

        var smallest = CGFloat.infinity, samples: [String] = [], started = false, outlinesSeen = 0
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        while clock.now < end {
            let drawn = cell(photo.id, controller)?.debugRevealOutline()
            if let shape = drawn?.outline ?? drawn?.cover {
                smallest = min(smallest, shape.height)
                if samples.count < 12 { samples.append("\(shape)") }
            }
            if drawn?.outline != nil { outlinesSeen += 1 }
            started = started || controller.coverMoveCount > movesBefore
            if started, controller.coverMovesRunning == 0 { break }
            try await tick()
        }
        #expect(started, "the reveal was seen running")
        #expect(outlinesSeen > 0, "the reveal's outline was drawn and sampled after the show")
        // The move ended, as a move: none running, the outline gone (Codex round 40).
        #expect(controller.coverMovesRunning == 0, "the reveal never ended")
        #expect(cell(photo.id, controller)?.debugRevealOutline().outline == nil, "the outline is gone once it ends")
        // Two points of room: the frames between the last sample and the show.
        #expect(smallest >= closing.height - 2, "the outline snapped toward the closed cover: drawn \(closing) at the show, smallest \(smallest)\n\(samples.joined(separator: "\n"))")
    }

    /// A reveal still opening when its message changes size (an edit makes the caption longer):
    /// the opening outline goes on to the new size in the same motion, so the message is never
    /// left cut at the old size and then shown whole at once (independent Codex review, round 24).
    @Test func anEditDuringARevealOpensTheOutlineToTheNewSize() async throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the moves run as in the app, Reduce Motion off")
        let (controller, model, window) = try await open()
        defer { withExtendedLifetime(window) {} }
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let photo = try #require(model.messages(in: conversation).first { !$0.text.isEmpty && !$0.media.isEmpty })
        controller.hiddenVisit.confirm()
        window.layer.speed = 0.1
        controller.showHidden(photo.id)
        try await until("the reveal is under way") { cell(photo.id, controller)?.message?.isCovered == false && controller.coverMovesRunning > 0 }
        let before = try #require(cell(photo.id, controller)?.debugRevealOutline().content, "the reveal is under way")
        // A third of the way open: well under way, far from its end.
        try await until("the outline is opening") {
            guard let drawn = cell(photo.id, controller)?.debugRevealOutline().outline else { return false }
            return drawn.height > before.height / 3
        }
        try #require(controller.coverMovesRunning > 0, "sampled mid-reveal")
        // The drawn reveal held still until the edit is laid out: on a loaded Mac the edit took
        // longer than the rest of the opening, which then ended at the old size first (FLAKY in
        // the merge gate of 2026-12-15). The edit still lands mid-reveal.
        let held = holdTime(window)
        // The outline as drawn just before the edit: the first sample after it must follow on
        // from here, not snap (Codex round 54).
        let beforeEdit = cell(photo.id, controller)?.debugRevealOutline().outline
        _ = await model.edit(photo.id, text: "The view from the top, and the long way down the ridge to the lake after", mentions: [], in: conversation)
        try await until("the edit is laid out") { (cell(photo.id, controller)?.debugRevealOutline().content?.height ?? 0) > before.height + 10 }
        let target = try #require(cell(photo.id, controller)?.debugRevealOutline().content)
        resumeTime(window, from: held, speed: 0.1)

        var last: CGRect? = beforeEdit, jumps: [String] = [], ended = false
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        while clock.now < end {
            let drawn = cell(photo.id, controller)?.debugRevealOutline()
            guard let outline = drawn?.outline else {
                ended = true
                break
            }
            if let last, outline.height - last.height > 40 { jumps.append("\(last) to \(outline)") }
            last = outline
            try await tick()
        }
        // The carried move ended, as a move: the outline went, nothing runs (Codex round 40).
        #expect(ended, "the outline never went")
        try await until("the move ends") { controller.coverMovesRunning == 0 }
        #expect(controller.coverMovesRunning == 0, "the move never ended")
        let reached = try #require(last, "the outline was seen after the edit")
        // The outline's last drawn shape before it went: the new size, not the old one.
        #expect(abs(reached.height - target.height) < 4, "the outline ended at \(reached), the message is \(target) (it was \(before))")
        #expect(jumps.isEmpty, "the outline jumped:\n\(jumps.joined(separator: "\n"))")
        #expect(cell(photo.id, controller)?.message?.isCovered == false, "the photo shows")
    }

    /// A new message and an edit during a reveal: the new row waits for the move, and the edited
    /// row's outline still goes on to its new size in the same motion (Codex round 55).
    @Test func aNewMessageAndAnEditDuringARevealStillOpenTheOutline() async throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the moves run as in the app, Reduce Motion off")
        let (controller, model, window) = try await open()
        defer { withExtendedLifetime(window) {} }
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let photo = try #require(model.messages(in: conversation).first { !$0.text.isEmpty && !$0.media.isEmpty })
        controller.hiddenVisit.confirm()
        window.layer.speed = 0.1
        controller.showHidden(photo.id)
        try await until("the reveal is under way") { cell(photo.id, controller)?.message?.isCovered == false && controller.coverMovesRunning > 0 }
        let before = try #require(cell(photo.id, controller)?.debugRevealOutline().content, "the reveal is under way")
        try await until("the outline is opening") {
            guard let drawn = cell(photo.id, controller)?.debugRevealOutline().outline else { return false }
            return drawn.height > before.height / 3
        }
        let rowsBefore = controller.collectionView.numberOfItems(inSection: 0)
        // The outline as drawn just before: what follows must go on from here (Codex round 57).
        let beforeChange = cell(photo.id, controller)?.debugRevealOutline().outline
        _ = model.send(text: "on my way", mentions: [], card: nil, replyingTo: nil, in: conversation)
        _ = await model.edit(photo.id, text: "The view from the top, and the long way down the ridge to the lake after", mentions: [], in: conversation)
        try await until("the edit is laid out") { (cell(photo.id, controller)?.debugRevealOutline().content?.height ?? 0) > before.height + 10 }
        #expect(controller.collectionView.numberOfItems(inSection: 0) == rowsBefore, "the new row waits for the move")
        let target = try #require(cell(photo.id, controller)?.debugRevealOutline().content)
        var last: CGRect? = beforeChange, jumps: [String] = []
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        while clock.now < end {
            guard let outline = cell(photo.id, controller)?.debugRevealOutline().outline else { break }
            if let last, outline.height - last.height > 40 { jumps.append("\(last) to \(outline)") }
            last = outline
            try await tick()
        }
        let reached = try #require(last, "the outline was seen after the edit")
        #expect(abs(reached.height - target.height) < 4, "the outline ended at \(reached), the message is \(target)")
        #expect(jumps.isEmpty, "the outline jumped:\n\(jumps.joined(separator: "\n"))")
        try await until("the new row comes once the move has ended") { controller.collectionView.numberOfItems(inSection: 0) > rowsBefore }
    }

    /// Hide Again while a reveal still opens: the cover closes from the outline as drawn, never
    /// snapping out to the whole message first (Codex round 50).
    @Test func hideAgainDuringARevealClosesFromWhereTheOutlineIs() async throws {
        try #require(UIView.areAnimationsEnabled && !Motion.prefersCrossfade, "the moves run as in the app, Reduce Motion off")
        let (controller, model, window) = try await open()
        defer { withExtendedLifetime(window) {} }
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let photo = try #require(model.messages(in: conversation).first { !$0.text.isEmpty && !$0.media.isEmpty })
        controller.hiddenVisit.confirm()
        window.layer.speed = 0.1
        controller.showHidden(photo.id)
        try await until("the reveal is under way") { cell(photo.id, controller)?.message?.isCovered == false && controller.coverMovesRunning > 0 }
        let open = try #require(cell(photo.id, controller)?.debugRevealOutline().content, "the reveal is under way")
        try await until("the outline is a third open") {
            guard let drawn = cell(photo.id, controller)?.debugRevealOutline().outline else { return false }
            return drawn.height > open.height / 3 && drawn.height < open.height * 2 / 3
        }
        let opening = try #require(cell(photo.id, controller)?.debugRevealOutline().outline, "the outline is opening")
        let movesBefore = controller.coverMoveCount
        controller.endHiddenVisit("hideAgain")

        var largest: CGFloat = 0, started = false
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        while clock.now < end {
            if let cover = cell(photo.id, controller)?.debugRevealOutline().cover { largest = max(largest, cover.height) }
            started = started || controller.coverMoveCount > movesBefore
            if started, controller.coverMovesRunning == 0 { break }
            try await tick()
        }
        #expect(started, "the close was seen running")
        #expect(controller.coverMovesRunning == 0, "the close never ended")
        // Two points of room: frames between the last sample and Hide Again.
        #expect(largest <= opening.height + 2, "the cover snapped out to \(largest) from an outline \(opening.height) high")
        #expect(cell(photo.id, controller)?.message?.isCovered == true, "the photo is covered")
    }

    /// Ivy's conversation with its covers on screen, at the iPhone 17's size.
    private func open() async throws -> (ConversationViewController, MessagesFixtureModel, UIWindow) {
        let model = MessagesFixtureModel(.hidden)
        let conversation = MessagesFixtureModel.MediaConversation.ivy
        let controller = ConversationViewController(conversation: conversation, model: model, host: CaptionHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        try await until("covers on screen") { cells(controller).contains { $0.message?.isCovered == true } }
        return (controller, model, window)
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

    /// A few drawn frames at a tenth of the speed: the interval of the frame-by-frame polls.
    /// Holds the window's drawn time still: every move stops where it is drawn. Returns the
    /// moment held, for `resumeTime`.
    private func holdTime(_ window: UIWindow) -> CFTimeInterval {
        let layer = window.layer
        let held = layer.convertTime(CACurrentMediaTime(), from: nil)
        layer.speed = 0
        layer.timeOffset = held
        return held
    }

    /// Lets the window's drawn time go on from `held`, at `speed`.
    private func resumeTime(_ window: UIWindow, from held: CFTimeInterval, speed: Float) {
        let layer = window.layer
        layer.speed = speed
        layer.timeOffset = held
        layer.beginTime = CACurrentMediaTime()
    }

    private func tick() async throws {
        try await Task.sleep(for: .milliseconds(5))
    }

    /// Returns as soon as `condition` holds; the deadline only guards against a hang (our own
    /// pipeline: 30 s, docs/testing.md).
    @discardableResult
    private func until(_ what: String, prefix: String = "", _ condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(30))
        while !condition() {
            guard clock.now < end else { Issue.record("\(prefix)timed out: \(what)"); return false }
            // The poll's interval (a measure runs off the main thread).
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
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
