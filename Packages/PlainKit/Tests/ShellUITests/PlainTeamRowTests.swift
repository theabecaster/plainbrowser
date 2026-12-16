#if canImport(UIKit)
import Testing
@testable import ShellUI

/// Plain Team's row in the Messages list (lead, 2026-12-16): only once its trust is known, and
/// only with its first message (or questions asked here after a delete); never an empty row.
@MainActor
struct PlainTeamRowTests {
    @Test func theRowComesWithItsFirstMessageOnceTrustIsKnown() {
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: true, trust: true, askedHere: false))
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: true, trust: false, askedHere: false), "untrusted shows, with its notice")
        #expect(!MessagesServiceModel.showsPlainTeamRow(hasMessage: true, trust: nil, askedHere: false), "not before the trust is known")
        #expect(!MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: true, askedHere: false), "never empty")
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: true, askedHere: true), "questions asked here after a delete")
    }
}

/// Off the main actor: it reads and decodes the bundled help, as the app does off it.
struct PlainTeamWelcomeTests {
    /// Plain Team's welcome in the app's language (owner, 2026-12-16): a Spanish app shows the
    /// help's Spanish welcome, in the list's row and in the chat (both read `shownWelcome`); an
    /// English app shows the welcome as it came; nothing changes for an untrusted sender, another
    /// message, or a language the help lacks.
    @Test func theWelcomeShowsInTheAppsLanguage() throws {
        let welcomes = MessagesServiceModel.welcomeLines()
        let spanish = try #require(welcomes["es"], "the help has the Spanish welcome")
        #expect(spanish.hasPrefix("Hola, soy Abe."))
        let english = "Hey, I'm Abe. I made Plain."
        func shown(_ isWelcome: Bool, _ trusted: Bool, _ language: String) -> String {
            MessagesServiceModel.shownWelcome(english, isWelcome: isWelcome, trusted: trusted, language: language, welcomes: welcomes)
        }
        #expect(shown(true, true, "es") == spanish, "a Spanish app: the help's Spanish")
        #expect(shown(true, true, "en") == english, "an English app: as it came")
        #expect(shown(true, false, "es") == english, "not trusted: as it came")
        #expect(shown(false, true, "es") == english, "not the welcome: as it came")
        #expect(shown(true, true, "ja") == english, "a language the help lacks: as it came")
        #expect(MessagesServiceModel.shownWelcome(english, isWelcome: true, trusted: true, language: "es", welcomes: [:]) == english,
                "before the help is read: as it came")
    }

}
#endif
