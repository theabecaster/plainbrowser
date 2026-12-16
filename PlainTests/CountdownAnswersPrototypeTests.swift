#if DEBUG
import DesignSystem
@testable import FeatureUI
import PlainShared
import SwiftUI
import XCTest

/// THROWAWAY design prototype (lane countdown-answers-clear, phase 1): three directions for the
/// countdown's answer buttons, drawn with Plain's real fonts (`ChatMetrics`), colors (`Palette`,
/// `CountdownColors`) and the card's real ring, title and time views. Not product code; it goes
/// before the lane builds anything. Pictures only, on request (`PLAIN_CAPTURE=1`).
@MainActor
final class CountdownAnswersPrototypeTests: XCTestCase {
    func testDirections() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        for dir in Proto.Dir.allCases {
            for row in Proto.rows(for: dir) {
                try shoot(row.view, name: "proto-\(dir.rawValue)-\(row.name)")
            }
        }
    }

    private func shoot(_ view: some View, name: String) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage, name)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
enum Proto {
    enum Dir: String, CaseIterable { case today, words, symbols, emoji }
    enum St: String, CaseIterable { case open, first, pressed, mine, others, changed, ended }
    enum Lang { case en, es }

    struct Opts {
        var dark = false
        var lang = Lang.en
        var size = UIContentSizeCategory.large
        var width: CGFloat = 402
        var sender = "Ana Reyes"
        var message = "Squads in 10, bring snacks"
    }

    struct Row { var name: String; var view: AnyView }

    static func label(_ st: St) -> String {
        switch st {
        case .open: "Unanswered"
        case .first: "First time"
        case .pressed: "Pressed"
        case .mine: "Answered by me"
        case .others: "Others answered before me"
        case .changed: "Changed my mind (In to Late)"
        case .ended: "Ended"
        }
    }

    static func rows(for dir: Dir) -> [Row] {
        var rows: [Row] = []
        let states: [St] = dir == .today ? [.open, .pressed, .mine, .others, .changed, .ended] : St.allCases
        // One picture per cell (a row of seven at 3x passes the renderer's 8192 px limit); the
        // sheets are put together afterwards with their labels.
        for st in states {
            for dark in [false, true] {
                rows.append(Row(name: "chat-\(dark ? "dark" : "light")-\(st.rawValue)", view: AnyView(
                    ChatCell(dir: dir, st: st, o: Opts(dark: dark)).frame(width: 402, height: 330, alignment: .top)
                )))
                rows.append(Row(name: "card-\(dark ? "dark" : "light")-\(st.rawValue)", view: AnyView(
                    CardCell(dir: dir, st: st, dark: dark, island: false, o: Opts(dark: dark)).frame(width: 402, height: 190, alignment: .top)
                )))
            }
            rows.append(Row(name: "island-\(st.rawValue)", view: AnyView(
                CardCell(dir: dir, st: st, dark: true, island: true, o: Opts(dark: true)).frame(width: 402, height: 190, alignment: .top)
            )))
        }
        // Stress: Spanish, the largest text, the Duo's outer screen, a long name.
        let ax = UIContentSizeCategory.accessibilityExtraLarge
        let es = Opts(lang: .es)
        var big = Opts(); big.size = ax
        var duo = Opts(); duo.width = 466
        var long = Opts(); long.sender = "Maximiliano Fernández-Okafor"; long.message = "Leaving for the airport in 20, last call for rides"
        var esFirst = es; esFirst.sender = "Maximiliano Fernández-Okafor"
        let firstOrOpen: St = dir == .today ? .open : .first
        let stress: [(String, Opts, St, CGFloat)] = [
            ("Spanish", es, .open, 402),
            ("Spanish, first time, long name", esFirst, firstOrOpen, 402),
            ("Text AX3", big, .open, 402),
            ("Text AX3, answered", big, .mine, 402),
            ("Duo outer (466 pt)", duo, firstOrOpen, 466),
            ("Long name and message", long, firstOrOpen, 402),
        ]
        rows.append(Row(name: "stress-chat", view: AnyView(
            HStack(alignment: .top, spacing: 24) {
                ForEach(Array(stress.enumerated()), id: \.offset) { _, s in
                    VStack(alignment: .leading, spacing: 8) {
                        caption(s.0)
                        ChatCell(dir: dir, st: s.2, o: s.1).frame(width: s.3, height: 620, alignment: .top)
                    }
                }
            }
            .padding(24).background(Color(white: 0.86))
        )))
        var cardEs = Opts(lang: .es); cardEs.sender = "Maximiliano Fernández-Okafor"
        var cardBig = Opts(); cardBig.size = .accessibilityMedium
        let cards: [(String, Opts, St, Bool)] = [
            ("Card, Spanish, long name", cardEs, firstOrOpen, false),
            ("Card, Spanish, answered", cardEs, .mine, false),
            ("Card, text AX1", cardBig, .open, false),
            ("Island, Spanish", cardEs, .open, true),
        ]
        rows.append(Row(name: "stress-card", view: AnyView(
            HStack(alignment: .top, spacing: 24) {
                ForEach(Array(cards.enumerated()), id: \.offset) { _, s in
                    VStack(alignment: .leading, spacing: 8) {
                        caption(s.0)
                        CardCell(dir: dir, st: s.2, dark: s.3, island: s.3, o: s.1).frame(width: 402, height: 230, alignment: .top)
                    }
                }
            }
            .padding(24).background(Color(white: 0.86))
        )))
        return rows
    }

