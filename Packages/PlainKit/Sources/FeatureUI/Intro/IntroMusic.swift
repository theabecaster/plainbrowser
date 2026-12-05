import DesignSystem
import Soundtrack

/// The music of the screens that have it (the first-run intro, the update intros, Passport's
/// sign-up), heard and felt: the soundtrack (docs/research/intro-sound.md) and its haptic
/// companion (docs/research/intro-haptics.md) as one run, so a screen cannot start, move or end
/// one without the other. Also the app's one call into the music from outside those screens.
public enum IntroMusic {
    /// A run began in this launch: the companion exists.
    private static var everBegan = false
    /// Intro runs that began and have not ended.
    private static var liveRuns = 0
    /// An intro run ended with a fade or its chord, which may still sound.
    private static var ringing = false

    /// An intro's music is live or still ringing out. The lobby's music waits for it: one owner
    /// of the soundtrack and the companion at a time, the intro first (lobby-music.md §5.3).
    @MainActor
    static var holdsMusic: Bool {
        if liveRuns > 0 { return true }
        guard ringing else { return false }
        if Soundtrack.shared.audibility == .off { ringing = false }
        return ringing
    }

    /// The lobby began a run of its own: `commandArrived` must reach the companion too.
    @MainActor
    static func lobbyBegan() {
        everBegan = true
        ringing = false
    }

    @MainActor
    fileprivate static func runEnded(_ ending: SoundtrackEnding?) {
        liveRuns = max(0, liveRuns - 1)
        ringing = ending == .resolve || ending == .fade
        #if os(iOS)
        LobbyMusic.existing?.musicOwnerChanged()
        #endif
    }

    /// Call once the screen's first frame is out: the music's files open off the main thread, and
    /// whether this device can play the haptic music is known before the first slide shows.
    @MainActor
    public static func prepare() {
        Soundtrack.shared.prepare()
        HapticCompanion.shared.prepare()
    }

    /// Starts a run of music on `cue`. Keep the run and end it from the exit the user takes.
    /// - Parameter pageAudioPlaying: a page is playing sound: the run stays silent and still.
    @MainActor
    public static func begin(_ cue: SoundtrackCue, pageAudioPlaying: Bool = false) -> IntroMusicRun {
        everBegan = true
        // The intro first: a lobby run ends, and its pending work does nothing, before this begins.
        liveRuns += 1
        #if os(iOS)
        LobbyMusic.existing?.musicOwnerChanged()
        #endif
        // The companion first, so it is listening when the music's clock starts.
        let felt = HapticCompanion.shared.begin()
        return IntroMusicRun(Soundtrack.shared.begin(cue, pageAudioPlaying: pageAudioPlaying), felt: felt)
    }

    /// A link, a widget, a shortcut or Handoff asked for something: its page is the change, so
    /// music still ringing from the intro goes at once. Costs nothing when none ever played.
    @MainActor
    public static func commandArrived() {
        Soundtrack.shared.cut()
        if everBegan { HapticCompanion.shared.end(.cut) }
        #if os(iOS)
        LobbyMusic.existing?.musicWasCut()
        #endif
    }

    /// The scene that showed the intro went away: its music goes with it, a ringing end included.
    @MainActor
    public static func introSceneDisconnected() {
        #if os(iOS)
        // A lobby run is not the intro's to cut: its own window's places report their leaving.
        if !holdsMusic, LobbyMusic.existing?.hasRun == true { return }
        #endif
        Soundtrack.shared.cut()
        if everBegan { HapticCompanion.shared.end(.cut) }
    }
}

/// One presentation's music, heard and felt. Made by `IntroMusic.begin`.
///
/// End it once, from the exit taken: `.resolve` for a completion (the ending chord, and one pluck
/// on it), `.fade` for any other way out, `.cut` for a link arriving or the scene going away. A
/// run released without being ended is cut.
///
/// While it is live, every UI haptic quiets the haptic music for a moment, so the UI haptic is
/// felt alone (docs/research/haptics.md §4.11). The UI haptic never waits for that.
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
        // Its own token: a newer run's observer stays.
        if let observer { Haptic.removeObserver(observer) }
        // Released without an end: cut, as its music is.
        if !ended {
            HapticCompanion.shared.end(.cut, run: felt)
            IntroMusic.runEnded(nil)
        }
    }

    /// A slide change: the mix moves at once, its figure lands on the next eighth note, and the
    /// figure is felt as four small rising taps.
    public func move(to cue: SoundtrackCue) {
        run.move(to: cue)
    }

    public func accent(_ accent: SoundtrackAccent) {
        run.accent(accent)
    }

    /// A sheet of Plain's went up over the slide, or came down: the haptic music is quiet under it.
    public func setSheetUp(_ up: Bool) {
        HapticCompanion.shared.setSheetUp(up, run: felt)
    }

    public func end(_ ending: SoundtrackEnding) {
        run.end(ending)
        // On the same line as the music's end: what is felt stops at once. Only upward after
        // that: a cut retires a resolve's pluck.
        if !ended || ending == .cut { HapticCompanion.shared.end(ending, run: felt) }
        if !ended { IntroMusic.runEnded(ending) }
        ended = true
        // After a resolve the ending's pluck still makes room for Let's Go's success; the
        // observer goes with the run.
        if ending != .resolve, let observer {
            Haptic.removeObserver(observer)
            self.observer = nil
        }
    }
}
