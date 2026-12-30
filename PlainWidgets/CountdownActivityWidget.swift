import ActivityKit
import AppIntents
import PlainShared
import SwiftUI
import UIKit
import WidgetKit

// A countdown on the Lock Screen and in the Dynamic Island: the label and the sender from the
// app's App Group record (never from a push), a ring and a time that count by themselves, "Now"
// once Plain or the server says zero passed, and In / Late / Can't for a recipient while it runs.
//
// Its look is Plain's paper by day and Deep Lagoon by night (`CountdownCardStyle`), with the chosen
// icon's gradient (`CountdownCardTheme`) on the outline, the ring, the chosen answer and the
// island. Graphics are muted while stale or dimmed; text never is, so it stays AA. Every
// presentation lays out from what the system says it has (`isDynamicIslandLimitedInWidth`), never
// the device: a narrow island (iPhone Duo's outer screen, landscape, two activities) drops the
// hours field and shrinks the time before it would be cut.

struct CountdownActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CountdownActivityAttributes.self) { context in
            let record = CountdownActivityRecords.drawn(for: context.state, attributes: context.attributes)
            let state = record?.drawnState(context.state, attributes: context.attributes) ?? context.state
            let look = CountdownLook(icon: CountdownCardIconFile.read(), stale: context.isStale)
            CountdownLockView(record: record, accountTag: context.attributes.a, state: state)
                .environment(\.countdownLook, look)
                .widgetURL(Self.tapURL(for: record))
        } dynamicIsland: { context in
            let record = CountdownActivityRecords.drawn(for: context.state, attributes: context.attributes)
            let state = record?.drawnState(context.state, attributes: context.attributes) ?? context.state
            let look = CountdownLook(icon: CountdownCardIconFile.read(), stale: context.isStale)
            return DynamicIsland {
                // One row under the camera: the regions beside it are too narrow for the time.
                DynamicIslandExpandedRegion(.bottom) {
                    CountdownExpandedView(record: record, accountTag: context.attributes.a, state: state)
                        .environment(\.countdownLook, look)
                }
            } compactLeading: {
                CountdownRing(record: record, accountTag: context.attributes.a, state: state, onIsland: true, size: .compact)
                    .environment(\.countdownLook, look)
            } compactTrailing: {
                CountdownTime(record: record, state: state, onIsland: true, style: .compact)
                    .environment(\.countdownLook, look)
            } minimal: {
                CountdownRing(record: record, accountTag: context.attributes.a, state: state, onIsland: true, size: .compact)
                    .environment(\.countdownLook, look)
            }
            .widgetURL(Self.tapURL(for: record))
            // The island's edge is the system's: it takes one color, not the gradient.
            .keylineTint(CountdownColors.color(CountdownCardTheme.keyline(look.icon)))
        }
    }

    private static func tapURL(for record: CountdownActivityRecord?) -> URL {
        guard let record else { return PlainLink.url(for: .openMessages) }
        return PlainLink.url(for: .openChat(conversationID: record.conversationID, messageID: record.messageID, accountTag: record.accountTag))
    }
}

/// The expanded island's one row under the camera: ring, who and what, the time, and the answers
/// under them. When the system's height is tight the words give way (the message to one line, then
/// the headline), never a button.
struct CountdownExpandedView: View {
    let record: CountdownActivityRecord?
    let accountTag: String?
    let state: CountdownActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                CountdownRing(record: record, accountTag: accountTag, state: state, onIsland: true, size: .expanded)
                CountdownTitle(record: record, onIsland: true, answerable: state.z != 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                CountdownTime(record: record, state: state, onIsland: true, style: .expanded)
                    .layoutPriority(1)
            }
            .accessibilityElement(children: .combine)
            if let record, record.canAnswer, state.z != 1 {
                CountdownButtons(record: record, accountTag: accountTag, state: state, onIsland: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(2)
            }
        }
        .padding(.horizontal, 4)
    }
}

struct CountdownLook: Sendable {
    var icon: CountdownCardIcon = .dawn
    var stale = false
}

extension EnvironmentValues {
    @Entry var countdownLook = CountdownLook()
    /// The answer is held (tapped, waiting): its emoji is a little larger.
    @Entry var countdownAnswerHeld = false
}

