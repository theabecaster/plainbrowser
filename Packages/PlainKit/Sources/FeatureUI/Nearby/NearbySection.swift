#if os(iOS)
import BrowserCore
import DesignSystem
import Nearby
import SwiftUI

/// People Nearby on the Passport's home (docs/research/nearby.md): one row, "People Nearby",
/// that opens in place into the people around you who have it open too. Never a prompt: the
/// row waits to be tapped, and iOS is asked for Local Network only after its one-line explanation.
struct NearbySection: View {
    var nearby: PassportNearby
    var coordinator: PassportCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var session: NearbySession { nearby.session }

    /// What changes the section's rows, for Reduce Motion's crossfade.
    private var structure: String {
        "\(nearby.isExpanded) \(session.phase) \(session.isQuiet) \(session.people.map(\.id)) \(nearby.incoming.map(\.id))"
    }

    var body: some View {
        Section {
            Button { nearby.toggle() } label: {
                HStack {
                    Label {
                        Text("People Nearby").foregroundStyle(Style.ink)
                    } icon: {
                        Image(systemName: "person.wave.2").foregroundStyle(Style.accent)
                    }
                    Spacer(minLength: Spacing.s)
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(nearby.isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
                // Opened near the bottom of the screen: the list rises so what opened shows.
                .background { NearbyScrollAnchor(isExpanded: nearby.isExpanded) }
            }
            .accessibilityValue(nearby.isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(nearby.isExpanded ? "Closes People Nearby." : "Shows people near you who have it open too.")
            .accessibilityIdentifier("passportNearby")

            if nearby.isExpanded {
                content
            }
        }
        .paperRows()
        // Under Reduce Motion the rows take their places at once inside a crossfade, and nothing
        // slides (docs/ui-motion.md §4.4).
        .animation(reduceMotion ? nil : Motion.reflow, value: nearby.isExpanded)
        .animation(reduceMotion ? nil : Motion.reflow, value: session.people.map(\.id))
        .animation(reduceMotion ? nil : Motion.reflow, value: session.phase)
        .animation(reduceMotion ? nil : Motion.reflow, value: session.isQuiet)
        .animation(reduceMotion ? nil : Motion.reflow, value: nearby.incoming.map(\.id))
        .crossfadesUnderReduceMotion(structure)
        .onChange(of: session.people.map(\.id)) { old, new in
            // VoiceOver hears who arrived, in one line per change; focus stays where it is.
            guard UIAccessibility.isVoiceOverRunning else { return }
            let arrived = session.people.filter { !old.contains($0.id) }
            guard !arrived.isEmpty else { return }
            let line = arrived.count == 1 ? "\(Self.shownName(arrived[0])) is nearby." : "\(arrived.count) people nearby."
            UIAccessibility.post(notification: .announcement, argument: line)
        }
        .onChange(of: nearby.incoming.map(\.id)) { old, new in
            guard UIAccessibility.isVoiceOverRunning, let added = nearby.incoming.last, !old.contains(added.id) else { return }
            UIAccessibility.post(notification: .announcement, argument: "\(added.from.shownName) wants to add you.")
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .idle, .starting:
            LookingRow()
        case .explaining:
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text("Find each other over Wi-Fi while you both have People Nearby open.")
                    .font(.subheadline)
                    .foregroundStyle(Style.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button { nearby.session.allow() } label: { NearbyLinkLabel(title: "Continue") }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("passportNearbyContinue")
            }
            .padding(.vertical, Spacing.xs)
        case .looking:
            incomingRows
            peopleRows
            LookingRow(hasPeople: !session.people.isEmpty || !nearby.incoming.isEmpty, isQuiet: session.isQuiet)
        case .wifiOff:
            NearbyLine(text: "Turn on Wi-Fi to find people nearby.")
        case .denied:
            // People on the same Wi-Fi still show: the server matches them, no permission needed.
            incomingRows
            peopleRows
            NearbyLine(
                text: session.onLocalNetwork ? "To find more people nearby, allow Local Network." : "Local Network is off for Plain.",
                button: "Open Settings"
            ) {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
        case .unsupported:
            NearbyLine(text: "This \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") can't look for people nearby.")
        case .failed(let failure):
            // Offline and busy come back by themselves: no button that promises more.
            NearbyLine(text: Self.line(failure), button: failure == .other ? "Try Again" : nil) { session.retry() }
        }
    }

    /// People who added this phone from People Nearby and aren't on the list (found you, you
    /// didn't find them): Accept in place.
    @ViewBuilder private var incomingRows: some View {
        ForEach(nearby.incoming.filter { added in !session.people.contains { $0.accountID.lowercased() == added.from.id.lowercased() } }) { added in
            NearbyPersonRow(
                accountID: added.from.id, handle: added.from.handle, name: added.from.name ?? "",
                relation: nearby.relation(accountID: added.from.id)
            ) {
                Task { await nearby.accept(added) }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder private var peopleRows: some View {
        ForEach(session.people) { person in
            NearbyPersonRow(accountID: person.accountID, handle: person.handle, name: person.name, relation: nearby.relation(person)) {
                if case .friends = nearby.relation(person) {
                    nearby.open(accountID: person.accountID, coordinator: coordinator)
                } else {
                    Task { await nearby.add(person, coordinator: coordinator) }
                }
            }
            .transition(.opacity)
        }
    }

    static func line(_ failure: NearbySession.Failure) -> String {
        switch failure {
        case .offline: "You're offline. Looking starts again when you're connected."
        case .busy: "Too many tries. Try again in a few minutes."
        case .other: "Couldn't look for people nearby."
        }
    }

    static func shownName(_ person: NearbySession.Person) -> String {
        person.name.isEmpty ? "@" + person.handle : person.name
    }
}

/// "Looking for people nearby…" under the list: the radio's pulse, so the searching shows
/// without words changing. After a while with nobody, the pulse stops and it says so, with what
/// to try: never a "Looking…" that runs forever.
private struct LookingRow: View {
    var hasPeople = false
    var isQuiet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: isQuiet ? "person.wave.2" : "dot.radiowaves.left.and.right")
                .foregroundStyle(isQuiet ? Style.inkSecondary : Style.accent)
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion && !isQuiet)
                .contentTransition(.symbolEffect(.replace))
                // The avatars' column, so the line sits under the names.
                .frame(width: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(isQuiet ? "No one nearby yet." : hasPeople ? "Still looking…" : "Looking for people nearby…")
                    .foregroundStyle(Style.inkSecondary)
                if !hasPeople {
                    Text(isQuiet ? "Both of you need People Nearby open, on the same Wi-Fi." : "They need People Nearby open too.")
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(isQuiet ? "passportNearbyQuiet" : "passportNearbyLooking")
    }
}

/// One person nearby: their picture, name and handle, and what you can do: Add, Sent, Accept,
/// Message.
private struct NearbyPersonRow: View {
    var accountID: String
    var handle: String
    var name: String
    var relation: PassportNearby.Relation
    var action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shown: String { name.isEmpty ? "@" + handle : name }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
            layout {
                HStack(spacing: Spacing.m) {
                    PassportAvatar(photo: nil, name: name.isEmpty ? handle : name, size: 40, accountID: accountID)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shown).foregroundStyle(Style.ink).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.footnote).foregroundStyle(Style.inkSecondary)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                trailing
                    // Stacked at the accessibility sizes: under the name, not the picture.
                    .padding(.leading, typeSize.isAccessibilitySize ? 40 + Spacing.m : 0)
            }
            if case .failed(let line) = relation {
                Text(line).font(.footnote).foregroundStyle(Style.inkSecondary)
            }
        }
        // A container: the row's own id never hides its button's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("passportNearbyPerson")
        .animation(reduceMotion ? nil : Motion.reflow, value: relation)
        .crossfadesUnderReduceMotion(String(describing: relation))
    }

    /// Under the name: the handle, or what they did.
    private var subtitle: String {
        switch relation {
        case .wantsYou: "Wants to add you"
        case .sent: "Request sent"
        case .friends: "Friends"
        default: name.isEmpty ? "" : "@" + handle
        }
    }

    @ViewBuilder private var trailing: some View {
        switch relation {
        case .none, .failed:
            NearbyRowButton(title: "Add", label: "Add \(shown)", id: "passportNearbyAdd.\(handle)", action: action)
        case .adding, .accepting, .checking:
            ProgressView().controlSize(.small)
                .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                .accessibilityLabel(relation == .adding ? "Adding \(shown)" : relation == .accepting ? "Accepting \(shown)" : "@\(handle)")
        case .sent:
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.inkSecondary)
                .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                .accessibilityLabel("Sent to \(shown)")
                .accessibilityIdentifier("passportNearbyRequested.\(handle)")
        case .wantsYou:
            NearbyRowButton(title: "Accept", label: "Accept \(shown)", id: "passportNearbyAccept.\(handle)", action: action)
        case .friends:
            NearbyRowButton(title: "Message", label: "Message \(shown)", id: "passportNearbyMatched.\(handle)", action: action)
        }
    }
}

/// The row's one action, its whole 44-point square tappable.
private struct NearbyRowButton: View {
    var title: String
    var label: String
    var id: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .fontWeight(.semibold)
                .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Style.accent)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// A text button's label with its whole 44-point height tappable.
private struct NearbyLinkLabel: View {
    var title: String

    var body: some View {
        Text(title)
            .fontWeight(.semibold)
            .foregroundStyle(Style.accent)
            .frame(minHeight: Metrics.tapTarget)
            .contentShape(.rect)
    }
}

/// One line, with at most one button under it.
private struct NearbyLine: View {
    var text: String
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Style.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let button {
                Button(action: action) { NearbyLinkLabel(title: button) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("passportNearbyLineButton")
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityIdentifier("passportNearbyLine")
    }
}

/// Brings the drop-down's row near the top of the Passport's list when it opens, so the rows it
/// opened into are on screen. Only ever scrolls down, and never past the list's end.
private struct NearbyScrollAnchor: UIViewRepresentable {
    var isExpanded: Bool

    final class Probe: UIView {
        var wasExpanded = false
    }

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ probe: Probe, context: Context) {
        defer { probe.wasExpanded = isExpanded }
        guard isExpanded, !probe.wasExpanded else { return }
        // After the rows are in, so the content size includes them.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak probe] in
            guard let probe, probe.window != nil else { return }
            var view = probe.superview
            while let next = view, !(next is UIScrollView) { view = next.superview }
            guard let scroll = view as? UIScrollView else { return }
            let row = probe.convert(probe.bounds, to: scroll)
            let inset = scroll.adjustedContentInset
            let highest = scroll.contentSize.height - scroll.bounds.height + inset.bottom
            let target = min(row.minY - inset.top - Spacing.m, highest)
            guard target > scroll.contentOffset.y + 1 else { return }
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: target), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
}

extension View {
    /// The radio follows the Passport's home: on screen and Plain in front.
    func nearbyLifecycle(_ nearby: PassportNearby?) -> some View {
        onAppear { nearby?.setVisible(true) }
            .onDisappear { nearby?.setVisible(false) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                nearby?.setActive(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                nearby?.setActive(true)
            }
    }
}
#endif
