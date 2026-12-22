#if os(iOS)
import DesignSystem
import Messages
import MessagesCore
import SwiftUI
import UIKit

/// One of Messages' privacy rows for the Passport (docs/research/messages-placement.md §8, §10:
/// never in Settings). The same shape as msg-passport's `PassportEntry`, which the lead maps it
/// to at merge:
///
///     PassportHost.shared.entries = {
///         MessagesSafety.passportEntries(messages: messages).map {
///             PassportEntry(id: $0.id, title: $0.title, systemImage: $0.systemImage, value: $0.value,
///                           makeViewController: $0.makeViewController)
///         }
///     }
public struct MessagesSafetyEntry: Identifiable {
    public let id: String
    public var title: String
    public var systemImage: String
    /// The row's value ("On", "3"), read each time the Passport shows; observable, so the row
    /// updates once the first read lands.
    public var value: (@MainActor () -> String?)?
    /// Whether the row shows now (observable); nil: always.
    public var isShown: (@MainActor () -> Bool)?
    public var makeViewController: @MainActor () -> UIViewController
}

extension MessagesSafety {
    /// Blocked, Your Name in Comments, Read Receipts and Notifications, as the Passport's rows.
    /// Each opens its own sheet. Call it each time the Passport opens: it reads the values anew.
    /// - Parameter openComment: a Your Name in Comments row tapped: the comment where it stands
    ///   (the shell's mention route, as a card's tap with no page).
    public static func passportEntries(
        messages: MessagesService, openComment: @escaping @MainActor (CommentMentionTarget) -> Void = { _ in }
    ) -> [MessagesSafetyEntry] {
        let safety = MessagesSafety(engine: messages)
        let model = safety.privacyModel()
        Task { await model.load() }
        let names = namesEntry(messages: messages, openComment: openComment)
        var entries = [
            MessagesSafetyEntry(
                id: "messages.blocked", title: String(localized: "Blocked"), systemImage: Glyph.block.rawValue,
                value: { model.blocked.phase == .loaded ? (model.blocked.people.isEmpty ? String(localized: "None") : model.blocked.people.count.formatted()) : nil },
                makeViewController: {
                    sheet { dismiss in BlockedPeopleView(model: model.blocked, onDone: dismiss) }
                }
            ),
            names,
            sitesEntry(claims: SiteClaims.shared(for: messages)),
            MessagesSafetyEntry(
                id: "messages.readReceipts", title: String(localized: "Read Receipts"), systemImage: "checkmark.message",
                value: { model.readReceiptsLoaded ? (model.readReceipts ? String(localized: "On") : String(localized: "Off")) : nil },
                makeViewController: {
                    sheet { dismiss in ReadReceiptsView(model: model, onDone: dismiss) }
                }
            ),
        ]
        // "Not set up" until iOS has asked, never "On" (review M30); its sheet asks.
        entries.append(MessagesSafetyEntry(
            id: "messages.notifications", title: String(localized: "Notifications"), systemImage: "bell",
            value: { model.notificationsLoaded ? model.notificationsValue : nil },
            makeViewController: {
                sheet { dismiss in NotificationsView(model: model, onDone: dismiss) }
            }
        ))
        return entries
    }

    /// Your Name in Comments (design §1.4a): "None", the count, or blank while it loads; not
    /// there when the server has no list. The Passport's ban notice shows the same row.
    public static func namesEntry(
        messages: some CommentNamesSource, openComment: @escaping @MainActor (CommentMentionTarget) -> Void
    ) -> MessagesSafetyEntry {
        // One list per Messages service, following the account for the app's life; the first
        // opening starts its read in `startFollowing()`, so only later openings refresh
        // (independent round 45, item 3). Include `.unavailable` so a server that later gains the
        // endpoint shows the row on reopen (Codex round 49, item 5).
        let names = PassportNamesModel.shared(for: messages)
        names.onOpen = openComment
        if names.phase == .loaded || names.phase == .failed || names.phase == .unavailable {
            Task { await names.refresh() }
        }
        return MessagesSafetyEntry(
            id: "messages.names", title: String(localized: "Your Name in Comments"), systemImage: "at",
            value: { names.value }, isShown: { names.isAvailable },
            makeViewController: {
                sheet { dismiss in CommentNamesView(model: names, onDone: dismiss) }
            }
        )
    }

