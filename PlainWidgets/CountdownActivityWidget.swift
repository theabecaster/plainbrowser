import ActivityKit
import AppIntents
import PlainShared
import SwiftUI
import WidgetKit

// A countdown on the Lock Screen and in the Dynamic Island (docs/research/chat-timer-plan.md §5.2):
// the label and the sender from the app's App Group record (never from a push), a ring and the
// time that count by themselves (no push while counting), "Now" once Plain or the server says
// zero passed, and In / Late / Can't for a recipient while it runs.
//
// Its look (owner, 2026-12-14: "style the live activity with the premium look and feel of the
// app"): Plain's Paper & Lagoon (`CountdownCardStyle`), paper by day and Deep Lagoon by night,
// Lagoon for the ring, Coral only for Now. Every presentation lays out from what the system says
// it has (`isDynamicIslandLimitedInWidth`, the Lock Screen's size), never the device: on a narrow
// island (iPhone Duo's outer screen, landscape, two activities) the time drops its hours field
// and shrinks before it would ever be cut (docs/research/notes.md, "Live Activities on narrow
// islands").

struct CountdownActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CountdownActivityAttributes.self) { context in
            let record = CountdownActivityRecords.record(context.attributes.c, accountTag: context.attributes.a)
            CountdownLockView(record: record, accountTag: context.attributes.a, state: context.state)
                .widgetURL(Self.tapURL(for: record))
        } dynamicIsland: { context in
            let record = CountdownActivityRecords.record(context.attributes.c, accountTag: context.attributes.a)
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CountdownRing(record: record, state: state, onIsland: true)
                        .frame(width: 40, height: 40)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    CountdownTitle(record: record, onIsland: true, lines: 1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CountdownTime(record: record, state: state, onIsland: true, style: .expanded)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let record, record.canAnswer, state.z != 1 {
                        CountdownButtons(record: record, accountTag: context.attributes.a, onIsland: true)
                            .padding(.top, 6)
                    }
                }
            } compactLeading: {
                CountdownRing(record: record, state: state, onIsland: true).frame(width: 20, height: 20)
            } compactTrailing: {
                CountdownTime(record: record, state: state, onIsland: true, style: .compact)
            } minimal: {
                CountdownRing(record: record, state: state, onIsland: true).frame(width: 20, height: 20)
            }
            .widgetURL(Self.tapURL(for: record))
            .keylineTint(CountdownColors.lagoon(onIsland: true, dark: true))
        }
    }

    private static func tapURL(for record: CountdownActivityRecord?) -> URL {
        guard let record else { return PlainLink.url(for: .openMessages) }
        return PlainLink.url(for: .openChat(conversationID: record.conversationID, messageID: record.messageID))
    }
}

/// The card's colors, from `CountdownCardStyle` (Palette's values). The island is always black,
/// so there the night ink and the light Lagoon apply in either appearance.
enum CountdownColors {
    static func color(_ hex: UInt32, opacity: Double = 1) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }

    static func paper(dark: Bool) -> Color { color(dark ? CountdownCardStyle.night : CountdownCardStyle.paper) }
    static func ink(onIsland: Bool, dark: Bool) -> Color { color(onIsland || dark ? CountdownCardStyle.inkNight : CountdownCardStyle.inkDay) }
    static func lagoon(onIsland: Bool, dark: Bool) -> Color { color(onIsland || dark ? CountdownCardStyle.lagoonNight : CountdownCardStyle.lagoonDay) }
    static let coral = color(CountdownCardStyle.coral)
}

private struct CountdownLockView: View {
    let record: CountdownActivityRecord?
    let accountTag: String?
    let state: CountdownActivityAttributes.ContentState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let dark = scheme == .dark
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                CountdownRing(record: record, state: state, onIsland: false)
                    .frame(width: 44, height: 44)
                CountdownTitle(record: record, onIsland: false, lines: 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // The time keeps its own width (the system's timer text otherwise reaches for all
                // the room it can), so the title takes everything up to it.
                CountdownTime(record: record, state: state, onIsland: false, style: .lock)
                    .layoutPriority(1)
            }
            if let record, record.canAnswer, state.z != 1 {
                CountdownButtons(record: record, accountTag: accountTag, onIsland: false)
            }
        }
        .padding(16)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .activityBackgroundTint(CountdownColors.paper(dark: dark).opacity(dimmed ? 0.7 : 1))
        .activitySystemActionForegroundColor(CountdownColors.ink(onIsland: false, dark: dark))
    }
}

