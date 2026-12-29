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
                ReadFailedView(message: String(localized: "Couldn't load blocked people."), systemImage: Glyph.block.rawValue) {
                    await model.load()
                }
            case .loaded where model.people.isEmpty:
                PaperEmptyState(message: String(localized: "No one is blocked."), systemImage: Glyph.block.rawValue)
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
                .paperListSpacing()
                // Under Reduce Motion the rows take their places at once inside a crossfade.
                .animation(reduceMotion ? nil : Motion.reflow, value: model.people)
            }
        }
        .paperSheet()
        // Under Reduce Motion the rows, and the list giving way to its empty state, change at
        // once inside a crossfade of the sheet: a marker outside the list, so it outlives it.
        .crossfadesUnderReduceMotion("\(model.phase) \(model.people.map(\.id))")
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
            Section {
                Button {
                    // Not asked yet: iOS's question. Asked: Plain's page in the Settings app.
                    if model.notifications == .notAsked {
                        Task { await model.turnOnNotifications() }
                    } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    ValueLabel(String(localized: "Notifications"), value: model.notificationsValue).foregroundStyle(Style.ink)
                }
                .accessibilityIdentifier("passport.notifications")
            }
            Section {
                Toggle(String(localized: "Read Receipts"), isOn: Binding(
                    get: { model.readReceipts }, set: { on in Task { await model.setReadReceipts(on) } }
                ))
                .tint(Style.accent)
                .disabled(!model.readReceiptsLoaded || model.isSavingReadReceipts)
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
        .task { if !model.readReceiptsLoaded { await model.load() } }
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
        switch PassportNotifications.debugState {
        case .notAsked?: return .notAsked
        case .on?: return .on
        case .quiet?: return .quiet
        case .off?: return .off
        case nil: break
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .off
        default: return settings.alertSetting == .enabled ? .on : .quiet
        }
    }
}

/// The ban notice, and nothing else of Messages (moderation §7.4): the rule, its title, where to
/// ask, Sign Out and Delete Account. Both buttons work while banned (auth §7.3, App Store
/// 5.1.1(v)); while one runs it shows progress and neither can be tapped again. Given its
/// question, each asks first from its own button (`Questions`).
public struct BannedNoticeView: View {
    /// Which of the two buttons is running.
    public enum Leaving: Equatable, Sendable { case signOut, delete }

    let rule: Int?
    let supportURL: URL
    let leaving: Leaving?
    /// One line under the buttons after a failure.
    let line: String?
    let onSignOut: () -> Void
    let onDeleteAccount: () -> Void
    /// The account's Notices (mod-notices): with them the review link opens the appeal in place,
    /// and the account's other entries are one row away. Nil keeps the support link, as before.
    var notices: NoticesCenter?
    var environment: PassportEnvironment = .current()
    var onOpenNotices: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let questions: Questions?
    /// Your Name in Comments above Sign Out (design §1.4a: a banned account can still remove its
    /// name, and the cards are out of reach behind the notice). Nil: no row.
    let names: NamesRow?

    /// The row: its value ("None", a count, nil while it loads) and what a tap opens.
    public struct NamesRow {
        public var value: String?
        public var open: () -> Void
        public init(value: String?, open: @escaping () -> Void) {
            self.value = value
            self.open = open
        }
    }

    /// The confirmations' titles, the sentences that name the loss. Each hangs on the button
    /// that asks, outside its `.disabled` (a dialog takes the enabled state of the view it hangs
    /// on), so on a wide screen it points at that button; `onSignOut` and `onDeleteAccount`
    /// then run on the confirmation's answer.
    public struct Questions {
        public var signOut: String
        public var deleteAccount: String
        public init(signOut: String, deleteAccount: String) {
            self.signOut = signOut
            self.deleteAccount = deleteAccount
        }
    }

    /// The question up, one at a time.
    @State private var asking: Leaving?
    /// Each question, while up: Plain's own question at the accessibility sizes (`AccessibleQuestion`).
    @State private var signOutAsAlert: Bool?
    @State private var deleteAsAlert: Bool?

