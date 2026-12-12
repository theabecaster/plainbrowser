import BrowserCore
import Testing

@Suite struct IntentGateTests {
    // MARK: Unit tests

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

    // MARK: Property test over random interleavings

    /// Seeded random interleavings of user side-pane requests (open Messages, close, pick section)
    /// and deferred works started at a user tap (link to page P_n, card post) or external arrival,
    /// finishing out of order with no app, app hand-off, or timeout followed by a late answer.
    ///
    /// Rule under test:
    /// - User pane requests apply at once and bump the gate on every real change.
    /// - Deferred completions ALWAYS open their content (unless an app took it), and apply their
    ///   side-pane effect only if their ticket is still current (also bumping the gate if that
    ///   changes the pane).
    /// - After every step, the pane equals the independent oracle's pane state (last user pane
    ///   request, or the effect of the newest deferred work whose ticket was still current when it
    ///   finished). At the end, every deferred work not taken by an app opened its content exactly
    ///   once.
    @Test func randomInterleavingsPreserveLastPaneRequestAndOpenAllContent() {
        var stalePaneDrops = 0
        var currentPaneChanges = 0
        var staleContentOpens = 0
        var lateAnswersAfterTimeout = 0
        var staleLateAnswersAfterTimeout = 0

        for seed: UInt64 in 0..<200 {
            var rng = SplitMix64(seed: seed)
            var gate = IntentGate()
            var shownPane = PaneState(open: false, section: .reader)
            var expectedPane = shownPane
            // Independent oracle generation, bumped on every real pane change without using IntentGate.
            var paneEpoch = 0
            var nextID = 1
            var pending: [PendingWork] = []
            var openedCounts: [ContentID: Int] = [:]
            var unloadedContent: Set<ContentID> = []
            var expectedOpened: Set<ContentID> = []

            func applyUserPane(_ next: PaneState) {
                if next != shownPane {
                    shownPane = next
                    gate.request()
                }
                if next != expectedPane {
                    expectedPane = next
                    paneEpoch += 1
                }
            }

            func applyDeferredPaneEffect(_ work: PendingWork) {
                let targetShown = Self.paneEffect(of: work.kind, on: shownPane)
                if gate.isCurrent(work.ticket) {
                    if targetShown != shownPane {
                        shownPane = targetShown
                        gate.request()
                        currentPaneChanges += 1
                    }
                } else if targetShown != shownPane {
                    stalePaneDrops += 1
                }

                let targetExpected = Self.paneEffect(of: work.kind, on: expectedPane)
                if work.startEpoch == paneEpoch {
                    if targetExpected != expectedPane {
                        expectedPane = targetExpected
                        paneEpoch += 1
                    }
                }
            }

            func finishWork(at index: Int, allowTimeout: Bool) {
                let work = pending[index]
                switch work.phase {
                case .waiting:
                    let outcome = allowTimeout ? Int.random(in: 0..<3, using: &rng) : Int.random(in: 0..<2, using: &rng)
                    if outcome == 0 {
                        // Answered: no app claims it. Content always opens; pane effect is gated.
                        pending.remove(at: index)
                        if !gate.isCurrent(work.ticket) { staleContentOpens += 1 }
                        openedCounts[work.content, default: 0] += 1
                        expectedOpened.insert(work.content)
                        applyDeferredPaneEffect(work)
                    } else if outcome == 1 {
                        // Answered: an app took it. No content opens in Plain; pane unchanged.
                        pending.remove(at: index)
                    } else {
                        // Timed out (3 s arrival wait): unloaded tab opens regardless of pane
                        // state, pane effect is gated, and the work stays pending for a late answer.
                        var timedOut = work
                        timedOut.phase = .timedOut
                        pending[index] = timedOut
                        unloadedContent.insert(work.content)
                        applyDeferredPaneEffect(work)
                    }
                case .timedOut:
                    // Late answer arriving after timeout for the same work.
                    pending.remove(at: index)
                    lateAnswersAfterTimeout += 1
                    let appTookIt = Bool.random(using: &rng)
                    let isStale = !gate.isCurrent(work.ticket)
                    if isStale { staleLateAnswersAfterTimeout += 1 }
                    unloadedContent.remove(work.content)
                    if !appTookIt {
                        // Unloaded tab resolves to loaded (content opened once total).
                        if isStale { staleContentOpens += 1 }
                        openedCounts[work.content, default: 0] += 1
                        expectedOpened.insert(work.content)
                    }
                }
            }

            for step in 0..<200 {
                // Bias toward completing pending work roughly 40% of the time once any is in flight.
                let finishPending = !pending.isEmpty && Int.random(in: 0..<10, using: &rng) < 4
                if finishPending {
                    let index = Int.random(in: 0..<pending.count, using: &rng)
                    finishWork(at: index, allowTimeout: true)
                } else {
                    let pick = Int.random(in: 0..<6, using: &rng)
                    switch pick {
                    case 0:
                        // User pane request: open Messages.
                        applyUserPane(PaneState(open: true, section: .messages))
                    case 1:
                        // User pane request: close side pane / Messages.
                        applyUserPane(PaneState(open: false, section: shownPane.section))
                    case 2:
                        // User pane request: pick side pane section.
                        let sections = Section.allCases
                        let section = sections[Int.random(in: 0..<sections.count, using: &rng)]
                        applyUserPane(PaneState(open: true, section: section))
                    case 3:
                        // User tap on a link to page P_n (does not touch the pane gate).
                        let id = nextID
                        nextID += 1
                        pending.append(PendingWork(
                            content: .link(id), kind: .link, ticket: gate.ticket(), startEpoch: paneEpoch, phase: .waiting
                        ))
                    case 4:
                        // User tap on a card's post (does not touch the pane gate).
                        let id = nextID
                        nextID += 1
                        pending.append(PendingWork(
                            content: .post(id), kind: .post, ticket: gate.ticket(), startEpoch: paneEpoch, phase: .waiting
                        ))
                    default:
                        // External arrival from another app (does not touch the pane gate).
                        let id = nextID
                        nextID += 1
                        pending.append(PendingWork(
                            content: .arrival(id), kind: .arrival, ticket: gate.ticket(), startEpoch: paneEpoch, phase: .waiting
                        ))
                    }
                }

                #expect(shownPane == expectedPane, "seed \(seed) step \(step): pane state diverged from last pane request")
            }

            // Drain all remaining deferred work to verify every non-app completion opens content once.
            while !pending.isEmpty {
                let index = Int.random(in: 0..<pending.count, using: &rng)
                finishWork(at: index, allowTimeout: false)
                #expect(shownPane == expectedPane, "seed \(seed) drain: pane state diverged from last pane request")
            }

            #expect(unloadedContent.isEmpty, "seed \(seed): every timed-out work resolved")
            #expect(Set(openedCounts.keys) == expectedOpened, "seed \(seed): opened content set matches every non-app work")
            for content in expectedOpened {
                #expect(openedCounts[content] == 1, "seed \(seed): \(content) must open exactly once")
            }
        }

        #expect(stalePaneDrops > 0)
        #expect(currentPaneChanges > 0)
        #expect(staleContentOpens > 0)
        #expect(lateAnswersAfterTimeout > 0)
        #expect(staleLateAnswersAfterTimeout > 0)
    }

    // MARK: Model helpers

    private enum Section: CaseIterable, Equatable {
        case reader, find, history, messages
    }

    private struct PaneState: Equatable {
        var open: Bool
        var section: Section
    }

    private enum ContentID: Hashable {
        case link(Int)
        case post(Int)
        case arrival(Int)
    }

    private enum WorkKind {
        case link
        case post
        case arrival
    }

    private enum WorkPhase {
        case waiting
        case timedOut
    }

    private struct PendingWork {
        var content: ContentID
        var kind: WorkKind
        var ticket: IntentGate.Ticket
        var startEpoch: Int
        var phase: WorkPhase
    }

    /// The side-pane change a deferred completion requests when its ticket is still current.
    private static func paneEffect(of kind: WorkKind, on pane: PaneState) -> PaneState {
        switch kind {
        case .link, .arrival:
            // Gives the page its room: hides Messages / closes the covering pane.
            PaneState(open: false, section: pane.section)
        case .post:
            // From Messages surface, gives the post's page its room; otherwise leaves non-Messages panes alone.
            pane.open && pane.section == .messages ? PaneState(open: false, section: pane.section) : pane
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