    static func caption(_ s: String) -> some View {
        Text(s).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(white: 0.2))
    }

    static func strip(dir: Dir, title: String, states: [St], dark: Bool, cell: @escaping (St) -> AnyView) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 17, weight: .bold)).foregroundStyle(Color(white: 0.15))
            HStack(alignment: .top, spacing: 16) {
                ForEach(states, id: \.self) { st in
                    VStack(alignment: .leading, spacing: 6) {
                        caption(label(st))
                        cell(st).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .padding(20)
        .background(Color(white: 0.86))
    }

    // MARK: Words

    static func words(_ dir: Dir, _ lang: Lang) -> [String] {
        switch (dir, lang) {
        case (.today, .en): ["In", "Late", "Can't"]
        case (.today, .es): ["Voy", "Tarde", "No puedo"]
        case (.words, .en): ["I'm in", "Running late", "Can't make it"]
        case (.words, .es): ["Voy", "Llego tarde", "No puedo"]
        case (.symbols, .en), (.emoji, .en): ["I'm in", "Late", "Can't"]
        case (.symbols, .es), (.emoji, .es): ["Voy", "Tarde", "No puedo"]
        }
    }

    static let emoji = ["👍", "⏳", "👎"]
    static let symbols = ["checkmark", "clock", "xmark"]

    static func intro(_ name: String, _ lang: Lang) -> String {
        let first = name.split(separator: " ").first.map(String.init) ?? name
        return lang == .en ? "\(first) started a countdown. Tap one to answer." : "\(first) inició una cuenta atrás. Toca una para responder."
    }

    /// Which answer is mine in a state (0 in, 1 late, 2 can't).
    static func chosen(_ st: St) -> Int? {
        switch st {
        case .mine: 0
        case .changed: 1
        default: nil
        }
    }

    /// The reaction pill (answers-as-reactions): everyone's answers as the message's reactions.
    static func pill(_ st: St) -> String? {
        switch st {
        case .others: "👍 2  ⏳"
        case .mine: "👍 3  ⏳"
        case .changed: "👍 2  ⏳ 2"
        case .ended: "👍 3  ⏳"
        default: nil
        }
    }

    static func hex(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func ui(_ c: UIColor, _ dark: Bool) -> Color {
        Color(uiColor: c.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light)))
    }
}

// MARK: - Chat

@MainActor
struct ChatCell: View {
    let dir: Proto.Dir
    let st: Proto.St
    let o: Proto.Opts

    private var traits: UITraitCollection {
        UITraitCollection(traitsFrom: [UITraitCollection(preferredContentSizeCategory: o.size), UITraitCollection(userInterfaceStyle: o.dark ? .dark : .light)])
    }
    private func f(_ s: UIFont.TextStyle, _ w: UIFont.Weight = .regular) -> Font { Font(ChatMetrics.font(s, weight: w, traits: traits)) }
    private func c(_ u: UIColor) -> Color { Proto.ui(u, o.dark) }

