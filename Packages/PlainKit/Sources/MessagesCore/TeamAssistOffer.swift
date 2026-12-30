import Foundation

/// What the server offers Plain Team's chat now (`team_assist` in the account status): cloud answers
/// through `provider`. The app never names the provider or who processes the questions: the Privacy
/// Policy the consent card links does.
nonisolated public struct TeamAssistOffer: Hashable, Sendable {
    /// The provider's id, never shown. The person's yes is tied to it, so a new provider asks again.
    public let provider: String

    /// Nil unless cloud answers run: `assist` is `on`, with a provider.
    public init?(assist: String?, provider: String?) {
        guard assist == "on", let provider, !provider.isEmpty else { return nil }
        self.provider = provider
    }
}
