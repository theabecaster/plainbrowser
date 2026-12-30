#if os(iOS)
import DesignSystem
import SwiftUI

/// A question asked from its control (Sign Out, Delete Account, Start Fresh): the system's
/// popover or sheet at the usual text sizes; at the accessibility sizes Plain's own
/// (`PlainQuestionSheet`), since the system's popover and alert break words and run off the
/// screen there. The form is the one the question came up in until it is answered, so a text
/// size changed while it is up never swaps it.
struct AccessibleQuestion<Actions: View>: ViewModifier {
    let title: String
    let message: String?
    @Binding var isPresented: Bool
    /// The form while the question is up (true: Plain's own sheet), nil when it is not.
    @Binding var asAlert: Bool?
    @ViewBuilder var actions: () -> Actions

    @Environment(\.dynamicTypeSize) private var typeSize
    /// The answer tapped in Plain's own sheet, run once the sheet has gone: run before that, an
    /// answer that changes the screen under it takes the Passport down with it.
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

/// Plain's own question at the accessibility text sizes: the words scroll when they outgrow
/// the room, and the answers under them are pinned to the bottom, always whole. A swipe down
/// is Cancel.
struct PlainQuestionSheet<Actions: View>: View {
    let title: String
    let message: String?
    let close: () -> Void
    /// An answer: what it does, to run once the sheet has gone.
    let answer: (@escaping () -> Void) -> Void
    @ViewBuilder var actions: () -> Actions

    /// The sheet is as tall as the words and the answers, never taller than the window (then the
    /// words scroll).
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
            // Leading wherever it is asked from: the banned notice centres its own words, and the sheet
            // would take that from it.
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
            .background { SheetGround().ignoresSafeArea(edges: .bottom) }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { answersHeight = $0 }
        }
        .frame(idealHeight: height > 0 ? height : nil)
        .paperSheet()
        .presentationDetents(height > 0 ? [.height(height), .large] : [.large])
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plainQuestion")
    }
}

/// A tap closes the question, then, once it has gone, does what the answer says.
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
    /// `AccessibleQuestion`: the actions without Cancel (both forms add their own).
    func accessibleQuestion<Actions: View>(
        _ title: String, message: String? = nil, isPresented: Binding<Bool>, asAlert: Binding<Bool?>,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        modifier(AccessibleQuestion(title: title, message: message, isPresented: isPresented, asAlert: asAlert, actions: actions))
    }
}
#endif
