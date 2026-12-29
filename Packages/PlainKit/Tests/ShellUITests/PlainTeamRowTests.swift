#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
@testable import ShellUI

/// Plain Team's row in the Messages list (lead, 2026-12-16): only once its trust is known, and
/// only with its first message (or questions asked here after a delete); empty only after Start
/// Fresh (team-report, 2026-12-29).
@MainActor
struct PlainTeamRowTests {
    @Test func theRowComesWithItsFirstMessageOnceTrustIsKnown() {
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: true, trust: true, askedHere: false))
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: true, trust: false, askedHere: false), "untrusted shows, with its notice")
        #expect(!MessagesServiceModel.showsPlainTeamRow(hasMessage: true, trust: nil, askedHere: false), "not before the trust is known")
        #expect(!MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: true, askedHere: false), "not while its hello may come, nor after a delete")
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: true, askedHere: true), "questions asked here after a delete")
        #expect(MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: true, askedHere: false, keptEmpty: true), "empty after Start Fresh")
        #expect(!MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: nil, askedHere: false, keptEmpty: true))
        #expect(!MessagesServiceModel.showsPlainTeamRow(hasMessage: false, trust: false, askedHere: false, keptEmpty: true), "untrusted, nothing to show")
    }

    /// New Message offers Plain Team only while it can be reached: the anchor set, its key the
    /// shipped one, and not blocked (lead, 2026-12-16).
    @Test func newMessageOffersPlainTeamOnlyWhileItCanBeReached() {
        let anchor = FixedChoices.PlainTeamAnchor(accountID: "04690d1f-e400-47e4-a59d-0fbe29efcd14", accountKey: "k")
        let person = MessagesServiceModel.plainTeamPerson(anchor: anchor, trust: true, blocked: [])
        #expect(person?.handle == "plain.team" && person?.name == "Plain Team")
        #expect(person?.id == UUID(uuidString: anchor.accountID))
        #expect(MessagesServiceModel.plainTeamPerson(anchor: nil, trust: true, blocked: []) == nil, "no anchor")
        #expect(MessagesServiceModel.plainTeamPerson(anchor: anchor, trust: nil, blocked: []) == nil, "trust not known")
        #expect(MessagesServiceModel.plainTeamPerson(anchor: anchor, trust: false, blocked: []) == nil, "untrusted")
        #expect(MessagesServiceModel.plainTeamPerson(anchor: anchor, trust: true, blocked: [anchor.accountID]) == nil, "blocked")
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
        #expect(spanish.hasPrefix("Hola, esto es Plain Team."))
        let english = "Hey, this is Plain Team. Ask anything about Plain."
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
