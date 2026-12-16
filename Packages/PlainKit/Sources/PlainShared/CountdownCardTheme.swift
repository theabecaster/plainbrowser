import BrowserCore
import Foundation

// The countdown card in the chosen app icon's colors (owner, 2026-12-15: "I like the outline and
// would like the color gradient to apply to the countdown matching the users chosen icon style ...
// use those colors through the states of the live activity"). One gradient per icon, taken from
// the icon's own art (Brand/tools/gen_icon.py, FeatureUI's `SplashTheme`), each in a day form for
// the paper card and a night form for the Deep Lagoon card and the island's black. The card reads
// the icon from the App Group (`CountdownCardIconFile`); nothing here is configured by anyone.

/// The app icon a countdown card wears: FeatureUI's `AppIconChoice` by its raw value, which the
/// app writes to the App Group. A missing or unknown value is Dawn, the app icon itself.
public enum CountdownCardIcon: String, CaseIterable, Sendable {
    case dawn = "Dawn"
    case night = "Night"
    case coral = "Coral"
    case paper = "Paper"

    public init(storedValue: String?) {
        let trimmed = storedValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = Self(rawValue: trimmed) ?? .dawn
    }
}

/// Which ground a color sits on: the paper card by day, the Deep Lagoon card by night, or the
/// Dynamic Island's black (always the night form: it is darker than the night card).
public enum CountdownCardGround: Sendable, CaseIterable {
    case day, night, island

    /// The ground's own color, for contrast checks.
    public var color: UInt32 {
        switch self {
        case .day: CountdownCardStyle.paper
        case .night: CountdownCardStyle.night
        case .island: 0x000000
        }
    }

    var isDay: Bool { self == .day }
}

/// One icon's colors on one ground. Every value is a 24-bit sRGB hex; gradients run start to end,
/// left to right (the outline, the answer) or clockwise from the top (the ring).
public struct CountdownCardColors: Equatable, Sendable {
    /// The card's outline, as the address bar's focus rim: the icon's art as it is. Decorative (it
    /// marks the card's edge, carries nothing), so it may sit under 3:1 on the paper card.
    public var outline: [UInt32]
    /// The ring's filled part, and the compact island's ring and time: every stop at least 3:1 on
    /// its ground (a graphic that carries the time left).
    public var ring: [UInt32]
    /// "Now" and the ring at zero: the icon's fold, the page's curled corner (lead ruling
    /// 2026-12-15: Now is never just another running color): coral for Dawn, Night and Paper, blue
    /// for Coral. At least 3:1 on its ground for the Lock Screen's large "Now", 4.5:1 on the
    /// island's black.
    public var now: UInt32
    /// The chosen answer's fill, and its words on it (at least 4.5:1 on every stop).
    public var chosen: [UInt32]
    public var chosenText: UInt32
}

extension CountdownCardStyle {
    public static var outlineLine: Double { FixedChoices.messagesCountdownCardOutlineLine }
}

public enum CountdownCardTheme {
    /// The island's keyline: one color of the icon's gradient, the one that reads as the icon (the
    /// island's edge belongs to the system; a gradient there would fight it).
    public static func keyline(_ icon: CountdownCardIcon) -> UInt32 {
        switch icon {
        // Dawn: the light Lagoon, the rim's end on dark ground (the keyline it always had).
        case .dawn: 0x8DB6FF
        // Night: its teal rim light, the line around the icon's planet.
        case .night: 0x7CFFE0
        // Coral: Curl Coral itself.
        case .coral: 0xFF6E5E
        // Paper: its cream.
        case .paper: 0xF7EAD8
        }
    }

