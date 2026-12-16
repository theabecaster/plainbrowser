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
#endif
