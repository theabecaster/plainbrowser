import Soundtrack

/// The app's one call into the intro's music from outside the intro.
public enum IntroMusic {
    /// A link, a widget, a shortcut or Handoff asked for something: its page is the change, so
    /// music still ringing from the intro goes at once. Costs nothing when none ever played.
    @MainActor
    public static func commandArrived() {
        Soundtrack.shared.cut()
    }

    /// The scene that showed the intro went away: its music goes with it, a ringing end included.
    @MainActor
    public static func introSceneDisconnected() {
        Soundtrack.shared.cut()
    }
}