    /// The colors of `icon` on `ground`.
    public static func colors(_ icon: CountdownCardIcon, on ground: CountdownCardGround) -> CountdownCardColors {
        let day = ground.isDay
        switch icon {
        case .dawn:
            // The app icon's field and the focus rim: Shallows Mint to Lagoon Blue, identical to
            // the pill's rim (`Palette.focusRim`). Coral is Now, as on the progress bar's tip.
            return CountdownCardColors(
                outline: [0x33DBC7, 0x2973FF],
                // By day the mint is too pale on paper (1.6:1): a deeper teal of the same field.
                ring: day ? [0x0E9A8A, 0x2973FF] : [0x33DBC7, 0x8DB6FF],
                // Now is the fold: its free edge by day (Curl Coral is 2.6:1 on paper), Curl Coral by night.
                now: day ? 0xEC4A57 : 0xFF6E5E,
                chosen: day ? [0x117A70, 0x2366F0] : [0x33DBC7, 0x8DB6FF],
                chosenText: day ? CountdownCardStyle.paper : CountdownCardStyle.inkDay
            )
        case .night:
            // Night's teal rim light around the planet, into its violet sky; its coral fold is Now.
            return CountdownCardColors(
                outline: [0x1FB5A0, 0x7A6BE8],
                ring: day ? [0x0E9A8A, 0x5B3BFF] : [0x7CFFE0, 0x9F93FF],
                now: day ? 0xEC4A57 : 0xFF6E5E,
                chosen: day ? [0x117A70, 0x5B3BFF] : [0x7CFFE0, 0xB9B0FF],
                chosenText: day ? CountdownCardStyle.paper : CountdownCardStyle.inkDay
            )
        case .coral:
            // Coral's field, peach through coral to its plum corner (the violet bloom over the
            // coral); Now is its fold, Lagoon blue (`SplashTheme.coral`'s curl, 0xA9C8FF to 0x1F4FD8):
            // the step that reads at AA on each ground.
            return CountdownCardColors(
                outline: [0xFF9E80, 0xFF6E5E, 0xAC4AAB],
                // By day peach cannot reach 3:1 on paper: the coral's deep end into plum.
                ring: day ? [0xD9483A, 0xA0407A] : [0xFF9E80, 0xFF6E5E, 0xD47FC9],
                now: day ? 0x2973FF : 0xA9C8FF,
                chosen: day ? [0xC2413F, 0x8A3B8F] : [0xFF9E80, 0xFF6E5E],
                chosenText: day ? CountdownCardStyle.paper : CountdownCardStyle.inkDay
            )
        case .paper:
            // Paper's ink ring on cream, with the coral of its fold; Now is that coral alone.
            // By night the ink would vanish on Deep Lagoon: the cream and warm paper instead.
            return CountdownCardColors(
                outline: day ? [0x1E3050, 0x4A3C7A, 0xFF6E5E] : [0xF7EAD8, 0xE8B9A4, 0xFF6E5E],
                ring: day ? [0x1E3050, 0x4A3C7A] : [0xF7EAD8, 0xE8B9A4],
                now: day ? 0xEC4A57 : 0xFF6E5E,
                chosen: day ? [0x1E3050, 0x4A3C7A] : [0xF7EAD8, 0xE8B9A4],
                chosenText: day ? CountdownCardStyle.paper : CountdownCardStyle.inkDay
            )
        }
    }

    /// The muted form of a graphic (the outline, the ring) on a stale or always-on dimmed card:
    /// each stop drawn `mutedMix` of the way toward its ground, so it keeps the icon's hue but
    /// steps back. Never for text, which keeps its AA ratio in every state.
    public static let mutedMix = 0.45
    /// The outline steps back less (a 2 pt line): at 0.45 Paper's ink faded into the cream and the
    /// outline no longer read as closed (lead, 2026-12-15).
    public static let mutedOutlineMix = 0.25

    public static func muted(_ hex: UInt32, on ground: CountdownCardGround, mix amount: Double = mutedMix) -> UInt32 {
        mix(hex, ground.color, amount)
    }

    /// A muted ring stop: `mutedMix` toward the ground, but never below 3:1 on it (the ring
    /// carries the time, alone on the minimal island); a stop already near 3:1 barely moves.
    public static func mutedGraphic(_ hex: UInt32, on ground: CountdownCardGround) -> UInt32 {
        var amount = mutedMix
        while amount > 0 {
            let muted = mix(hex, ground.color, amount)
            if contrast(muted, ground.color) >= 3 { return muted }
            amount -= 0.05
        }
        return hex
    }

