import Messages

// A phone setting up Messages: the same words on the Passport, the intro's Messages step and
// the Messages list (`MessagesWording.setupTitle`).

extension ChatSetup {
    init(_ step: MessagesSetupStep) {
        switch step {
        case .publishing: self = .publishing
        case .waitingForKey: self = .waitingForKey
        case .keyMissing: self = .keyMissing
        case .tooManyDevices: self = .tooManyDevices
        }
    }

    var waits: Bool { self == .publishing || self == .waitingForKey }
    /// Something is still going on, so a spinner turns: a phone without the account key keeps
    /// looking for it while Start Fresh is offered.
    var isBusy: Bool { waits || self == .keyMissing }
}

#if os(iOS)
import DesignSystem
import SwiftUI

struct PassportSetupStatus: View {
    let setup: ChatSetup
    /// Why setup is not moving: its line replaces the step's.
    var problem: SetupProblem?
    /// Centered, for the intro's step; leading, for a list row.
    var centered = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.passportQuiet) private var quiet

    var body: some View {
        // At the accessibility sizes the mark goes above the words: beside them it left the title too
        // narrow for one word.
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
        // Heading navigation finds it here and on the Messages list.
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("passportSetupStatus")
    }
}
#endif
