import Foundation
import MessagesCore

/// Plain Team as the fixtures play it (`MessagesFixtureModel`'s team scenarios): sends are taken
/// a moment later, and a cloud question gets its answer after a short write.
@MainActor
final class FixtureTeamTransport: TeamChatTransport {
    private let trusted: Bool
    private let provider: String?
    private var inFlight: Set<String> = []
    var onAnswer: (@MainActor (TeamAnswer) -> Void)?

    init(trusted: Bool, provider: String?) {
        self.trusted = trusted
        self.provider = provider
    }

    func isTrusted() async -> Bool { trusted }
    func assistProvider() async -> String? { provider }

    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String {
        guard stillWanted() else { throw CancellationError() }
        let id = clientID ?? UUID().uuidString.lowercased()
        inFlight.insert(id)
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            inFlight.remove(id)
        }
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], object["t"] as? String == "team_q",
           let question = object["id"] as? String {
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                onAnswer?(TeamAnswer(
                    inReplyTo: question, kind: "answer",
                    text: "That's AutoFill. Your cards stay on this iPhone, and Plain asks for Face ID, Touch ID or your passcode each time it fills one.",
                    place: "settings.autofill"
                ))
            }
        }
        return id
    }

    func states(_ ids: [String]) async -> [String: TeamSendState] {
        Dictionary(uniqueKeysWithValues: ids.map { ($0, inFlight.contains($0) ? TeamSendState.pending : .taken) })
    }
}