/// The card's colors, from `CountdownCardStyle` and the icon's `CountdownCardTheme`. The island is
/// always black, so it takes the night forms in either appearance.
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

    static func ground(onIsland: Bool, dark: Bool) -> CountdownCardGround {
        onIsland ? .island : (dark ? .night : .day)
    }

    /// The icon's colors where this view sits.
    static func theme(_ look: CountdownLook, onIsland: Bool, dark: Bool) -> CountdownCardColors {
        CountdownCardTheme.colors(look.icon, on: ground(onIsland: onIsland, dark: dark))
    }

    /// Stops as colors, the muted form when `muted`: for graphics only, never text, which keeps its AA
    /// ratio in every state.
    static func stops(_ hexes: [UInt32], muted: Bool, onIsland: Bool, dark: Bool, mix: Double = CountdownCardTheme.mutedMix) -> [Color] {
        let ground = ground(onIsland: onIsland, dark: dark)
        return hexes.map { color(muted ? CountdownCardTheme.muted($0, on: ground, mix: mix) : $0) }
    }

    static func one(_ hex: UInt32, muted: Bool, onIsland: Bool, dark: Bool) -> Color {
        stops([hex], muted: muted, onIsland: onIsland, dark: dark)[0]
    }

    /// The ring's stops, muted no further than 3:1 on the ground: the minimal island shows the ring
    /// alone, so it still carries the time.
    static func ringStops(_ hexes: [UInt32], muted: Bool, onIsland: Bool, dark: Bool) -> [Color] {
        let ground = ground(onIsland: onIsland, dark: dark)
        return hexes.map { color(muted ? CountdownCardTheme.mutedGraphic($0, on: ground) : $0) }
    }
}

