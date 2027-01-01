#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// What a long conversation costs as it changes, at 60, 180, 600 and 3,000 messages: the rows built
/// and measured, and the main thread's share as one message comes in (the store's window slides)
/// and as an earlier page comes in above. Each number is the median of five, in milliseconds,
/// printed as `COST` lines. Debug builds: the numbers compare runs, they are not a device's. The
/// checks hold however fast the machine is.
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

    /// As `measure` does off the main thread (and on it, the first time and for a short history).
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
            // The window slides: measured again with the last measure's rows.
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

    /// The screen goes on by itself meanwhile.
    private func run(_ screen: Screen, for time: Duration, until done: () -> Bool = { false }) async throws {
        let deadline = ContinuousClock.now + time
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            screen.controller.view.layoutIfNeeded()
        }
    }

    /// Waits until every message of `messages` has its row.
    private func settle(_ screen: Screen, showing messages: [ChatMessage]) async throws {
        let first = try #require(messages.first?.id), last = try #require(messages.last?.id)
        func done() -> Bool {
            screen.controller.indexByMessage[first] != nil && screen.controller.rows.last?.id.message == last
        }
        // The deadline only guards against a hang (docs/testing.md).
        try await run(screen, for: .seconds(30), until: done)
        let arrived = done()
        #expect(arrived, "the rows did not arrive")
        await Task.yield()
    }

    /// The model's change, the look at uploads and downloads, and, when the rows were measured off
    /// the main thread, the measure's whole return.
    private func mainTime(_ screen: Screen, count: Int) -> Double {
        let change = Self.milliseconds(screen.controller.lastModelChange)
        let apply = Self.milliseconds(screen.controller.lastContinuation)
        let transfers = Self.milliseconds(screen.controller.lastTransfers)
        // Histories within the on-main limit measure inside the change; everything above shows
        // later.
        return (count > FixedChoices.messagesMeasureOnMainLimit ? change + apply : change) + transfers
    }

    /// A message that comes in costs the main thread what it changed, not the history loaded: at
    /// 3,000 messages within twice the cost at 60 (or 2 ms over it, for a fast machine's noise),
    /// times how much slower the host was meanwhile (`references`). Only a slower host widens the
    /// bound. `factor` and `slack` widen it for a change that is not flat yet (a regression guard,
    /// docs/perf-log.md).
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

    /// A fixed piece of main-thread work (thirty rows built and measured with nothing cached),
    /// timed beside each sample: it says only how fast the host is at that moment.
    private static let referenceRows = ChatTimeline(
        messages: history(30), isGroup: true, now: MessagesFixtureModel.referenceNow
    ).rows

    private static func reference() -> Double {
        let start = ContinuousClock.now
        let rows = ChatMeasurer.measure(referenceRows, width: 390, isGroup: true, fonts: ChatFonts(category: .large))
        withExtendedLifetime(rows) {}
        return milliseconds(ContinuousClock.now - start)
    }

    private static func preview(_ seed: Int, side: Int = 32) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: side, height: side * 3 / 4), format: .preferred()).jpegData(withCompressionQuality: 0.5) { context in
            for y in 0..<6 {
                for x in 0..<8 {
                    UIColor(hue: CGFloat((x * 7 + y * 11 + seed * 5) % 23) / 23, saturation: 0.5, brightness: 0.8, alpha: 1).setFill()
                    context.fill(CGRect(x: x * side / 8, y: y * side / 8, width: side / 8, height: side / 8))
                }
            }
        }
    }

    /// A chat whose every other message is a photo on its way, and one report for each photo in view.
    @Test func scrollingPastPhotosOnTheirWay() async throws {
        let messages = Self.withPhotos { index, count in
            (0..<count).map { ChatMedia(id: "\(index)/\($0)", index: $0, kind: .photo, aspect: 1.3333, thumb: Self.preview(index + $0), state: .loading) }
        }
        let screen = try await open(messages)
        func report(_ share: Double) {
            for message in messages where !message.media.isEmpty {
                screen.model.transfers[message.id] = share
                screen.model.itemTransfers[message.id] = Dictionary(uniqueKeysWithValues: message.media.map { ($0.index, share) })
            }
        }
        report(0.3)
        // The words come after a second.
        try await scroll("photos", screen, messages, settling: .milliseconds(1200))
        var reports: [Double] = []
        for step in 1...20 {
            report(0.3 + Double(step) * 0.02)
            try await run(screen, for: .milliseconds(30))
            reports.append(Self.milliseconds(screen.controller.lastTransfers))
        }
        Self.report("photos.report", messages.count, reports)
    }

    /// The chat everybody has: the same photos, all here, and one of words alone.
    @Test func scrollingPastPhotosThatAreHereAndTexts() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "here-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try (0..<4).map { seed in
            let file = folder.appending(path: "\(seed).jpg")
            try Self.preview(seed, side: 800).write(to: file)
            return file
        }
        let here = Self.withPhotos { index, count in
            (0..<count).map {
                ChatMedia(id: "\(index)/\($0)", index: $0, kind: .photo, aspect: 1.3333, thumb: Self.preview(index + $0), file: files[(index + $0) % 4], state: .ready)
            }
        }
        try await scroll("here", try await open(here), here, settling: .milliseconds(600))
        let texts = Self.history(60)
        try await scroll("texts", try await open(texts), texts, settling: .milliseconds(200))
    }

    private static func withPhotos(_ media: (Int, Int) -> [ChatMedia]) -> [ChatMessage] {
        var messages = history(60)
        for index in messages.indices where index % 2 == 0 {
            messages[index] = ChatMessage(id: messages[index].id, sender: people[index % 4], isOwn: false, text: "", date: messages[index].date)
            messages[index].media = media(index, index % 8 == 0 ? 3 : 1)
        }
        return messages
    }

    /// Up and down, 20 pt a frame. `frame` and `pass` are what the frames take; `all` adds what was put off
    /// to after them.
    private func scroll(_ name: String, _ screen: Screen, _ messages: [ChatMessage], settling: Duration) async throws {
        let list = screen.controller.collectionView
        let bottom = list.contentOffset.y, top = -list.adjustedContentInset.top
        #expect(bottom - top > 1000)
        for y in stride(from: bottom, through: top, by: -200) {
            list.contentOffset.y = y
            try await run(screen, for: .milliseconds(20))
        }
        try await run(screen, for: settling)
        var frames: [Double] = [], passes: [Double] = [], wholes: [Double] = []
        for _ in 0..<5 {
            var pass = 0.0
            let began = ContinuousClock.now
            for y in Array(stride(from: top, through: bottom, by: 20)) + Array(stride(from: bottom, through: top, by: -20)) {
                let start = ContinuousClock.now
                list.contentOffset.y = y
                screen.controller.view.layoutIfNeeded()
                CATransaction.flush()
                frames.append(Self.milliseconds(ContinuousClock.now - start))
                pass += frames.last!
                await Task.yield()
            }
            passes.append(pass)
            wholes.append(Self.milliseconds(ContinuousClock.now - began))
        }
        let sorted = frames.sorted()
        Self.report("\(name).scroll.frame", messages.count, frames)
        Self.report("\(name).scroll.frame99", messages.count, [sorted[sorted.count * 99 / 100]])
        Self.report("\(name).scroll.pass", messages.count, passes)
        Self.report("\(name).scroll.all", messages.count, wholes)
    }

    /// The store's window slides (its oldest leaves).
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

    /// Every tenth message hidden, Hide Media on, a few shown on this visit. The visit judges what
    /// covers on the main thread, so covers and revocations are immediate.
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
        // Not flat yet: `HiddenIndex` still compares each loaded row on what hiding reads. A
        // regression guard, with room for a loaded Mac (docs/perf-log.md).
        Self.expectFlat("a message coming in, with hidden content", medians, references: references, factor: 6, slack: 20)
    }

    /// On-main measuring is allowed only where it keeps the main thread at 4 ms or less per arrival
    /// (`FixedChoices.messagesMeasureOnMainLimit`). A mid-size history (180 messages, two pages
    /// read up and a third) forced onto the main thread, against the default: the main thread's
    /// time, and how long until the row shows.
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

    /// Where the on-main measure crosses 4 ms per arrival, across history sizes
    /// (`PLAIN_SWEEP_COUNTS`, comma-separated; repeated `PLAIN_SWEEP_REPEATS` times, default 1). On
    /// (`measureWindowForTests = 10_000`) and off (`0`) are interleaved per arrival, so host noise
    /// hits both alike.
    ///
    /// - `lastModelChange`: `modelChanged()`, with `measure` inline in on mode and only its task's
    ///   launch in off mode.
    /// - `lastContinuation`: the off-main measure's return.
    /// - `lastTransfers`: `updateTransfers()`, for watched on-screen moving messages.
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

    /// The window grows by 60 above what is on screen.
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

    /// Mirrors `MessagesServiceModel.holdsHidden(in:)`: worked out when the history changes, so
    /// `hiddenModelChanged()` does not walk a plain history on every arrival. `true` when any
    /// message is hidden or quotes a hidden one, `nil` when unknown (Hide Media on, or no history).
    @Test func theFixtureAnswersWhetherItsHistoryHoldsHiddenLikeTheAdapter() {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        #expect(model.holdsHidden(in: conversation) == false)
        let plain = Self.history(60)
        model.replaceHistory(plain, in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)

        // By an append (a send) and by a sliding replacement.
        _ = model.send(text: "On my way", card: nil, replyingTo: nil, in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)
        let incoming = ChatMessage(
            id: UUID(), sender: Self.people[0], isOwn: false, text: "Almost there",
            date: MessagesFixtureModel.referenceNow.addingTimeInterval(30)
        )
        model.replaceHistory(Array(plain.dropFirst()) + [incoming], in: conversation)
        #expect(model.holdsHidden(in: conversation) == false)

        // Replaced, or marked via `setHidden`.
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

        // Hide Media on: `messages(in:)` hides quotes on the fly, so the screen looks itself.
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
