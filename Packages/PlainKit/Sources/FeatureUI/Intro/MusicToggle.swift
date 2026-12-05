#if os(iOS)
import DesignSystem
import Soundtrack
import SwiftUI

/// The intro music's glyph (docs/research/intro-sound.md, "The music glyph"): a speaker that
/// mutes the music or plays it even on Silent, on the screens it plays on. One remembered choice
/// for onboarding, every update intro and Passport.
///
/// Three choices, two looks. Automatic (the default) follows the Silent switch, which iOS does not
/// let an app read, so it shows as sound: the music plays wherever the phone is not on Silent.
/// The first tap mutes (Off, a slashed speaker); the next is On (sound again, now heard even on
/// Silent), then Off, and so on. Every tap changes the glyph, so a tap never looks unanswered:
/// someone hearing the music mutes it with one tap, and someone on Silent sees it go to Off and
/// taps again to hear it.
///
/// Where it goes: immediately before the haptic music's glyph (so the two music controls sit
/// together, then Skip), on the same rules: there only while a choice can change what is heard
/// (`Soundtrack.canChooseMusic`), hidden, never dimmed.
public struct MusicToggle: View {
    public static let identifier = "introMusicToggle"
    static let soundSymbol = "speaker.wave.2"
    static let offSymbol = "speaker.slash"

    private let ground: HapticMusicToggle.Ground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(on ground: HapticMusicToggle.Ground = .sky) {
        self.ground = ground
    }

    static func symbol(_ music: SoundtrackMusic) -> String {
        music == .off ? offSymbol : soundSymbol
    }

    static func value(_ music: SoundtrackMusic) -> String {
        switch music {
        case .automatic: "Automatic"
        case .on: "On"
        case .off: "Off"
        }
    }

    /// What the two choices that look alike do, for VoiceOver (Off says it in its value).
    static func hint(_ music: SoundtrackMusic) -> String {
        switch music {
        case .automatic: "Follows Silent Mode"
        case .on: "Plays even in Silent Mode"
        case .off: ""
        }
    }

    public var body: some View {
        let soundtrack = Soundtrack.shared
        // It comes and goes in a short fade, and nothing beside it moves: the haptics glyph and
        // Skip are after it, the spacer before.
        Group {
            if soundtrack.canChooseMusic {
                Button {
                    // A tick: on Silent the first tap changes nothing heard, so the hand hears it.
                    Haptic.selection.play()
                    withAnimation(reduceMotion ? IntroMotion.crossfade : Motion.quick) { soundtrack.cycleMusic() }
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
                .accessibilityHint(Self.hint(soundtrack.music))
                .accessibilityShowsLargeContentViewer {
                    Label("Music", systemImage: Self.symbol(soundtrack.music))
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: soundtrack.canChooseMusic)
    }
}

/// The music's two glyphs, as every screen with music shows them: the sound's, then the haptic
/// music's, immediately before Skip (or trailing where there is no Skip). The update intros and
/// Passport use this, so the two always sit together and in this order.
public struct IntroMusicGlyphs: View {
    private let ground: HapticMusicToggle.Ground

    public init(on ground: HapticMusicToggle.Ground = .sky) {
        self.ground = ground
    }

    public var body: some View {
        HStack(spacing: 0) {
            MusicToggle(on: ground)
            HapticMusicToggle(on: ground)
        }
    }
}
#endif