    /// `a` moved `t` of the way to `b`, per sRGB channel.
    public static func mix(_ a: UInt32, _ b: UInt32, _ t: Double) -> UInt32 {
        func ch(_ v: UInt32, _ s: UInt32) -> Double { Double((v >> s) & 0xFF) }
        func m(_ s: UInt32) -> UInt32 { UInt32((ch(a, s) * (1 - t) + ch(b, s) * t).rounded()) << s }
        return m(16) | m(8) | m(0)
    }

    /// The widest form of the time a timer text shows for `seconds` left: the island's gradient
    /// is sized by it, so it spans the digits ("0:00" below ten minutes, "00:00", "0:00:00" from
    /// an hour; minutes only, "000:00" at most, when `showsHours` is false).
    public static func timeTemplate(seconds: Double, showsHours: Bool) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        if showsHours, s >= 3600 { return s >= 36_000 ? "00:00:00" : "0:00:00" }
        return String(repeating: "0", count: max(1, String(s / 60).count)) + ":00"
    }

    /// WCAG 2 contrast ratio of two sRGB colors (1 to 21).
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// WCAG relative luminance.
    public static func luminance(_ hex: UInt32) -> Double {
        func lin(_ s: UInt32) -> Double {
            let c = Double((hex >> s) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(16) + 0.7152 * lin(8) + 0.0722 * lin(0)
    }
}

/// The chosen icon in the App Group: one word ("Coral"), written by the app at launch and when the
/// person picks another icon, read by the card at every draw. An isolated test run writes its own
/// folder (`AppGroup.containerURL`).
public enum CountdownCardIconFile {
    public static let name = "card-icon"

    public static var url: URL? { AppGroup.containerURL?.appending(path: name) }

    /// At most 16 bytes, whatever the file holds: the widget reads it at each draw.
    public static func read(from url: URL? = url) -> CountdownCardIcon {
        guard let url, let handle = try? FileHandle(forReadingFrom: url) else { return .dawn }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16) else { return .dawn }
        return CountdownCardIcon(storedValue: String(decoding: data, as: UTF8.self))
    }

    /// Writes `icon` when it differs from what is there. True when the file changed (then a card
    /// that is up needs a redraw).
    @discardableResult
    public static func write(_ icon: CountdownCardIcon, to url: URL? = url) -> Bool {
        guard let url else { return false }
        let current = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
        guard current != icon.rawValue else { return false }
        do {
            try Data(icon.rawValue.utf8).write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }
}

/// The accounts that have had the countdown's one-time moment (owner, 2026-12-16,
/// countdown-answers-clear), in the App Group: one account tag a line (`CountdownAccountTag`, never
/// an account id), written by the app, read by the card at each draw. A card of an account not in
/// it says who started the countdown in words ("Ana started a countdown") while it can be answered.
/// Missing or unreadable: not had, so everybody gets it once.
public enum CountdownIntroFile {
    public static let name = "countdown-taught"

    public static var url: URL? { AppGroup.containerURL?.appending(path: name) }

    /// At most 4 KB, whatever the file holds (a handful of tags).
    public static func tags(from url: URL? = url) -> Set<String> {
        guard let url, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096) else { return [] }
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init).filter { !$0.isEmpty })
    }

    public static func isTaught(_ tag: String?, from url: URL? = url) -> Bool {
        guard let tag, !tag.isEmpty else { return true }
        return tags(from: url).contains(tag)
    }

    /// Adds `tag`; true when the file changed (then a card that is up needs a redraw).
    @discardableResult
    public static func add(_ tag: String, to url: URL? = url) -> Bool {
        guard let url, !tag.isEmpty else { return false }
        var known = tags(from: url)
        guard known.insert(tag).inserted else { return false }
        do {
            try Data(known.sorted().joined(separator: "\n").utf8).write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }
}
