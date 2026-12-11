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
    /// The answer tapped in Plain's own sheet, run once the sheet has gone: run while it was
    /// still going, an answer that changes the screen under it (Sign Out, Delete Account) took
    /// the Passport down with it (matrix-t2, se-ax3).
    @State private var answer: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(title, isPresented: shown(asAlert: false), titleVisibility: .visible) {
                actions()
            } message: {
                if let message { Text(message) }
            }
            .sheet(isPresented: shown(asAlert: true), onDismiss: {
                let run = answer
                answer = nil
                run?()
            }) {
                PlainQuestionSheet(title: title, message: message, close: { isPresented = false },
                                   answer: { run in answer = run; isPresented = false }, actions: actions)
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
    /// Cancel.
    let close: () -> Void
    /// An answer: what it does, to run once the sheet has gone.
    let answer: (@escaping () -> Void) -> Void
    @ViewBuilder var actions: () -> Actions

    /// The words' and the answers' own heights: the sheet is as tall as they are, never taller
    /// than the window (then the words scroll).
    @State private var wordsHeight: CGFloat = 0
    @State private var answersHeight: CGFloat = 0
    private var height: CGFloat { wordsHeight + answersHeight }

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
            // Leading wherever it is asked from: the banned notice centres its own words, and the
            // sheet took that alignment from it (matrix-t4).
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Spacing.xl)
            .padding(.top, Spacing.xl)
            .padding(.bottom, Spacing.l)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { wordsHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Spacing.s) {
                actions()
                    .buttonStyle(PlainQuestionAnswerStyle(answer: answer))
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
            // The paper under the answers too: words scrolled under them never show through.
            .background { SheetGround().ignoresSafeArea(edges: .bottom) }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { answersHeight = $0 }
        }
        // As tall as the words and answers: a bottom sheet on a phone (it can grow to large), a
        // form sheet fitted to them on a wide window.
        .frame(idealHeight: height > 0 ? height : nil)
        .paperSheet()
        .presentationDetents(height > 0 ? [.height(height), .large] : [.large])
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plainQuestion")
    }
}

/// An answer in `PlainQuestionSheet`: across the sheet, in its role's color; a tap closes the
/// question, then, once it has gone, does what the answer says (as an alert's button does).
private struct PlainQuestionAnswerStyle: PrimitiveButtonStyle {
    let answer: (@escaping () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            answer(configuration.trigger)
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
