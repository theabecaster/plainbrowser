#if canImport(UIKit)
import FeatureUI
import WebEngine

/// The shell's side of the lobby music (docs/research/lobby-music.md §5.1): FeatureUI cannot see
/// the web engine, so the shell hands it the one answer it needs from there, whether any tab
/// has media going. Two closures; nothing runs until a place first shows.
public enum LobbySetup {
    /// Idempotent: every scene may call it.
    public static func configure() {
        LobbyMusic.pageMedia = { PageMediaPresence.shared.hasMedia }
        PageMediaPresence.shared.onChange = { LobbyMusic.pageMediaChanged() }
    }
}
#endif
