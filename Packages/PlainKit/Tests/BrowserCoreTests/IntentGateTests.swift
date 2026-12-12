import BrowserCore
import Testing

@Suite struct IntentGateTests {
    // MARK: IntentGate unit tests

    @Test func freshGateStartsAtZeroAndTicketIsCurrent() {
        let gate = IntentGate()
        let ticket = gate.ticket()
        #expect(gate.generation == 0)
        #expect(gate.isCurrent(ticket))
    }

    @Test func requestAdvancesGenerationAndInvalidatesEarlierTickets() {
        var gate = IntentGate()
        let first = gate.ticket()
        gate.request()
        let second = gate.ticket()
        #expect(gate.generation == 1)
        #expect(first != second)
        #expect(!gate.isCurrent(first))
        #expect(gate.isCurrent(second))

        gate.request()
        #expect(gate.generation == 2)
        #expect(!gate.isCurrent(first))
        #expect(!gate.isCurrent(second))
    }

    @Test func multipleTicketsAtSameGenerationShareValidity() {
        var gate = IntentGate()
        let a = gate.ticket()
        let b = gate.ticket()
        #expect(a == b)
        #expect(gate.isCurrent(a))
        #expect(gate.isCurrent(b))

        gate.request()
        #expect(!gate.isCurrent(a))
        #expect(!gate.isCurrent(b))
    }

    @Test func ticketRemainsCurrentAcrossRepeatedChecksUntilNextRequest() {
        var gate = IntentGate()
        for _ in 0..<5 { gate.request() }
        let ticket = gate.ticket()
        #expect(gate.generation == 5)
        for _ in 0..<3 {
            #expect(gate.isCurrent(ticket))
        }
        gate.request()
        #expect(!gate.isCurrent(ticket))
    }

    // MARK: LateWork unit tests

    @Test func lateWorkAlwaysOpensContentAndGatesPane() {
        var gate = IntentGate()
        let currentTicket = gate.ticket()
        var currentWork = LateWork(ticket: currentTicket)
        var currentContent = 0
        var currentPane = 0
        var currentStale = 0

        let applied = currentWork.finish(
            gate: gate,
            content: { currentContent += 1 },
            pane: { currentPane += 1; gate.request() },
            door: "unit.current",
            onStale: { _ in currentStale += 1 }
        )
        #expect(applied)
        #expect(currentContent == 1)
        #expect(currentPane == 1)
        #expect(currentStale == 0)
        #expect(currentWork.phase == .finished)

        // A second finish on the same LateWork is a no-op (never double-opens).
        let duplicate = currentWork.finish(
            gate: gate,
            content: { currentContent += 1 },
            pane: { currentPane += 1 },
            door: "unit.duplicate",
            onStale: { _ in currentStale += 1 }
        )
        #expect(!duplicate)
        #expect(currentContent == 1)
        #expect(currentPane == 1)
        #expect(currentStale == 0)

        // Stale ticket: content still opens, pane is dropped and onStale runs once.
        var staleWork = LateWork(ticket: currentTicket)
        var staleContent = 0
        var stalePane = 0
        var staleDoors: [String] = []
        let staleApplied = staleWork.finish(
            gate: gate,
            content: { staleContent += 1 },
            pane: { stalePane += 1 },
            door: "unit.stale",
            onStale: { staleDoors.append("\($0)") }
        )
        #expect(!staleApplied)
        #expect(staleContent == 1)
        #expect(stalePane == 0)
        #expect(staleDoors == ["unit.stale"])
    }

