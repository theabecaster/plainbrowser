import Foundation
import Messages
#if os(iOS)
import DesignSystem
import SwiftUI
#endif

/// What Settings' first row says for the account: who the person is once there is an account,
/// else the line the Passport's own sign-in page leads with for that state.
struct SettingsPassportContent: Equatable {
    /// The row leads with the person's picture (an account), or with the Passport's glyph.
    var showsAvatar: Bool
    var title: String
    var subtitle: String?

    static let messages = String(localized: "Messages")

    init(showsAvatar: Bool, title: String, subtitle: String?) {
        self.showsAvatar = showsAvatar
        self.title = title
        self.subtitle = subtitle
    }

    init(account: MessagesAccountState, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch account {
        case .needsHandle:
            self.init(showsAvatar: true, title: name.isEmpty ? Self.messages : name, subtitle: String(localized: "Choose a username."))
        case .settingUp(let account), .ready(let account):
            let handle = account.handle.map { "@" + $0 }
            if name.isEmpty {
                self.init(showsAvatar: true, title: handle ?? Self.messages, subtitle: nil)
            } else {
                self.init(showsAvatar: true, title: name, subtitle: handle)
            }
        case .loading:
            self.init(showsAvatar: false, title: Self.messages, subtitle: nil)
        case .signedOut:
            self.init(showsAvatar: false, title: Self.messages, subtitle: String(localized: "Message friends who use Plain."))
        case .signInAgain:
            self.init(showsAvatar: false, title: Self.messages, subtitle: String(localized: "Sign in again to use Messages."))
        case .updateRequired:
            self.init(showsAvatar: false, title: Self.messages, subtitle: String(localized: "Update Plain to use Messages."))
        case .banned:
            self.init(showsAvatar: false, title: Self.messages, subtitle: String(localized: "This account can't use Messages."))
        }
    }

    /// One phrase for VoiceOver: the name, then the username or the state's line.
    var accessibilityLabel: String {
        [title, subtitle].compactMap { $0 }.joined(separator: ", ")
    }
}

#if os(iOS)

/// Settings' way to the Passport: the account Messages reads, and what a tap on the first row does.
/// The Passport stays one screen, the one Messages opens (docs/ui-reference.md, "Settings").
@MainActor
public struct SettingsPassport {
    let service: any PassportService
    let open: () -> Void

    /// - Parameter open: shows the Passport over Settings (its own sheet: signed out, the sign-in
    ///   page; signed in, the card).
    public init(service: any PassportService, open: @escaping () -> Void) {
        self.service = service
        self.open = open
    }
}

/// Settings' first row (docs/ui-reference.md, "Settings"): signed in, the person's picture, name
/// and username, as the account leads iOS's own Settings; otherwise Messages and the one line
/// the sign-in page leads with. Either way it opens the Passport. Fixed-size picture (the
/// Passport's own rows' rule); the words follow Dynamic Type and wrap.
struct SettingsPassportRow: View {
    let passport: SettingsPassport

    /// The picture's side: the Passport's profile row's 44 pt, a step larger here where it leads
    /// the screen (iOS's account row is 60).
    static let avatarSide: CGFloat = 52

    var body: some View {
        let service = passport.service
        let content = SettingsPassportContent(account: service.account, name: service.profile.name)
        Button(action: passport.open) {
            HStack(spacing: Spacing.m) {
                Group {
                    if content.showsAvatar {
                        PassportAvatar(photo: service.profile.photoJPEG, name: content.title, size: Self.avatarSide)
                    } else {
                        Image(glyph: .passport)
                            .font(.system(size: Self.avatarSide * 0.82, weight: .light))
                            .foregroundStyle(Style.accent)
                            .frame(width: Self.avatarSide, height: Self.avatarSide)
                            .accessibilityHidden(true)
                    }
                }
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(content.title)
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Style.ink)
                    if let subtitle = content.subtitle {
                        Text(subtitle).font(.subheadline).foregroundStyle(Style.inkSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The system's own chevron color, so it matches the rows under it (`.tertiary`
                // inside a button drew it darker).
                Image(glyph: .disclosure)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, Spacing.xs)
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("settings.passport")
        .animation(Motion.crossfadeAnimation, value: content)
    }
}
#endif