struct CountdownLockView: View {
    let record: CountdownActivityRecord?
    let accountTag: String?
    let state: CountdownActivityAttributes.ContentState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.countdownLook) private var look
    @Environment(\.accessibilityReduceTransparency) private var solidGround

    var body: some View {
        let dark = scheme == .dark
        let outline = CountdownColors.stops(
            CountdownColors.theme(look, onIsland: false, dark: dark).outline, muted: dimmed || look.stale, onIsland: false, dark: dark,
            mix: CountdownCardTheme.mutedOutlineMix
        )
        VStack(alignment: .leading, spacing: 12) {
            // One VoiceOver element; the answers follow as their own buttons.
            HStack(alignment: .center, spacing: 12) {
                CountdownRing(record: record, accountTag: accountTag, state: state, onIsland: false, size: .lock)
                CountdownTitle(record: record, onIsland: false, answerable: state.z != 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // The system's timer text otherwise reaches for all the room it can.
                CountdownTime(record: record, state: state, onIsland: false, style: .lock)
                    .layoutPriority(1)
            }
            .accessibilityElement(children: .combine)
            if let record, record.canAnswer, state.z != 1 {
                CountdownButtons(record: record, accountTag: accountTag, state: state, onIsland: false)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(2)
            }
        }
        .padding(16)
        // The address bar's focus rim on the shape the system gives the card
        // (`ContainerRelativeShape`), drawn inside it.
        .overlay {
            ContainerRelativeShape()
                .strokeBorder(LinearGradient(colors: outline, startPoint: .leading, endPoint: .trailing), lineWidth: CountdownCardStyle.outlineLine)
                .accessibilityHidden(true)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        // Reduce Transparency: the card's ground stays solid when dimmed too.
        .activityBackgroundTint(CountdownColors.paper(dark: dark).opacity(dimmed && !solidGround ? 0.7 : 1))
        .activitySystemActionForegroundColor(CountdownColors.ink(onIsland: false, dark: dark))
    }
}

/// Who and what: the sender's name ("You" on one's own) with the group's name when both fit; the
/// message under it; on one's own, who is in, when somebody is. Under Show Previews When Unlocked
/// every line is private. Without the words, only what is true of every card.
struct CountdownTitle: View {
    let record: CountdownActivityRecord?
    let onIsland: Bool
    /// The card can still be answered now (not at "Now"): the first-time headline needs it.
    var answerable = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let ink = CountdownColors.ink(onIsland: onIsland, dark: scheme == .dark)
        // Reduce Transparency and Increase Contrast: the second lines in full ink.
        let quiet = solid || contrast == .increased
        let sensitive = record?.face?.sensitive ?? false
        // Read once a draw: it opens the App Group file.
        let intro = self.intro
        VStack(alignment: .leading, spacing: 1) {
            Text(headline(intro: intro))
                .font(.headline)
                .foregroundStyle(ink)
                .lineLimit(intro && !typeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.85)
                .privacySensitive(sensitive)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(ink.opacity(quiet ? 1 : (dimmed ? 0.65 : 0.75)))
                    // One line at the accessibility sizes, to stay under the Lock Screen's 160 pt with
                    // the answers, and while the first-time headline may take two.
                    .lineLimit(typeSize.isAccessibilitySize || intro ? 1 : 2)
                    .truncationMode(.tail)
                    .privacySensitive(sensitive)
            }
            if let going {
                Text(going)
                    .font(.caption)
                    .foregroundStyle(ink.opacity(quiet ? 1 : (dimmed ? 0.55 : 0.65)))
                    .lineLimit(1)
                    .privacySensitive(sensitive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dynamicTypeSize(...(onIsland ? DynamicTypeSize.xxLarge : DynamicTypeSize.accessibility2))
    }

    /// The sender or "You"; without the words "Countdown", or "Your countdown", which is not private.
    private func headline(intro: Bool) -> String {
        guard let record else { return String(localized: "Countdown") }
        if intro, let sender = record.sender {
            let first = sender.split(separator: " ").first.map(String.init) ?? sender
            return String(localized: "\(first) started a countdown", comment: "Card headline, first time only")
        }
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

    /// The first countdown this account can answer: the headline says who started it, in words, until
    /// the account has had the moment (`CountdownIntroFile`) or answers.
    private var intro: Bool {
        guard answerable, let record, record.face != nil, !record.isMine, record.canAnswer, record.answer == nil,
              let sender = record.sender, !sender.isEmpty else { return false }
        return !CountdownIntroFile.isTaught(record.accountTag)
    }

    private var message: String? {
        guard record?.face != nil, let words = record?.cardLabel, !words.isEmpty else { return nil }
        return words
    }

    /// On one's own countdown, who is in; nothing while nobody is.
    private var going: String? {
        guard let record, record.face != nil, record.isMine, !record.goingNames.isEmpty else { return nil }
        return String(localized: "\(record.goingNames.joined(separator: ", ")) in", comment: "The names of the people coming")
    }
}

/// The time left, counted by the system with no update; "Now" from zero (when Plain or the server
/// said so, or once the wall-clock end passed at a redraw). Converts server-time `e` using
/// `record?.offset`; never reads `w`.
struct CountdownTime: View {
    enum Style { case lock, expanded, compact }

    let record: CountdownActivityRecord?
    let state: CountdownActivityAttributes.ContentState
    let onIsland: Bool
    let style: Style
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.countdownLook) private var look

    /// "Now" in the icon's fold, never muted (text keeps its AA ratio).
    private var nowColor: Color {
        let dark = scheme == .dark
        return CountdownColors.one(CountdownColors.theme(look, onIsland: onIsland, dark: dark).now, muted: false, onIsland: onIsland, dark: dark)
    }

    /// The island's time wears the icon's ring gradient, never muted: every stop reads 4.5:1 on black.
    private var islandStops: [Color] {
        CountdownColors.stops(CountdownColors.theme(look, onIsland: true, dark: true).ring, muted: false, onIsland: true, dark: true)
    }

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
                Text(String(localized: "Now")).foregroundStyle(nowColor)
            } else if style == .lock {
                // A hidden template of the widest time it can show now ("0:00:00" from an hour,
                // "00:00" below), monospaced, so the timer text never takes more.
                Text(verbatim: end.timeIntervalSince(now) >= 3600 ? "0:00:00" : "00:00")
                    .hidden()
                    .overlay(alignment: .trailing) {
                        Text(timerInterval: now...end, countsDown: true).foregroundStyle(ink)
                    }
            } else if style == .expanded {
                // The expanded island: always the longest form's width, so every card's time has the
                // same size and none is cut; the words take what is left.
                Text(verbatim: "0:00:00")
                    .hidden()
                    .overlay(alignment: .trailing) {
                        Text(timerInterval: now...end, countsDown: true).foregroundStyle(ink)
                    }
            } else {
                if style == .compact {
                    CountdownGradientTime(end: end, now: now, showsHours: true, centered: false, stops: islandStops)
                } else {
                    Text(timerInterval: now...end, countsDown: true).foregroundStyle(ink)
                }
            }
        }
        .font(font)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(style == .compact ? 0.5 : (style == .expanded ? 1 : 0.7))
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: maxWidth, alignment: .trailing)
    }

    /// A narrow island: minutes and seconds only, "64:56" up to "240:00". The system's timer text
    /// always carries seconds and cannot switch format by itself, so an hours form would need redraws.
    private var narrow: some View {
        let now = Date()
        let end = state.wallEnd(for: record)
        // Drawn large and scaled down to the column, so it is whole at every length. The scale holds
        // while the system ticks it; a redraw at another digit count may land on another size.
        return Group {
            if state.z == 1 || end <= now {
                Text(String(localized: "Now")).foregroundStyle(nowColor)
            } else {
                CountdownGradientTime(end: end, now: now, showsHours: false, centered: true, stops: islandStops)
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

    /// Sized for the widest time it can show, so the island never changes width as the digits move.
    private var maxWidth: CGFloat? {
        switch style {
        case .compact: limited ? 40 : 56
        case .expanded, .lock: nil
        }
    }
}

/// The island's time in the icon's gradient, ticking. A gradient STYLE on a timer text makes iOS
/// draw it as a still picture, so the gradient is laid under and masked BY the timer text, which
/// keeps ticking. It is sized by a hidden template of the time shown now, so it spans exactly the
/// digits. The only place a timer text masks anything
/// (`CountdownCardThemeTests.noTimerTextTakesAGradient`).
struct CountdownGradientTime: View {
    let end: Date
    let now: Date
    let showsHours: Bool
    /// The narrow island centres on the ring's axis; the compact island keeps the time at its trailing
    /// edge. A card drawn at 10:0x that ticks to 9:5x keeps its digits there.
    let centered: Bool
    let stops: [Color]

    var body: some View {
        Text(verbatim: CountdownCardTheme.timeTemplate(seconds: end.timeIntervalSince(now), showsHours: showsHours))
            .hidden()
            .overlay {
                LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing)
                    .mask(alignment: centered ? .center : .trailing) {
                        Text(timerInterval: now...end, countsDown: true, showsHours: showsHours)
                            .multilineTextAlignment(centered ? .center : .trailing)
                    }
            }
            .accessibilityRepresentation {
                Text(timerInterval: now...end, countsDown: true, showsHours: showsHours)
            }
    }
}

/// The ring: the share of the span gone, drawn by the system as time passes; full, in the icon's
/// Now color, at Now. Inside it, the sender's photo (one's own on one's own countdown) or their
/// initial on their wash. Without the words, the ring alone. Converts server-time `e` using
/// `record?.offset`; never reads `w`.
struct CountdownRing: View {
    enum Size { case lock, expanded, compact }

    let record: CountdownActivityRecord?
    let accountTag: String?
    let state: CountdownActivityAttributes.ContentState
    let onIsland: Bool
    let size: Size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.countdownLook) private var look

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
        let start = state.ringStart(for: record)
        let dark = scheme == .dark
        let theme = CountdownColors.theme(look, onIsland: onIsland, dark: dark)
        // A stale or dimmed card's ring steps back; not under Increase Contrast.
        let muted = (dimmed || look.stale) && contrast != .increased
        // Increase Contrast: the ring in the chosen answer's stops, 4.5:1 or more on the ground.
        let stops = CountdownColors.ringStops(contrast == .increased ? theme.chosen : theme.ring, muted: muted, onIsland: onIsland, dark: dark)
        let ink = CountdownColors.ink(onIsland: onIsland, dark: dark)
        ZStack {
            if state.z == 1 || end <= Date() || start >= end {
                Circle()
                    .strokeBorder(CountdownColors.ringStops([theme.now], muted: muted, onIsland: onIsland, dark: dark)[0], lineWidth: line)
            } else {
                Circle().strokeBorder(ink.opacity(0.12), lineWidth: line)
                // The system draws the share as time passes; its shape cuts the gradient.
                AngularGradient(colors: stops + [stops[0]], center: .center, startAngle: .degrees(-90), endAngle: .degrees(270))
                    .mask {
                        ProgressView(timerInterval: start...end, countsDown: true) { EmptyView() } currentValueLabel: { EmptyView() }
                            .progressViewStyle(.circular)
                            .tint(.white)
                    }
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
/// initial on their wash. Private under Show Previews When Unlocked.
struct CountdownFace: View {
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

struct CountdownButtons: View {
    let record: CountdownActivityRecord
    let accountTag: String?
    var state: CountdownActivityAttributes.ContentState?
    let onIsland: Bool

    var body: some View {
        HStack(spacing: 8) {
            ForEach(CountdownCardAnswer.all, id: \.wire) { answer in button(answer) }
        }
        .dynamicTypeSize(...(onIsland ? DynamicTypeSize.xxLarge : DynamicTypeSize.accessibility1))
        // VoiceOver: one group, "Answer to Ana's countdown".
        .accessibilityElement(children: .contain)
        .accessibilityLabel(groupLabel)
    }

    private var groupLabel: String {
        // A private card never says whose countdown it is, even to VoiceOver: its name is shown only
        // through the redacting views.
        let first = record.face?.sensitive == false ? (record.sender?.split(separator: " ").first.map(String.init) ?? "") : ""
        return first.isEmpty
            ? String(localized: "Answer to the countdown", comment: "es: Respuesta a la cuenta atrás")
            : String(localized: "Answer to \(first)'s countdown", comment: "es: Respuesta a la cuenta atrás de <nombre>")
    }

    private func button(_ answer: CountdownCardAnswer) -> some View {
        let look = CountdownCardPending.look(of: answer.wire, chosen: record.answer, pending: state?.p, failed: state?.f)
        // A toggle: iOS draws its new state at once, before the intent reaches Plain, so the tapped
        // answer shows as waiting from the tap. Plain's own redraw then calms the others.
        return Toggle(isOn: look == .pending, intent: CountdownAnswerIntent(key: record.key, answer: answer.wire, accountTag: accountTag, duringWait: state?.p != nil)) {
            HStack(spacing: 5) {
                // The reaction it makes on the message, never spoken. A refused answer shows the failed
                // mark in its place for a moment.
                Group {
                    if look == .failed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(CountdownColors.color(CountdownCardStyle.coral))
                            .transition(.opacity)
                    } else {
                        CountdownAnswerEmoji(emoji: answer.emoji)
                    }
                }
                .accessibilityHidden(true)
                Text(answer.title)
            }
        }
        .toggleStyle(CountdownAnswerToggleStyle(look: look, since: state?.t, onIsland: onIsland))
        .accessibilityLabel(answer.title)
        // Spoken as a button: the toggle is only how the tap shows at once.
        .accessibilityRemoveTraits(.isToggle)
        .accessibilityAddTraits(look == .chosen || look == .pending ? [.isButton, .isSelected] : .isButton)
    }
}

/// The card's three answers: "👍 I'm in", "⏳ Late", "👎 Can't", with the emoji the answer's reaction
/// on the message has. The wire values are the intent's.
struct CountdownCardAnswer {
    let wire: String
    let emoji: String
    let title: String

    static let all = [
        CountdownCardAnswer(wire: "in", emoji: "👍", title: String(localized: "I'm in", comment: "Countdown answer button")),
        CountdownCardAnswer(wire: "late", emoji: "⏳", title: String(localized: "Late", comment: "Countdown answer button")),
        CountdownCardAnswer(wire: "out", emoji: "👎", title: String(localized: "Can't", comment: "Countdown answer button")),
    ]
}

/// An answer as a toggle: on is "tapped, waiting" (drawn by iOS at the tap, then by Plain's `p`).
struct CountdownAnswerToggleStyle: ToggleStyle {
    let look: CountdownCardChipLook
    var since: Double?
    let onIsland: Bool

    func makeBody(configuration: Configuration) -> some View {
        // Plain's own wait wins over the toggle's: a second tap while one waits (Plain ignores it)
        // never changes which answer looks waiting.
        let shown: CountdownCardChipLook = switch look {
        case .pending, .calm: look
        default: configuration.isOn ? .pending : look
        }
        Button { configuration.isOn.toggle() } label: {
            configuration.label.environment(\.countdownAnswerHeld, shown == .pending)
        }
        .buttonStyle(CountdownCapsuleStyle(look: shown, since: since, onIsland: onIsland))
    }
}

/// An answer capsule. At touch-down it sinks and its fill deepens at once, before the slower change
/// to the chosen fill. 36 pt tall, at least 44 pt to the finger.
struct CountdownCapsuleStyle: ButtonStyle {
    /// Chosen, open, quiet (another is chosen: an outline, still one tap), waiting, calm (another
    /// waits) or refused.
    let look: CountdownCardChipLook
    /// When a waiting answer was tapped: its bar fills from here.
    var since: Double?
    let onIsland: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.countdownLook) private var cardLook

    private var chosen: Bool { look == .chosen }
    private var quiet: Bool { look == .quiet || look == .calm || look == .failed }

    func makeBody(configuration: Configuration) -> some View {
        let dark = onIsland || scheme == .dark
        let ink = CountdownColors.ink(onIsland: onIsland, dark: dark)
        let theme = CountdownColors.theme(cardLook, onIsland: onIsland, dark: dark)
        // A waiting answer keeps the press's deeper fill while Plain works.
        let pressed = configuration.isPressed || look == .pending
        let coral = CountdownColors.color(CountdownCardStyle.coral)
        let stops = CountdownColors.stops(theme.chosen, muted: dimmed, onIsland: onIsland, dark: dark)
        let fill: AnyShapeStyle = chosen
            ? AnyShapeStyle(LinearGradient(
                // Never muted: its words stay 4.5:1 on it.
                colors: CountdownColors.stops(theme.chosen, muted: false, onIsland: onIsland, dark: dark),
                startPoint: .leading, endPoint: .trailing
            ))
            // Refused: a Coral wash under the Coral mark and edge.
            : look == .failed && !dimmed ? AnyShapeStyle(coral.opacity(0.22))
            // Held: a wash of the chosen gradient under a full-strength edge, so it reads as "in
            // progress", never as the solid chosen fill.
            : look == .pending && !dimmed ? AnyShapeStyle(LinearGradient(
                colors: stops.map { $0.opacity(CountdownCardStyle.heldWash) },
                startPoint: .leading, endPoint: .trailing
            ))
            : AnyShapeStyle(ink.opacity(dimmed || (quiet && !pressed) ? 0 : (pressed ? 0.24 : 0.1)))
        configuration.label
            .font(.subheadline.weight(look == .pending ? .bold : .semibold))
            // The gradient's own text color: 4.5:1 or more on every stop.
            .foregroundStyle(chosen ? CountdownColors.color(theme.chosenText) : ink.opacity(quiet && look != .calm ? 0.78 : 1))
            // Calm (another answer waits): the whole answer steps back, its emoji too.
            .opacity(look == .calm ? CountdownCardStyle.calmOpacity : 1)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 36)
            // Pressed, the chosen fill deepens away from its words (darker under paper text, lighter
            // under ink), so they only gain contrast.
            .background {
                ZStack {
                    Capsule().fill(fill)
                    if chosen, pressed { Capsule().fill(dark ? Color.white.opacity(0.2) : Color.black.opacity(0.18)) }
                }
            }
            .overlay(dimmed || quiet ? Capsule().strokeBorder(edge(ink: ink), lineWidth: look == .failed ? 1.5 : 1) : nil)
            .overlay(look == .pending && !dimmed
                ? Capsule().strokeBorder(LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing), lineWidth: 1.5)
                : nil)
            // Waiting: a thin bar fills along the capsule's foot by itself. A date-relative progress
            // view is the one thing besides timer text that moves on a Live Activity with no update.
            // Only Plain's own wait has one: the toggle's instant "on" has no start to fill from.
            .overlay(alignment: .bottom) {
                if look == .pending, since != nil {
                    ProgressView(timerInterval: CountdownCardPending.barInterval(since: since), countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                    .progressViewStyle(.linear)
                    .tint(stops.last ?? ink)
                    .labelsHidden()
                    .padding(.horizontal, 14)
                    .padding(.bottom, 3)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }
            .contentShape(Capsule().inset(by: -4))
            .scaleEffect(pressed ? CountdownCardStyle.pressScale : 1)
            .animation(.easeOut(duration: CountdownCardStyle.pressSeconds), value: pressed)
    }

    /// Coral on a refused answer, else the ink's quiet edge.
    private func edge(ink: Color) -> Color {
        if look == .failed { return CountdownColors.color(CountdownCardStyle.coral) }
        return ink.opacity(dimmed ? 0.4 : (look == .calm ? 0.16 : 0.26))
    }
}

/// An answer's emoji: a little larger while the answer is held.
struct CountdownAnswerEmoji: View {
    let emoji: String
    @Environment(\.countdownAnswerHeld) private var held

    var body: some View {
        Text(emoji)
            .scaleEffect(held ? CountdownCardStyle.heldEmojiScale : 1)
            .transition(.opacity)
    }
}