private struct CountdownTitle: View {
    let record: CountdownActivityRecord?
    let onIsland: Bool
    let lines: Int
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let ink = CountdownColors.ink(onIsland: onIsland, dark: scheme == .dark)
        VStack(alignment: onIsland ? .center : .leading, spacing: 2) {
            Text(record?.cardLabel ?? String(localized: "Countdown"))
                .font(.headline)
                .foregroundStyle(ink)
                .lineLimit(lines)
                .minimumScaleFactor(0.85)
            if let second = secondLine {
                Text(second)
                    .font(.subheadline)
                    .foregroundStyle(ink.opacity(dimmed ? 0.6 : 0.7))
                    .lineLimit(1)
            }
        }
        .dynamicTypeSize(...(onIsland ? DynamicTypeSize.xxLarge : DynamicTypeSize.accessibility2))
    }

    /// Who sent it, or for one's own, who is in.
    private var secondLine: String? {
        guard let record else { return nil }
        if let sender = record.sender { return sender }
        guard record.isMine, !record.goingNames.isEmpty else { return nil }
        return record.goingNames.joined(separator: ", ") + " " + String(localized: "in")
    }
}

/// The time left, counted by the system with no update; "Now" in Coral from zero (when Plain or
/// the server said so, or once the wall-clock end passed at a redraw). Converts server-time `e`
/// using `record?.offset` (§13.4); never reads `w`.
private struct CountdownTime: View {
    enum Style { case lock, expanded, compact }

    let record: CountdownActivityRecord?
    let state: CountdownActivityAttributes.ContentState
    let onIsland: Bool
    let style: Style
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited

    var body: some View {
        if style == .compact, limited {
            narrow
        } else {
            wide
        }
    }