    var body: some View {
        let ink = c(Palette.ink)
        let avatar: CGFloat = 32
        VStack(alignment: .leading, spacing: 0) {
            Text(o.sender).font(f(.caption1)).foregroundStyle(c(Palette.inkSecondary))
                .padding(.leading, 16 + avatar + 8 + 12).padding(.bottom, 3)
            // The avatar sits by the bubble's foot, as in the chat; the answers start under the bubble.
            VStack(alignment: .leading, spacing: 0) {
                bubble
                    .overlay(alignment: .bottomLeading) {
                        ZStack {
                            Circle().fill(c(Palette.avatarWashes[1]))
                            Text(String(o.sender.prefix(1))).font(.system(size: avatar * 0.46, weight: .semibold, design: .serif)).foregroundStyle(ink)
                        }
                        .frame(width: avatar, height: avatar)
                        .offset(x: -(avatar + 8), y: Proto.pill(st) != nil && dir != .today ? -20 : -2)
                    }
                if dir != .symbols, st != .ended { below.padding(.top, Proto.pill(st) == nil ? 8 : 4) }
                if dir == .today, st == .others || st == .changed || st == .mine { todayAnswers.padding(.top, st == .others ? 10 : 6) }
            }
            .padding(.leading, avatar + 8)
            .padding(.leading, 16)
        }
        .padding(.top, 18)
        .frame(width: o.width, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(c(Palette.background))
        .environment(\.colorScheme, o.dark ? .dark : .light)
    }

    private var room: CGFloat { o.width - 16 - 32 - 8 - 16 }

    // The bubble: message, then the ring and time (or the record when ended). Direction B
    // carries its answers inside, under a hairline.
    private var bubble: some View {
        let ink = c(Palette.ink)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(o.message).font(f(.body)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
                if st == .ended {
                    Text(o.lang == .en ? "Ended 9:20 PM · Leo, Mia, you in" : "Terminó 21:20 · Leo, Mia, tú vais").font(f(.subheadline)).foregroundStyle(c(Palette.inkSecondary))
                } else {
                    HStack(spacing: 6) {
                        ring
                        Text("7:12").font(f(.body, .semibold).monospacedDigit()).foregroundStyle(ink)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            if dir == .symbols, st != .ended {
                if st == .first {
                    introLine.padding(.horizontal, 14).padding(.bottom, 8)
                }
                Rectangle().fill(c(Palette.paperHairline)).frame(height: 0.5)
                SymbolTray(st: st, words: Proto.words(dir, o.lang), font: f(.footnote, .semibold), dark: o.dark, big: o.size.isAccessibilityCategory)
            }
        }
        .frame(minWidth: dir == .symbols && st != .ended ? min(room, 290) : nil, alignment: .leading)
        .background(c(Palette.paperCard))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(c(Palette.paperHairline), lineWidth: 0.5))
        .frame(maxWidth: room, alignment: .leading)
        .overlay(alignment: .bottomTrailing) {
            if let p = Proto.pill(st), dir != .today {
                Text(p).font(f(.footnote, .medium)).foregroundStyle(ink)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(c(Palette.paperCard)))
                    .overlay(Capsule().strokeBorder(c(Palette.paperHairline), lineWidth: 0.5))
                    .offset(x: 6, y: 20)
            }
        }
        .padding(.bottom, Proto.pill(st) != nil && dir != .today ? 18 : 0)
    }

    private var ring: some View {
        let ink = c(Palette.ink)
        return ZStack {
            Circle().stroke(ink.opacity(0.18), lineWidth: 2.5)
            Circle().trim(from: 0, to: 0.72).stroke(ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
        }
        .frame(width: 17, height: 17)
    }

    private var introLine: some View {
        Text(Proto.intro(o.sender, o.lang)).font(f(.footnote)).foregroundStyle(c(Palette.inkSecondary))
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var below: some View {
        let words = Proto.words(dir, o.lang)
        VStack(alignment: .leading, spacing: 8) {
            if st == .first { introLine.frame(maxWidth: room, alignment: .leading) }
            switch dir {
            case .today:
                if st == .open || st == .pressed || st == .others {
                    HStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { i in
                            Text(words[i]).font(f(.caption1, .semibold)).foregroundStyle(c(Palette.ink))
                                .padding(.horizontal, 12).frame(minHeight: 30)
                                .background(Capsule().fill(c(Palette.paperCard)))
                                .overlay(Capsule().strokeBorder(c(Palette.paperHairline), lineWidth: 0.5))
                                .scaleEffect(st == .pressed && i == 0 ? 0.94 : 1)
                        }
                    }
                }
            case .words, .emoji:
                ChoiceRow(dir: dir, st: st, words: words, font: f(.subheadline, .semibold), dark: o.dark, room: room)
            case .symbols:
                EmptyView()
            }
        }
    }

    // Today's group answers row (b84): the same words as the buttons, then faces.
    private var todayAnswers: some View {
        HStack(spacing: 4) {
            Text(Proto.words(.today, o.lang)[0]).font(f(.caption1, .semibold)).foregroundStyle(c(Palette.inkSecondary))
            face("A", 1); face("L", 2)
            Text(Proto.words(.today, o.lang)[1]).font(f(.caption1, .semibold)).foregroundStyle(c(Palette.inkSecondary)).padding(.leading, 8)
            face("S", 0)
        }
    }

    private func face(_ s: String, _ wash: Int) -> some View {
        ZStack {
            Circle().fill(c(Palette.avatarWashes[wash]))
            Text(s).font(.system(size: 9, weight: .semibold, design: .serif)).foregroundStyle(c(Palette.ink))
        }.frame(width: 18, height: 18)
    }
}

/// Directions A (words) and C (emoji): three buttons under the bubble, in a row that wraps to a
/// column when it does not fit.
struct ChoiceRow: View {
    let dir: Proto.Dir
    let st: Proto.St
    let words: [String]
    let font: Font
    let dark: Bool
    let room: CGFloat

    private func c(_ u: UIColor) -> Color { Proto.ui(u, dark) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons(stretch: false) }
            VStack(alignment: .leading, spacing: 8) { buttons(stretch: true) }.frame(width: room)
        }
        .frame(maxWidth: room, alignment: .leading)
    }

