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
    private var inFlight: Set<String> = []
    var onAnswer: (@MainActor (TeamAnswer) -> Void)?

    /// - Parameter offer: what the made-up server offers; nil is articles only (no processor name
    ///   among the launch arguments fails closed, as the real server's answer does).
    init(trusted: Bool, offer: TeamAssistOffer?, asksDevice: Bool = false) {
        self.trusted = trusted
        self.offer = offer
        self.asksDevice = asksDevice
    }

    func isTrusted() async -> Bool { trusted }
    func assistOffer(storefront: String?) async -> TeamAssistOffer? { offer }

    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String {
        guard stillWanted() else { throw CancellationError() }
        let id = clientID ?? UUID().uuidString.lowercased()
        inFlight.insert(id)
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            inFlight.remove(id)
        }
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        if object?["t"] as? String == "team_q", let question = object?["id"] as? String {
            let device = asksDevice
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                if device {
                    onAnswer?(TeamAnswer(
                        inReplyTo: question, kind: TeamAnswer.deviceKind, text: TeamWording.deviceAsk(.version, lang: "en"), reason: .version
                    ))
                    return
                }
                onAnswer?(Self.autofill(question, ai: false))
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

    func states(_ ids: [String]) async -> [String: TeamSendState] {
        Dictionary(uniqueKeysWithValues: ids.map { ($0, inFlight.contains($0) ? TeamSendState.pending : .taken) })
    }
}
