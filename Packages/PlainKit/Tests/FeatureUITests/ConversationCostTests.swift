#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// What a long conversation costs as it changes (chat-send-scroll lane, owner 2026-12-10: "bad
/// message scrolling shows bad quality right off the bat"). A long group's history (text short and
/// long, photos, cards, quotes, reactions, mentions) at 60, 180, 600 and 3,000 messages: the rows
/// built and measured, and the main thread's share of what a person meets while reading: one
/// message coming in (the store's window slides) and an earlier page coming in above (it grows by
/// 60). Each number is the median of five, in milliseconds, printed as `COST` lines for the lane's
/// before-and-after table. Debug builds: the numbers compare runs, they are not a device's. The
/// checks are what must hold however fast the machine: nothing is measured twice on the main
/// thread for a change, and the rows are all there.
@MainActor
@Suite(.serialized) struct ConversationCostTests {
    private let conversation = MessagesFixtureModel.Conversation.runClub
    private static let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private static let people = [
        ChatPerson(id: MessagesFixtureModel.id(6), name: "Ivy Tran", handle: "ivy"),
        ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam"),
        ChatPerson(id: MessagesFixtureModel.id(7), name: "Noor Haddad", handle: "noor"),
        ChatPerson(id: MessagesFixtureModel.id(2), name: "Leo Park", handle: "leo"),
    ]
    private static let sizes = [60, 180, 600, 3000]

    private static func history(_ count: Int) -> [ChatMessage] {
        MessagesFixtureModel.longGroupHistory(count: count, me: me, people: people, end: MessagesFixtureModel.referenceNow)
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func report(_ name: String, _ count: Int, _ values: [Double], pass: Int? = nil) {
        let passField = pass.map { " pass=\($0)" } ?? ""
        print("COST \(name) n=\(count)\(passField) ms=\(String(format: "%.2f", median(values)))")
    }

    private struct SweepSamples {
        var main: [Double] = []
        var visible: [Double] = []
        var change: [Double] = []
        var continuation: [Double] = []
        var transfers: [Double] = []
        var onMain = 0
        var offMain = 0
        var longPlans = 0
    }

    private static func formatList(_ values: [Double]) -> String {
        "[" + values.map { String(format: "%.1f", $0) }.joined(separator: ",") + "]"
    }

    private static func reportParts(_ mode: String, count: Int, pass: Int, _ samples: SweepSamples) {
        print(
            "COST window.\(mode).parts n=\(count) pass=\(pass)"
                + " main=\(String(format: "%.2f", median(samples.main)))"
                + " change=\(String(format: "%.2f", median(samples.change)))"
                + " continuation=\(String(format: "%.2f", median(samples.continuation)))"
                + " transfers=\(String(format: "%.2f", median(samples.transfers)))"
                + " mainAll=\(formatList(samples.main))"
                + " changeAll=\(formatList(samples.change))"
                + " continuationAll=\(formatList(samples.continuation))"
                + " onMain=\(samples.onMain) offMain=\(samples.offMain) longPlans=\(samples.longPlans)"
        )
    }

    // MARK: Rows

    /// The rows built and measured, as `measure` does off the main thread (and on it, the first
    /// time and for a short history).
    @Test func buildingAndMeasuringTheRows() {
        let fonts = ChatFonts(category: .large)
        for count in Self.sizes {
            let messages = Self.history(count)
            var built: [Double] = [], measured: [Double] = []
            for _ in 0..<5 {
                var start = ContinuousClock.now
                let timeline = ChatTimeline(messages: messages, isGroup: true, now: MessagesFixtureModel.referenceNow)
                built.append(Self.milliseconds(ContinuousClock.now - start))
                start = ContinuousClock.now
                let rows = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: true, fonts: fonts)
                measured.append(Self.milliseconds(ContinuousClock.now - start))
                #expect(rows.count == timeline.rows.count)
            }
            Self.report("timeline", count, built)
            Self.report("measure", count, measured)
            // A message comes in (the window slides): measured again with the last measure's rows.
            let longer = Self.history(count + 5)
            var again: [Double] = []
            for step in 0..<5 {
                var cache = ChatMeasureCache()
                let before = ChatTimeline(messages: Array(longer[step..<(step + count)]), isGroup: true, now: MessagesFixtureModel.referenceNow)
                _ = ChatMeasurer.measure(before.rows, width: 390, isGroup: true, fonts: fonts, cache: &cache)
                let after = ChatTimeline(messages: Array(longer[(step + 1)...(step + count)]), isGroup: true, now: MessagesFixtureModel.referenceNow)
                let start = ContinuousClock.now
                let rows = ChatMeasurer.measure(after.rows, width: 390, isGroup: true, fonts: fonts, cache: &cache)
                again.append(Self.milliseconds(ContinuousClock.now - start))
                #expect(rows.count == after.rows.count)
            }
            Self.report("measure.again", count, again)
        }
    }

