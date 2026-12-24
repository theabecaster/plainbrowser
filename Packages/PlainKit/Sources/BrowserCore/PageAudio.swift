import Foundation
import Synchronization

/// A page started to play sound. The web engine posts it (main thread) when a tab becomes
/// audible; the intro's soundtrack listens while it runs and hands the audio session over
/// (docs/research/intro-sound.md, "Handing over to a page"). Here so neither has to know the other.
public enum PageAudio {
    public static let began = Notification.Name("PlainPageAudioBegan")

    /// Listen to Page holds the audio session (spoken audio, from its first word until it stops):
    /// a soundtrack that begins meanwhile (Passport's sign-up) starts silent and touches nothing,
    /// as it does for a page playing sound. Listen posts `began` too when it starts, so a run
    /// already playing hands over. Any thread.
    public static var isSpeaking: Bool {
        get { speaking.withLock { $0 } }
        set { speaking.withLock { $0 = newValue } }
    }

    private static let speaking = Mutex(false)

    /// Something of Plain's own sounds now: a tab that can be heard, a chat's video, Listen to
    /// Page. The soundtrack asks while it is silent for a page, so it comes back once the page has
    /// gone quiet. Any thread.
    public static var isSounding: Bool { isSpeaking || sources.withLock { !$0.isEmpty } }

    /// A tab (its id) or another player began or stopped to be heard.
    public static func setSounding(_ sounding: Bool, by source: UUID) {
        sources.withLock { sources in
            if sounding { sources.insert(source) } else { sources.remove(source) }
        }
    }

    private static let sources = Mutex(Set<UUID>())
}
