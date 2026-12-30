import Foundation
import Messages
#if os(iOS)
import DesignSystem
import SwiftUI
#endif

/// What Settings' first row says: who the person is, or without an account the line the
/// Passport's sign-in page leads with.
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
            self.init(showsAvatar: false, title: Self.messages, subtitle: PassportWords.accountLine)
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

/// Settings' way to the Passport: the account Messages reads, and what a tap on the first row
/// does (docs/ui-reference.md, "Settings").
@MainActor
public struct SettingsPassport {
    let service: any PassportService
    let open: () -> Void

    /// - Parameter open: shows the Passport over Settings, as a sheet of its own.
    public init(service: any PassportService, open: @escaping () -> Void) {
        self.service = service
        self.open = open
    }
}

/// Settings' first row (docs/ui-reference.md, "Settings"): the person's picture, name and
/// username, or without an account Messages and the sign-in page's line. The picture's size is
/// fixed, as in the Passport's rows; the words follow Dynamic Type.
struct SettingsPassportRow: View {
    let passport: SettingsPassport

    /// The picture's side: a step larger than the Passport's profile row (44 pt), as it leads the
    /// screen.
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
                // The system's own chevron color, as in the rows under it: `.tertiary` inside a button
                // draws darker.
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
