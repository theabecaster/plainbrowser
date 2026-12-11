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
}
