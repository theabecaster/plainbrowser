#if canImport(UIKit)
import BrowserCore
import CoreFoundation
import Foundation
@testable import FeatureUI
@testable import Messages
@testable import ShellUI
import Testing
import UIKit

/// What a message coming in costs the main thread, on the app's own path (the engine's preview
/// behind the real adapter and thread), with every side state a screen can be in (lead,
/// 2026-12-11, class A of chat-send-scroll: main-thread work must follow the change, not the
/// history loaded). Each state at 60 and at 3,000 loaded messages; the cost is the main thread's
/// own work (`work()`, the instructions it retired) from the arrival until its row shows and the
/// screen is quiet, so any walk of the history on the main thread, or any history-sized value
/// freed there, counts wherever it is. The bound states the class: flat in history size. The 60
/// and the 3,000 are measured in turn in one run (which goes first alternates), several times
/// each, and the median at 3,000 is held to a fixed factor of the median at 60 (`flatFactor`),
/// never to wall time.
@MainActor
@Suite(.serialized) struct ConversationStateCostTests {
    /// The preview's group ("Saturday hike").
    private static let chatID = "00000000-0000-7000-8000-000000000023"
    /// Another chat, for a Hide on its way there.
    private static let otherID = "00000000-0000-7000-8000-000000000021"
    private static let sizes = [60, 3000]

    /// The states a screen can be in as a message comes in.
    enum SideState: String, CaseIterable, CustomTestStringConvertible {
        case plain
        /// A Hide in another chat, still on its way.
        case hideWaitingElsewhere
        /// A photo still loading, on screen.
        case transfer
        /// A Retry of a send that did not go.
        case retry
        /// A message's menu open: the rows wait under it.
        case menuOpen
        /// Two windows on the chat.
        case twoScreens
        /// All of the above at once.
        case all
        var testDescription: String { rawValue }

        func has(_ state: SideState) -> Bool { self == state || (self == .all && state != .plain) }
    }

    private struct Screen {
        let backend: PreviewBackend
        let model: MessagesServiceModel
        let chat: UUID
        let controller: ConversationViewController
        let window: UIWindow
        var others: [(ConversationViewController, UIWindow)] = []
    }

    // MARK: Measuring

    /// The calling thread's work (here, the main thread's): the instructions it retired, in
    /// millions, from the kernel's own count for the thread (`thread_selfcounts`). Until
    /// 2026-12-15 this was the thread's CPU time, which a loaded test Mac moves by up to 2-3x for
    /// the same work (clock speed, efficiency cores, caches): medians of seven crossed the bounds
    /// in four of five merge gates with the work unchanged. The same samples in instructions
    /// (lane ci-green-2, 8 runs on test Mac 2 under other lanes' jobs): one arrival within 2% run
    /// to run, the 3,000 against the 60 at 0.92x to 1.22x in every state, where CPU time gave 0.77x
    /// to 2.28x in the merge gates.
    private static func work() -> Double {
        guard let selfCounts = Self.selfCounts else { return .nan }
        var counts: (instructions: UInt64, cycles: UInt64) = (0, 0)
        let status = withUnsafeMutableBytes(of: &counts) { selfCounts(1, $0.baseAddress!, $0.count) }
        return status == 0 ? Double(counts.instructions) / 1e6 : .nan
    }

    /// `thread_selfcounts(1, …)`: this thread's instructions and cycles (xnu's per-thread fixed
    /// counters; the simulator's processes run on the Mac's kernel). Looked up, not linked: a host
    /// without it fails the tests (`requireWork`) instead of loading nothing.
    private typealias SelfCounts = @convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32
    private static let selfCounts: SelfCounts? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts")
        .map { unsafeBitCast($0, to: SelfCounts.self) }

    private static func requireWork() throws {
        try #require(!work().isNaN, "this host does not count a thread's instructions (thread_selfcounts)")
    }

    /// Samples of each size per case, taken in turn.
    private static let repeats = 7

