#if os(iOS)
import BrowserCore
import DesignSystem
import Soundtrack
import SwiftUI

/// The music's glyph in a place's header, immediately before Done (docs/research/lobby-music.md
/// §6.2): there while the lobby music plays for the place, on the intro's rules. One tap turns
/// the music and the haptic music off or back on, as the intro's glyph (the same session-only
/// choice).
///
/// Its 44 pt slot is always kept in a place's header, so Done and the title never move when it
/// comes or goes. Never hidden for a choice: Off shows the slashed speaker, one tap from back.
public struct LobbyGlyph: View {
    public static let identifier = "lobbyMusicGlyph"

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
    }

    private var glyph: some View {
        let soundtrack = Soundtrack.shared
        return Button {
            withAnimation(Motion.quick) { soundtrack.toggleMusic() }
        } label: {
            Image(systemName: MusicToggle.symbol(soundtrack.music))
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
        }
        .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: alignment))
        .accessibilityIdentifier(Self.identifier)
        .accessibilityLabel("Music")
        .accessibilityValue(MusicToggle.value(soundtrack.music))
        .accessibilityAddTraits(.isToggle)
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
