import Foundation
import Synchronization

/// Who in Plain is heard: a page, a chat's video, Listen to Page.
///
/// A page started to play sound. The web engine posts it (main thread) when a tab becomes
/// audible; the intro's soundtrack asks `isHeard` then and goes silent
/// (docs/research/intro-sound.md, "One answer"). Here so neither has to know the other.
public enum PageAudio {
    public static let began = Notification.Name("PlainPageAudioBegan")

    /// Someone is heard now: the soundtrack is silent and touches nothing until it is false. Any
    /// thread.
    public static var isHeard: Bool { isSpeaking || sources.withLock { !$0.isEmpty } }

    /// A tab or a video started or stopped being heard. Set it before `began` is posted.
    public static func setHeard(_ heard: Bool, by source: UUID) {
        sources.withLock { if heard { $0.insert(source) } else { $0.remove(source) } }
    }

    /// Listen to Page holds the audio session (spoken audio, from its first word until it stops).
    /// Listen posts `began` too when it starts, so a run already playing hands over. Any thread.
    public static var isSpeaking: Bool {
        get { speaking.withLock { $0 } }
        set { speaking.withLock { $0 = newValue } }
    }

    private static let speaking = Mutex(false)
    private static let sources = Mutex<Set<UUID>>([])
}
