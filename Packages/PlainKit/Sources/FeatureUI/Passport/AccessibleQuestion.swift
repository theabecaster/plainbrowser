#if os(iOS)
import DesignSystem
import SwiftUI

/// A question asked from its control (Sign Out, Delete Account, Start Fresh): the system's
/// popover or sheet from that control at the usual text sizes; at the accessibility sizes Plain's
/// own question, a sheet whose words scroll above answers that always show whole
/// (`PlainQuestionSheet`). There the popover is a narrow column laid over its own control, its
/// words broken mid-word ("Mes-sages", 17-ax5), and a tall one runs off the screen (matrix-t,
/// 2026-12-10). The system's alert was tried there first: on the Duo's inner screen at the largest
/// size it cut Cancel in half at its edge, over the page's own Start Fresh, and wrapped its message
/// a word a line (matrix-t, 2026-12-11). The form is the one the question came up in until it is
/// answered, so a text size changed while it is up never swaps it, and only the form that is up
/// can close it.
struct AccessibleQuestion<Actions: View>: ViewModifier {
    let title: String
    let message: String?
    @Binding var isPresented: Bool
    /// The form while the question is up (true: Plain's own sheet), nil when it is not: its owner
    /// greys what would draw the eye beside it (`passportQuiet`).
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
            .sheet(isPresented: shown(asAlert: true)) {
                PlainQuestionSheet(title: title, message: message, close: { isPresented = false }, actions: actions)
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

/// Plain's own question at the accessibility text sizes: the title and its message at the top,
/// scrolling when they outgrow the room, and the answers under them, pinned to the bottom, each
/// across the sheet: the destructive answer in the red every Delete in Plain wears, then Cancel.
/// However large the text and however short the window, both answers show whole and can be
/// tapped. A swipe down is Cancel. On a wide window it is a form sheet over the Passport.
struct PlainQuestionSheet<Actions: View>: View {
    let title: String
    let message: String?
    let close: () -> Void
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Text(title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Style.ink)
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    Text(message)
                        .font(.body)
                        .foregroundStyle(Style.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Spacing.xl)
            .padding(.top, Spacing.xl)
            .padding(.bottom, Spacing.l)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Spacing.s) {
                actions()
                    .buttonStyle(PlainQuestionAnswerStyle(close: close))
                Button(role: .cancel, action: close) {
                    Text("Cancel")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .passportSecondButton()
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.top, Spacing.m)
            .padding(.bottom, Spacing.l)
            .background(.background)
        }
        .presentationSizing(.form)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plainQuestion")
    }
}

/// An answer in `PlainQuestionSheet`: across the sheet, in its role's color; a tap closes the
/// question, then does what the answer says (as an alert's button does).
private struct PlainQuestionAnswerStyle: PrimitiveButtonStyle {
    let close: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            close()
            configuration.trigger()
        } label: {
            configuration.label
                .font(.headline)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .passportSecondButton(role: configuration.role)
    }
}

extension View {
    /// `AccessibleQuestion`: the actions without Cancel (the dialog adds its own; Plain's own
    /// question too).
    func accessibleQuestion<Actions: View>(
        _ title: String, message: String? = nil, isPresented: Binding<Bool>, asAlert: Binding<Bool?>,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        modifier(AccessibleQuestion(title: title, message: message, isPresented: isPresented, asAlert: asAlert, actions: actions))
    }
}
#endif