    /// Lock Screen, expanded and the ordinary compact island: "18:42", "1:04:43" above an hour.
    private var wide: some View {
        let now = Date()
        let end = state.wallEnd(for: record)
        let ink = CountdownColors.ink(onIsland: onIsland, dark: scheme == .dark)
        return Group {
            if state.z == 1 || end <= now {
                Text(String(localized: "Now")).foregroundStyle(CountdownColors.coral)
            } else if style == .lock {
                // Sized by a hidden template of the widest time it can show now ("0:00:00" from an
                // hour, "00:00" below), monospaced, so the timer text never takes more.
                Text(end.timeIntervalSince(now) >= 3600 ? "0:00:00" : "00:00")
                    .hidden()
                    .overlay(alignment: .trailing) {
                        Text(timerInterval: now...end, countsDown: true).foregroundStyle(ink)
                    }
            } else {
                Text(timerInterval: now...end, countsDown: true)
                    .foregroundStyle(style == .compact ? CountdownColors.lagoon(onIsland: true, dark: true) : ink)
            }
        }
        .font(font)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(style == .compact ? 0.5 : 0.7)
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: maxWidth, alignment: .trailing)
    }

    /// A narrow island (the Duo's outer screen stands it upright): minutes and seconds only,
    /// "64:56" up to "240:00" (lead ruling 2026-12-15, option C: the system's timer text always
    /// carries seconds and cannot switch format by itself, so an hours form would need redraws).
    /// The digits are as large as the column allows for the widest time
    /// (`FixedChoices.messagesCountdownNarrowIslandCharacters`), so they never jump size or cut.
    private var narrow: some View {
        let now = Date()
        let end = state.wallEnd(for: record)
        let lagoon = CountdownColors.lagoon(onIsland: true, dark: true)
        let running = !(state.z == 1 || end <= now)
        // The largest size whose widest time fits the column wins (`ViewThatFits` measures the
        // hidden template, never the moving timer), so the digits never jump or cut.
        let template = String(repeating: "0", count: CountdownCardStyle.narrowIslandCharacters - 3) + ":00"
        return ViewThatFits(in: .horizontal) {
            ForEach([17, 15, 13, 11, 9], id: \.self) { size in
                Text(template)
                    .font(.system(size: CGFloat(size), weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .hidden()
                    .overlay {
                        Group {
                            if running {
                                Text(timerInterval: now...end, countsDown: true, showsHours: false).foregroundStyle(lagoon)
                            } else {
                                Text(String(localized: "Now")).foregroundStyle(CountdownColors.coral)
                            }
                        }
                        .font(.system(size: CGFloat(size), weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .multilineTextAlignment(.center)
                    }
            }
        }
    }

    private var font: Font {
        switch style {
        case .lock: .title2.weight(.semibold)
        case .expanded: .title3.weight(.semibold)
        case .compact: .caption.weight(.semibold)
        }
    }

    /// The compact trailing region is sized for the widest time it can show, so the island never
    /// changes width as the digits move ("0:00:00"; "00:00" when narrow).
    private var maxWidth: CGFloat? {
        switch style {
        case .compact: limited ? 40 : 56
        case .expanded: 96
        case .lock: nil
        }
    }
}

/// The ring: the share of the span gone, drawn by the system as time passes, in Lagoon on a faint
/// mint track; a full Coral ring at Now. Converts server-time `e` using `record?.offset` (§13.4);
/// never reads `w`.
private struct CountdownRing: View {
    let record: CountdownActivityRecord?
    let state: CountdownActivityAttributes.ContentState
    let onIsland: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let end = state.wallEnd(for: record)
        let start = record.map { Date(timeIntervalSince1970: $0.start) } ?? end.addingTimeInterval(-600)
        let lagoon = CountdownColors.lagoon(onIsland: onIsland, dark: scheme == .dark)
        if state.z == 1 || end <= Date() || start >= end {
            Circle()
                .strokeBorder(CountdownColors.coral.opacity(dimmed ? 0.7 : 1), lineWidth: 3)
                .accessibilityHidden(true)
        } else {
            ProgressView(timerInterval: start...end, countsDown: true) { EmptyView() } currentValueLabel: { EmptyView() }
                .progressViewStyle(.circular)
                .tint(lagoon.opacity(dimmed ? 0.7 : 1))
                .background(Circle().strokeBorder(CountdownColors.color(CountdownCardStyle.mint, opacity: 0.18), lineWidth: 3))
                .accessibilityHidden(true)
        }
    }
}

private struct CountdownButtons: View {
    let record: CountdownActivityRecord
    let accountTag: String?
    let onIsland: Bool

    var body: some View {
        HStack(spacing: 8) {
            button("in", String(localized: "In"))
            button("late", String(localized: "Late"))
            button("out", String(localized: "Can't"))
        }
        .dynamicTypeSize(...(onIsland ? DynamicTypeSize.xxLarge : DynamicTypeSize.accessibility1))
    }

    private func button(_ answer: String, _ title: String) -> some View {
        Button(intent: CountdownAnswerIntent(key: record.key, answer: answer, accountTag: accountTag)) {
            Text(title)
        }
        .buttonStyle(CountdownCapsuleStyle(chosen: record.answer == answer, onIsland: onIsland))
        .accessibilityLabel(answer == "in" ? String(localized: "I'm In") : title)
        .accessibilityAddTraits(record.answer == answer ? .isSelected : [])
    }
}

/// An answer capsule. At touch-down it sinks and its fill deepens at once (owner, 2026-12-15:
/// "the tap itself feels like nothing was pressed"), before the answer's own slower change to
/// the chosen fill. 36 pt tall, at least 44 pt to the finger.
private struct CountdownCapsuleStyle: ButtonStyle {
    let chosen: Bool
    let onIsland: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed

    func makeBody(configuration: Configuration) -> some View {
        let dark = onIsland || scheme == .dark
        let ink = CountdownColors.ink(onIsland: onIsland, dark: dark)
        let lagoon = CountdownColors.lagoon(onIsland: onIsland, dark: dark)
        let pressed = configuration.isPressed
        let fill: Color = chosen
            ? lagoon.opacity(pressed ? 0.8 : 1)
            : ink.opacity(dimmed ? 0 : (pressed ? 0.24 : 0.1))
        configuration.label
            .font(.subheadline.weight(.semibold))
            // On Lagoon: paper text on the day Lagoon; Deep Lagoon ink on the lighter night Lagoon
            // (paper there would read at about 1.9:1).
            .foregroundStyle(chosen ? (dark ? CountdownColors.color(CountdownCardStyle.inkDay) : CountdownColors.paper(dark: false)) : ink)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(Capsule().fill(fill))
            .overlay(dimmed ? Capsule().strokeBorder(ink.opacity(0.4), lineWidth: 1) : nil)
            .contentShape(Capsule().inset(by: -4))
            .scaleEffect(pressed ? CountdownCardStyle.pressScale : 1)
            .animation(.easeOut(duration: CountdownCardStyle.pressSeconds), value: pressed)
    }
}
