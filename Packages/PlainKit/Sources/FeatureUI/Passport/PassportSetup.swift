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
}

#if os(iOS)
import DesignSystem
import SwiftUI

/// The setup's status: a spinner while it waits (an alert mark when a choice is needed), the
/// title, and the line under it.
struct PassportSetupStatus: View {
    let setup: ChatSetup
    /// Centered, for the intro's step; leading, for a list row.
    var centered = false

    var body: some View {
        let layout = centered
            ? AnyLayout(VStackLayout(alignment: .center, spacing: Spacing.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.m))
        layout {
            Group {
                if setup.waits {
                    ProgressView()
                } else {
                    Image(systemName: "exclamationmark.icloud").foregroundStyle(Style.accent).font(.title3)
                }
            }
            .frame(minWidth: 24, minHeight: 24)
            VStack(alignment: centered ? .center : .leading, spacing: Spacing.xs) {
                Text(MessagesWording.setupTitle(setup)).font(.body.weight(.semibold)).foregroundStyle(Style.ink)
                Text(MessagesWording.setupDetail(setup)).font(.footnote).foregroundStyle(Style.inkSecondary)
            }
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("passportSetupStatus")
    }
}
#endif