    /// The class bound: at 3,000 loaded messages, the median main-thread work of a change is at
    /// most this many times the median of the same change at 60. Why 2: the medians of seven at
    /// 3,000 against 60 stay within 0.92x to 1.22x in every state (instructions, see `work`), so
    /// twice leaves 1.6 times that. One history walk on the main thread, building 3,000 messages'
    /// rows (`walk`, about 114 million instructions), is past the bound wherever the change at 60
    /// costs less than the walk: every arrival, the cut, and the send too, because the send's
    /// window counts only the sending screen (the second window's share is measured by
    /// `aMessageComingIn(.twoScreens)`): each case prints `walk` and `teeth`.
    static let flatFactor = 2.0
    /// Below this, a median at 60 counts as this much: noise is not a factor of nothing. Two
    /// million instructions, a quarter of the cheapest change measured (an arrival under an open
    /// menu, about 8 million).
    private static let floorWork = 2.0
    /// Most a sent message's tap-to-bubble median at 3,000 loaded messages may exceed 60 loaded:
    /// one frame at 60 Hz (lead, 2026-12-13).
    static let sendShowFrameBudgetMs = 16.7

    private static func median(_ values: [Double]) -> Double { values.isEmpty ? .nan : values.sorted()[values.count / 2] }
    private static func medianInt(_ values: [Int]) -> Int { values.isEmpty ? 0 : values.sorted()[values.count / 2] }

    private static func durationMs(_ duration: Duration) -> Double {
        Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
    }

    private static func ms(_ values: [Double]) -> String { values.map { String(format: "%.1f", $0) }.joined(separator: ",") }

    /// The cheapest walk of the history on the main thread: building its rows once (what the
    /// bound must still see).
    private static func walk(_ messages: [ChatMessage]) -> Double {
        let start = work()
        let rows = ChatTimeline(messages: messages, isGroup: true, now: MessagesFixtureModel.referenceNow).rows
        withExtendedLifetime(rows) {}
        return work() - start
    }