    /// - Parameter supportURL: the build's own server's support page
    ///   (`PassportEnvironment.supportURL`): Plain Dev's never points at production.
    public init(
        rule: Int?, supportURL: URL, leaving: Leaving? = nil, line: String? = nil, questions: Questions? = nil,
        names: NamesRow? = nil, onSignOut: @escaping () -> Void, onDeleteAccount: @escaping () -> Void
    ) {
        self.names = names
        self.rule = rule
        self.supportURL = supportURL
        self.leaving = leaving
        self.line = line
        self.onSignOut = onSignOut
        self.onDeleteAccount = onDeleteAccount
        self.questions = questions
    }

    /// The Passport's own, with Notices.
    init(
        rule: Int?, supportURL: URL, leaving: Leaving?, line: String?, notices: NoticesCenter?, environment: PassportEnvironment,
        questions: Questions?, names: NamesRow? = nil, onOpenNotices: @escaping () -> Void, onSignOut: @escaping () -> Void,
        onDeleteAccount: @escaping () -> Void
    ) {
        self.init(
            rule: rule, supportURL: supportURL, leaving: leaving, line: line, questions: questions,
            names: names, onSignOut: onSignOut, onDeleteAccount: onDeleteAccount
        )
        self.notices = notices
        self.environment = environment
        self.onOpenNotices = onOpenNotices
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: Spacing.l) {
                // The account is closed: a person, crossed out. Not the hand, which is private
                // browsing (docs/ui-motion.md §2.1). Left out at the accessibility sizes, where
                // its room is what keeps the appeal above the fold.
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "person.crop.circle.badge.xmark")
                        .font(.largeTitle)
                        .foregroundStyle(Style.inkSecondary)
                        .accessibilityHidden(true)
                }
                VStack(spacing: Spacing.s) {
                    Text(String(localized: "Your account was closed"))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Style.ink)
                    // What happened and why in one line: the rule, and what was acted on once
                    // the ban's entry has come (a crossfade, never a jump).
                    Text(reason)
                        .font(.body)
                        .foregroundStyle(Style.inkSecondary)
                        .contentTransition(.opacity)
                        .accessibilityIdentifier("banned.reason")
                }
                .accessibilityElement(children: .combine)
                .animation(reduceMotion ? nil : Motion.content, value: basis)
                if let notices {
                    BannedAppealSection(
                        notices: notices, environment: environment, supportURL: supportURL, onOpenNotices: onOpenNotices
                    )
                } else {
                    supportLink
                }
                VStack(spacing: Spacing.s) {
                    if let names {
                        Button(action: names.open) {
                            HStack(spacing: Spacing.s) {
                                Text(String(localized: "Your Name in Comments")).foregroundStyle(Style.ink)
                                if let value = names.value { Text(value).foregroundStyle(Style.inkSecondary) }
                                Image(glyph: .disclosure).font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: Metrics.tapTarget)
                        }
                        .buttonStyle(.borderless)
                        .disabled(leaving != nil)
                        .accessibilityIdentifier("banned.names")
                    }
                    Button { tapped(.signOut) } label: {
                        HStack(spacing: Spacing.s) {
                            if leaving == .signOut { ProgressView().controlSize(.small) }
                            Text(String(localized: "Sign Out"))
                        }
                        // The wait comes in beside the words on the curve (only here: the
                        // buttons' disabled look changes at once, as before).
                        .animation(reduceMotion ? nil : Motion.quick, value: leaving == .signOut)
                        .frame(maxWidth: 320)
                    }
                        .font(.headline)
                        .passportSecondButton()
                        .accessibilityIdentifier("banned.signOut")
                        .disabled(leaving != nil)
                        .accessibleQuestion(questions?.signOut ?? "", isPresented: asks(.signOut), asAlert: $signOutAsAlert) {
                            Button(String(localized: "Sign Out"), role: .destructive, action: onSignOut)
                        }
                    // Quiet red words apart from Sign Out, as on the signed-in Passport (owner,
                    // 2026-12-09); the wait shows beside the words, so they never move.
                    Button { tapped(.delete) } label: {
                        Text(String(localized: "Delete Account"))
                            .overlay(alignment: .leading) {
                                if leaving == .delete {
                                    ProgressView().controlSize(.small).fixedSize()
                                        .padding(.trailing, Spacing.s)
                                        .frame(width: 0, alignment: .trailing)
                                }
                            }
                            .animation(reduceMotion ? nil : Motion.quick, value: leaving == .delete)
                    }
                        .buttonStyle(QuietDestructiveButtonStyle())
                        .accessibilityLabel(Text("Delete Account"))
                        .accessibilityIdentifier("banned.deleteAccount")
                        .disabled(leaving != nil)
                        .accessibleQuestion(questions?.deleteAccount ?? "", isPresented: asks(.delete), asAlert: $deleteAsAlert) {
                            Button(String(localized: "Delete Account"), role: .destructive, action: onDeleteAccount)
                        }
                        // 48 pt apart from Sign Out with the stack's spacing, as on the signed-in
                        // Passport (docs/ui-reference.md, "Quiet destructive actions").
                        // After the question, so its popover points at the words, not the space above them.
                        .padding(.top, Spacing.xl * 2 - Spacing.s)
                    if let line {
                        Text(line)
                            .font(.footnote)
                            .foregroundStyle(Style.ink)
                            .accessibilityIdentifier("banned.line")
                    }
                }
                // The line under the buttons comes in on the curve.
                .animation(reduceMotion ? nil : Motion.quick, value: line)
                .padding(.top, Spacing.s)
            }
            // The ban's entry arriving grows what is above the buttons: they move with it, on the
            // same curve, never in a jump. Under Reduce Motion they take their place at once and
            // the Passport crossfades from how it was (docs/ui-motion.md §4.4).
            .animation(reduceMotion ? nil : Motion.content, value: notices?.banShown?.notice)
            .crossfadesUnderReduceMotion(
                "\(String(describing: notices?.banShown?.notice.key))|\(String(describing: basis))|\(String(describing: leaving))|\(String(describing: line))"
            )
            // The Notices link's own arrival moves them by an explicit animation in
            // `BannedAppealSection`.
            .multilineTextAlignment(.center)
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, typeSize.isAccessibilitySize ? Spacing.l : 48)
            .frame(maxWidth: .infinity)
        }
        .paperSheet()
        .onAppear { Signposts.signposter.emitEvent(Signposts.messagesBanNotice) }
        .accessibilityIdentifier("bannedNotice")
    }

    /// A tap: its question when there is one, else the action itself.
    private func tapped(_ button: Leaving) {
        guard leaving == nil, asking == nil else { return }
        if questions == nil {
            button == .signOut ? onSignOut() : onDeleteAccount()
        } else {
            asking = button
        }
    }

    private func asks(_ button: Leaving) -> Binding<Bool> {
        Binding(get: { asking == button }, set: { if !$0, asking == button { asking = nil } })
    }

    /// "Think it's a mistake? Ask for a Review" to the support page: a server without Notices.
    private var supportLink: some View {
        Link(destination: supportURL) {
            Text(String(localized: "Think it's a mistake? Ask for a Review"))
                .font(.subheadline)
                .foregroundStyle(Style.accent)
                .padding(.vertical, Spacing.s)
                .contentShape(Rectangle())
        }
        .tint(Style.accent)
        .accessibilityIdentifier("banned.support")
    }

    /// The rule by its name, never its number: a number means nothing to the person reading it.
    /// The ban's entry gives the rule and the basis together; the service's rule only without one
    /// (a cached rule could belong to an earlier ban).
    private var reason: String {
        NoticeWording.banReason(rule: (notices?.banShown?.notice.rule ?? rule).flatMap(MessagesRule.title), basis: basis)
    }

    /// What the ban was for, from its Notices entry (a server with Notices only). Drawn or with its
    /// acknowledgment owed alike: a failed acknowledgment changes nothing shown (review 122-3).
    private var basis: ModerationNotice.Basis? { notices?.banShown?.notice.basis }
}
#endif
