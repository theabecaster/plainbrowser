import ActivityKit
import AppIntents
import PlainShared
import SwiftUI
import UIKit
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
            let record = CountdownActivityRecords.record(context.state.key(for: context.attributes), accountTag: context.attributes.a)
            let state = record?.drawnState(context.state, attributes: context.attributes) ?? context.state
            CountdownLockView(record: record, accountTag: context.attributes.a, state: state)
                .widgetURL(Self.tapURL(for: record))
        } dynamicIsland: { context in
            let record = CountdownActivityRecords.record(context.state.key(for: context.attributes), accountTag: context.attributes.a)
            let state = record?.drawnState(context.state, attributes: context.attributes) ?? context.state
            return DynamicIsland {
                // One row under the camera, as the Lock Screen card: ring, who and what, then the
                // time at its full width (the regions beside the camera are too narrow for it).
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            CountdownRing(record: record, accountTag: context.attributes.a, state: state, onIsland: true, size: .expanded)
                            CountdownTitle(record: record, onIsland: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            CountdownTime(record: record, state: state, onIsland: true, style: .expanded)
                                .layoutPriority(1)
                        }
                        .accessibilityElement(children: .combine)
                        if let record, record.canAnswer, state.z != 1 {
                            CountdownButtons(record: record, accountTag: context.attributes.a, onIsland: true)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                CountdownRing(record: record, accountTag: context.attributes.a, state: state, onIsland: true, size: .compact)
            } compactTrailing: {
                CountdownTime(record: record, state: state, onIsland: true, style: .compact)
            } minimal: {
                CountdownRing(record: record, accountTag: context.attributes.a, state: state, onIsland: true, size: .compact)
            }
            .widgetURL(Self.tapURL(for: record))
            .keylineTint(CountdownColors.lagoon(onIsland: true, dark: true))
        }
    }

    private static func tapURL(for record: CountdownActivityRecord?) -> URL {
        guard let record else { return PlainLink.url(for: .openMessages) }
        return PlainLink.url(for: .openChat(conversationID: record.conversationID, messageID: record.messageID, accountTag: record.accountTag))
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
            // One VoiceOver element: who, the message, who is in, then the time left; the
            // answers follow as their own buttons.
            HStack(alignment: .center, spacing: 12) {
                CountdownRing(record: record, accountTag: accountTag, state: state, onIsland: false, size: .lock)
                CountdownTitle(record: record, onIsland: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // The time keeps its own width (the system's timer text otherwise reaches for all
                // the room it can), so the words take everything up to it.
                CountdownTime(record: record, state: state, onIsland: false, style: .lock)
                    .layoutPriority(1)
            }
            .accessibilityElement(children: .combine)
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

/// Who and what (owner, 2026-12-15: "show the person who sent the message and the message in
/// smaller text"): the sender's name as the headline ("You" on one's own), with the group's name
/// when both fit on the line; the message under it, two lines at most; and on one's own, who is
/// in, only when somebody is. Under Show Previews When Unlocked every line is private: the system
/// shows it only while the phone is unlocked. Without the words, only what is true of every card.
private struct CountdownTitle: View {
    let record: CountdownActivityRecord?
    let onIsland: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let ink = CountdownColors.ink(onIsland: onIsland, dark: scheme == .dark)
        let sensitive = record?.face?.sensitive ?? false
        VStack(alignment: .leading, spacing: 1) {
            Text(headline)
                .font(.headline)
                .foregroundStyle(ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .privacySensitive(sensitive)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(ink.opacity(dimmed ? 0.65 : 0.75))
                    // One line at the accessibility sizes: the card stays under the Lock Screen's
                    // 160 pt with the answers under it.
                    .lineLimit(typeSize.isAccessibilitySize ? 1 : 2)
                    .truncationMode(.tail)
                    .privacySensitive(sensitive)
            }
            if let going {
                Text(going)
                    .font(.caption)
                    .foregroundStyle(ink.opacity(dimmed ? 0.55 : 0.65))
                    .lineLimit(1)
                    .privacySensitive(sensitive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dynamicTypeSize(...(onIsland ? DynamicTypeSize.xxLarge : DynamicTypeSize.accessibility2))
    }

    /// The sender, "You", or without the words "Countdown" ("Your countdown" on one's own: the
    /// card knows that much without saying anything private).
    private var headline: String {
        guard let record else { return String(localized: "Countdown") }
        guard let face = record.face else {
            return record.isMine ? String(localized: "Your countdown") : String(localized: "Countdown")
        }
        let name = record.isMine ? String(localized: "You") : (record.sender ?? String(localized: "Countdown"))
        let room = onIsland ? CountdownCardStyle.islandGroupLineChars : CountdownCardStyle.groupLineChars
        if let group = face.group, !group.isEmpty, name.count + 3 + group.count <= room {
            return name + " · " + group
        }
        return name
    }

    private var message: String? {
        guard record?.face != nil, let words = record?.cardLabel, !words.isEmpty else { return nil }
        return words
    }

    /// On one's own countdown, who is in; nothing while nobody is.
    private var going: String? {
        guard let record, record.face != nil, record.isMine, !record.goingNames.isEmpty else { return nil }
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
            } else if style == .expanded {
                // The expanded island: always the longest form's width ("0:00:00", up to 4:15:00),
                // so every card's time has the same size and none is ever cut; the words take
                // what is left.
                Text(verbatim: "0:00:00")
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
        .minimumScaleFactor(style == .compact ? 0.5 : (style == .expanded ? 1 : 0.7))
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: maxWidth, alignment: .trailing)
    }

    /// A narrow island (the Duo's outer screen stands it upright): minutes and seconds only,
    /// "64:56" up to "240:00" (lead ruling 2026-12-15, option C: the system's timer text always
    /// carries seconds and cannot switch format by itself, so an hours form would need redraws).
    private var narrow: some View {
        let now = Date()
        let end = state.wallEnd(for: record)
        let lagoon = CountdownColors.lagoon(onIsland: true, dark: true)
        // Drawn large and scaled down to the column, so it is whole at every length. The scale is
        // chosen when the card is drawn and holds while the system ticks it; a redraw at another
        // digit count may land on another size (decisions: "Narrow islands").
        return Group {
            if state.z == 1 || end <= now {
                Text(String(localized: "Now")).foregroundStyle(CountdownColors.coral)
            } else {
                Text(timerInterval: now...end, countsDown: true, showsHours: false).foregroundStyle(lagoon)
            }
        }
        .font(.system(size: 17, weight: .semibold).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.3)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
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
        case .expanded, .lock: nil
        }
    }
}

/// The ring: the share of the span gone, drawn by the system as time passes, in Lagoon on a faint
/// mint track; a full Coral ring at Now. Inside it, the sender's photo (one's own on one's own
/// countdown), or their initial on their wash when they have none: the chat's own picture of them.
/// Without the words, the ring alone. Converts server-time `e` using `record?.offset` (§13.4);
/// never reads `w`.
private struct CountdownRing: View {
    enum Size { case lock, expanded, compact }

    let record: CountdownActivityRecord?
    let accountTag: String?
    let state: CountdownActivityAttributes.ContentState
    let onIsland: Bool
    let size: Size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed

    private var side: CGFloat {
        switch size {
        case .lock: CountdownCardStyle.ringSide
        case .expanded: CountdownCardStyle.islandRingSide
        case .compact: CountdownCardStyle.compactRingSide
        }
    }

    private var line: CGFloat { size == .compact ? CountdownCardStyle.compactRingLine : CountdownCardStyle.ringLine }

    var body: some View {
        let end = state.wallEnd(for: record)
        let start = record.map { Date(timeIntervalSince1970: $0.start) } ?? end.addingTimeInterval(-600)
        let lagoon = CountdownColors.lagoon(onIsland: onIsland, dark: scheme == .dark)
        ZStack {
            if state.z == 1 || end <= Date() || start >= end {
                Circle()
                    .strokeBorder(CountdownColors.coral.opacity(dimmed ? 0.7 : 1), lineWidth: line)
            } else {
                Circle().strokeBorder(CountdownColors.color(CountdownCardStyle.mint, opacity: 0.18), lineWidth: line)
                ProgressView(timerInterval: start...end, countsDown: true) { EmptyView() } currentValueLabel: { EmptyView() }
                    .progressViewStyle(.circular)
                    .tint(lagoon.opacity(dimmed ? 0.7 : 1))
            }
            if let face = record?.face {
                CountdownFace(face: face, accountTag: accountTag, onIsland: onIsland, side: side - 2 * (line + CountdownCardStyle.photoGap))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// The sender's photo from the card's own account's folder (`CountdownCardPhotos`), or their
/// initial on their wash. Private under Show Previews When Unlocked, as the words.
private struct CountdownFace: View {
    let face: CountdownCardFace
    let accountTag: String?
    let onIsland: Bool
    let side: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let dark = onIsland || scheme == .dark
        Group {
            if let url = CountdownCardPhotos.url(accountTag: accountTag, photo: face.photo),
               let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                let wash = CountdownCardStyle.washes[max(0, face.wash) % CountdownCardStyle.washes.count]
                Text(face.initial)
                    .font(.system(size: side * 0.46, weight: .semibold, design: .serif))
                    .foregroundStyle(CountdownColors.color(dark ? CountdownCardStyle.inkNight : CountdownCardStyle.inkDay))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(width: side, height: side)
                    .background(CountdownColors.color(dark ? wash.night : wash.day))
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
        .opacity(dimmed ? 0.8 : 1)
        .privacySensitive(face.sensitive)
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
