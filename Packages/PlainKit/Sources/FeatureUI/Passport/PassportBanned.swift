#if os(iOS)
import DesignSystem
import Messages
import SwiftUI

/// The Passport of a banned account: the ban notice, a support link to this build's own
/// server, and Sign Out and Delete Account, which must work while banned (App Store
/// 5.1.1(v)). Both ask first, as on the signed-in Passport.
struct PassportBannedView: View {
    @Bindable var coordinator: PassportCoordinator
    var onDone: () -> Void

    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        BannedNoticeView(
            rule: coordinator.service.bannedRule, supportURL: coordinator.environment.supportURL,
            leaving: leaving, line: home.leaveLine, notices: coordinator.notices, environment: coordinator.environment,
            questions: .init(signOut: home.signOutMessage(device: deviceName), deleteAccount: PassportHomeModel.deleteMessage),
            names: names,
            onOpenNotices: { coordinator.path = [.notices] },
            onSignOut: { Task { await home.signOut() } },
            onDeleteAccount: { Task { await home.deleteAccount() } }
        )
        // The support page and the rules open in a tab, the Passport closing.
        .environment(\.openURL, coordinator.notices == nil ? OpenURLAction { _ in .systemAction } : coordinator.noticesOpenURL)
        .sheetTitle(String(localized: "Passport"), onDone: onDone)
        // A ban met on a call may not have said its rule yet.
        .task { await coordinator.service.refreshBan() }
        // An email account confirms with a fresh code.
        .modifier(PassportEmailCodeAlert(home: home, deviceName: deviceName))
    }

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