    /// Sites (docs/research/site-claim-design.md §4.4): the sites this account claims, by name
    /// while there is one, else how many. Not there without one.
    public static func sitesEntry(claims: SiteClaims) -> MessagesSafetyEntry {
        Task { await claims.refresh() }
        return MessagesSafetyEntry(
            id: "messages.sites", title: SiteClaimWording.sites, systemImage: "globe",
            value: { claims.list.count == 1 ? claims.list[0].host : claims.list.count.formatted() },
            isShown: { !claims.list.isEmpty },
            makeViewController: {
                sheet { dismiss in SitesView(claims: claims, onDone: dismiss) }
            }
        )
    }

    /// A paper sheet whose Done dismisses it.
    private static func sheet<Content: View>(_ content: @escaping (@escaping () -> Void) -> Content) -> UIViewController {
        weak var host: UIViewController?
        let controller = UIHostingController(rootView: NavigationStack { content { host?.dismiss(animated: true) } }.tint(Style.accent))
        host = controller
        controller.modalPresentationStyle = .formSheet
        return controller
    }
}

extension MessagesPrivacyModel {
    var notificationsValue: String {
        switch notifications {
        case .on: String(localized: "On")
        case .notAsked: String(localized: "Not set up")
        case .quiet: String(localized: "Delivered Quietly")
        case .off: String(localized: "Off")
        }
    }
}

/// Passport > Read Receipts: the switch and what it does.
private struct ReadReceiptsView: View {
    let model: MessagesPrivacyModel
    let onDone: () -> Void

    var body: some View {
        List {
            Section {
                Toggle(String(localized: "Read Receipts"), isOn: Binding(
                    get: { model.readReceipts }, set: { on in Task { await model.setReadReceipts(on) } }
                ))
                .tint(Style.accent)
                .disabled(!model.readReceiptsLoaded || model.isSavingReadReceipts)
                .accessibilityIdentifier("passport.readReceipts")
            } footer: {
                SettingsFooter(model.readReceiptsFailed
                    ? String(localized: "Couldn't change read receipts.")
                    : String(localized: "When off, you don't send or see read receipts."))
            }
            .paperRows()
        }
        .paperSheet()
        .sheetTitle(String(localized: "Read Receipts"), onDone: onDone)
        .task { if !model.readReceiptsLoaded { await model.load() } }
    }
}

/// Passport > Notifications: iOS owns the switch, so this says where it stands and opens Plain's
/// page in the Settings app.
private struct NotificationsView: View {
    let model: MessagesPrivacyModel
    let onDone: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            Section {
                ValueLabel(String(localized: "Notifications"), value: model.notificationsValue)
                if model.notifications == .notAsked {
                    // iOS has not asked yet: the question is one tap away, never Settings.
                    Button(String(localized: "Turn On Notifications")) { Task { await model.turnOnNotifications() } }
                        .foregroundStyle(Style.accent)
                        .accessibilityIdentifier("passport.notifications.turnOn")
                } else {
                    Button(String(localized: "Open Settings")) {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .foregroundStyle(Style.accent)
                    .accessibilityIdentifier("passport.notifications.settings")
                }
            } footer: {
                SettingsFooter(String(localized: "Messages from people you've accepted notify you. Requests arrive quietly."))
            }
            .paperRows()
        }
        .paperSheet()
        .sheetTitle(String(localized: "Notifications"), onDone: onDone)
        .task { await model.refreshNotifications() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshNotifications() } }
        }
    }
}
#endif
