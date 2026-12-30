import DesignSystem
import Soundtrack

/// The music of the intro, the update intros and Passport's sign-up, heard and felt: the
/// soundtrack and its haptic companion as one run, so a screen cannot start, move or end one
/// without the other.
public enum IntroMusic {
    private static var everBegan = false
    /// Call once the screen's first frame is out: opens the music's files off the main thread and
    /// learns whether this device can play the haptic music.
    @MainActor
    public static func prepare() {
        Soundtrack.shared.prepare()
        HapticCompanion.shared.prepare()
    }

    /// Keep the run and end it from the exit the user takes.
    @MainActor
    public static func begin(_ cue: SoundtrackCue) -> IntroMusicRun {
        everBegan = true
        // The companion first, so it is listening when the music's clock starts.
        let felt = HapticCompanion.shared.begin()
        return IntroMusicRun(Soundtrack.shared.begin(cue), felt: felt)
    }

    /// A link, a widget, a shortcut or Handoff asked for something: music still ringing goes at once.
    @MainActor
    public static func commandArrived() {
        Soundtrack.shared.cut()
        if everBegan { HapticCompanion.shared.end(.cut) }
    }

    /// The scene that showed the intro went away: its music goes with it, a ringing end included.
    @MainActor
    public static func introSceneDisconnected() {
        Soundtrack.shared.cut()
        if everBegan { HapticCompanion.shared.end(.cut) }
    }
}

/// One presentation's music, heard and felt. Made by `IntroMusic.begin`.
///
/// End it once: `.resolve` for a completion, `.fade` for any other way out, `.cut` for a link
/// arriving or the scene going away. A run released without being ended is cut. While it is live,
/// every UI haptic quiets the haptic music for a moment, so the UI haptic is felt alone; the UI
/// haptic never waits for that.
@MainActor
public final class IntroMusicRun {
    private let run: SoundtrackRun
    /// The haptic companion's token for this run: an old run's end never ends a newer one's feel.
    private let felt: Int
    private var ended = false
    private var observer: Haptic.ObserverToken?

    init(_ run: SoundtrackRun, felt: Int) {
        self.run = run
        self.felt = felt
        observer = Haptic.observe { _ in HapticCompanion.shared.uiHapticPlayed() }
    }

    isolated deinit {
        if let observer { Haptic.removeObserver(observer) }
        if !ended { HapticCompanion.shared.end(.cut, run: felt) }
    }

    public func move(to cue: SoundtrackCue) {
        run.move(to: cue)
    }

    public func accent(_ accent: SoundtrackAccent) {
        run.accent(accent)
    }

    /// The haptic music is quiet under a sheet of Plain's.
    public func setSheetUp(_ up: Bool) {
        HapticCompanion.shared.setSheetUp(up, run: felt)
    }

    public func end(_ ending: SoundtrackEnding) {
        run.end(ending)
        // Only upward after the first end: a cut retires a resolve's pluck.
        if !ended || ending == .cut { HapticCompanion.shared.end(ending, run: felt) }
        ended = true
        // After a resolve the ending's pluck still makes room for Let's Go's success; the
        // observer goes with the run.
        if ending != .resolve, let observer {
            Haptic.removeObserver(observer)
            self.observer = nil
        }
    }
}
