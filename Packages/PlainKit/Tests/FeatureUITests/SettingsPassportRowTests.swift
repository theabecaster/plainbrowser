import BrowserCore
@testable import FeatureUI
import Foundation
import Messages
import Testing

/// Settings' first row (docs/ui-reference.md, "Settings"): who the person is once there is an
/// account, else Messages and the line the Passport's sign-in page leads with. Never a dead row.
@MainActor
@Suite struct SettingsPassportRowTests {
    let account = MessagesAccount(id: "a1", handle: "ana", memberNumber: 7)

    @Test func signedInShowsThePictureNameAndUsername() {
        let row = SettingsPassportContent(account: .ready(account), name: "Ana Ruiz")
        #expect(row == SettingsPassportContent(showsAvatar: true, title: "Ana Ruiz", subtitle: "@ana"))
        #expect(row.accessibilityLabel == "Ana Ruiz, @ana")
    }

    @Test func aPhoneStillSettingUpShowsThePersonToo() {
        let row = SettingsPassportContent(account: .settingUp(account), name: "Ana")
        #expect(row.showsAvatar && row.title == "Ana" && row.subtitle == "@ana")
    }

    @Test func noNameLeadsWithTheUsernameAlone() {
        let row = SettingsPassportContent(account: .ready(account), name: "  ")
        #expect(row == SettingsPassportContent(showsAvatar: true, title: "@ana", subtitle: nil))
    }

    @Test func noUsernameYetAsksForOne() {
        var unnamed = account
        unnamed.handle = nil
        let row = SettingsPassportContent(account: .needsHandle(unnamed), name: "Ana")
        #expect(row == SettingsPassportContent(showsAvatar: true, title: "Ana", subtitle: "Choose a username."))
        #expect(SettingsPassportContent(account: .needsHandle(unnamed), name: "").title == "Messages")
    }

    @Test func signedOutIsTheWayInWithTheSignInPagesWords() {
        let row = SettingsPassportContent(account: .signedOut, name: "")
        #expect(row == SettingsPassportContent(showsAvatar: false, title: "Messages", subtitle: "Message friends and comment on any site."))
    }

    @Test func everyStateWithoutAnAccountSaysWhatItNeeds() {
        #expect(SettingsPassportContent(account: .signInAgain, name: "Ana").subtitle == "Sign in again to use Messages.")
        #expect(SettingsPassportContent(account: .updateRequired, name: "").subtitle == "Update Plain to use Messages.")
        #expect(SettingsPassportContent(account: .banned, name: "").subtitle == "This account can't use Messages.")
        // The first moments after launch: the row is there, quiet, and still opens the Passport.
        #expect(SettingsPassportContent(account: .loading, name: "") == SettingsPassportContent(showsAvatar: false, title: "Messages", subtitle: nil))
    }

    @Test func pageAppearancesValueSaysWhatThePagesShow() {
        #expect(PageAppearance.off.settingsTitle == "Original")
        #expect(PageAppearance.dark.settingsTitle == "Dark")
        #expect(PageAppearance.light.settingsTitle == "Light")
        // The page's own menu keeps its words.
        #expect(PageAppearance.off.title == "Off")
    }
}