    /// The median at 3,000 within `flatFactor` of the median at 60 (`small`: the same change on a
    /// small history), both from samples taken in turn.
    /// `factor`: the bound's factor over the small history (`flatFactor`, or a regression guard's
    /// for a change not flat yet, logged in docs/perf-log.md).
    private static func expectFlat(
        _ name: String, key: String, small: [Double], large: [Double], walks: [Double], detail: String = "", factor: Double = flatFactor
    ) {
        let low = median(small), high = median(large), walk = median(walks)
        let bound = factor * max(low, floorWork)
        print(
            "COST \(key) small=\(String(format: "%.2f", low)) large=\(String(format: "%.2f", high)) ratio=\(String(format: "%.2f", high / max(low, floorWork)))"
                + " bound=\(String(format: "%.2f", bound)) walk=\(String(format: "%.2f", walk)) teeth=\(low + walk > bound)"
                + " samplesSmall=[\(ms(small))] samplesLarge=[\(ms(large))]"
        )
        #expect(
            high <= bound,
            "\(name): median \(high) million instructions of main-thread work at 3,000 messages against \(low) on a small history, more than \(factor)x (samples \(ms(small)) and \(ms(large)))\(detail)"
        )
    }

    /// A change not flat yet, held to what it reached: its extra work at 3,000 over 60, in million
    /// instructions, is at most `extraAllowed`. Absolute, not a ratio: instructions do not move with
    /// a loaded Mac, and a guard divided by another measure (the walk, the change at 60) loosens
    /// when that measure grows. Prints the extra in history walks too (`walk`, same run).
    private static func expectExtraWithin(
        _ name: String, key: String, small: [Double], large: [Double], walks: [Double], extraAllowed: Double
    ) {
        let low = median(small), high = median(large), walk = median(walks)
        let extra = high - low
        print(
            "COST \(key) small=\(String(format: "%.2f", low)) large=\(String(format: "%.2f", high)) extra=\(String(format: "%.2f", extra))"
                + " allowed=\(String(format: "%.2f", extraAllowed)) walk=\(String(format: "%.2f", walk)) extraWalks=\(String(format: "%.2f", extra / walk))"
                + " ratio=\(String(format: "%.2f", high / max(low, floorWork))) samplesSmall=[\(ms(small))] samplesLarge=[\(ms(large))]"
        )
        #expect(
            extra <= extraAllowed,
            "\(name): \(high) million instructions of main-thread work at 3,000 messages against \(low) on a small history, \(String(format: "%.1f", extra)) million more, past \(extraAllowed) (samples \(ms(small)) and \(ms(large)))"
        )
    }

    /// Where the main thread's time went in the last change (the screen's own clocks, DEBUG).
    private static func split(_ controller: ConversationViewController) -> String {
        func ms(_ duration: Duration) -> String { String(format: "%.1f", Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000) }
        return "apply \(ms(controller.lastApply)) model \(ms(controller.lastModelChange)) return \(ms(controller.lastContinuation))"
            + " transfers \(ms(controller.lastTransfers)) plansHere \(controller.longPlansMadeHereForTests) notShown \(controller.measuresNotShownForTests.suffix(4))"
    }

    /// Waits, without work on the main thread, until `done`; then until the screen is quiet (no
    /// measure under way), and a moment more for what follows on the main thread.
    private func until(_ what: String, _ done: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        // A poll's interval inside a bounded wait: the chain from the engine's preview to the rows
        // has no single event to wait on, and a sleep costs the main thread no CPU (what is
        // measured), where a callback chain would add its own.
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(4)) }
        #expect(done(), "\(what) did not happen")
    }

    /// Resumes one checked continuation at most once, either when the awaited event fires or when
    /// the 30 s hang guard expires.
    @MainActor
    private final class EventWaiter {
        private var continuation: CheckedContinuation<Bool, Never>?
        private var timeout: Task<Void, Never>?
        private var cleanup: (@MainActor () -> Void)?
        private var result: Bool?

        func wait(timeout seconds: Duration = .seconds(30), cleanup: @escaping @MainActor () -> Void) async -> Bool {
            if let result {
                cleanup()
                return result
            }
            self.cleanup = cleanup
            if Task.isCancelled {
                finish(false)
                return false
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if let result = self.result {
                        let cleanup = self.cleanup
                        self.cleanup = nil
                        cleanup?()
                        continuation.resume(returning: result)
                        return
                    }
                    self.continuation = continuation
                    self.timeout = Task { @MainActor [weak self] in
                        // A 30 s hang guard for an event-driven wait: resumes the continuation once
                        // if the callback never fires, with no polling loop.
                        try? await Task.sleep(for: seconds)
                        guard !Task.isCancelled else { return }
                        self?.finish(false)
                    }
                }
            } onCancel: {
                Task { @MainActor in self.finish(false) }
            }
        }

        func signal() {
            finish(true)
        }

        private func finish(_ succeeded: Bool) {
            guard result == nil else { return }
            result = succeeded
            timeout?.cancel()
            timeout = nil
            let cleanup = self.cleanup
            self.cleanup = nil
            cleanup?()
            let continuation = self.continuation
            self.continuation = nil
            continuation?.resume(returning: succeeded)
        }
    }

    private static func isQuiet(_ controllers: [ConversationViewController]) -> Bool {
        controllers.allSatisfy { !$0.measureInFlight && !$0.measureQueuedForTests }
    }

    private func waitForMeasures(_ controllers: [ConversationViewController]) async {
        if !Self.isQuiet(controllers) {
            let waiter = EventWaiter()
            for controller in controllers {
                controller.onMeasureSettledForTests = {
                    if Self.isQuiet(controllers) { waiter.signal() }
                }
            }
            let settled = await waiter.wait {
                for controller in controllers { controller.onMeasureSettledForTests = nil }
            }
            #expect(settled, "the screen's measures ending did not happen")
        }
    }

    private func quiet(_ screen: Screen, others: Bool = true) async throws {
        let controllers = others ? [screen.controller] + screen.others.map(\.0) : [screen.controller]
        await waitForMeasures(controllers)
        // What follows the rows on the main thread (a read the change set off, a free) has no
        // event: the pause lets it run. No check here depends on time; the CPU it takes counts.
        try await Task.sleep(for: .milliseconds(30))
    }

    private func quietOthers(_ screen: Screen) async throws {
        let controllers = screen.others.map(\.0)
        guard !controllers.isEmpty else { return }
        await waitForMeasures(controllers)
    }

    // MARK: The screen

    private func open(size: Int, state: SideState) async throws -> Screen {
        let backend = PreviewBackend(signedIn: true)
        let model = MessagesServiceModel(
            service: MessagesService(backend: backend), defaults: UserDefaults(suiteName: "plain.test.state-cost.\(UUID())")!
        )
        let chat = try #require(UUID(uuidString: Self.chatID))
        await backend.growForTests(conversationID: Self.chatID, to: size)
        try await until("the chat listed") { model.conversations.contains { $0.id == chat } }
        if state.has(.transfer) {
            let photo = MessageAttachment(index: 0, kind: .photo, width: 1200, height: 900, state: .loading, mimeType: "image/jpeg")
            await backend.receiveForTests(.media([photo], text: nil), in: Self.chatID)
        }
        var failed: String?
        if state.has(.retry) {
            failed = await backend.lastOwnForTests(in: Self.chatID)
            if let failed { await backend.setDeliveryForTests(.failed, messageID: failed, in: Self.chatID) }
        }
        let controller = ConversationViewController(conversation: chat, model: model, host: StateCostHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 508))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        var screen = Screen(backend: backend, model: model, chat: chat, controller: controller, window: window)
        try await until("the first rows") { !controller.rows.isEmpty }
        // Read up the history, then hold it loaded: a screen reading above its newest message
        // keeps its pages (at the newest message it lets them go).
        read(screen, distanceFromEnd: 300)
        while model.messages(in: chat).count < size, model.hasEarlier(in: chat) {
            let before = model.messages(in: chat).count
            await model.loadEarlier(in: chat)
            try await until("a page") { model.messages(in: chat).count > before }
        }
        try await until("every row") { controller.rows.count >= min(size, model.messages(in: chat).count) }
        try await quiet(screen)
        read(screen, distanceFromEnd: 1200)
        if state.has(.twoScreens) {
            let other = ConversationViewController(conversation: chat, model: model, host: StateCostHost())
            let otherWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 508))
            otherWindow.rootViewController = other
            otherWindow.isHidden = false
            other.view.frame = otherWindow.bounds
            other.view.layoutIfNeeded()
            screen.others.append((other, otherWindow))
            try await until("the second window's rows") { !other.rows.isEmpty && !other.measureInFlight }
        }
        if let failed, let id = UUID(uuidString: failed), let message = model.messages(in: chat).first(where: { $0.id == id }) {
            controller.retry(message)
        }
        if state.has(.menuOpen) { controller.holdRowsForTests() }
        try await quiet(screen)
        return screen
    }

    private func read(_ screen: Screen, distanceFromEnd distance: CGFloat) {
        let controller = screen.controller, list = controller.collectionView
        controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, controller.layout.contentHeight - list.bounds.height - distance)
        controller.scrollViewDidScroll(list)
        controller.scrollViewDidEndDragging(list, willDecelerate: false)
    }

    private static func hasArrived(_ id: UUID, in controller: ConversationViewController) -> Bool {
        // The newest held rows only: this check runs on the main thread, and a walk of 3,000
        // held rows on each look would count as the screen's (the suites at 17d85fdce: 22 ms
        // at 3,000 under an open menu, with the screen's own clocks near zero).
        controller.indexByMessage[id] != nil || controller.rowsAfterMenu?.suffix(4).contains { $0.id.message == id } == true
    }

    /// One message comes in; the main thread's work until it is handled (its row, or under an
    /// open menu its rows held) and the screen is quiet.
    private func arrival(_ screen: Screen, state: SideState, step: Int) async throws -> Double {
        if state.has(.hideWaitingElsewhere), let other = UUID(uuidString: Self.otherID),
           let message = screen.model.messages(in: other).last {
            screen.model.setHidden(step % 2 == 0, message: message.id, in: other)
        }
        let start = Self.work()
        let id = try #require(await screen.backend.receiveForTests(.text("Coffee after? \(step)"), in: Self.chatID))
        let arrived = try #require(UUID(uuidString: id))
        let controller = screen.controller
        // The poll's own wake-ups grew with the arrival's wall time and counted as the screen's
        // cost (Time Profiler, menuOpen, 2026-12-13), so the wait is by events.
        if !Self.hasArrived(arrived, in: controller) {
            let waiter = EventWaiter()
            controller.onRowsShownForTests = { controller in
                if Self.hasArrived(arrived, in: controller) { waiter.signal() }
            }
            _ = await waiter.wait {
                controller.onRowsShownForTests = nil
            }
        }
        #expect(Self.hasArrived(arrived, in: controller), "the arrival did not happen")
        try await quiet(screen)
        // The quiet moment is no main-thread work; what ran in it, counts.
        return Self.work() - start
    }

    /// A message coming in, in each side state: the main thread's cost follows the change, not
    /// the history loaded.
    @Test(.timeLimit(.minutes(5)), arguments: SideState.allCases)
    func aMessageComingIn(_ state: SideState) async throws {
        try Self.requireWork()
        let screens = [60: try await open(size: 60, state: state), 3000: try await open(size: 3000, state: state)]
        let big = try #require(screens[3000])
        let history = big.model.messages(in: big.chat)
        var costs: [Int: [Double]] = [:], walks: [Double] = []
        var detail = ""
        for step in 0..<Self.repeats {
            for size in step.isMultiple(of: 2) ? Self.sizes : Self.sizes.reversed() {
                let screen = try #require(screens[size])
                costs[size, default: []].append(try await arrival(screen, state: state, step: step))
                detail += "\n  n=\(size) #\(step) \(String(format: "%.1f", costs[size]?.last ?? 0)) ms: \(Self.split(screen.controller))"
            }
            walks.append(Self.walk(history))
        }
        Self.expectFlat(
            "a message coming in (\(state.rawValue))", key: "state.\(state.rawValue).arrival.work", small: costs[60] ?? [],
            large: costs[3000] ?? [], walks: walks, detail: detail
        )
        withExtendedLifetime(screens) {}
    }

    private struct SendRun {
        struct Parts {
            var model: [Double] = []
            var apply: [Double] = []
            var continuation: [Double] = []
            var transfers: [Double] = []
            var adapterHere = 0
            var adapterMs: [Double] = []
            var derived = 0
            var sameLast = 0
            var memberWalk = 0
            var memberMs: [Double] = []
            var hiddenCopy = 0
            var hiddenMs: [Double] = []
            var itemLookup = 0
            var itemMs: [Double] = []
            var optimisticHere = 0
            var optimisticOff = 0
            var optimisticHopMs: [Double] = []
            var loadHopMs: [Double] = []
            var sync: [Double] = []
            var toBubble: [Double] = []
            var toQuiet: [Double] = []
            var offMain: [Int] = []
            var offMainTotal = 0
            var offMainFromMain: [Int] = []
            var offMainFromMainTotal = 0
            var retireTotal = 0
            var swapTotal = 0
            var passCounts: [Int] = []
            var heaviestPass: [Double] = []
            var passSums: [Double] = []
        }

        var costs: [Int: [Double]] = [:]
        var waits: [Int: [Double]] = [:]
        var walks: [Double] = []
        var parts: [Int: Parts] = [:]
    }

    private func measureSends(state: SideState, recordWalks: Bool, hideMedia: Bool = false) async throws -> SendRun {
        let screens = [60: try await open(size: 60, state: state), 3000: try await open(size: 3000, state: state)]
        if hideMedia {
            for screen in screens.values {
                screen.model.setHidesMedia(true, for: screen.chat)
                try await until("hide media") {
                    screen.controller.hiddenState.hidesMedia
                        && screen.model.service.hidesMediaAhead[Self.chatID] == nil
                        && screen.others.allSatisfy { $0.0.hiddenState.hidesMedia && !$0.0.measureInFlight }
                }
                try await quiet(screen)
            }
        }
        if state == .plain {
            // Hold the loaded pages without a second screen so every send at 3,000 stays at 3,000
            // instead of dropping earlier pages on the first send.
            for screen in screens.values {
                if let first = screen.controller.rows.first?.id.message {
                    screen.model.setLease(in: screen.chat, screen: UUID(), anchors: [first])
                }
            }
        }
        let history: [ChatMessage]
        if recordWalks {
            let big = try #require(screens[3000])
            history = big.model.messages(in: big.chat)
        } else {
            history = []
        }
        var run = SendRun()
        for step in 0..<Self.repeats {
            for size in step.isMultiple(of: 2) ? Self.sizes : Self.sizes.reversed() {
                let screen = try #require(screens[size])
                let controller = screen.controller
                let thread = screen.model.service.thread(for: Self.chatID)
                let text = "On my way \(step)"
                var shown: ContinuousClock.Instant?
                var shownWork: Double?
                let bubbleWaiter = EventWaiter()
                // The newest rows only: a walk of 3,000 here would count.
                controller.onRowsShownForTests = { controller in
                    guard shown == nil else { return }
                    guard let id = controller.rows.suffix(4).last(where: { row in
                        if case .bubble(_, let bubble) = row.row { bubble.message.isOwn && bubble.message.text == text } else { false }
                    })?.row.messageID,
                          let index = controller.indexByMessage[id],
                          controller.rows.indices.contains(index),
                          controller.rows[index].row.messageID == id,
                          let frame = controller.layout.frame(at: index),
                          frame.height > 0
                    else { return }
                    let list = controller.collectionView
                    let visible = list.bounds
                    guard visible.height > 0,
                          frame.minY >= visible.minY - 0.5,
                          frame.maxY <= visible.maxY + 0.5
                    else { return }
                    let rowInView = list.convert(frame, to: controller.view)
                    guard rowInView.minY >= list.frame.minY - 0.5,
                          rowInView.maxY <= controller.composer.frame.minY + 0.5
                    else { return }
                    shown = .now
                    shownWork = Self.work()
                    bubbleWaiter.signal()
                }
                defer { controller.onRowsShownForTests = nil }
                controller.composer.text = text
                screen.model.resetReadsForTests()
                thread.resetStatsForTests()
                ReleaseOffMainStats.reset()
                let loopPasses = MainRunLoopPasses()
                loopPasses.install()
                defer { loopPasses.removeIfInstalled() }
                let start = Self.work(), startCPU = MainRunLoopPasses.threadCPU(), tapped = ContinuousClock.now
                loopPasses.begin(at: startCPU)
                controller.composer.send()
                let afterSync = Self.work()
                if shown == nil {
                    let arrived = await bubbleWaiter.wait { controller.onRowsShownForTests = nil }
                    #expect(arrived, "the bubble did not happen")
                } else {
                    controller.onRowsShownForTests = nil
                }
                let atBubble = max(afterSync, shownWork ?? Self.work())
                try await quiet(screen, others: false)
                let end = Self.work()
                loopPasses.stop(at: MainRunLoopPasses.threadCPU())
                let frees = ReleaseOffMainStats.snapshot
                run.costs[size, default: []].append(end - start)
                let wait = (shown ?? tapped) - tapped
                run.waits[size, default: []].append(Self.durationMs(wait))
                var record = run.parts[size, default: SendRun.Parts()]
                record.sync.append(afterSync - start)
                record.toBubble.append(atBubble - afterSync)
                record.toQuiet.append(max(0, end - atBubble))
                record.offMain.append(frees.total)
                record.offMainTotal += frees.total
                record.offMainFromMain.append(frees.fromMain)
                record.offMainFromMainTotal += frees.fromMain
                record.retireTotal += frees.retire
                record.swapTotal += frees.swap
                record.passCounts.append(loopPasses.passes.count)
                record.heaviestPass.append(loopPasses.passes.max() ?? 0)
                record.passSums.append(loopPasses.passes.reduce(0, +))
                record.model.append(Self.durationMs(controller.lastModelChange))
                record.apply.append(Self.durationMs(controller.lastApply))
                record.continuation.append(Self.durationMs(controller.lastContinuation))
                record.transfers.append(Self.durationMs(controller.lastTransfers))
                let reads = screen.model.readsForTests
                record.adapterHere += reads.convertedHere
                record.adapterMs.append(reads.convertMs)
                record.derived += reads.derived
                record.sameLast += reads.sameLast
                record.memberWalk += reads.memberChangeWalks
                record.memberMs.append(reads.memberChangeMs)
                record.hiddenCopy += reads.hiddenCopies
                record.hiddenMs.append(reads.hiddenCopyMs)
                record.itemLookup += reads.itemLookups
                record.itemMs.append(reads.itemLookupMs)
                let stats = thread.statsForTests
                record.optimisticHere += stats.optimisticHere
                record.optimisticOff += stats.optimisticOff
                record.optimisticHopMs.append(stats.optimisticHopMs)
                record.loadHopMs.append(stats.loadHopMs)
                run.parts[size] = record
                try await quietOthers(screen)
            }
            if recordWalks { run.walks.append(Self.walk(history)) }
        }
        withExtendedLifetime(screens) {}
        return run
    }

    private static func printSendDiagnostics(state: SideState, run: SendRun) {
        for size in Self.sizes {
            let p = run.parts[size] ?? SendRun.Parts()
            print(
                "COST state.send.segments n=\(size) state=\(state.rawValue)"
                    + " work=\(String(format: "%.2f", Self.median(run.costs[size] ?? [])))"
                    + " sync=\(String(format: "%.2f", Self.median(p.sync)))"
                    + " toBubble=\(String(format: "%.2f", Self.median(p.toBubble)))"
                    + " toQuiet=\(String(format: "%.2f", Self.median(p.toQuiet)))"
            )
            print(
                "COST state.send.frees n=\(size) state=\(state.rawValue)"
                    + " offMain=\(p.offMainTotal)"
                    + " offMainMedian=\(Self.medianInt(p.offMain))"
                    + " fromMain=\(p.offMainFromMainTotal)"
                    + " fromMainMedian=\(Self.medianInt(p.offMainFromMain))"
                    + " retire=\(p.retireTotal)"
                    + " swap=\(p.swapTotal)"
            )
            print(
                "COST state.send.passes n=\(size) state=\(state.rawValue)"
                    + " count=\(Self.medianInt(p.passCounts))"
                    + " heaviest=\(String(format: "%.2f", Self.median(p.heaviestPass)))"
                    + " sum=\(String(format: "%.2f", Self.median(p.passSums)))"
            )
        }
    }

    /// The user's own message sent, at 60 and 3,000 loaded: the main thread's cost follows the
    /// send, not the history (Codex review on 72a3e659d: the bubble copied the window and the
    /// adapter walked it, on the main thread), and how soon the bubble shows, the tap to its row
    /// (`sendMs`'s moment), is printed for the old-against-new pair (lead, 2026-12-11: at 3,000
    /// no later than before by more than a frame, at 60 the same). A second window holds the
    /// history loaded: the send takes this one to its newest message, which alone would let the
    /// earlier pages go.
    /// In a long chat, waiting on the whole loaded window's off-main measure delays the sent
    /// bubble past a frame after tapping Send instead of appearing as fast as in a 60-message
    /// chat (lead, 2026-12-13). If the sent row sits only in the data source without an
    /// `indexByMessage` entry or a layout frame inside the visible bounds above the composer, the
    /// person still sees no bubble after tapping Send even though tap-to-bubble timing would
    /// falsely look fast (Codex r3 on 95c03ee67).
    @Test(.timeLimit(.minutes(5))) func aSendShows() async throws {
        try Self.requireWork()
        let twoScreens = try await measureSends(state: .twoScreens, recordWalks: true)
        var waitMedians: [Int: Double] = [:]
        for size in Self.sizes {
            let waits = twoScreens.waits[size] ?? []
            let waitMedian = Self.median(waits)
            waitMedians[size] = waitMedian
            print(
                "COST state.send.tapToBubble n=\(size) ms=\(String(format: "%.2f", waitMedian))"
                    + " all=[\(Self.ms(waits))] work=\(String(format: "%.2f", Self.median(twoScreens.costs[size] ?? [])))"
            )
            let p = twoScreens.parts[size] ?? SendRun.Parts()
            print(
                "COST state.send.parts n=\(size)"
                    + " work=\(String(format: "%.2f", Self.median(twoScreens.costs[size] ?? [])))"
                    + " model=\(String(format: "%.2f", Self.median(p.model)))"
                    + " apply=\(String(format: "%.2f", Self.median(p.apply)))"
                    + " return=\(String(format: "%.2f", Self.median(p.continuation)))"
                    + " adapterHere=\(p.adapterHere)"
                    + " adapterMs=\(String(format: "%.2f", Self.median(p.adapterMs)))"
                    + " derived=\(p.derived)"
                    + " sameLast=\(p.sameLast)"
                    + " optimisticHere=\(p.optimisticHere)"
                    + " optimisticOff=\(p.optimisticOff)"
                    + " optimisticHopMs=\(String(format: "%.2f", Self.median(p.optimisticHopMs)))"
                    + " loadHopMs=\(String(format: "%.2f", Self.median(p.loadHopMs)))"
                    + " transfers=\(String(format: "%.2f", Self.median(p.transfers)))"
                    + " memberWalk=\(p.memberWalk)"
                    + " memberMs=\(String(format: "%.2f", Self.median(p.memberMs)))"
                    + " hiddenCopy=\(p.hiddenCopy)"
                    + " hiddenMs=\(String(format: "%.2f", Self.median(p.hiddenMs)))"
                    + " itemLookup=\(p.itemLookup)"
                    + " itemMs=\(String(format: "%.2f", Self.median(p.itemMs)))"
            )
        }
        Self.printSendDiagnostics(state: .twoScreens, run: twoScreens)
        let plain = try await measureSends(state: .plain, recordWalks: false)
        Self.printSendDiagnostics(state: .plain, run: plain)
        Self.expectFlat(
            "a send", key: "state.send.work", small: twoScreens.costs[60] ?? [],
            large: twoScreens.costs[3000] ?? [], walks: twoScreens.walks
        )
        let smallWaits = twoScreens.waits[60] ?? []
        let largeWaits = twoScreens.waits[3000] ?? []
        let smallWaitMedian = waitMedians[60] ?? Self.median(smallWaits)
        let largeWaitMedian = waitMedians[3000] ?? Self.median(largeWaits)
        #expect(
            largeWaitMedian <= smallWaitMedian + Self.sendShowFrameBudgetMs,
            "a send's tap-to-bubble wait: median \(String(format: "%.2f", largeWaitMedian)) ms at 3,000 messages against \(String(format: "%.2f", smallWaitMedian)) ms at 60, more than \(String(format: "%.1f", Self.sendShowFrameBudgetMs)) ms slower (samples 60: [\(Self.ms(smallWaits))], 3000: [\(Self.ms(largeWaits))])"
        )
    }

    /// The user's own text message sent at 60 and 3,000 loaded with Hide Media on: Hide Media
    /// makes every chat judge its covers, so the send must cost what it changed there too (the
    /// visit's covers come from `HiddenIndex`, row by row). Not flat yet: at 3,000 it does at most
    /// 608 million instructions more than at 60 (medians of 28 runs on test Mac 2, 2026-12-15:
    /// 596 to 608, or 469 to 537 where heavy load let model changes coalesce), about 5.3 history
    /// walks; dev before the index 869 to 876 (4a06400dc, 3 runs). In CPU time against 60 it read 2.9x under
    /// load and 4.4x to 4.6x on a quieter Mac, so its old 3.5x guard failed every quiet merge gate
    /// and passed on the retry. A regression guard at what it reached, 660 million: about 9% over
    /// the most measured, and dev before the index fails it. The rest of the send's walk is in
    /// docs/feedback.md and docs/perf-log.md (flat, within 2x of 60, is the goal).
    @Test(.timeLimit(.minutes(5))) func aSendShowsUnderHideMedia() async throws {
        try Self.requireWork()
        let run = try await measureSends(state: .twoScreens, recordWalks: true, hideMedia: true)
        for size in Self.sizes {
            print(
                "COST state.send.hideMedia n=\(size) work=\(String(format: "%.2f", Self.median(run.costs[size] ?? [])))"
            )
        }
        Self.expectExtraWithin(
            "a send under Hide Media", key: "state.send.hideMedia.work", small: run.costs[60] ?? [], large: run.costs[3000] ?? [], walks: run.walks,
            extraAllowed: 660
        )
    }

    /// Back at the newest message after reading up: the earlier pages are let go. What that
    /// costs the main thread with 3,000 read, against the same cut with 120 read (two pages, the
    /// smallest history with a page to let go); a fresh screen for each, the sizes in turn.
    @Test(.timeLimit(.minutes(10))) func theEarlierPagesLetGo() async throws {
        try Self.requireWork()
        let sizes = [120, 3000]
        var cuts: [Int: [Double]] = [:], walks: [Double] = []
        for step in 0..<Self.repeats {
            for size in step.isMultiple(of: 2) ? sizes : sizes.reversed() {
                let screen = try await open(size: size, state: .plain)
                if size == 3000 { walks.append(Self.walk(screen.model.messages(in: screen.chat))) }
                let start = Self.work()
                read(screen, distanceFromEnd: 0)
                try await until("the cut") { screen.model.messages(in: screen.chat).count < size }
                try await until("the cut's rows") { screen.controller.rows.count < size }
                try await quiet(screen)
                cuts[size, default: []].append(Self.work() - start)
                withExtendedLifetime(screen) {}
            }
        }
        Self.expectFlat("the earlier pages let go", key: "state.cut.work", small: cuts[120] ?? [], large: cuts[3000] ?? [], walks: walks)
    }
}

