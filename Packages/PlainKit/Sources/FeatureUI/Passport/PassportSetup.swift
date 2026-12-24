import Messages

// A phone setting up Messages (review B3 and N4): the same words on the Passport, the intro's
// Messages step and the Messages list (`MessagesWording.setupTitle`), so a person sees one story
// wherever they look: what is happening, and what to do.

extension ChatSetup {
    init(_ step: MessagesSetupStep) {
        switch step {
        case .publishing: self = .publishing
        case .waitingForKey: self = .waitingForKey
        case .keyMissing: self = .keyMissing
        case .tooManyDevices: self = .tooManyDevices
        }
    }

    /// A wait: nothing to tap, a spinner. Otherwise a choice to make.
    var waits: Bool { self == .publishing || self == .waitingForKey }
    /// Something is still going on, so a spinner turns: a wait, or the ask of a phone without the
    /// account key, which keeps looking for it while Start Fresh is offered
    /// (docs/research/new-device-keys.md §3.1).
    var isBusy: Bool { waits || self == .keyMissing }
}

#if os(iOS)
import DesignSystem
import SwiftUI

/// The setup's status: a spinner while it waits or looks (an alert mark with too many devices),
/// the title, and the line under it.
struct PassportSetupStatus: View {
    let setup: ChatSetup
    /// Why setup is not moving: its line replaces the step's (key-recovery-design §2).
    var problem: SetupProblem?
    /// Centered, for the intro's step; leading, for a list row.
    var centered = false
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The Start Fresh alert is up: the mark loses its color too (`passportQuiet`).
    @Environment(\.passportQuiet) private var quiet

    var body: some View {
        // At the accessibility sizes the mark goes above the words: beside them it left the title
        // too narrow for one word, and "Messages" broke as "Mes-sages" (matrix-o, 17 at AX5).
        let layout = centered
            ? AnyLayout(VStackLayout(alignment: .center, spacing: Spacing.s))
            : typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.m))
        layout {
            Group {
                if problem == .offline {
                    Image(systemName: Glyph.offline.rawValue).foregroundStyle(Style.inkSecondary).font(.title3)
                } else if setup.isBusy {
                    ProgressView()
                } else {
                    Image(systemName: "exclamationmark.icloud").foregroundStyle(quiet ? Style.inkSecondary : Style.accent).font(.title3)
                        .animation(Motion.crossfadeAnimation, value: quiet)
                }
            }
            .frame(minWidth: 24, minHeight: 24)
            VStack(alignment: centered ? .center : .leading, spacing: Spacing.xs) {
                Text(MessagesWording.setupTitle(setup)).font(.body.weight(.semibold)).foregroundStyle(Style.ink)
                if let detail = problem.map(JoinWording.setupProblem) ?? MessagesWording.setupDetail(setup) {
                    Text(detail).font(.footnote).foregroundStyle(Style.inkSecondary)
                        .contentTransition(.opacity)
                }
            }
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        // The Messages list's setup title is a header too: heading navigation finds both.
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("passportSetupStatus")
    }
}
#endif
