#if os(iOS)
import BrowserCore
import DesignSystem
import Soundtrack
import SwiftUI

/// The music's glyph in a place's header, immediately before Done (docs/research/lobby-music.md
/// §6.2): there while the lobby music plays for the place, on the intro's rules. One tap mutes
/// or brings the sound back (the intro glyph's cycle: Automatic or On to Off, Off to On); a long
/// press opens the menu with every choice: Sound (Automatic, On, Off) and Haptic Music. They are
/// the one saved choice the intro's glyphs and Settings > Music change.
///
/// Its 44 pt slot is always kept in a place's header, so Done and the title never move when it
/// comes or goes. Never hidden for a choice: Off shows the slashed speaker, one tap from back.
public struct LobbyGlyph: View {
    public static let identifier = "lobbyMusicGlyph"

    @State private var hasHaptics = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let alignment: Alignment

    /// - Parameter alignment: where the symbol sits in its 44 pt slot: centered before Done,
    ///   trailing where it is the header's last control.
    public init(alignment: Alignment = .center) {
        self.alignment = alignment
    }

    public var body: some View {
        let shown = LobbyMusic.shared.glyphShown
        ZStack {
            if shown {
                glyph.transition(.opacity)
            }
        }
        .frame(width: Metrics.tapTarget, height: Metrics.tapTarget)
        .animation(.easeInOut(duration: FixedChoices.lobbyGlyphFade), value: shown)
        .task { hasHaptics = await Task.detached { HapticCompanion.deviceSupportsHaptics }.value }
    }

    private var glyph: some View {
        let soundtrack = Soundtrack.shared, companion = HapticCompanion.shared
        return Menu {
            Picker("Sound", selection: Binding(get: { soundtrack.music }, set: { soundtrack.setMusic($0) })) {
                ForEach(SoundtrackMusic.allCases, id: \.self) { music in
                    Text(MusicToggle.value(music)).tag(music)
                }
            }
            if hasHaptics {
                Toggle("Haptic Music", isOn: Binding(get: { companion.isOn }, set: { companion.setOn($0) }))
            }
        } label: {
            Image(systemName: MusicToggle.symbol(soundtrack.music))
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
        } primaryAction: {
            // A tick, as the intro's glyph: on Silent the first tap changes nothing heard.
            Haptic.selection.play()
            withAnimation(Motion.quick) { soundtrack.cycleMusic() }
        }
        .menuStyle(.button)
        .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: alignment))
        .accessibilityIdentifier(Self.identifier)
        .accessibilityLabel("Music")
        .accessibilityValue(Self.value(sound: soundtrack.music, haptics: hasHaptics ? companion.isOn : nil))
        .accessibilityHint(MusicToggle.hint(soundtrack.music))
    }

    /// What VoiceOver reads: each part as it is.
    static func value(sound: SoundtrackMusic, haptics: Bool?) -> String {
        let sound = "Sound \(MusicToggle.value(sound))"
        guard let haptics else { return sound }
        return "\(sound), Haptic Music \(haptics ? "On" : "Off")"
    }
}

/// A place header's room for the glyph: there only inside a place (`.lobbyPlace`), so other
/// sheets' titles keep their width.
struct LobbyGlyphSlot: View {
    /// Nothing follows it (a pushed page has no Done): the symbol lines up with the cards' edge,
    /// as Done's text does.
    var isAlone = false
    @Environment(\.lobbyPlace) private var place

    var body: some View {
        if place != nil { LobbyGlyph(alignment: isAlone ? .trailing : .center) }
    }
}
#endif