    @ViewBuilder private func buttons(stretch: Bool) -> some View {
        ForEach(0..<3, id: \.self) { i in
            button(i).frame(maxWidth: stretch ? .infinity : nil)
        }
    }

    private func button(_ i: Int) -> some View {
        let chosen = Proto.chosen(st)
        let isChosen = chosen == i
        let other = chosen != nil && !isChosen
        let primary = dir == .words && i == 0 && chosen == nil
        let pressed = st == .pressed && i == 0
        let accentText = Color(uiColor: dark ? Proto.hex(0xB3CEFF) : Proto.hex(0x1A52D0))
        let accentFill = Color(uiColor: dark ? Proto.hex(0x8DB6FF) : Palette.accentFill)
        let ink = c(Palette.ink)
        let fg: Color = isChosen ? (dark ? Color(uiColor: Proto.hex(0x0A2133)) : .white) : (other ? c(Palette.inkSecondary) : (primary ? accentText : ink))
        let fill: Color
        if isChosen { fill = accentFill }
        else if other { fill = .clear }
        else if primary { fill = accentFill.opacity(pressed ? 0.3 : (dark ? 0.22 : 0.14)) }
        else if dir == .emoji { fill = c(Palette.paperCard) }
        else { fill = ink.opacity(pressed ? 0.16 : (dark ? 0.1 : 0.07)) }
        let edge: Color = other ? c(Palette.paperHairline) : (dir == .emoji && !isChosen ? ink.opacity(dark ? 0.24 : 0.16) : .clear)
        return HStack(spacing: 6) {
            if dir == .emoji { Text(Proto.emoji[i]).font(font) }
            Text(words[i]).font(font).foregroundStyle(fg).lineLimit(1)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 38)
        .background(Capsule().fill(fill))
        .overlay(Capsule().strokeBorder(edge, lineWidth: 1))
        .shadow(color: dir == .emoji && !other && !isChosen ? Color.black.opacity(dark ? 0.3 : 0.08) : .clear, radius: 1.5, y: 1)
        .scaleEffect(pressed ? 0.94 : 1)
        .overlay {
            // First time: one sweep of light across the buttons as the countdown arrives
            // (frozen here half way across).
            if st == .first, i == 0 {
                Capsule().fill(LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: .white.opacity(dark ? 0.18 : 0.4), location: 0.5), .init(color: .clear, location: 0.65)], startPoint: .leading, endPoint: .trailing))
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Direction B (symbols): the answers inside the bubble, three equal parts under a hairline.
struct SymbolTray: View {
    let st: Proto.St
    let words: [String]
    let font: Font
    let dark: Bool
    let big: Bool

