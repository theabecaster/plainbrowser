import Foundation

/// What the server offers Plain Team's chat now (`team_assist` in the account status, design §8.6,
/// §10.7): cloud answers through `provider`. The app never names the provider or who processes the
/// questions (owner, 2026-12-10: "No name, link to privacy"): the Privacy Policy the consent card
/// links names them, on the server.
nonisolated public struct TeamAssistOffer: Hashable, Sendable {
    /// The provider's id: the person's yes is tied to it, so a new provider asks again. Never shown.
    public let provider: String

    /// Nil unless cloud answers run: `assist` is `on`, with a provider.
    public init?(assist: String?, provider: String?) {
        guard assist == "on", let provider, !provider.isEmpty else { return nil }
        self.provider = provider
    }
}
