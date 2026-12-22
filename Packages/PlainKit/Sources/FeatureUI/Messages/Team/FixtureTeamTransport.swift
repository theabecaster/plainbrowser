import Foundation
import MessagesCore

/// Plain Team as the fixtures play it (`MessagesFixtureModel`'s team scenarios): sends are taken
/// a moment later, and a cloud question gets its answer after a short write. With `asksDevice`,
/// a question gets the device card instead, and Share or Not Now gets the answer.
@MainActor
final class FixtureTeamTransport: TeamChatTransport {
    private let trusted: Bool
    private let offer: TeamAssistOffer?
    private let asksDevice: Bool
    /// The trust and the offer as stored before the chat opens; false: not known at open, read a
    /// moment later (`team-unknown`).
    private let knownAtOpen: Bool
    /// No network (`team-offline`).
    private let offline: Bool
    private var inFlight: Set<String> = []
    /// The account's AI choice on the made-up Plain Team: `-PlainFixtureTeamAccountChoice yes|no`
    /// (Debug) says another device answered; "none" by default.
    private var accountChoice: (text: String, epoch: Int) = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "-PlainFixtureTeamAccountChoice"), i + 1 < arguments.count,
           ["yes", "no"].contains(arguments[i + 1]) {
            return (arguments[i + 1], 5)
        }
        #endif
        return ("none", 0)
    }()
    var onAnswer: (@MainActor (TeamAnswer) -> Void)?

    /// - Parameter offer: what the made-up server offers; nil: no AI to answer.
    init(trusted: Bool, offer: TeamAssistOffer?, asksDevice: Bool = false, knownAtOpen: Bool = true, offline: Bool = false) {
        self.trusted = trusted
        self.offer = offer
        self.asksDevice = asksDevice
        self.knownAtOpen = knownAtOpen
        self.offline = offline
    }

    func isTrusted() async -> Bool {
        if !knownAtOpen { try? await Task.sleep(for: .milliseconds(1500)) }
        return trusted
    }
    func assistOffer() async -> TeamAssistOffer? {
        if !knownAtOpen { try? await Task.sleep(for: .milliseconds(1500)) }
        return offer
    }
    func trustNow() -> Bool? { knownAtOpen ? trusted : nil }
    func cachedOffer() -> TeamAssistOffer?? { knownAtOpen ? .some(offer) : nil }
    func isOffline() -> Bool { offline }
    /// `-PlainFixtureTeamBlocked` (Debug): this account blocked Plain Team.
    func isBlocked() -> Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-PlainFixtureTeamBlocked")
        #else
        false
        #endif
    }

    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String {
        guard stillWanted() else { throw CancellationError() }
        let id = clientID ?? UUID().uuidString.lowercased()
        inFlight.insert(id)
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            inFlight.remove(id)
        }
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        // The account's AI choice as the made-up Plain Team keeps it: an ask hears it, and a
        // choice is kept (team-ai-consent).
        if object?["t"] as? String == "team_consent", let state = object?["state"] as? String {
            if state == "ask" {
                let choice = accountChoice
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: choice.text, epoch: choice.epoch))
                }
            } else {
                accountChoice = (state == "yes" ? "yes" : "no", (object?["epoch"] as? Int) ?? 0)
            }
        }
        if object?["t"] as? String == "team_q", let question = object?["id"] as? String {
            let device = asksDevice
            // A question about history gets its own answer, so a second question's shot is honest.
            let aboutHistory = (object?["text"] as? String)?.localizedCaseInsensitiveContains("history") == true
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                if device {
                    onAnswer?(TeamAnswer(
                        inReplyTo: question, kind: TeamAnswer.deviceKind, text: TeamWording.deviceAsk(.version, lang: "en"), reason: .version
                    ))
                    return
                }
                onAnswer?(aboutHistory ? Self.history(question) : Self.autofill(question, ai: true))
            }
        }
        if object?["t"] as? String == "team_device", let question = object?["in_reply_to"] as? String {
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                onAnswer?(Self.autofill(question, ai: true))
            }
        }
        return id
    }

    private static func autofill(_ question: String, ai: Bool) -> TeamAnswer {
        TeamAnswer(
            inReplyTo: question, kind: "answer",
            text: "That's AutoFill. Your cards stay on this iPhone, and Plain asks for Face ID, Touch ID or your passcode each time it fills one.",
            place: "settings.autofill", ai: ai
        )
    }

    private static func history(_ question: String) -> TeamAnswer {
        TeamAnswer(inReplyTo: question, kind: "answer", text: "Open More and tap History. Type in Search History at the top to find a page.", ai: true)
    }

    func states(_ ids: [String]) async -> [String: TeamSendState] {
        Dictionary(uniqueKeysWithValues: ids.map { ($0, inFlight.contains($0) ? TeamSendState.pending : .taken) })
    }
}