    @Test func lateWorkTimeoutThenLateSecondAnswerDoesNotDoubleOpen() {
        var gate = IntentGate()
        let ticket = gate.ticket()
        // Newer pane request arrives before timeout.
        gate.request()

        var work = LateWork(ticket: ticket)
        var contentOpens = 0
        var paneChanges = 0
        var staleDrops = 0
        var lateResolutions = 0

        let timedOutApplied = work.timeOut(
            gate: gate,
            content: { contentOpens += 1 },
            pane: { paneChanges += 1 },
            door: "unit.timeout",
            onStale: { _ in staleDrops += 1 }
        )
        #expect(!timedOutApplied)
        #expect(work.phase == .timedOut)
        #expect(contentOpens == 1)
        #expect(paneChanges == 0)
        #expect(staleDrops == 1)

        // Calling finish after timeout must not open content a second time.
        let spuriousFinish = work.finish(
            gate: gate,
            content: { contentOpens += 1 },
            pane: { paneChanges += 1 },
            door: "unit.timeout",
            onStale: { _ in staleDrops += 1 }
        )
        #expect(!spuriousFinish)
        #expect(contentOpens == 1)
        #expect(paneChanges == 0)
        #expect(staleDrops == 1)

        // Late second answer resolves the held item in place without touching the pane.
        let resolved = work.finishLateAnswer { lateResolutions += 1 }
        #expect(resolved)
        #expect(work.phase == .finished)
        #expect(contentOpens == 1)
        #expect(lateResolutions == 1)

        // Another duplicate late answer is ignored.
        let duplicateLate = work.finishLateAnswer { lateResolutions += 1 }
        #expect(!duplicateLate)
        #expect(lateResolutions == 1)
        #expect(contentOpens == 1)
    }

    @Test func lateWorkCancelledForAppHandoffOpensNothing() {
        let gate = IntentGate()
        var work = LateWork(ticket: gate.ticket())
        work.cancelForAppHandoff()

        var contentOpens = 0
        var paneChanges = 0
        var lateResolutions = 0
        let finished = work.finish(gate: gate, content: { contentOpens += 1 }, pane: { paneChanges += 1 }, door: "unit.cancel")
        let timedOut = work.timeOut(gate: gate, content: { contentOpens += 1 }, pane: { paneChanges += 1 }, door: "unit.cancel")
        let resolved = work.finishLateAnswer { lateResolutions += 1 }
        #expect(!finished)
        #expect(!timedOut)
        #expect(!resolved)
        #expect(contentOpens == 0)
        #expect(paneChanges == 0)
        #expect(lateResolutions == 0)
    }

    // MARK: Property test driving production LateWork directly (M1)

