#if os(iOS)
import BrowserCore
import DesignSystem
import Nearby
import SwiftUI

/// People Nearby on the Passport's home (docs/research/nearby.md): one row, "People Nearby",
/// that opens in place into the people around you who have it open too. Never a prompt: the
/// row waits to be tapped, and iOS is asked for Bluetooth only after its one-line explanation.
struct NearbySection: View {
    var nearby: PassportNearby
    var coordinator: PassportCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var session: NearbySession { nearby.session }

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
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.reflow, value: nearby.isExpanded)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.reflow, value: session.people.map(\.id))
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.reflow, value: session.phase)
        .onChange(of: session.people.map(\.id)) { old, new in
            // VoiceOver hears who arrived, in one line per change; focus stays where it is.
            guard UIAccessibility.isVoiceOverRunning else { return }
            let arrived = session.people.filter { !old.contains($0.id) }
            guard !arrived.isEmpty else { return }
            let line = arrived.count == 1 ? "\(Self.shownName(arrived[0])) is nearby." : "\(arrived.count) people nearby."
            UIAccessibility.post(notification: .announcement, argument: line)
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .idle, .starting:
            LookingRow()
        case .explaining:
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text("Find each other over Bluetooth while you both have People Nearby open.")
                    .font(.subheadline)
                    .foregroundStyle(Style.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button { nearby.session.allow() } label: { NearbyLinkLabel(title: "Continue") }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("passportNearbyContinue")
            }
            .padding(.vertical, Spacing.xs)
        case .looking:
            ForEach(session.people) { person in
                NearbyPersonRow(person: person, state: nearby.adds[person.id]) {
                    Task { await nearby.add(person, coordinator: coordinator) }
                }
                .transition(.opacity)
            }
            LookingRow(hasPeople: !session.people.isEmpty)
        case .bluetoothOff:
            NearbyLine(text: "Turn on Bluetooth in Settings to find people nearby.")
        case .denied:
            NearbyLine(text: "Bluetooth is off for Plain.", button: "Open Settings") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
        case .restricted:
            NearbyLine(text: "Bluetooth isn't allowed on this \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone").")
        case .unsupported:
            NearbyLine(text: "This \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") can't look for people nearby.")
        case .failed(let failure):
            // Offline and busy come back by themselves: no button that promises more.
            NearbyLine(text: Self.line(failure), button: failure == .other ? "Try Again" : nil) { session.retry() }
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
/// without words changing.
private struct LookingRow: View {
    var hasPeople = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundStyle(Style.accent)
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                // The avatars' column, so the line sits under the names.
                .frame(width: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(hasPeople ? "Still looking…" : "Looking for people nearby…")
                    .foregroundStyle(Style.inkSecondary)
                if !hasPeople {
                    Text("They need People Nearby open too.")
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                }
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("passportNearbyLooking")
    }
}

/// One person nearby: their picture, name and handle, and Add.
private struct NearbyPersonRow: View {
    var person: NearbySession.Person
    var state: PassportNearby.AddState?
    var add: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shown = NearbySection.shownName(person)
        VStack(alignment: .leading, spacing: Spacing.xs) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
            layout {
                HStack(spacing: Spacing.m) {
                    PassportAvatar(photo: nil, name: person.name.isEmpty ? person.handle : person.name, size: 40, accountID: person.accountID)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shown).foregroundStyle(Style.ink).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        if !person.name.isEmpty {
                            Text("@" + person.handle).font(.footnote).foregroundStyle(Style.inkSecondary)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                Button(action: add) {
                    ZStack {
                        Text("Add").opacity(state == .adding ? 0 : 1)
                        if state == .adding { ProgressView().controlSize(.small) }
                    }
                    .fontWeight(.semibold)
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Style.accent)
                // Stacked at the accessibility sizes: under the name, not the picture.
                .padding(.leading, typeSize.isAccessibilitySize ? 40 + Spacing.m : 0)
                .disabled(state == .adding)
                .accessibilityLabel(state == .adding ? "Adding \(shown)" : "Add \(shown)")
                .accessibilityIdentifier("passportNearbyAdd.\(person.handle)")
            }
            if case .failed(let line) = state {
                Text(line).font(.footnote).foregroundStyle(Style.inkSecondary)
            }
        }
        .accessibilityIdentifier("passportNearbyPerson")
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
