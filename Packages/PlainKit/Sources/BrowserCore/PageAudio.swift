import Foundation

/// A page started to play sound. The web engine posts it (main thread) when a tab becomes
/// audible; the intro's soundtrack listens while it runs and hands the audio session over
/// (docs/research/intro-sound.md, "Handing over to a page"). Here so neither has to know the other.
public enum PageAudio {
    public static let began = Notification.Name("PlainPageAudioBegan")
}
