#if os(iOS)
import DesignSystem
import Soundtrack
import SwiftUI

/// The intro music's one glyph (docs/research/intro-sound.md, "The music glyph"): a speaker that
/// turns the music and the haptic music off and on together (owner, 2026-12-05: "music and
/// haptics mute should be one button, not two separate controls"), on the screens they play on.
/// On at every launch; the choice lasts for the app's session and is never saved.
///
/// Off fades both out over `soundtrackMuteFade` (1.2 s), the haptics on the music's envelope; On
/// fades both in over `soundtrackFadeIn` (1.6 s). On a device with no Taptic Engine (an iPad) it
/// is the music's alone.
///
/// Where it goes: immediately before Skip (trailing where there is no Skip), and in Passport's
/// header before its close control. It shows while it can change what is heard or felt
/// (`Soundtrack.canChooseMusic`, `HapticCompanion.isAvailable`): hidden, never dimmed, while the
/// user's own audio or a page's sound has the run.
public struct MusicToggle: View {
    /// What the glyph sits on.
    public enum Ground: Sendable {
        /// The dawn window's sky: white, as Skip and the rings.
        case sky
        /// Paper (a wide layout's words column, Passport's header): ink.
        case paper
    }

    public static let identifier = "introMusicToggle"
    static let onSymbol = "speaker.wave.2"
    static let offSymbol = "speaker.slash"

    private let ground: Ground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(on ground: Ground = .sky) {
        self.ground = ground
    }

    static func symbol(_ music: SoundtrackMusic) -> String {
        music == .off ? offSymbol : onSymbol
    }

    static func value(_ music: SoundtrackMusic) -> String {
        music == .off ? String(localized: "Off") : String(localized: "On")
    }

    public var body: some View {
        let soundtrack = Soundtrack.shared, companion = HapticCompanion.shared
        let shown = soundtrack.canChooseMusic || companion.isAvailable
        // It comes and goes in a short fade, and nothing beside it moves: Skip is after it, the
        // spacer before.
        Group {
            if shown {
                Button {
                    withAnimation(reduceMotion ? IntroMotion.crossfade : Motion.quick) { soundtrack.toggleMusic() }
                } label: {
                    Image(systemName: Self.symbol(soundtrack.music))
                        // Skip's weight and size, up to the largest plain text size; past that the
                        // Large Content Viewer shows it, and the row keeps its room.
                        .font(.body.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                        .foregroundStyle(ground == .sky ? Color.white : IntroStyle.text)
                        // Matched gaps with its neighbors, never under a 44 pt target.
                        .padding(.horizontal, IntroLayout.controlPadding)
                        .frame(minHeight: 44)
                        .contentShape(.rect.inset(by: -IntroLayout.targetOutset))
                }
                .accessibilityIdentifier(Self.identifier)
                .accessibilityLabel("Music")
                .accessibilityValue(Self.value(soundtrack.music))
                .accessibilityAddTraits(.isToggle)
                .accessibilityShowsLargeContentViewer {
                    Label("Music", systemImage: Self.symbol(soundtrack.music))
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: shown)
    }
}
#endif
