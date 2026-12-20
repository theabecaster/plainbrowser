import BrowserCore
import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// The help chat between two states (lead, 2026-12-16): trust known at the first frame, a question
/// asked before it is known waits and then goes the normal way, no network and a failing cloud
/// answer on the phone at once, an empty chat shows the welcome's place as loading.
@MainActor
struct TeamChatStatesTests {
    /// A transport whose stored trust and offer, network and cloud answers the test sets.
    final class Stored: TeamChatTransport {
        var trusted = true
        var known = true
        var offline = false
        var provider: String? = "fixture"
        var sent: [[String: Any]] = []
        var onAnswer: (@MainActor (TeamAnswer) -> Void)?
        /// The first read of the trust waits until `release()` (the store not read yet).
        var holds = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func release() {
            holds = false
            let waiting = waiters
            waiters = []
            for waiter in waiting { waiter.resume() }
        }

        func isTrusted() async -> Bool {
            if holds { await withCheckedContinuation { waiters.append($0) } }
            known = true
            return trusted
        }
        func assistOffer() async -> TeamAssistOffer? { TeamAssistOffer(assist: provider == nil ? "articles" : "on", provider: provider) }
        func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String {
            guard stillWanted() else { throw CancellationError() }
            let object = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            // The account allowed Plain's AI (team-ai-consent): an ask hears yes.
            if object["t"] as? String == "team_consent" {
                if object["state"] as? String == "ask" {
                    Task { @MainActor in self.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: 1)) }
                }
                return clientID ?? UUID().uuidString.lowercased()
            }
            sent.append(object)
            return clientID ?? UUID().uuidString.lowercased()
        }
        func states(_ ids: [String]) async -> [String: TeamSendState] { [:] }
        func trustNow() -> Bool? { known ? trusted : nil }
        func cachedOffer() -> TeamAssistOffer?? { known ? .some(TeamAssistOffer(assist: "on", provider: provider)) : nil }
        func isOffline() -> Bool { offline }
        func kinds() -> [String] { sent.compactMap { $0["t"] as? String } }
    }

    private func chat(_ transport: Stored, consent: TeamConsent? = nil, health: TeamCloudHealth = TeamCloudHealth()) -> TeamChat {
        TeamChat(
            conversation: UUID(), transport: transport,
            facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, consent: consent, cloudHealth: health, helpData: { TeamChatTests.data() }
        )
    }

    private func yes() -> TeamConsent {
        // The person allowed Plain's AI on the card (team-ai-consent).
        TeamConsent(provider: TeamChat.autoProvider, yes: true, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 1)
    }

    private func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("never: \(what)", sourceLocation: sourceLocation)
                return
            }
            // The poll's interval: never a guess at how long a step takes.
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Trust at the first frame

    @Test func aStoredRightKeyIsKnownBeforeTheFirstFrame() {
        let chat = chat(Stored())
        #expect(chat.trustKnown)
        #expect(chat.isTrusted)
    }

    @Test func aStoredWrongKeyIsKnownBeforeTheFirstFrame() {
        let transport = Stored()
        transport.trusted = false
        let chat = chat(transport)
        #expect(chat.trustKnown)
        #expect(!chat.isTrusted)
    }

    @Test func anUnknownTrustIsNotGuessed() {
        let transport = Stored()
        transport.known = false
        transport.holds = true
        let chat = chat(transport)
        #expect(!chat.trustKnown)
        #expect(!chat.isTrusted)
        transport.release()
    }

    // MARK: A question in the first moment

    @Test func aQuestionAskedBeforeTheTrustIsKnownWaitsThenGoesToTheAI() async {
        let transport = Stored()
        transport.known = false
        transport.holds = true
        let chat = chat(transport)
        chat.ask("why does a site look different in reader view than on my laptop")
        // While the trust is read: the typing dots, no answer of any kind yet.
        await until("the dots while it waits") { chat.isWriting }
        #expect(!chat.entries.contains { $0.role == .assistant })
        transport.release()
        await until("the question to the AI, as the normal way goes") { transport.kinds().contains("team_q") }
        #expect(!chat.entries.contains { $0.role == .assistant }, "never the phone's line instead")
    }

    // MARK: No network, a failing cloud

    @Test func offlineThePhoneAnswersAtOnceAndNothingIsQueued() async {
        let transport = Stored()
        transport.offline = true
        let chat = chat(transport, consent: yes())
        chat.ask("can I save my card")
        await until("the phone's answer") { chat.entries.last?.role == .assistant }
        #expect(chat.entries.last?.text == HelpLine.unavailable.fallback && chat.entries.last?.report != nil)
        #expect(!transport.kinds().contains("team_q"), "no question queued for later")
        #expect(!chat.isWriting, "no dots")
    }

    @Test func twoCloudFailuresInTenMinutesAnswerOnThePhoneUntilOneWorks() async {
        let health = TeamCloudHealth()
        health.noteFailure(at: Date().addingTimeInterval(-120))
        health.noteFailure()
        #expect(health.isFailing())
        let transport = Stored()
        let chat = chat(transport, consent: yes(), health: health)
        chat.ask("can I save my card")
        await until("the phone's answer") { chat.entries.last?.role == .assistant }
        #expect(chat.entries.filter { $0.role == .assistant }.count == 1, "the phone's answer, at once, alone")
        #expect(!chat.isWriting, "no dots")
        health.noteSuccess()
        #expect(!health.isFailing())
    }

    @Test func theWaitEndsWithTheRefreshNotAtTheWaitsEnd() async {
        let transport = Stored()
        transport.known = false
        transport.holds = true
        let chat = chat(transport)
        chat.ask("why does a site look different in reader view than on my laptop")
        await until("the dots while it waits") { chat.isWriting }
        let released = ContinuousClock.now
        transport.release()
        await until("the question sent") { transport.kinds().contains("team_q") }
        #expect(ContinuousClock.now - released < .seconds(5), "the wait ends with the refresh, not 9 s later")
    }

    @Test func aFailingCloudGetsOneQuietTryAndItsAnswerHealsIt() async {
        let health = TeamCloudHealth()
        health.noteFailure(at: Date().addingTimeInterval(-60))
        health.noteFailure()
        let transport = Stored()
        let chat = chat(transport, consent: yes(), health: health)
        chat.ask("can I save my card")
        await until("the phone's answer") { chat.entries.last?.role == .assistant }
        await until("one quiet question goes") { transport.kinds().contains("team_q") }
        let answers = chat.entries.filter { $0.role == .assistant }.count
        let quiet = transport.sent.first { $0["t"] as? String == "team_q" }?["id"] as? String ?? ""
        transport.onAnswer?(TeamAnswer(inReplyTo: quiet, kind: "answer", text: "late", place: nil, ai: true))
        #expect(!health.isFailing(), "the cloud works again")
        #expect(chat.entries.filter { $0.role == .assistant }.count == answers, "its answer never shows")
    }

    @Test func oneFailureOrOldFailuresDoNotSkipTheCloud() {
        let health = TeamCloudHealth()
        health.noteFailure()
        #expect(!health.isFailing(), "one is a slow moment")
        health.noteFailure(at: Date().addingTimeInterval(-11 * 60))
        #expect(!health.isFailing(), "older than the window")
    }

    // MARK: Not trusted: nothing that cannot work is offered

    @Test func notTrustedNoSendToAbeIsOffered() {
        let transport = Stored()
        transport.trusted = false
        let chat = chat(transport)
        let passOn = chat.localEntry(for: "tell abe the share sheet is slow", decision: .passOn, lang: "en")
        #expect(passOn.report == nil)
        #expect(passOn.text == HelpLine.cantReach.fallback)
        let problem = chat.localEntry(for: "the page is broken", decision: .problem, lang: "en")
        #expect(problem.report == nil)
        #expect(problem.text == HelpLine.cantReach.fallback)
    }

    @Test func trustedSendToAbeIsOffered() {
        let chat = chat(Stored())
        #expect(chat.localEntry(for: "tell abe the share sheet is slow", decision: .passOn, lang: "en").report != nil)
    }

    // MARK: An empty chat

    @Test func anEmptyChatShowsTheWelcomesPlaceAsLoading() async {
        let chat = chat(Stored())
        await until("the welcome's place shows as loading") { chat.awaitsWelcome }
    }
}
