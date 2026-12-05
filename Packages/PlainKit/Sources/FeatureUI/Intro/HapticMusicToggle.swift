#if os(iOS)
import DesignSystem
import Soundtrack
import SwiftUI

/// The one control of the intro's haptic music (docs/research/intro-haptics.md §6): a glyph that
/// turns it off and on, on the screens it plays on. On by default; one remembered choice for
/// onboarding, every update intro and Passport.
///
/// Where it goes: in the screen's top row, immediately before Skip (alone at the trailing edge
/// where there is no Skip), and in Passport's header before its close control. It shows only
/// while the haptic music can play there (`HapticCompanion.isAvailable`): no Taptic Engine, Low
/// Power Mode, a hot phone, the user's own audio or a page's sound hide it, never dim it.
///
/// The symbol is Apple's own for music felt as haptics. Its license allows exactly that use,
/// unmodified ("may only be used to refer to music based haptic feedback for software that is
/// compatible with the Core Haptics API"), so it is only tinted, never redrawn.
public struct HapticMusicToggle: View {
    /// What the glyph sits on.
    public enum Ground: Sendable {
        /// The dawn window's sky: white, as Skip and the rings.
        case sky
        /// Paper (a wide layout's words column, Passport's header): ink.
        case paper
    }

    public static let identifier = "introHapticsToggle"
    static let onSymbol = "apple.haptics.and.music.note"
    static let offSymbol = "apple.haptics.and.music.note.slash"

    private let ground: Ground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(on ground: Ground = .sky) {
        self.ground = ground
    }

    public var body: some View {
        let companion = HapticCompanion.shared
        // It comes and goes in a short fade (Low Power Mode turned on in Control Center), and
        // nothing beside it moves: Skip is after it, the spacer before.
        Group {
            if companion.isAvailable {
                Button {
                    // No haptic of its own: the answer is in the hand (or its absence).
                    withAnimation(reduceMotion ? IntroMotion.crossfade : Motion.quick) { companion.toggle() }
                } label: {
                    Image(systemName: companion.isOn ? Self.onSymbol : Self.offSymbol)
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
                .accessibilityLabel("Haptic Music")
                .accessibilityValue(companion.isOn ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
                .accessibilityShowsLargeContentViewer {
                    Label("Haptic Music", systemImage: companion.isOn ? Self.onSymbol : Self.offSymbol)
                }

                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: companion.isAvailable)
    }
}
#endif
