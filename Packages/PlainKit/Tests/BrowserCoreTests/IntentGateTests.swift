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

    /// Seeded random interleavings of immediate user requests and deferred works (links and card
    /// posts) finishing out of order with no app, app hand-off, or a timeout followed by a late
    /// answer. After every step, the shown window state must equal the effect of the last user
    /// request (as tracked by an independent request-id oracle).
    @Test func randomInterleavingsAlwaysMatchLastUserRequest() {
        var staleDrops = 0
        var currentCompletions = 0
        var lateAnswersAfterTimeout = 0
        var staleLateAnswersAfterTimeout = 0

        for seed: UInt64 in 0..<200 {
            var rng = SplitMix64(seed: seed)
            var gate = IntentGate()
            var shown = WindowState(page: 0, sidePaneOpen: false, section: .reader, postViewer: nil, unloadedPage: nil)
            var expected = shown
            var lastRequestID = 0
            var nextPage = 1
            var nextPost = 1
            var pending: [PendingWork] = []

            for step in 0..<200 {
                // Bias toward completing pending work roughly 40% of the time once any is in flight.
                let finishPending = !pending.isEmpty && Int.random(in: 0..<10, using: &rng) < 4
                if finishPending {
                    let index = Int.random(in: 0..<pending.count, using: &rng)
                    let work = pending[index]
                    switch work.phase {
                    case .waiting:
                        let outcome = Int.random(in: 0..<3, using: &rng)
                        if outcome == 0 {
                            // Answered: no app claims it.
                            pending.remove(at: index)
                            if gate.isCurrent(work.ticket) {
                                currentCompletions += 1
                                Self.applyNoApp(work, to: &shown)
                            } else {
                                staleDrops += 1
                            }
                            if work.requestID == lastRequestID {
                                Self.applyNoApp(work, to: &expected)
                            }
                        } else if outcome == 1 {
                            // Answered: an app took it (no change to window state).
                            pending.remove(at: index)
                            if gate.isCurrent(work.ticket) {
                                currentCompletions += 1
                            } else {
                                staleDrops += 1
                            }
                        } else {
                            // Timed out (3 s arrival wait): shows unloaded page if current, and
                            // stays in `pending` so a late answer can arrive for the same work.
                            var timedOut = work
                            timedOut.phase = .timedOut
                            pending[index] = timedOut
                            if gate.isCurrent(work.ticket) {
                                currentCompletions += 1
                                Self.applyTimeout(work, to: &shown)
                            } else {
                                staleDrops += 1
                            }
                            if work.requestID == lastRequestID {
                                Self.applyTimeout(work, to: &expected)
                            }
                        }
                    case .timedOut:
                        // Late answer arriving after a timeout for the same work.
                        pending.remove(at: index)
                        lateAnswersAfterTimeout += 1
                        let appTookIt = Bool.random(using: &rng)
                        if gate.isCurrent(work.ticket) {
                            currentCompletions += 1
                            Self.applyLateAnswer(work, appTookIt: appTookIt, to: &shown)
                        } else {
                            staleDrops += 1
                            staleLateAnswersAfterTimeout += 1
                        }
                        if work.requestID == lastRequestID {
                            Self.applyLateAnswer(work, appTookIt: appTookIt, to: &expected)
                        }
                    }
                } else {
                    // User request: immediate or starting deferred work.
                    lastRequestID += 1
                    gate.request()
                    let pick = Int.random(in: 0..<6, using: &rng)
                    switch pick {
                    case 0:
                        // Open Messages.
                        Self.applyOpenMessages(to: &shown)
                        Self.applyOpenMessages(to: &expected)
                    case 1:
                        // Close Messages / side pane.
                        Self.applyCloseSidePane(to: &shown)
                        Self.applyCloseSidePane(to: &expected)
                    case 2:
                        // Open page P_n immediately.
                        let page = nextPage
                        nextPage += 1
                        Self.applyOpenPage(page, to: &shown)
                        Self.applyOpenPage(page, to: &expected)
                    case 3:
                        // Pick side pane section.
                        let sections = Section.allCases
                        let section = sections[Int.random(in: 0..<sections.count, using: &rng)]
                        Self.applyPickSection(section, to: &shown)
                        Self.applyPickSection(section, to: &expected)
                    case 4:
                        // Tap a link to page P_n (deferred app-link check).
                        let page = nextPage
                        nextPage += 1
                        let ticket = gate.ticket()
                        pending.append(PendingWork(
                            requestID: lastRequestID, kind: .link(page: page), ticket: ticket,
                            stateBefore: shown, phase: .waiting
                        ))
                    default:
                        // Tap a card's post (deferred app-link check).
                        let post = nextPost
                        nextPost += 1
                        let ticket = gate.ticket()
                        pending.append(PendingWork(
                            requestID: lastRequestID, kind: .cardPost(post: post), ticket: ticket,
                            stateBefore: shown, phase: .waiting
                        ))
                    }
                }

                #expect(shown == expected, "seed \(seed) step \(step): shown state diverged from last user request")
            }
        }

        #expect(staleDrops > 0)
        #expect(currentCompletions > 0)
        #expect(lateAnswersAfterTimeout > 0)
        #expect(staleLateAnswersAfterTimeout > 0)
    }

    // MARK: Model helpers

    private enum Section: CaseIterable, Equatable {
        case reader, find, history, messages
    }

    private struct WindowState: Equatable {
        var page: Int
        var sidePaneOpen: Bool
        var section: Section
        var postViewer: Int?
        var unloadedPage: Int?
    }

    private enum WorkKind {
        case link(page: Int)
        case cardPost(post: Int)
    }

    private enum WorkPhase {
        case waiting
        case timedOut
    }

    private struct PendingWork {
        var requestID: Int
        var kind: WorkKind
        var ticket: IntentGate.Ticket
        var stateBefore: WindowState
        var phase: WorkPhase
    }

    private static func applyOpenMessages(to state: inout WindowState) {
        state.sidePaneOpen = true
        state.section = .messages
        state.postViewer = nil
        state.unloadedPage = nil
    }

    private static func applyCloseSidePane(to state: inout WindowState) {
        state.sidePaneOpen = false
        state.postViewer = nil
        state.unloadedPage = nil
    }

    private static func applyOpenPage(_ page: Int, to state: inout WindowState) {
        state.page = page
        state.sidePaneOpen = false
        state.postViewer = nil
        state.unloadedPage = nil
    }

    private static func applyPickSection(_ section: Section, to state: inout WindowState) {
        state.sidePaneOpen = true
        state.section = section
        if section != .messages { state.postViewer = nil }
        state.unloadedPage = nil
    }

    private static func applyNoApp(_ work: PendingWork, to state: inout WindowState) {
        switch work.kind {
        case .link(let page):
            state.page = page
            state.sidePaneOpen = false
            state.postViewer = nil
            state.unloadedPage = nil
        case .cardPost(let post):
            state.postViewer = post
            state.unloadedPage = nil
        }
    }

    private static func applyTimeout(_ work: PendingWork, to state: inout WindowState) {
        switch work.kind {
        case .link(let page):
            state.sidePaneOpen = false
            state.postViewer = nil
            state.unloadedPage = page
        case .cardPost(let post):
            state.postViewer = post
            state.unloadedPage = nil
        }
    }

    private static func applyLateAnswer(_ work: PendingWork, appTookIt: Bool, to state: inout WindowState) {
        if appTookIt {
            state = work.stateBefore
        } else {
            applyNoApp(work, to: &state)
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