    private func c(_ u: UIColor) -> Color { Proto.ui(u, dark) }

    var body: some View {
        let layout = big ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(0..<3, id: \.self) { i in
                if i > 0 {
                    if big { Rectangle().fill(c(Palette.paperHairline)).frame(height: 0.5) }
                    else { Rectangle().fill(c(Palette.paperHairline)).frame(width: 0.5) }
                }
                part(i)
            }
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func part(_ i: Int) -> some View {
        let chosen = Proto.chosen(st)
        let isChosen = chosen == i
        let other = chosen != nil && !isChosen
        let accentText = Color(uiColor: dark ? Proto.hex(0xB3CEFF) : Proto.hex(0x1A52D0))
        let accentFill = Color(uiColor: dark ? Proto.hex(0x8DB6FF) : Palette.accentFill)
        let ink = c(Palette.ink)
        let primary = i == 0 && chosen == nil
        let fg: Color = isChosen ? (dark ? Color(uiColor: Proto.hex(0x0A2133)) : .white) : (other ? c(Palette.inkSecondary) : (primary ? accentText : ink))
        let pressed = st == .pressed && i == 0
        let symbol = Proto.symbols[i] + (isChosen ? ".circle.fill" : "")
        let content = Group {
            Image(systemName: symbol).font(font.weight(.bold)).imageScale(.large)
            Text(words[i]).font(font).lineLimit(1).minimumScaleFactor(0.8)
        }
        return Group {
            if big {
                HStack(spacing: 10) { content }.frame(maxWidth: .infinity, minHeight: 50).padding(.horizontal, 14)
            } else {
                VStack(spacing: 3) { content }.frame(maxWidth: .infinity, minHeight: 54)
            }
        }
        .foregroundStyle(fg)
        .background(isChosen ? accentFill : (pressed ? ink.opacity(0.1) : (primary ? accentFill.opacity(dark ? 0.16 : 0.08) : .clear)))
        .overlay {
            if st == .first, i == 0 {
                LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: .white.opacity(dark ? 0.16 : 0.4), location: 0.5), .init(color: .clear, location: 0.65)], startPoint: .leading, endPoint: .trailing)
            }
        }
    }
}

// MARK: - Live Activity

@MainActor
struct CardCell: View {
    let dir: Proto.Dir
    let st: Proto.St
    let dark: Bool
    let island: Bool
    let o: Proto.Opts

    private var record: CountdownActivityRecord {
        let answer: String? = switch Proto.chosen(st) { case 0: "in"; case 1: "late"; default: nil }
        let first = String(o.sender.split(separator: " ").first ?? "")
        return CountdownActivityRecord(
            key: "proto", conversationID: "c", messageID: "m", label: o.message.count > 32 ? String(o.message.prefix(30)) + "…" : o.message,
            sender: first, start: Date().timeIntervalSince1970 - 120, canAnswer: true, answer: answer, rev: 1, accountTag: "proto",
            face: CountdownCardFace(photo: nil, initial: String(first.prefix(1)), wash: 1, group: nil, sensitive: false)
        )
    }

    private var state: CountdownActivityAttributes.ContentState {
        let now = Date().timeIntervalSince1970
        return st == .ended
            ? CountdownActivityAttributes.ContentState(e: now - 1, z: 1)
            : CountdownActivityAttributes.ContentState(e: now + 7 * 60 + 12, z: 0)
    }

