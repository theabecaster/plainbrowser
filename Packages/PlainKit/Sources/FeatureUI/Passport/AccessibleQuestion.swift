#if os(iOS)
import SwiftUI

/// A question asked from its control (Sign Out, Delete Account, Start Fresh): the system's
/// popover or sheet from that control at the usual text sizes; at the accessibility sizes an
/// alert, centered, its text scrolling. There the popover is a narrow column laid over its own
/// control, its words broken mid-word ("Mes-sages", 17-ax5), and a tall one runs off the screen
/// (matrix-t, 2026-12-10). The form is the one the question came up in until it is answered, so
/// a text size changed while it is up never swaps it, and only the form that is up can close it.
struct AccessibleQuestion<Actions: View>: ViewModifier {
    let title: String
    let message: String?
    @Binding var isPresented: Bool
    /// The form while the question is up (true: the alert), nil when it is not: its owner greys
    /// what would shine through the alert's glass (`passportQuiet`).
    @Binding var asAlert: Bool?
    @ViewBuilder var actions: () -> Actions

    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content
            .confirmationDialog(title, isPresented: shown(asAlert: false), titleVisibility: .visible) {
                actions()
            } message: {
                if let message { Text(message) }
            }
            .alert(title, isPresented: shown(asAlert: true)) {
                actions()
                Button("Cancel", role: .cancel) {}
            } message: {
                if let message { Text(message) }
            }
            .onChange(of: isPresented, initial: true) { _, up in
                asAlert = up ? typeSize.isAccessibilitySize : nil
            }
    }

    private func shown(asAlert form: Bool) -> Binding<Bool> {
        Binding(
            get: { isPresented && (asAlert ?? typeSize.isAccessibilitySize) == form },
            set: { up in
                if up { isPresented = true } else if (asAlert ?? typeSize.isAccessibilitySize) == form { isPresented = false }
            }
        )
    }
}

extension View {
    /// `AccessibleQuestion`: the actions without Cancel (the dialog adds its own; the alert gets one).
    func accessibleQuestion<Actions: View>(
        _ title: String, message: String? = nil, isPresented: Binding<Bool>, asAlert: Binding<Bool?>,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        modifier(AccessibleQuestion(title: title, message: message, isPresented: isPresented, asAlert: asAlert, actions: actions))
    }
}
#endif
