import BrowserCore
import Foundation

/// What the server offers Plain Team's chat now (`team_assist` in the account status, design §8.6,
/// §10.7): cloud answers through `provider`, processed by the company `processor` names. The consent
/// card shows that name in its one "Processed by <company>." line (App Review 5.1.2(i)); the app
/// holds no company's name of its own, so a new processor needs no release.
nonisolated public struct TeamAssistOffer: Hashable, Sendable {
    /// The provider's id: the person's yes is tied to it, so a new provider asks again. Never shown.
    public let provider: String
    /// The company that processes the questions, as the server names it.
    public let processor: String

    /// Nil unless cloud answers run: `assist` is `on`, with a provider and a processor's name
    /// (one line, at most `FixedChoices.teamProcessorNameMaxScalars`). A missing or odd name fails
    /// closed: no consent card, no cloud answers, the help on the phone only.
    public init?(assist: String?, provider: String?, processor: String?) {
        guard assist == "on", let provider, !provider.isEmpty else { return nil }
        let name = (processor ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= FixedChoices.teamProcessorNameMaxScalars,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else { return nil }
        self.provider = provider
        self.processor = name
    }

    /// An App Store storefront code as it goes to the server and Plain Team (the EU gate, §10.7):
    /// three letters A to Z, upper-cased (ISO 3166-1 alpha-3, StoreKit's `countryCode`); nil
    /// otherwise, which the server and the bot read as a storefront with no cloud answers.
    public static func storefrontCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let code = raw.uppercased()
        guard code.unicodeScalars.count == 3, code.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) }) else { return nil }
        return code
    }
}
