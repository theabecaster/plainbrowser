#if os(iOS)
import BrowserCore
import SwiftUI

/// What a package's live status shows (tracking-codes §7.6, owner 2026-12-18): a place on the
/// way (a four-step track), a distinct problem state, the estimate as a date, and at most one
/// short line. Text is the last resort; the symbols and the track carry the state.
public struct PackageStatusDisplay: Hashable, Sendable {
    public enum Stage: Int, Hashable, Sendable, CaseIterable {
        /// The carrier has the label, not the parcel.
        case waiting
        case inTransit
        case outForDelivery
        case delivered
    }

    public var stage: Stage
    /// Something went wrong (held, returned, address problem): shown apart, in orange.
    public var isProblem: Bool
    /// The carrier doesn't know the code (yet): the track stays empty.
    public var isUnknown: Bool
    /// The last event, one line ("Arrived at facility · Memphis").
    public var line: String?
    /// The day it should come (or the first day of a window).
    public var estimate: Date?

    public init(stage: Stage, isProblem: Bool = false, isUnknown: Bool = false, line: String? = nil, estimate: Date? = nil) {
        self.stage = stage
        self.isProblem = isProblem
        self.isUnknown = isUnknown
        self.line = line
        self.estimate = estimate
    }

    /// What the server said, as the display shows it.
    public init(_ status: PackageStatus) {
        let stage: Stage = switch status.state {
        case .pending, .notFound, .unknown: .waiting
        case .inTransit, .exception: .inTransit
        case .outForDelivery: .outForDelivery
        case .delivered: .delivered
        }
        // One short line: the event and its town ("Departed facility · Memphis").
        let town = status.lastEvent?.place?.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) }
        let line = status.lastEvent.map { event in [event.text, town].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ") }
        self.init(
            stage: stage, isProblem: status.state == .exception, isUnknown: status.state == .notFound || status.state == .unknown,
            line: line, estimate: status.estimate?.expectedDate()
        )
    }

    /// The symbol for the state as a whole (the list row's).
    var symbol: String {
        if isProblem { return "exclamationmark.triangle.fill" }
        if isUnknown { return "questionmark.circle" }
        return switch stage {
        case .waiting: "shippingbox"
        case .inTransit: "shippingbox.fill"
        case .outForDelivery: "box.truck.fill"
        case .delivered: "checkmark.circle.fill"
        }
    }

    var tint: Color {
        if isProblem { return .orange }
        if isUnknown { return .secondary }
        return stage == .delivered ? .green : Style.accent
    }

    /// VoiceOver's words for the state.
    var spoken: String {
        if isProblem { return PackagesWording.statusProblem }
        if isUnknown { return PackagesWording.statusUnknown }
        return switch stage {
        case .waiting: PackagesWording.statusWaiting
        case .inTransit: PackagesWording.statusInTransit
        case .outForDelivery: PackagesWording.statusOutForDelivery
        case .delivered: PackagesWording.statusDelivered
        }
    }
}

/// The four steps as symbols on a line: done ones filled in the tint, the current one pulsing
/// (still under Reduce Motion), the rest faint. A problem turns the current step orange.
struct PackageStatusTrack: View {
    let display: PackageStatusDisplay
    /// The list row's: small dots instead of symbols.
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let steps: [(PackageStatusDisplay.Stage, String)] = [
        (.waiting, "shippingbox"), (.inTransit, "shippingbox.fill"), (.outForDelivery, "box.truck.fill"), (.delivered, "house.fill"),
    ]

    var body: some View {
        HStack(spacing: compact ? 3 : 0) {
            ForEach(Array(Self.steps.enumerated()), id: \.offset) { index, step in
                if index > 0 { connector(reached: !display.isUnknown && step.0.rawValue <= display.stage.rawValue) }
                node(step.0, symbol: step.1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.spoken)
    }

    private func color(for stage: PackageStatusDisplay.Stage) -> Color {
        guard !display.isUnknown, stage.rawValue <= display.stage.rawValue else { return Color.secondary.opacity(0.3) }
        if display.isProblem, stage == display.stage { return .orange }
        return display.stage == .delivered ? .green : Style.accent
    }

    @ViewBuilder
    private func node(_ stage: PackageStatusDisplay.Stage, symbol: String) -> some View {
        let current = !display.isUnknown && stage == display.stage && stage != .delivered
        if compact {
            Circle()
                .fill(color(for: stage))
                .frame(width: current ? 8 : 6, height: current ? 8 : 6)
        } else {
            Image(systemName: display.isProblem && stage == display.stage ? "exclamationmark.triangle.fill" : symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(color(for: stage))
                .symbolEffect(.pulse, options: .repeating, isActive: current && !reduceMotion && !display.isProblem)
                .frame(width: 34, height: 34)
                .background(Circle().fill(color(for: stage).opacity(current ? 0.15 : 0)))
        }
    }

    private func connector(reached: Bool) -> some View {
        Capsule()
            .fill(reached ? (display.stage == .delivered ? Color.green : Style.accent).opacity(0.7) : Color.secondary.opacity(0.2))
            .frame(width: compact ? 6 : nil, height: compact ? 2 : 3)
            .frame(maxWidth: compact ? 6 : .infinity)
    }
}

/// The estimate as a date with a calendar glyph, no words ("Dec 21").
struct PackageEstimate: View {
    let date: Date

    var body: some View {
        Label {
            Text(date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
        } icon: {
            Image(systemName: "calendar")
        }
        .labelStyle(.titleAndIcon)
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
    }
}

/// The detail's LIVE STATUS: the track, then one line (the last event) and the estimate.
struct PackageStatusSection: View {
    let display: PackageStatusDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PackageStatusTrack(display: display)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let line = display.line {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(display.isProblem ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if let estimate = display.estimate, display.stage != .delivered { PackageEstimate(date: estimate) }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("package.detail.status")
    }
}

/// The list row's trailing part: the dots, and the estimate (or the state's own symbol when
/// it has none to show).
struct PackageRowStatus: View {
    let display: PackageStatusDisplay

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if display.isProblem || display.isUnknown || display.stage == .delivered {
                Image(systemName: display.symbol).foregroundStyle(display.tint).imageScale(.medium)
            } else {
                PackageStatusTrack(display: display, compact: true)
            }
            if let estimate = display.estimate, display.stage != .delivered, !display.isProblem {
                Text(estimate, format: .dateTime.month(.abbreviated).day())
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.spoken)
        .accessibilityIdentifier("packages.row.status")
    }
}

#if DEBUG
#Preview("Statuses") {
    let soon = Date().addingTimeInterval(2 * 86_400)
    List {
        ForEach(
            [
                PackageStatusDisplay(stage: .waiting, line: "Label created", estimate: soon),
                PackageStatusDisplay(stage: .inTransit, line: "Departed facility · Memphis, TN", estimate: soon),
                PackageStatusDisplay(stage: .outForDelivery, line: "Out for delivery · Austin, TX", estimate: Date()),
                PackageStatusDisplay(stage: .delivered, line: "Delivered · Front door"),
                PackageStatusDisplay(stage: .inTransit, isProblem: true, line: "Address problem: carrier will try again"),
                PackageStatusDisplay(stage: .waiting, isUnknown: true),
            ],
            id: \.self
        ) { display in
            PackageStatusSection(display: display)
            HStack { Text("Row"); Spacer(); PackageRowStatus(display: display) }
        }
    }
}
#endif
#endif
