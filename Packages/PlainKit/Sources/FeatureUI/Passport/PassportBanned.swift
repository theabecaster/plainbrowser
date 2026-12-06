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

    @State private var confirmsSignOut = false
    @State private var confirmsDelete = false

    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        BannedNoticeView(
            rule: coordinator.service.bannedRule, supportURL: coordinator.environment.supportURL,
            leaving: leaving, line: home.leaveLine,
            onSignOut: { confirmsSignOut = true },
            onDeleteAccount: { confirmsDelete = true }
        )
        .sheetTitle("Passport", onDone: onDone)
        // The rule by name: a ban met on a call may not have said which yet.
        .task { await coordinator.service.refreshBan() }
        .confirmationDialog(home.signOutMessage(device: deviceName), isPresented: $confirmsSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await home.signOut() } }
        }
        .confirmationDialog(PassportHomeModel.deleteMessage, isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) { Task { await home.deleteAccount() } }
        }
        // An email account confirms with a fresh code (docs/messages-auth.md §4A).
        .alert("Enter the code we just emailed you", isPresented: Binding(get: { home.asksForEmailCode }, set: { if !$0 { home.answerEmailCode(nil) } })) {
            TextField("6-digit code", text: Binding(get: { home.emailCodeText }, set: { home.emailCodeText = $0 }))
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
            Button("Delete Account", role: .destructive) { home.answerEmailCode(home.emailCodeText) }
            Button("Cancel", role: .cancel) { home.answerEmailCode(nil) }
        } message: {
            Text("To delete your account, confirm it's you.")
        }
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
