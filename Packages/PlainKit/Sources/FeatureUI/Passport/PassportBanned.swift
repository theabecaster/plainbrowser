#if os(iOS)
import DesignSystem
import Messages
import SwiftUI

/// The Passport of a banned account (moderation §7.4, review M16): the ban notice and nothing
/// else, with a support link to this build's own server, and Sign Out and Delete Account that
/// work while banned (auth §7.3; App Store 5.1.1(v)). Both ask first, as on the signed-in
/// Passport, and Delete asks for a fresh sign-in the same way.
struct PassportBannedView: View {
    @Bindable var coordinator: PassportCoordinator
    var onDone: () -> Void

    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        BannedNoticeView(
            rule: coordinator.service.bannedRule, supportURL: coordinator.environment.supportURL,
            leaving: leaving, line: home.leaveLine, notices: coordinator.notices, environment: coordinator.environment,
            // Each asks from its own button (on a wide screen, a popover pointing at it).
            questions: .init(signOut: home.signOutMessage(device: deviceName), deleteAccount: PassportHomeModel.deleteMessage),
            names: names,
            onOpenNotices: { coordinator.path = [.notices] },
            onSignOut: { Task { await home.signOut() } },
            onDeleteAccount: { Task { await home.deleteAccount() } }
        )
        // The support page and the rules in a tab, the Passport closing (a server with Notices).
        .environment(\.openURL, coordinator.notices == nil ? OpenURLAction { _ in .systemAction } : coordinator.noticesOpenURL)
        .sheetTitle(String(localized: "Passport"), onDone: onDone)
        // The rule by name: a ban met on a call may not have said which yet.
        .task { await coordinator.service.refreshBan() }
        // An email account confirms with a fresh code (docs/messages-auth.md §4A).
        .modifier(PassportEmailCodeAlert(home: home, deviceName: deviceName))
    }

    /// Your Name in Comments, the same row the signed-in Passport lists (its entry).
    private var names: BannedNoticeView.NamesRow? {
        guard let entry = coordinator.entries.first(where: { $0.id == "messages.names" }), entry.isShown?() ?? true else { return nil }
        return BannedNoticeView.NamesRow(value: entry.value?()) { coordinator.entry = entry }
    }

    private var leaving: BannedNoticeView.Leaving? {
        switch home.leaving {
        case .signOut?: .signOut
        case .delete?: .delete
        case nil: nil
        }
    }

    private var deviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }
}
#endif