    /// Generates random interleavings of user pane requests (open Messages, close, pick section,
    /// change width / Full Width) and deferred work (`LateWork`: links, posts, arrivals, drops,
    /// queued commands, notifications, Passport) finishing out of order with normal answers, app
    /// hand-offs, timeouts followed by late second answers, and duplicate spurious answers.
    ///
    /// Expected content opens, late resolutions, stale drops, and pane states are derived purely
    /// from the generated input event stream (never from the callbacks). Production `IntentGate`
    /// and `LateWork` are then driven with recording callbacks and checked against the oracle:
    /// - Suppressing `content()` on stale tickets inside `LateWork` fails `openedCounts == expectedOpenedCounts`.
    /// - Ignoring `generation` in `IntentGate.isCurrent` fails `shownPane == expectedPane` and
    ///   `staleDrops == expectedStaleDrops`.
    /// - Allowing a timeout + late second answer (or duplicate answer) to double-open fails
    ///   `openedCounts == expectedOpenedCounts` and `lateResolvedCounts == expectedLateResolvedCounts`.
    @Test func randomInterleavingsDriveLateWorkPreservePaneAndOpenAllContent() {
        var totalStaleDrops = 0
        var totalCurrentPaneChanges = 0
        var totalStaleContentOpens = 0
        var totalTimeoutsWithLateAnswer = 0
        var totalDuplicateAnswers = 0
        var totalWidthChoices = 0

        for seed: UInt64 in 0..<200 {
            let events = Self.generateEvents(seed: seed, count: 200)
            let oracle = Self.computeOracle(for: events)

            var gate = IntentGate()
            var shownPane = PaneState(open: false, section: .reader, width: .narrow, fullWidth: false)
            var works: [Int: (kind: WorkKind, work: LateWork)] = [:]
            var openedCounts: [Int: Int] = [:]
            var lateResolvedCounts: [Int: Int] = [:]
            var staleDrops = 0

            for (step, event) in events.enumerated() {
                switch event {
                case .userPane(let next):
                    if next.width != shownPane.width || next.fullWidth != shownPane.fullWidth {
                        totalWidthChoices += 1
                    }
                    if next != shownPane {
                        shownPane = next
                        gate.request()
                    }

                case .startWork(let id, let kind):
                    works[id] = (kind, LateWork(ticket: gate.ticket()))

                case .timeOut(let id):
                    guard var entry = works[id] else { break }
                    let kind = entry.kind
                    let wasPending = entry.work.phase == .pending
                    let wasStale = !gate.isCurrent(entry.work.ticket)
                    let applied = entry.work.timeOut(
                        gate: gate,
                        content: { openedCounts[id, default: 0] += 1 },
                        pane: {
                            let target = Self.paneEffect(of: kind, on: shownPane)
                            if target != shownPane {
                                shownPane = target
                                gate.request()
                                totalCurrentPaneChanges += 1
                            }
                        },
                        door: "prop.timeout",
                        onStale: { _ in staleDrops += 1 }
                    )
                    if wasPending && wasStale {
                        totalStaleContentOpens += 1
                        #expect(!applied)
                    }
                    works[id] = entry

                case .answer(let id, let appTookIt):
                    guard var entry = works[id] else { break }
                    let kind = entry.kind
                    switch entry.work.phase {
                    case .pending:
                        if appTookIt {
                            entry.work.cancelForAppHandoff()
                        } else {
                            let wasStale = !gate.isCurrent(entry.work.ticket)
                            let applied = entry.work.finish(
                                gate: gate,
                                content: { openedCounts[id, default: 0] += 1 },
                                pane: {
                                    let target = Self.paneEffect(of: kind, on: shownPane)
                                    if target != shownPane {
                                        shownPane = target
                                        gate.request()
                                        totalCurrentPaneChanges += 1
                                    }
                                },
                                door: "prop.answer",
                                onStale: { _ in staleDrops += 1 }
                            )
                            if wasStale {
                                totalStaleContentOpens += 1
                                #expect(!applied)
                            }
                        }
                    case .timedOut:
                        totalTimeoutsWithLateAnswer += 1
                        // Attempting finish() on a timed-out LateWork must be a no-op (no double-open).
                        let ignoredFinish = entry.work.finish(
                            gate: gate,
                            content: { openedCounts[id, default: 0] += 1 },
                            pane: { shownPane = Self.paneEffect(of: kind, on: shownPane); gate.request() },
                            door: "prop.spuriousFinish",
                            onStale: { _ in staleDrops += 1 }
                        )
                        #expect(!ignoredFinish)
                        let resolved = entry.work.finishLateAnswer {
                            lateResolvedCounts[id, default: 0] += 1
                        }
                        #expect(resolved)
                    case .finished:
                        // Spurious duplicate answer after completion must neither double-open nor resolve again.
                        totalDuplicateAnswers += 1
                        let ignoredFinish = entry.work.finish(
                            gate: gate,
                            content: { openedCounts[id, default: 0] += 1 },
                            pane: { shownPane = Self.paneEffect(of: kind, on: shownPane); gate.request() },
                            door: "prop.duplicate",
                            onStale: { _ in staleDrops += 1 }
                        )
                        let ignoredLate = entry.work.finishLateAnswer {
                            lateResolvedCounts[id, default: 0] += 1
                        }
                        #expect(!ignoredFinish)
                        #expect(!ignoredLate)
                    }
                    works[id] = entry
                }

                #expect(
                    shownPane == oracle.panePerStep[step],
                    "seed \(seed) step \(step): shown pane diverged from input-derived oracle"
                )
            }

            totalStaleDrops += staleDrops
            #expect(staleDrops == oracle.expectedStaleDrops, "seed \(seed): stale drop count mismatch")
            #expect(openedCounts == oracle.expectedOpenedCounts, "seed \(seed): opened content counts diverged from input oracle")
            #expect(
                lateResolvedCounts == oracle.expectedLateResolvedCounts,
                "seed \(seed): late timeout resolution counts diverged from input oracle"
            )
        }

        #expect(totalStaleDrops > 0)
        #expect(totalCurrentPaneChanges > 0)
        #expect(totalStaleContentOpens > 0)
        #expect(totalTimeoutsWithLateAnswer > 0)
        #expect(totalDuplicateAnswers > 0)
        #expect(totalWidthChoices > 0)
    }

    // MARK: Event generator & independent input-only oracle

    private enum Section: CaseIterable, Equatable {
        case reader, find, history, messages
    }

    private enum Width: CaseIterable, Equatable {
        case narrow, half, wide
    }

    private struct PaneState: Equatable {
        var open: Bool
        var section: Section
        var width: Width
        var fullWidth: Bool
    }

    private enum WorkKind: CaseIterable {
        case link
        case post
        case arrival
        case drop
        case command
        case notification
        case passport
    }

    private enum Event {
        case userPane(PaneState)
        case startWork(id: Int, kind: WorkKind)
        case timeOut(id: Int)
        case answer(id: Int, appTookIt: Bool)
    }

    private struct OracleResult {
        var panePerStep: [PaneState]
        var expectedOpenedCounts: [Int: Int]
        var expectedLateResolvedCounts: [Int: Int]
        var expectedStaleDrops: Int
    }

    private static func generateEvents(seed: UInt64, count: Int) -> [Event] {
        var rng = SplitMix64(seed: seed)
        var events: [Event] = []
        var nextID = 1
        var pendingIDs: [Int] = []
        var timedOutIDs: [Int] = []
        var finishedIDs: [Int] = []
        var currentSection: Section = .reader
        var currentWidth: Width = .narrow
        var currentFullWidth = false

        for _ in 0..<count {
            let roll = Int.random(in: 0..<100, using: &rng)
            if roll < 10, !finishedIDs.isEmpty {
                // Inject a duplicate spurious answer for already-finished work.
                let id = finishedIDs[Int.random(in: 0..<finishedIDs.count, using: &rng)]
                events.append(.answer(id: id, appTookIt: Bool.random(using: &rng)))
            } else if roll < 22, !timedOutIDs.isEmpty {
                let idx = Int.random(in: 0..<timedOutIDs.count, using: &rng)
                let id = timedOutIDs.remove(at: idx)
                finishedIDs.append(id)
                events.append(.answer(id: id, appTookIt: Bool.random(using: &rng)))
            } else if roll < 48, !pendingIDs.isEmpty {
                let idx = Int.random(in: 0..<pendingIDs.count, using: &rng)
                let id = pendingIDs.remove(at: idx)
                if Int.random(in: 0..<3, using: &rng) == 0 {
                    timedOutIDs.append(id)
                    events.append(.timeOut(id: id))
                } else {
                    finishedIDs.append(id)
                    events.append(.answer(id: id, appTookIt: Bool.random(using: &rng)))
                }
            } else {
                switch Int.random(in: 0..<6, using: &rng) {
                case 0:
                    currentSection = .messages
                    events.append(.userPane(PaneState(open: true, section: .messages, width: currentWidth, fullWidth: currentFullWidth)))
                case 1:
                    currentFullWidth = false
                    events.append(.userPane(PaneState(open: false, section: currentSection, width: currentWidth, fullWidth: false)))
                case 2:
                    let sections = Section.allCases
                    currentSection = sections[Int.random(in: 0..<sections.count, using: &rng)]
                    events.append(.userPane(PaneState(open: true, section: currentSection, width: currentWidth, fullWidth: currentFullWidth)))
                case 3:
                    // User width preset or Full Width choice (F6).
                    let widths = Width.allCases
                    currentWidth = widths[Int.random(in: 0..<widths.count, using: &rng)]
                    currentFullWidth = Bool.random(using: &rng)
                    events.append(.userPane(PaneState(open: true, section: currentSection, width: currentWidth, fullWidth: currentFullWidth)))
                default:
                    let kinds = WorkKind.allCases
                    let kind = kinds[Int.random(in: 0..<kinds.count, using: &rng)]
                    let id = nextID
                    nextID += 1
                    pendingIDs.append(id)
                    events.append(.startWork(id: id, kind: kind))
                }
            }
        }

        // Drain all remaining pending and timed-out items so every non-app work resolves.
        while !pendingIDs.isEmpty {
            let idx = Int.random(in: 0..<pendingIDs.count, using: &rng)
            let id = pendingIDs.remove(at: idx)
            events.append(.answer(id: id, appTookIt: Bool.random(using: &rng)))
        }
        while !timedOutIDs.isEmpty {
            let idx = Int.random(in: 0..<timedOutIDs.count, using: &rng)
            let id = timedOutIDs.remove(at: idx)
            events.append(.answer(id: id, appTookIt: Bool.random(using: &rng)))
        }
        return events
    }

    /// Independent reference model computed solely from the generated `events` (no `IntentGate` or
    /// `LateWork` calls).
    private static func computeOracle(for events: [Event]) -> OracleResult {
        enum Lifecycle { case pending, timedOut, finished }
        var pane = PaneState(open: false, section: .reader, width: .narrow, fullWidth: false)
        var epoch = 0
        var items: [Int: (kind: WorkKind, startEpoch: Int, lifecycle: Lifecycle)] = [:]
        var panePerStep: [PaneState] = []
        panePerStep.reserveCapacity(events.count)
        var expectedOpened: [Int: Int] = [:]
        var expectedLateResolved: [Int: Int] = [:]
        var expectedStaleDrops = 0

        for event in events {
            switch event {
            case .userPane(let next):
                if next != pane {
                    pane = next
                    epoch += 1
                }
            case .startWork(let id, let kind):
                items[id] = (kind, epoch, .pending)
            case .timeOut(let id):
                guard var item = items[id], item.lifecycle == .pending else { break }
                item.lifecycle = .timedOut
                items[id] = item
                expectedOpened[id] = 1
                if item.startEpoch == epoch {
                    let target = paneEffect(of: item.kind, on: pane)
                    if target != pane {
                        pane = target
                        epoch += 1
                    }
                } else {
                    expectedStaleDrops += 1
                }
            case .answer(let id, let appTookIt):
                guard var item = items[id] else { break }
                switch item.lifecycle {
                case .pending:
                    item.lifecycle = .finished
                    items[id] = item
                    if !appTookIt {
                        expectedOpened[id] = 1
                        if item.startEpoch == epoch {
                            let target = paneEffect(of: item.kind, on: pane)
                            if target != pane {
                                pane = target
                                epoch += 1
                            }
                        } else {
                            expectedStaleDrops += 1
                        }
                    }
                case .timedOut:
                    item.lifecycle = .finished
                    items[id] = item
                    expectedLateResolved[id] = 1
                case .finished:
                    break
                }
            }
            panePerStep.append(pane)
        }

        return OracleResult(
            panePerStep: panePerStep,
            expectedOpenedCounts: expectedOpened,
            expectedLateResolvedCounts: expectedLateResolved,
            expectedStaleDrops: expectedStaleDrops
        )
    }

    private static func paneEffect(of kind: WorkKind, on pane: PaneState) -> PaneState {
        switch kind {
        case .link, .arrival, .drop, .command:
            // Gives the page its room: hides Messages surface / leaves Full Width.
            PaneState(open: false, section: pane.section, width: pane.width, fullWidth: false)
        case .post:
            // Gives the post's page its room: leaves Full Width and narrows Messages pane.
            pane.open && pane.section == .messages
                ? PaneState(open: true, section: .messages, width: .narrow, fullWidth: false)
                : pane
        case .notification, .passport:
            // Opens Messages in the pane.
            PaneState(open: true, section: .messages, width: pane.width, fullWidth: false)
        }
    }

    /// Deterministic 64-bit PRNG so property test runs are reproducible across platforms.
    private struct SplitMix64: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