/// Records the main thread's CPU time for each run-loop pass while installed during one send.
private final class MainRunLoopPasses {
    private var observer: CFRunLoopObserver?
    private var passStart: Double?
    private(set) var passes: [Double] = []

    static func threadCPU() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6
    }

    func install() {
        precondition(observer == nil)
        passes.removeAll(keepingCapacity: true)
        passStart = nil
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        // Order after Core Animation's transaction commit (2_000_000) so `.beforeWaiting` layout
        // and commit work counts inside the pass rather than between passes.
        let created: CFRunLoopObserver? = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities,
            true,
            Int(Int32.max)
        ) { [weak self] _, activity in
            guard let self else { return }
            if activity.contains(.beforeWaiting) {
                if let began = self.passStart {
                    self.passes.append(max(0, Self.threadCPU() - began))
                    self.passStart = nil
                }
            } else if activity.contains(.afterWaiting) {
                self.passStart = Self.threadCPU()
            }
        }
        if let created {
            observer = created
            CFRunLoopAddObserver(CFRunLoopGetMain(), created, .commonModes)
        }
    }

    func begin(at initialCPU: Double) {
        passStart = initialCPU
    }

    func stop(at finalCPU: Double) {
        removeIfInstalled()
        if let began = passStart {
            passes.append(max(0, finalCPU - began))
            passStart = nil
        }
    }

    func removeIfInstalled() {
        if let created = observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), created, .commonModes)
            observer = nil
        }
    }

    deinit {
        removeIfInstalled()
    }
}

private final class StateCostHost: ConversationHost {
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