    var body: some View {
        let look = CountdownLook(icon: .dawn, stale: false)
        let ground = island ? Color.black : CountdownColors.paper(dark: dark)
        Group {
            if dir == .today, !island {
                CountdownLockView(record: record, accountTag: "proto", state: state)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        CountdownRing(record: record, accountTag: "proto", state: state, onIsland: island, size: island ? .expanded : .lock)
                        if st == .first {
                            FirstTitle(sender: record.sender ?? "", message: record.label ?? "", lang: o.lang, island: island, dark: dark)
                        } else {
                            CountdownTitle(record: record, onIsland: island).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        CountdownTime(record: record, state: state, onIsland: island, style: island ? .expanded : .lock).layoutPriority(1)
                    }
                    if st != .ended {
                        CardChoices(dir: dir, st: st, words: Proto.words(dir, o.lang), island: island, dark: dark)
                    }
                }
                .padding(island ? 18 : 16)
                .overlay {
                    if !island {
                        let outline = CountdownColors.stops(CountdownColors.theme(look, onIsland: false, dark: dark).outline, muted: false, onIsland: false, dark: dark)
                        ContainerRelativeShape().strokeBorder(LinearGradient(colors: outline, startPoint: .leading, endPoint: .trailing), lineWidth: CountdownCardStyle.outlineLine)
                    }
                }
            }
        }
        .environment(\.countdownLook, look)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.dynamicTypeSize, DynamicTypeSize(o.size) ?? .large)
        .background(ground)
        .containerShape(RoundedRectangle(cornerRadius: island ? 44 : 24, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: island ? 44 : 24, style: .continuous))
        .frame(width: island ? 371 : 370)
        .padding(.horizontal, island ? 15 : 16).padding(.vertical, 12)
        .background(island ? Color(white: 0.3) : Color(white: dark ? 0.12 : 0.55))
    }
}

/// The card's headline the first time: who started it, in words.
struct FirstTitle: View {
    let sender: String
    let message: String
    let lang: Proto.Lang
    let island: Bool
    let dark: Bool

    var body: some View {
        let ink = CountdownColors.ink(onIsland: island, dark: dark)
        VStack(alignment: .leading, spacing: 1) {
            Text(lang == .en ? "\(sender) started a countdown" : "\(sender) inició una cuenta atrás")
                .font(.headline).foregroundStyle(ink).lineLimit(2).minimumScaleFactor(0.9)
            Text(message).font(.subheadline).foregroundStyle(ink.opacity(0.75)).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The card's three answers per direction.
struct CardChoices: View {
    let dir: Proto.Dir
    let st: Proto.St
    let words: [String]
    let island: Bool
    let dark: Bool
    @Environment(\.countdownLook) private var look

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { ForEach(0..<3, id: \.self) { i in choice(i, words[i]) } }
            HStack(spacing: 8) { ForEach(0..<3, id: \.self) { i in choice(i, short[i]) } }
        }
    }

    private var short: [String] { words.first == "Voy" ? ["Voy", "Tarde", "No puedo"] : ["I'm in", "Late", "Can't"] }

    private func choice(_ i: Int, _ word: String) -> some View {
        let d = island || dark
        let ink = CountdownColors.ink(onIsland: island, dark: d)
        let theme = CountdownColors.theme(look, onIsland: island, dark: d)
        let stops = CountdownColors.stops(theme.chosen, muted: false, onIsland: island, dark: d)
        let chosen = Proto.chosen(st)
        let isChosen = chosen == i
        let other = chosen != nil && !isChosen
        let primary = dir == .words && i == 0 && chosen == nil
        let pressed = st == .pressed && i == 0
        let fg = isChosen ? CountdownColors.color(theme.chosenText) : (other ? ink.opacity(0.72) : ink)
        let shape = RoundedRectangle(cornerRadius: dir == .symbols ? 14 : 22, style: .continuous)
        return Group {
            switch dir {
            case .symbols:
                VStack(spacing: 2) {
                    Image(systemName: Proto.symbols[i] + (isChosen ? ".circle.fill" : "")).font(.subheadline.weight(.bold)).imageScale(.large)
                    Text(word).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: 50)
            case .emoji:
                HStack(spacing: 5) {
                    Text(Proto.emoji[i])
                    Text(word).lineLimit(1).fixedSize()
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
            default:
                Text(word).font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .foregroundStyle(fg)
        .background {
            ZStack {
                if isChosen { shape.fill(LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing)) }
                else if other { shape.strokeBorder(ink.opacity(0.22), lineWidth: 1) }
                else { shape.fill(ink.opacity(pressed ? 0.24 : (primary ? 0.06 : 0.12))) }
                if primary { shape.strokeBorder(LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing), lineWidth: 2) }
            }
        }
        .scaleEffect(pressed ? 0.94 : 1)
    }
}

private extension DynamicTypeSize {
    init?(_ c: UIContentSizeCategory) {
        switch c {
        case .large: self = .large
        case .accessibilityMedium: self = .accessibility1
        case .accessibilityExtraLarge: self = .accessibility3
        default: return nil
        }
    }
}
#endif
