#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UserNotifications

/// Passport > Blocked: the people this account blocked, each with Unblock.
public struct BlockedPeopleView: View {
    let model: BlockedPeopleModel
    /// Given when the list is a sheet's first screen: Done in place of Back.
    let onDone: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: BlockedPeopleModel, onDone: (() -> Void)? = nil) {
        self.model = model
        self.onDone = onDone
    }

    public var body: some View {
        Group {
            switch model.phase {
            case .loading:
                Color.clear
            case .failed:
                ReadFailedView(message: String(localized: "Couldn't load blocked people."), systemImage: "hand.raised") {
                    await model.load()
                }
            case .loaded where model.people.isEmpty:
                PaperEmptyState(message: String(localized: "No one is blocked."), systemImage: "hand.raised")
            case .loaded:
                List {
                    Section {
                        ForEach(model.people) { person in
                            BlockedRow(person: person, failed: model.failedUnblock == person.id) {
                                Task { await model.unblock(person) }
                            }
                        }
                    } footer: {
                        Text(String(localized: "Blocked people can't message you or add you to groups. They aren't told."))
                            .foregroundStyle(Style.inkSecondary)
                    }
                    .paperRows()
                }
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.3), value: model.people)
            }
        }
        .paperSheet()
        .modifier(BlockedTitle(onDone: onDone))
        .navigationTitle(String(localized: "Blocked"))
        .task { if model.phase == .loading { await model.load() } }
        .accessibilityIdentifier("blockedPeople")
    }
}

/// Back when pushed, Done when the list is a sheet of its own.
private struct BlockedTitle: ViewModifier {
    let onDone: (() -> Void)?

    func body(content: Content) -> some View {
        if let onDone {
            content.sheetTitle(String(localized: "Blocked"), onDone: onDone)
        } else {
            content.sheetTitle(String(localized: "Blocked"))
        }
    }
}

private struct BlockedRow: View {
    let person: Friend
    let failed: Bool
    let unblock: () -> Void

    var body: some View {
        HStack(spacing: Spacing.s) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(person.displayName).foregroundStyle(Style.ink)
                if failed {
                    Text(String(localized: "Couldn't unblock.")).font(.footnote).foregroundStyle(Style.ink)
                } else if person.name?.isEmpty == false {
                    Text(person.atHandle).font(.footnote).foregroundStyle(Style.inkSecondary)
                }
            }
            Spacer(minLength: Spacing.s)
            Button(String(localized: "Unblock"), action: unblock)
                .buttonStyle(.borderless)
                .foregroundStyle(Style.accent)
                .accessibilityIdentifier("blocked.unblock")
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: String(localized: "Unblock"), unblock)
        .swipeActions(edge: .trailing) {
            Button(String(localized: "Unblock"), action: unblock).tint(Style.accent)
        }
    }
}

/// The Passport's privacy rows, as sections to put in its `List`: Notifications (opens Plain's
/// page in the Settings app), Read Receipts, Blocked.
public struct MessagesPrivacyRows: View {
    let model: MessagesPrivacyModel
    @Environment(\.scenePhase) private var scenePhase

    public init(model: MessagesPrivacyModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if model.notifications != .notAsked {
                Section {
                    Button {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        ValueLabel(String(localized: "Notifications"), value: model.notificationsValue).foregroundStyle(Style.ink)
                    }
                    .accessibilityIdentifier("passport.notifications")
                }
            }
            Section {
                Toggle(String(localized: "Read Receipts"), isOn: Binding(
                    get: { model.readReceipts }, set: { on in Task { await model.setReadReceipts(on) } }
                ))
                .tint(Style.accent)
                .disabled(!model.isLoaded || model.isSavingReadReceipts)
                .accessibilityIdentifier("passport.readReceipts")
            } footer: {
                SettingsFooter(model.readReceiptsFailed
                    ? String(localized: "Couldn't change read receipts. Try again.")
                    : String(localized: "Others see when you've read their messages. Turn it off to hide yours; then you won't see theirs either."))
            }
            Section {
                NavigationLink {
                    BlockedPeopleView(model: model.blocked)
                } label: {
                    ValueLabel(String(localized: "Blocked"), value: blockedValue)
                }
                .accessibilityIdentifier("passport.blocked")
            }
        }
        .paperRows()
        .task { if !model.isLoaded { await model.load() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshNotifications() } }
        }
    }

    private var blockedValue: String {
        guard model.blocked.phase == .loaded else { return "" }
        return model.blocked.people.isEmpty ? String(localized: "None") : model.blocked.people.count.formatted()
    }
}

extension MessagesPrivacyModel {
    /// The system's notification answer for Plain, in the row's terms.
    public static func systemNotifications() async -> Notifications {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .off
        default: return settings.alertSetting == .enabled ? .on : .quiet
        }
    }
}

/// The ban notice, and nothing else of Messages (moderation §7.4): the rule, its title, where to
/// ask, Sign Out and Delete Account.
public struct BannedNoticeView: View {
    let rule: Int?
    let onSignOut: () -> Void
    let onDeleteAccount: () -> Void

    public init(rule: Int?, onSignOut: @escaping () -> Void, onDeleteAccount: @escaping () -> Void) {
        self.rule = rule
        self.onSignOut = onSignOut
        self.onDeleteAccount = onDeleteAccount
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: Spacing.l) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 40))
                    .foregroundStyle(Style.inkSecondary)
                    .accessibilityHidden(true)
                VStack(spacing: Spacing.s) {
                    Text(String(localized: "Your account was closed"))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Style.ink)
                    Text(reason).font(.body).foregroundStyle(Style.inkSecondary)
                }
                .accessibilityElement(children: .combine)
                Link(destination: FixedChoices.messagesSupportURL) {
                    Text(String(localized: "Think it's a mistake? Ask for a Review"))
                        .font(.subheadline)
                        .foregroundStyle(Style.accent)
                        .padding(.vertical, Spacing.s)
                        .contentShape(Rectangle())
                }
                .tint(Style.accent)
                .accessibilityIdentifier("banned.support")
                VStack(spacing: Spacing.s) {
                    Button(String(localized: "Sign Out"), action: onSignOut)
                        .font(.headline)
                        .frame(maxWidth: 320)
                        .buttonStyle(.bordered)
                        .tint(Style.ink)
                        .accessibilityIdentifier("banned.signOut")
                    Button(role: .destructive, action: onDeleteAccount) {
                        Text(String(localized: "Delete Account")).foregroundStyle(Style.destructive)
                    }
                        .font(.headline)
                        .buttonStyle(.borderless)
                        .tint(Style.destructive)
                        .accessibilityIdentifier("banned.deleteAccount")
                }
                .padding(.top, Spacing.s)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .paperSheet()
        .onAppear { Signposts.signposter.emitEvent(Signposts.messagesBanNotice) }
        .accessibilityIdentifier("bannedNotice")
    }

    /// The rule by its name, never its number: a number means nothing to the person reading it.
    private var reason: String {
        if let title = rule.flatMap(MessagesRule.title) { String(localized: "Reason: \(title).") }
        else { String(localized: "Reason: breaking Plain's rules.") }
    }
}
#endif