    // MARK: The screen

    private struct Screen {
        let controller: ConversationViewController
        let model: MessagesFixtureModel
        let window: UIWindow
    }

    private func open(_ messages: [ChatMessage]) async throws -> Screen {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        model.replaceHistory(messages, in: conversation)
        let controller = ConversationViewController(conversation: conversation, model: model, host: CostHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 508))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let screen = Screen(controller: controller, model: model, window: window)
        try await settle(screen, showing: messages)
        return screen
    }

    /// Waits until every message of `messages` has its row.
    private func settle(_ screen: Screen, showing messages: [ChatMessage]) async throws {
        let first = try #require(messages.first?.id), last = try #require(messages.last?.id)
        func done() -> Bool {
            screen.controller.indexByMessage[first] != nil && screen.controller.rows.last?.id.message == last
        }
        // A poll inside a bounded wait: it returns as soon as the rows are there; the deadline
        // only guards against a hang (docs/testing.md, 30 s for Plain's own pipelines).
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            screen.controller.view.layoutIfNeeded()
        }
        let arrived = done()
        #expect(arrived, "the rows did not arrive")
        await Task.yield()
    }

    /// The main thread's time for the last change: the model's change, the look at uploads and
    /// downloads, and, when the rows were measured off the main thread, the measure's whole return
    /// (its cache put in place, the old one let go, the rows shown).
    private func mainTime(_ screen: Screen, count: Int) -> Double {
        let change = Self.milliseconds(screen.controller.lastModelChange)
        let apply = Self.milliseconds(screen.controller.lastContinuation)
        let transfers = Self.milliseconds(screen.controller.lastTransfers)
        // Histories within the on-main limit measure inside the change; everything above shows later.
        return (count > FixedChoices.messagesMeasureOnMainLimit ? change + apply : change) + transfers
    }

    /// The shape the owner asked for (lead, 2026-12-10): a message that comes in costs the main
    /// thread what it changed, not the history loaded. At 3,000 messages read, within twice the
    /// cost at 60 (or 2 ms over it, for a fast machine's noise), times how much slower the host
    /// was while the 3,000 were timed: `references` are a fixed piece of main-thread work timed
    /// beside each sample, so a loaded host (2-3x slower for a while) moves the bound with it
    /// (lead, 2026-12-11: the bound is relative to a same-run reference, not wall time). Only a
    /// slower host widens it; a faster one never narrows it.
    /// `factor` and `slack` widen the shape for a change that is not flat yet and is held to what
    /// it reached (a regression guard, logged in docs/perf-log.md).
    private static func expectFlat(
        _ name: String, _ medians: [Int: Double], references: [Int: Double], factor: Double = 2, slack: Double = 2
    ) {
        guard let small = medians[60], let large = medians[3000],
              let calm = references[60], let busy = references[3000], calm > 0 else { return }
        let load = max(1, busy / calm)
        #expect(
            large <= load * max(factor * small, small + slack),
            "\(name): \(large) ms at 3,000 messages against \(small) ms at 60 (host \(load)x as slow: reference \(busy) ms against \(calm) ms)"
        )
    }

    /// The same-run reference: a fixed piece of main-thread work (thirty rows of the long group,
    /// built and measured with nothing cached), timed beside each sample. It never changes with
    /// the code under test's history size, so how long it takes says only how fast the host is
    /// at that moment.
    private static let referenceRows = ChatTimeline(
        messages: history(30), isGroup: true, now: MessagesFixtureModel.referenceNow
    ).rows

    private static func reference() -> Double {
        let start = ContinuousClock.now
        let rows = ChatMeasurer.measure(referenceRows, width: 390, isGroup: true, fonts: ChatFonts(category: .large))
        withExtendedLifetime(rows) {}
        return milliseconds(ContinuousClock.now - start)
    }

    /// One message comes in while the person reads: the store's window slides (its oldest leaves).
    @Test func aMessageComingIn() async throws {
        var medians: [Int: Double] = [:], references: [Int: Double] = [:]
        for count in Self.sizes {
            let all = Self.history(count + 5)
            var shown = Array(all.prefix(count))
            let screen = try await open(shown)
            var main: [Double] = [], wait: [Double] = [], change: [Double] = [], apply: [Double] = [], reference: [Double] = []
            for step in 0..<5 {
                reference.append(Self.reference())
                shown = Array(shown.dropFirst()) + [all[count + step]]
                let start = ContinuousClock.now
                screen.model.replaceHistory(shown, in: conversation)
                try await settle(screen, showing: shown)
                wait.append(Self.milliseconds(ContinuousClock.now - start))
                main.append(mainTime(screen, count: count))
                change.append(Self.milliseconds(screen.controller.lastModelChange))
                apply.append(Self.milliseconds(screen.controller.lastApply))
            }
            Self.report("arrival.main", count, main)
            medians[count] = Self.median(main)
            Self.report("arrival.change", count, change)
            Self.report("arrival.apply", count, apply)
            Self.report("arrival.shown", count, wait)
            Self.report("arrival.reference", count, reference)
            references[count] = Self.median(reference)
        }
        Self.expectFlat("a message coming in", medians, references: references)
    }

    /// The same in a chat with something hidden (lead, 2026-12-11): every tenth message hidden,
    /// Hide Media on (the photos cover too), a few of them shown on this visit. The visit judges
    /// what covers on the main thread, so covers and revocations are immediate: its cost per
    /// message that comes in, at 60 and at 3,000, against the same flat shape.
    @Test func aMessageComingInWithHiddenContent() async throws {
        var medians: [Int: Double] = [:], references: [Int: Double] = [:]
        for count in [60, 3000] {
            var all = Self.history(count + 5)
            for index in all.indices where index % 10 == 3 { all[index].isHidden = true }
            var shown = Array(all.prefix(count))
            let screen = try await open(shown)
            screen.model.setHidesMedia(true, for: conversation)
            let hiddenIDs = shown.filter(\.isHidden).map(\.id)
            screen.controller.hiddenVisit.confirm()
            screen.controller.hiddenVisit.show(hiddenIDs.suffix(3), in: shown, hidesMedia: true)
            screen.controller.measure(screen.controller.shownMessages(), width: screen.controller.columnWidth)
            try await settle(screen, showing: shown)
            var main: [Double] = [], change: [Double] = [], reference: [Double] = []
            for step in 0..<5 {
                reference.append(Self.reference())
                shown = Array(shown.dropFirst()) + [all[count + step]]
                screen.model.replaceHistory(shown, in: conversation)
                try await settle(screen, showing: shown)
                main.append(mainTime(screen, count: count))
                change.append(Self.milliseconds(screen.controller.lastModelChange))
            }
            Self.report("hidden.arrival.main", count, main)
            Self.report("hidden.arrival.change", count, change)
            Self.report("hidden.arrival.reference", count, reference)
            medians[count] = Self.median(main)
            references[count] = Self.median(reference)
        }
        // The visit's covers follow the change, not the history (`HiddenIndex`). Not flat yet: the
        // index still compares each loaded row on what hiding reads (Debug: 13.2-13.8 ms of the
        // change at 3,000 against 0.4-0.7 ms at 60 on test Mac 2, main 15.7-17.9 against
        // 2.3-5.0; dev before it 35.5 against 0.6, main 37.8 against 3.1). A regression guard at
        // what it reached, with room for a loaded Mac: dev's whole passes fail it. The rest is
        // logged in docs/perf-log.md for the end-of-work perf pass (flat is the goal).
        Self.expectFlat("a message coming in, with hidden content", medians, references: references, factor: 6, slack: 20)
    }

    /// Every arrival measures off the main thread (`FixedChoices.messagesMeasureOnMainLimit`, 0;
    /// lead ruling, 2026-12-13: on-main only where it keeps the main thread <= 4 ms per arrival on
    /// test Mac 1). Compares a mid-size history (180 messages, two pages read up and a third)
    /// forced onto the main thread against the off-main default: the main thread's time, and how
    /// long until the row shows (from the model's change, the observation's hop included).
    @Test func aMessageComingInMidHistoryOnOrOffTheMainThread() async throws {
        let count = 180
        for (mode, limit) in [("on", count), ("off", nil)] as [(String, Int?)] {
            let all = Self.history(count + 5)
            var shown = Array(all.prefix(count))
            let screen = try await open(shown)
            screen.controller.measureWindowForTests = limit
            var main: [Double] = [], visible: [Double] = []
            for step in 0..<5 {
                shown = Array(shown.dropFirst()) + [all[count + step]]
                let start = ContinuousClock.now
                screen.model.replaceHistory(shown, in: conversation)
                try await settle(screen, showing: shown)
                let shownAt = try #require(screen.controller.lastShownAt)
                visible.append(Self.milliseconds(shownAt - start))
                let change = Self.milliseconds(screen.controller.lastModelChange)
                let apply = mode == "off" ? Self.milliseconds(screen.controller.lastContinuation) : 0
                main.append(change + apply + Self.milliseconds(screen.controller.lastTransfers))
            }
            Self.report("mid.\(mode).main", count, main)
            Self.report("mid.\(mode).visible", count, visible)
        }
    }

    /// Where the on-main measure crosses 4 ms per arrival (lead ruling, 2026-12-13): one message
    /// coming in across history sizes from 10 to 180 (`PLAIN_SWEEP_COUNTS`, comma-separated;
    /// repeated `PLAIN_SWEEP_REPEATS` times, default 1), measured on the main thread
    /// (`measureWindowForTests = 10_000`) and off it (`measureWindowForTests = 0`), interleaved
    /// per arrival so host noise hits both alike. Printed for the record in `FixedChoices` and
    /// `docs/decisions.md`.
    /// - `lastModelChange`: `modelChanged()` — header, composer, typing, hidden covers, mentions, and `measure` (inline work in on mode; task launch in off mode).
    /// - `lastContinuation`: off-main measure return — swaps `measureCache`, runs `apply(plan)`, and settles watched sends/retries.
    /// - `lastTransfers`: `updateTransfers()` — reads `transfer(of:)` for watched on-screen moving messages and updates visible cells' rings.
    @Test func theMainThreadsCostOfMeasuringOnItByHistorySize() async throws {
        let defaultCounts = [10, 20, 30, 40, 50, 60, 80, 100, 120, 150, 180]
        let env = ProcessInfo.processInfo.environment
        let parsedCounts = env["PLAIN_SWEEP_COUNTS"]?
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 > 0 }
        let counts = parsedCounts.flatMap { $0.isEmpty ? nil : $0 } ?? defaultCounts
        let repeats = max(1, env["PLAIN_SWEEP_REPEATS"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 1)
        let arrivals = 7
        for count in counts {
            let all = Self.history(count + arrivals)
            for pass in 1...repeats {
                var shown = Array(all.prefix(count))
                let onScreen = try await open(shown)
                onScreen.controller.measureWindowForTests = 10_000
                let offScreen = try await open(shown)
                offScreen.controller.measureWindowForTests = 0
                var on = SweepSamples()
                var off = SweepSamples()
                for step in 0..<arrivals {
                    shown = Array(shown.dropFirst()) + [all[count + step]]
                    for (screen, isOffMain) in [(onScreen, false), (offScreen, true)] {
                        let onMainBefore = screen.controller.onMainMeasuresForTests
                        let offMainBefore = screen.controller.offMainMeasuresForTests
                        let longPlansBefore = screen.controller.longPlansMadeHereForTests
                        let start = ContinuousClock.now
                        screen.model.replaceHistory(shown, in: conversation)
                        try await settle(screen, showing: shown)
                        let shownAt = try #require(screen.controller.lastShownAt)
                        let visible = Self.milliseconds(shownAt - start)
                        let change = Self.milliseconds(screen.controller.lastModelChange)
                        let continuation = isOffMain ? Self.milliseconds(screen.controller.lastContinuation) : 0
                        let transfers = Self.milliseconds(screen.controller.lastTransfers)
                        let main = change + continuation + transfers
                        let onMainDelta = screen.controller.onMainMeasuresForTests - onMainBefore
                        let offMainDelta = screen.controller.offMainMeasuresForTests - offMainBefore
                        let longPlansDelta = screen.controller.longPlansMadeHereForTests - longPlansBefore
                        if isOffMain {
                            off.main.append(main)
                            off.visible.append(visible)
                            off.change.append(change)
                            off.continuation.append(continuation)
                            off.transfers.append(transfers)
                            off.onMain += onMainDelta
                            off.offMain += offMainDelta
                            off.longPlans += longPlansDelta
                        } else {
                            on.main.append(main)
                            on.visible.append(visible)
                            on.change.append(change)
                            on.continuation.append(continuation)
                            on.transfers.append(transfers)
                            on.onMain += onMainDelta
                            on.offMain += offMainDelta
                            on.longPlans += longPlansDelta
                        }
                    }
                }
                Self.report("window.on.main", count, on.main, pass: pass)
                Self.report("window.off.main", count, off.main, pass: pass)
                Self.report("window.on.visible", count, on.visible, pass: pass)
                Self.report("window.off.visible", count, off.visible, pass: pass)
                Self.reportParts("on", count: count, pass: pass, on)
                Self.reportParts("off", count: count, pass: pass, off)
            }
        }
    }

    /// Near the top, an earlier page comes in: the window grows by 60 above what is on screen.
    @Test func anEarlierPageComingIn() async throws {
        for count in Self.sizes {
            let page = MessagesFixtureModel.windowPage
            let all = Self.history(count + page * 5)
            var shown = Array(all.suffix(count))
            let screen = try await open(shown)
            var main: [Double] = [], wait: [Double] = []
            for _ in 0..<5 {
                shown = Array(all.suffix(shown.count + page))
                let start = ContinuousClock.now
                screen.model.replaceHistory(shown, in: conversation)
                try await settle(screen, showing: shown)
                wait.append(Self.milliseconds(ContinuousClock.now - start))
                main.append(mainTime(screen, count: shown.count))
            }
            Self.report("earlier.main", count, main)
            Self.report("earlier.shown", count, wait)
        }
    }

    /// `MessagesFixtureModel.holdsHidden(in:)` mirrors `MessagesServiceModel.holdsHidden(in:)`:
    /// worked out when the history changes so `hiddenModelChanged()` does not walk a plain
    /// history on every arrival, `true` when any message is hidden or quotes a hidden one, and
    /// `nil` whenever the adapter would treat it as unknown (Hide Media on, or no history).
    @Test func theFixtureAnswersWhetherItsHistoryHoldsHiddenLikeTheAdapter() {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        // Plain history from init and after replacing with a plain history: false.
        #expect(model.holdsHidden(in: conversation) == false)
        let plain = Self.history(60)
        model.replaceHistory(plain, in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)

        // Arrival into a plain history (incremental append via send, and sliding replacement): still false.
        _ = model.send(text: "On my way", card: nil, replyingTo: nil, in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)
        let incoming = ChatMessage(
            id: UUID(), sender: Self.people[0], isOwn: false, text: "Almost there",
            date: MessagesFixtureModel.referenceNow.addingTimeInterval(30)
        )
        model.replaceHistory(Array(plain.dropFirst()) + [incoming], in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)

        // With a hidden message (replaced or marked via `setHidden`): true.
        var withHidden = plain
        withHidden[10].isHidden = true
        model.replaceHistory(withHidden, in: conversation)
        #expect(model.holdsHidden(in: conversation) == true)

        model.replaceHistory(plain, in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)
        model.setHidden(true, message: plain[0].id, in: conversation)
        #expect(model.holdsHidden(in: conversation) == true)
        model.setHidden(false, message: plain[0].id, in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)

        // With a hidden quote alone: true.
        var withHiddenQuote = plain
        withHiddenQuote[5].quote = ChatQuote(messageID: UUID(), author: "Ivy Tran", text: "Secret", isHidden: true)
        model.replaceHistory(withHiddenQuote, in: conversation)
        #expect(model.holdsHidden(in: conversation) == true)

        // Hide Media on (matching the adapter's `quotesAhead`, where `messages(in:)` hides quotes
        // on the fly): nil, so the screen looks itself; turning it off restores the answer.
        model.replaceHistory(plain, in: conversation)
        model.setHidesMedia(true, for: conversation)
        #expect(model.holdsHidden(in: conversation) == nil)
        model.setHidesMedia(false, for: conversation)
        #expect(model.holdsHidden(in: conversation) == false)

        // Unknown or deleted conversation: nil.
        #expect(model.holdsHidden(in: UUID()) == nil)
        model.delete(conversation)
        #expect(model.holdsHidden(in: conversation) == nil)
    }
}

@MainActor
private final class CostHost: ConversationHost {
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
