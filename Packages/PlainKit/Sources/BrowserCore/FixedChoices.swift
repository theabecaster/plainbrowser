import Foundation

/// Every value Plain decides instead of asking the user, in one place, each with the reason.
/// See AGENTS.md ("Opinionated and simple") and docs/ui-reference.md ("Fixed choices").
/// Changing one of these is a product decision; a new user-facing setting is not the fix.
public enum FixedChoices {
    // MARK: Setting defaults

    /// Most people already search with Google; it is the first-launch default.
    public static let defaultSearchEngine = SearchEngine.google
    /// Tabs above the page, as Safari does on the Duo's inner screen: the strip shows only with two
    /// or more tabs, costs 34 pt, hides with the bar while reading and leaves the page its full
    /// width. Left and Right show a rail of site icons instead (`sidebarRailMinimumPageWidth`).
    public static let defaultTabLayout = TabLayout.above
    /// A week keeps the tabs people still mean to come back to; the rest waits in the Archive for
    /// 30 days and comes back with one tap. The migration `v21.archiveOneWeek` sets older installs
    /// to it once; a choice made after that stays.
    public static let defaultArchiveAfter = ArchiveAfter.oneWeek
    /// Follow iOS: people set light or dark once for every app, often on a schedule. Light and Dark
    /// are for someone who wants the browser different from the rest of the phone.
    public static let defaultAppearance = Appearance.system

    // MARK: Decided for the user, no setting

    /// Ads, trackers and cookie banners are blocked everywhere, with no global switch: almost
    /// nobody wants them, and a page that breaks can be turned off in its page menu, remembered for
    /// that site.
    public static let contentBlockingAlwaysOn = true
    /// The content-blocking list compiled first on first launch (and after an update changes it):
    /// the highest-value network rules, third-party ad and tracker domains plus EasyPrivacy,
    /// filled to the rule limit by tools/blocklists. Trackers leak data on every page, so they
    /// must not wait for every list to compile.
    public static let priorityBlocklist = "blocklist-01"
    /// Every cosmetic (element-hiding) rule lives in this one list, compiled second: hiding ads
    /// matters less than stopping the requests. One list means one `display: none` stylesheet per
    /// frame, and cosmetic churn recompiles one list.
    public static let cosmeticBlocklist = "blocklist-02"
    /// HTTPS is always tried first; nobody wants plain HTTP when HTTPS works.
    public static let httpsUpgradeAlwaysOn = true
    /// Haptics follow the iOS system setting, so there is no second switch to find. The one
    /// exception is the intro's haptic music (`introHaptics…` below), which has its own glyph.
    public static let hapticsFollowSystem = true
    /// Text size follows Dynamic Type, which people already set once for every app.
    public static let textFollowsDynamicType = true
    /// Reduce Motion swaps zooms and slides for a short crossfade.
    public static let motionFollowsReduceMotion = true
    /// Page zoom and desktop/mobile site are remembered per site, automatically.
    public static let perSiteChoicesRemembered = true
    /// A row of Messages' `history_out` that CryptoKit cannot seal for Sign Out is retried at the
    /// next activations. After this many failures of the same kind in a row it is dropped with a
    /// content-free log line: Sign Out must not wait forever on a row that can never be sent.
    public static let unsendableHistoryRowSealAttempts = 3

    /// The search sheet comes over a new tab's start screen this long after the tap, so the start
    /// screen is seen: the mark and Search have their color by then. The keyboard does not wait,
    /// typing counts from the first moment, and any key, paste, dictation or tap brings the sheet
    /// at once.
    public static let newTabSheetDelay: TimeInterval = 0.5
    /// The start screen into the paper, felt (docs/ui-reference.md, "Haptics", signature motions): the
    /// soft generator as the shortcuts sink, a dull press under the sheet.
    public static let imprintHapticSoft = 0.45
    /// The light generator as the last shape breaks through on the way back: the clearer of the two,
    /// and still softer than a system toggle, since search closes many times a day.
    public static let imprintHapticLight = 0.5
    /// Someone who makes tabs in a row wants the field: within this long of the last one made, a
    /// new tab opens straight to search.
    public static let startMakingRest: TimeInterval = 10

    // MARK: Haptics (docs/ui-reference.md, "Haptics"; docs/research/haptics.md)

    /// Two haptics closer than this are one event: the first, synced to the visual, wins. 60 ms is
    /// under one tap's duration and over the gap between two calls for the same moment.
    public static let hapticMinimumGap: TimeInterval = 0.06
    /// A refusal repeated faster than this stays silent, so a held or repeated press never buzzes.
    public static let hapticNothingThereGap: TimeInterval = 1
    /// Hysteresis on a gesture threshold, in points, so a finger resting on the line never chatters.
    public static let hapticThresholdHysteresis: CGFloat = 10
    /// The same hysteresis for a threshold measured in progress (0 to 1), such as the swipe up
    /// into the switcher: about 10 pt of a bar's travel.
    public static let hapticProgressHysteresis: CGFloat = 0.03
    /// A download's start plays its tap this long after it starts, and only while it still runs:
    /// most small files are done sooner, and then their success is the one haptic.
    public static let hapticDownloadStartDelay: Duration = .milliseconds(150)

    // MARK: Launch and return (docs/research/launch.md)

    /// Away this long or longer, Plain opens to a fresh search over the last tab instead of the
    /// tab itself: a short break comes back to the page being read, while the next morning is a new
    /// errand. Well inside the shortest auto-archive interval (12 hours), so the last tab is still
    /// there behind the search.
    public static let freshSearchAfter: TimeInterval = 4 * 3600
    /// The longest the first frame waits for the last tab's picture to finish decoding off the
    /// main thread (it usually finishes first). Bare paper where the page should be reads as
    /// "empty"; 40 ms is under three frames, and the launch screen is still up meanwhile.
    public static let launchPictureWait: Duration = .milliseconds(40)
    /// A remembered page's picture (the last tab at launch, a post opened from Messages or a
    /// proof) gives way only once the live page has painted, failed or been left
    /// (`LaunchHoldRules`). Past this long it eases back to about half strength over the page's
    /// paper, so a slow page's picture reads as the remembered one, not a frozen live page.
    public static let launchPictureMaxHold: Duration = .seconds(3)
    /// The longest a picked card's face stays over its page while the page has drawn nothing (a
    /// tab that was asleep). Unlike the launch picture it then goes: the person just asked for this
    /// page, so its own state is the answer, blank or not. As `launchPictureMaxHold`.
    public static let cardFaceMaxHold: Duration = .seconds(3)
    /// Content-rule compiles after the priority list wait until no touch came for this long
    /// (`MainThreadQuiet`): WebKit parses each list on the main thread, for several frames. One
    /// second covers a tap, a swipe and most of a scroll's deceleration.
    public static let mainThreadQuietAfterTouch: Duration = .seconds(1)
    /// The longest one of those compiles waits for quiet: blocking stays incomplete meanwhile, so
    /// continuous use (a long scroll) delays each remaining list by this much at most.
    public static let mainThreadQuietLongestWait: Duration = .seconds(5)

    // MARK: Launch splash (docs/decisions.md, "Launch splash: through the P")

    /// A cold launch opens with the chosen icon's world and a dive through the P's counter. The app
    /// is built and interactive underneath from its first frame; the splash only covers it.
    public static let launchSplashEnabled = true
    /// The mark's width on the splash, in points: a little under half the narrowest phone, so
    /// the P reads as the subject with the icon's field around it on every screen.
    public static let splashMarkWidth: Double = 152
    /// The dive starts no sooner than this after the process started, so the mark is seen for a
    /// moment on a fast launch and never lingers on a slow one.
    public static let splashMinimumTime: TimeInterval = 0.55
    /// ...and no sooner than this after the app's first frame: iOS crossfades from the launch
    /// screen to that frame, and a dive begun inside the fade would show both at once.
    public static let splashHandoff: TimeInterval = 0.3
    /// The whole dive, from the first movement to the app filling the screen. Short: the dive is
    /// the way in, not a show.
    public static let splashDive: TimeInterval = 0.66
    /// The GPU renderer must be ready this long before the dive starts, or Core Animation plays
    /// the plain iris instead. The dive never waits for a shader.
    public static let splashRendererLead: TimeInterval = 0.08
    /// A touch (or a link from another app) ends the splash with this fade: gone at once, without
    /// a hard cut. The touch itself already went to the app underneath.
    public static let splashSkipFade: TimeInterval = 0.12
    /// A search-first launch has the field focused under the splash from the first frame, but
    /// its keyboard stays down until this far into the dive: iOS draws the keyboard above every
    /// window of the app, so it would lie over the splash. A touch brings it at once. The keyboard
    /// shows its first rows 0.1 to 0.25 s after it is asked for, so at 0.45 it comes up as the
    /// dive's last edge leaves the screen.
    public static let splashKeyboardAt: TimeInterval = 0.45
    /// The start screen's pictures (the relief's and the empty tab's card) are made once the
    /// launch's keyboard is up, or this long after it was asked for where none comes (a hardware
    /// keyboard). A new tab before that opens with the plain motion.
    public static let launchReliefDelay: TimeInterval = 1.3
    /// The status bar turns from the icon field's text color to the app's this far into the dive,
    /// as the opening's edge passes the top of the screen. Left to the splash window's removal,
    /// dark text would sit over a dark app for about 0.3 s.
    public static let splashStatusBarAt: TimeInterval = 0.45
    /// The app starts this much larger under the hole and settles to its size as the hole opens,
    /// so the page comes up toward the viewer instead of sitting flat behind a growing circle.
    public static let splashContentZoom: Double = 1.08

    // MARK: Private's ink, felt (docs/ui-reference.md, "Haptics", signature motions)

    /// The ink at the foot of the window, as it starts to rise or runs out: the soft generator, low. The same
    /// both ways, so the two differ by order and not by strength.
    public static let inkHapticPour = 0.4
    /// The ink at the top, as it settles or lets go: the light generator, lighter still, since it is felt
    /// many times a day.
    public static let inkHapticSettle = 0.3

    // MARK: Private's ink, seen (docs/decisions.md, "Private pours in as ink")

    /// The whole pour in seconds. The surface crosses the window in about 0.4 s of it, the rest is the ink
    /// clearing to the page, so it reads as poured and is over before the next thing done.
    public static let inkPour = 0.66
    /// Over a page the window fills with ink first; then the ink thins over all of the page at once, this
    /// long, inside the pour's time. Clearing from the surface down while it still rises reads as smoke
    /// over a white page.
    public static let inkThins = 0.18
    /// The whole drain: a touch quicker, nobody waits to leave.
    public static let inkDrain = 0.48
    /// The surface's speed as a pour starts and ends, in whole ways a second: off at once under the finger,
    /// then a clear ease into the top.
    public static let inkPourSpeeds = (starts: 3.2, ends: 0.3)
    /// A drain's: it hangs for a frame or two, falls faster and faster, and runs out.
    public static let inkDrainSpeeds = (starts: 0.1, ends: 3.0)
    /// The main wave at its highest, midway up, in points: higher reads as choppy water, lower as a wipe.
    public static let inkWave = 9.0
    /// A longer, lower one that is never noticed: only that no two crests are alike.
    public static let inkSecondWave = 4.0
    /// The main wave's length in points on a phone, and at most in a wide window: a wide one shows more
    /// waves, never a pattern and never one stretched swell.
    public static let inkWaveLength = 320.0 ... 464.0
    /// How many of its own lengths each wave travels sideways in one change; it slows as the surface does.
    public static let inkTravel = (main: 0.62, second: 0.35)
    /// The rock's strength in points at the sides, a phone's and a wide window's. It has settled by a third at
    /// its first turn: one side then leads by about 26 points on a phone and 36 in a wide window.
    public static let inkLean = 22.0 ... 31.0
    /// The rock's period and how fast it settles, in seconds: once through level, then level.
    public static let inkRock = (period: 0.62, settles: 0.26)
    /// The ink's part of the GPU is made again this long after a memory warning took it, in seconds: a key or a
    /// shortcut changes the mode with no press before it to make it on. The shortage is over by then, or a new
    /// warning takes it again.
    public static let inkReturns: TimeInterval = 10
    /// The light on the ink, as shares of full: the rim along the crest, the shade on the page over it, the
    /// highlight under the crest. A still that reads as water, chrome or plastic has too much of them.
    public static let inkLight = (rim: 0.5, shade: 0.24, highlight: 0.06)

    // MARK: Frameless's fold, felt

    /// Turned back within this share of the way, nothing is felt: nothing was seen to turn.
    public static let paperHapticsMinimumWay = 0.1

    // MARK: Launch splash: the fold first (docs/decisions.md, "Launch splash: the fold first")

    /// Every splash folds (cold launches only, `SplashGate`): the P's corner lies flat as paper on
    /// the first frame and turns over to the icon's fold before the dive. Not with Reduce Motion.
    public static let splashFolds = true
    /// Every splash is felt: a tap as the corner lands and a build-up through the dive. The haptic
    /// music's rules apply (`HapticCuePlayer`: the music glyph, Low Power Mode, a hot phone) but
    /// one: another app's audio or a call does not silence the opening. Reduce Motion has none.
    public static let splashHaptics = true
    /// The opening's haptic engine is replaced this often when it fails: a call can refuse or reset
    /// it. Once, as in the haptic music (`introHapticsEngineRestarts`): the opening lasts two seconds.
    public static let splashHapticsEngineRestarts = 1
    /// The wait before that: long enough for the haptic server to be back from a reset, short enough
    /// that the burst, 0.55 s after the first frame, is still felt.
    public static let splashHapticsRestartDelay: TimeInterval = 0.05
    /// The opening's strengths. A phone held in the hand takes the edge off a short tap, and below
    /// about half strength little is left.
    ///
    /// The crackle: from clearly there to strong, and always under the burst.
    public static let splashCrackleHapticIntensity: (from: Double, to: Double) = (0.55, 0.8)
    /// The burst: the motor's full strength and, because a tap alone is over in an instant, a tail
    /// that dies away within `body` seconds. Shorter is a click again; longer is heard as a buzz.
    /// Duller than the grains.
    public static let splashBurstHaptic: (intensity: Double, sharpness: Double, body: Double) = (1.0, 0.45, 0.06)
    /// The mark lying down after it: about the crackle's middle, so it is noticed and stays an echo.
    public static let splashSettleHaptic: (intensity: Double, sharpness: Double) = (0.65, 0.35)
    /// A splash that folds starts turning the corner this long after its first frame, sooner than
    /// `splashHandoff`: iOS's fade from the launch screen takes 0.13 to 0.17 s, and the turn starts
    /// slowly on its eased curve, so it never shows inside the fade. A longer still mark reads as
    /// waiting.
    public static let splashFoldHandoff: TimeInterval = 0.2
    /// On the first-run launch only, the most the first frame waits for the splash's and the fold's
    /// pictures (drawn off the main thread as the scene connects). The intro is up far sooner
    /// than the browser, so without it a fresh install outruns them and has no fold and no
    /// haptics. The system's launch screen covers the wait; past it the launch goes on without them.
    public static let splashFirstRunWait: Double = 0.35
    /// A splash opens with the mark pressed into the icon's paper, and the mark starts to push at it
    /// this long after the first frame's callback. iOS's fade is nearly over by then, so the imprint
    /// stands whole for about 0.15 s; at 0.1 s the paper is not seen. The press and the burst
    /// (`SplashPress`, `SplashRise`) and `splashFoldHandoff` follow before the dive.
    public static let splashRiseHandoff: TimeInterval = 0.2
    /// The corner's roll over the crease (`SplashFold.curve`): a little quicker than the intro
    /// mark's 0.46 s fold, and long enough to read the paper turning over, coral side up.
    public static let splashFoldDuration: TimeInterval = 0.36
    /// The beat between the fold landing and the dive's first movement, so the landing reads as
    /// one event and the dive as the next. The renderer swaps in here, so this is never shorter
    /// than `splashRendererLead`.
    public static let splashFoldSettle: TimeInterval = 0.1
    /// The fold lands as one crisp tap: nearly the full motor, a touch under the dive's peak, which
    /// is the moment the app arrives.
    public static let splashFoldHaptic: (intensity: Double, sharpness: Double) = (0.95, 0.7)
    /// The dive is felt as a build-up: this many taps from the camera's first movement to the
    /// opening clearing the screen, closer together each time (their times go as
    /// `(i / (n - 1))^spacing`, never under `hapticMinimumGap`), rising in strength and sharpness,
    /// the last and strongest one as the zoom completes. The strength rises in even steps from
    /// half: lower, the first half of the dive is hardly felt.
    public static let splashDiveHapticTaps = 7
    public static let splashDiveHapticSpacing: Double = 0.75
    public static let splashDiveHapticIntensity: (from: Double, to: Double) = (0.5, 1.0)
    public static let splashDiveHapticSharpness: (from: Double, to: Double) = (0.3, 0.9)

    // MARK: First run: one logo (docs/decisions.md, "First run: one logo")

    /// On a first run there is no dive: the icon's paper opens outward from under the mark's ring onto the
    /// intro, in this long. About the dive's 0.66 s, so the way in takes as long as on every other start.
    public static let introSheetOpening: TimeInterval = 0.62
    /// The mark starts for its place on the first page, and the dawn out of its window, this long after
    /// the paper started to open: the ring of new paper round the mark is seen first. At once, on the
    /// open Duo, the mark would run out of the hole to the left.
    public static let introSheetLead: TimeInterval = 0.16
    /// The hole comes out from behind the mark and is past the stem's foot this long after: seen for longer,
    /// its edge seems to cut the stem.
    public static let introSheetClearsMark: TimeInterval = 0.08
    /// The dawn starts as a narrow band all round the ring, and comes in within two frames.
    public static let introDawnFade: TimeInterval = 2.0 / 60
    /// The splash's picture of the mark gives way to the intro's own mark, which differs only in its
    /// softer shadow, in this long: done while the mark moves, so the change is not seen.
    public static let introMarkChange: TimeInterval = 0.4
    /// The opening is felt as a build-up like the dive's, in fewer taps for the shorter way, closing
    /// up by the same rule (`splashDiveHapticSpacing`), the last and strongest as the hole's edge passes
    /// the screen's farthest edge. Then nothing: no landing follows.
    public static let introSheetHapticTaps = 6
    public static let introSheetHapticIntensity: (from: Double, to: Double) = (0.45, 1.0)
    public static let introSheetHapticSharpness: (from: Double, to: Double) = (0.3, 0.8)

    // MARK: First run

    /// A short intro on first launch only (docs/ui-reference.md, "First run"), never again after it
    /// is finished or skipped. No permission prompts in it: those wait until a site needs them.
    public static let introShownOnce = true
    /// The gap between the intro's two columns on a wide screen (`IntroRules.columns`): the
    /// intro's 24 pt side margin on each column's inner edge, so the words and the picture read
    /// as two pages. On the Duo's crease it is at least the crease plus `chromeCreaseClearance`
    /// on each side.
    public static let introColumnGutter: Double = 48
    /// The widest the intro's buttons get where the window is regular both ways (the Duo's inner
    /// screen, iPads): a button that spans a 440 pt column reads as a banner. Phones keep the full
    /// column.
    public static let introButtonMaxWidth: Double = 320
    /// The widest the intro's two columns spread on a wide screen with no fold: past it (an iPad
    /// Pro 13-inch in landscape) the words and the picture drift into two islands, so the pair keeps
    /// to the middle.
    public static let introWideMaxWidth: Double = 1000
    /// The tallest the two-column intro grows: past it (an iPad Pro 13-inch in landscape) the
    /// picture, the headline and the buttons drift apart over empty paper, so the spread keeps to
    /// the middle, about 4:3 with `introWideMaxWidth`.
    public static let introWideMaxHeight: Double = 760
    /// The two-column intro's outer margin, between the screen's safe edge and the spread (the
    /// dawn window on one side, Skip's word on the other). The phone's 24 pt side margin; on an
    /// iPad the spread's centering adds to it.
    public static let introWideMargin: Double = 24
    // MARK: Intro soundtrack (docs/research/intro-sound.md)

    /// The first-run intro, the update intros and Passport's sign-up play a quiet bossa under their
    /// slides, whether the ringer is on or off. The volume buttons set its level, and one glyph turns
    /// it and the haptic music off or back on for the app's session, never saved.
    public static let soundtrackEnabled = true
    /// The music never starts at full level: it comes in over this long on an equal-power curve,
    /// from its first rendered sample, so the engine's warm-up sits in the quiet start. The same
    /// fade brings it back after a mute, a lock, a return to the front, another app's audio ending
    /// or a call. Not so long that the music seems gone.
    public static let soundtrackFadeIn: Double = 1.6
    /// The glyph or Settings turning the music Off: out over this long, equal-power.
    public static let soundtrackMuteFade: Double = 1.2
    /// Another app's audio began: out over this long.
    public static let soundtrackOtherAudioFade: Double = 0.8
    /// A link or a page takes over (a command arrived, the intro's scene ended it): out over this
    /// long instead of a cut.
    public static let soundtrackTakeoverFade: Double = 0.3
    /// A slide change's mix moves over this long: it ends as the new step's parts settle
    /// (`IntroMotion.stepSettle`, 0.72 s).
    public static let soundtrackSceneFade: Double = 0.6
    /// The stems fade out over the step's lift (0.22 s) plus the dissolve (0.5 s): silent when
    /// the intro is gone.
    public static let soundtrackEndFade: Double = 0.7
    /// Out when Plain is no longer in front (an alert, the app switcher, a lock: iOS may suspend
    /// Plain before it ends, which is fine), back with the fade-in's length.
    public static let soundtrackDuckFade: Double = 0.5
    /// The music's level while VoiceOver runs: about 8 dB down, so speech sits clearly on top
    /// while the music still carries the intro. Turning VoiceOver on or off mid-intro moves it over
    /// `soundtrackVoiceOverFade`, never a jump.
    public static let soundtrackVoiceOverLevel: Double = 0.4
    public static let soundtrackVoiceOverFade: Double = 0.8
    public static let soundtrackReturnFade: Double = soundtrackFadeIn
    /// "At once" for sound: short enough to read as a cut, long enough not to click. Also the
    /// least time before an ending chord, so a cleared stinger is gone before it lands.
    public static let soundtrackCutFade: Double = 0.06
    /// How far ahead the players' shared start is set once the engine runs, so every player is
    /// told its first sample before that sample comes.
    public static let soundtrackStartLead: Double = 0.05
    /// A one-shot is scheduled two I/O buffers plus this margin ahead (never more than the cut
    /// fade), so it is never asked for a moment already rendered.
    public static let soundtrackSchedulingMargin: Double = 0.01
    /// Moving levels are stepped this often; the mixer smooths between steps (a 0.4 s ramp stays
    /// within -40 dB of the ideal one, SoundtrackGraphTests).
    public static let soundtrackLevelStep: Double = 0.005
    /// While an intro is silent for anything but the user's own Off, Plain looks this often whether
    /// that is over (a few property reads, and a new try of a failed engine). Also how long another
    /// app must be reported before the music button shows Off: iOS can report an app that has just
    /// stopped for about a second.
    public static let soundtrackLook: Double = 2.0
    /// The engine is released this long after a fade has ended, so its last buffer is out.
    public static let soundtrackReleasePadding: Double = 0.03
    /// A slide change's figure is skipped when the last one began under this many beats before:
    /// tapping Next quickly gives a moving mix, not a pile of figures.
    public static let soundtrackStingerGapBeats: Double = 2

    // MARK: Intro haptic music (docs/research/intro-haptics.md)

    /// The intro's music is also felt: a haptic companion made from the soundtrack's own notes. It
    /// plays while the music's clock runs and the music is heard (`introHapticsSilentVolume`), and
    /// the music's one glyph turns both off and on.
    public static let introHapticsEnabled = true
    /// Every hit of the haptic music is crisp, not mushy. A bass note is a sharp tap on its onset
    /// (a transient) with a brief tail under it, so the beat is clearly defined and never a swell. A
    /// note held a beat or more gets the longer tail; the short pickup notes between get the
    /// shorter one.
    public static let introHapticsBassDuration: Double = 0.06
    public static let introHapticsBassPickupDuration: Double = 0.04
    /// The tail's strength against its onset's: body under the tap, never louder than it.
    public static let introHapticsBassTailLevel: Double = 0.6
    /// Louder notes are felt a little more: intensity = base + span x velocity (0 to 1).
    public static let introHapticsBassIntensity: (base: Double, span: Double) = (0.75, 0.25)
    /// The bass line's contour, not its pitch: sharpness from `low` at D2 (MIDI 38) to `high` an
    /// octave up.
    public static let introHapticsBassSharpness: (low: Double, high: Double, lowPitch: Int, octave: Int) = (0.25, 0.55, 38, 12)
    /// How fast the tail dies away (Core Haptics' decay time, seconds): over its own length.
    public static let introHapticsBassDecay: Double = 0.06
    /// The brushes' cross-stick: crisp, clearly not the bass.
    public static let introHapticsRhythmIntensity: (base: Double, span: Double) = (0.60, 0.20)
    public static let introHapticsRhythmSharpness: Double = 0.80
    /// The drum in score.json that is felt (not the shaker or the swirl: constant eighths buzz).
    public static let introHapticsRhythmDrum = "sideStick"
    /// A slide change's figure: four taps rising in sharpness.
    public static let introHapticsStingerIntensity: Double = 0.90
    public static let introHapticsStingerSharpness: (first: Double, step: Double) = (0.60, 0.10)
    public static let introHapticsStingerNotes = 4
    /// One warm, full close on the ending's chord.
    public static let introHapticsEnding: (duration: Double, intensity: Double, sharpness: Double, decay: Double) = (0.20, 1.0, 0.10, 0.8)
    /// The loop's notes stay just under the downbeats, the figures and the ending, which may use
    /// the full motor.
    public static let introHapticsLoopIntensityCap: Double = 0.95
    public static let introHapticsPeakIntensity: Double = 1.0
    /// A pluck, never a buzz.
    public static let introHapticsMaxContinuous: Double = 0.20
    /// The motor is on for at most this share of any 20 s: felt as music, not as a phone that
    /// keeps vibrating. A transient counts as `introHapticsTransientLength`.
    public static let introHapticsMaxDuty: Double = 0.20
    public static let introHapticsDutyWindow: Double = 20
    public static let introHapticsTransientLength: Double = 0.03
    /// Two touches this close read as one, as in the UI. A touch also never starts while a pluck
    /// still sounds, so two never stack into something stronger than either.
    public static let introHapticsMinimumGap: TimeInterval = hapticMinimumGap
    /// The companion plays as long as the music plays on a slide. One pattern covers this far ahead
    /// (more than the 16-bar loop's 40 s); a fresh one replaces it a lead before each loop's start,
    /// and never later than `introHapticsRefresh`, so the engine never holds an endless pattern,
    /// every loop starts from the clock, and the duty and spacing hold across the swap.
    public static let introHapticsPatternLength: Double = 50
    public static let introHapticsRefresh: Double = 45
    /// The bass note on each bar's first beat is the chord change (one chord a bar): it is struck
    /// at the full motor, so the bar is felt.
    public static let introHapticsDownbeat: (intensity: Double, sharpness: Double) = (1.0, 0.15)
    /// Where the brushes rest, the guitar's comping is the rhythm that is heard: its strums are
    /// felt as the rhythm's taps (one tap a strum, its first string). Not where the bass doubles
    /// it: the bass's pluck is that note.
    public static let introHapticsGuitarStrumBeats: Double = 0.1
    /// After a UI haptic the music is quiet this long: the UI haptic is felt alone, and the
    /// music is back on its next note.
    public static let introHapticsDuckHold: Double = 0.18
    /// How long a resolve waits for the ending's clip to be scheduled before it just ends.
    public static let introHapticsEndingWait: Double = 0.5
    /// A new pattern starts this far ahead, so its first touch is never asked for the past.
    public static let introHapticsLead: Double = 0.025
    /// The Taptic Engine's own delay from a scheduled event to the felt hit, taken off every
    /// touch's time. Apple publishes no figure, and Core Haptics schedules on its own engine clock,
    /// which already includes its output path: 0 unless a device measurement says otherwise
    /// (`-PlainIntroHapticsOffsetMs`).
    public static let introHapticsTapticLatency: Double = 0
    /// The design target for felt against heard (judged on the device).
    public static let introHapticsSyncTarget: Double = 0.02
    /// One recovery of the haptic engine per run; after that the intro matters more.
    public static let introHapticsEngineRestarts = 1
    /// The user asked the phone to save power: decorative haptics are the first thing to drop.
    public static let introHapticsOffInLowPower = true
    /// The haptic music is felt only while the music is heard: with no sound the taps follow
    /// nothing, so they read as a fault. It stops at once when the device's volume reaches this
    /// level (or the sound is lost: headphones pulled, a failed engine) and comes back on the
    /// music's fade-in. The session is `.playback`, so the Silent switch is not a condition. Zero,
    /// not a step above: iOS's lowest step (1/16) is quiet but heard. Until the first reading of
    /// the volume, it counts as not heard. The splash's haptics and the intros' opening tap are
    /// one-off moments and play whatever the volume.
    public static let introHapticsSilentVolume: Float = 0
    /// Muted by the device's volume, the music glyph shows Off, and its tap opens the system's
    /// own volume slider beside it (no API sets the volume). Once the volume is up, the slider stays
    /// this long after its last change, so it never leaves from under a finger still sliding.
    public static let introVolumeSliderLinger: Double = 1.2
    /// The same for a hot phone: off at `ProcessInfo.ThermalState.serious` and above.
    public static let introHapticsOffAtSeriousThermal = true
    /// iOS cannot tell an app the Silent switch's state (Apple QA1417), so the companion plays
    /// along with the music instead of only when it is muted.
    public static let introHapticsFollowSilentSwitch = false
    /// Scenes with no companion though their bass plays: typing a handle (the keyboard has its
    /// own key haptics, which Plain cannot observe), and the splash, whose haptic is the mark's
    /// landing `tap`.
    public static let introHapticsQuietScenes: Set<String> = ["passportHandle", "splash"]

    /// The intro's default-browser step and the empty-tab "Set as Default Browser" card. They need
    /// Apple's default-browser entitlement (`com.apple.developer.web-browser`): without it Plain
    /// can't be chosen, and the prompts would point at a choice that is not there.
    public static let defaultBrowserPromptsEnabled = true
    /// How old the system's "not the default" gets before Plain asks again ("is the default" has its
    /// own wait, `defaultBrowserProofLasts`): 30 days. Someone who picked Plain in Settings on their
    /// own stops seeing the asks within a month (sooner when a link from another app opens Plain).
    public static let defaultBrowserRecheckInterval: TimeInterval = 30 * 24 * 60 * 60
    /// The scheduled asks (the first, and the recheck above) run only while fewer than 2 answers
    /// came in the last year. The system answers an app at most four times a year
    /// (`UIApplication.isDefault(_:)`), so at least two stay for the return from Settings after
    /// an offer's button (the ask that matters most).
    public static let defaultBrowserScheduledAnswers = 2
    /// How long "Plain is the default" is believed with no new proof before the system is asked: 5
    /// days. Every web link from another app is a new proof; five days without one is longer than a
    /// quiet weekend, and soon enough to notice another browser within the week. If the system
    /// refuses, Plain stops claiming to know, and the offers show.
    public static let defaultBrowserProofLasts: TimeInterval = 5 * 24 * 60 * 60
    /// The system said "still the default" after such a silence: few links are normal for this
    /// person, so from then on the silence has to last 30 days.
    public static let defaultBrowserQuietProofLasts: TimeInterval = 30 * 24 * 60 * 60
    /// Those later checks run only while fewer than 3 answers came in the last year, so one stays
    /// for the return from Settings. The first check may use the last answer: a switch nobody
    /// notices offers nothing, and then there is no return to keep an answer for.
    public static let defaultBrowserQuietAnswers = 3
    /// The intro's default page asks the system after at most 2 trips to Settings. With the ask
    /// after the splash that is three of the year's four answers, so one is left for later. A third
    /// trip still opens Settings; its return only offers the way on.
    public static let defaultBrowserIntroTrips = 2
    /// And only while fewer than 3 answers came in the last year: someone who used Plain before the
    /// page existed may have spent some, and one of the four still stays for later.
    public static let defaultBrowserIntroAnswers = 3
    /// After a rate-limit error without a retry date, or any other failure, Plain waits a day
    /// before asking again (meanwhile the last answer, or else the card, stands): failures don't
    /// repeat on every return to the app.
    public static let defaultBrowserRetryFallback: TimeInterval = 24 * 60 * 60
    /// The system answers an app at most this many times a year (`UIApplication.isDefault(_:)`): a
    /// later ask's trip past them opens Settings and asks nothing.
    public static let defaultBrowserYearlyAnswers = 4
    /// The first later ask waits for the calendar day after the intro ended: never twice on the
    /// day someone met Plain, and soon enough that they still remember why it matters. The same after
    /// an update intro with the default-browser page.
    public static let defaultBrowserFirstAskDays = 1
    /// The second waits 14 calendar days after the first ended (docs/decisions.md, "Two later asks
    /// for the default browser"): two weeks of browsing is a new reason to say yes.
    public static let defaultBrowserSecondAskDays = 14
    /// Every later one waits 30 calendar days: it is a reminder, so it never stops while Plain is not
    /// the default, and once a month in an empty field is easy to pass over.
    public static let defaultBrowserAskEveryDays = 30
    /// An ask nobody answers ends after 3 different days on screen: seen, and passed over.
    public static let defaultBrowserAskDaysSeen = 3
    /// A day counts once the ask has been in sight for a second, so one that flashes by on the way
    /// to a page doesn't use up the days.
    public static let defaultBrowserAskInSight: Duration = .seconds(1)

    // MARK: Sign-in (docs/research/sign-in.md)

    /// Passkeys (WebAuthn) in web pages. They need the `com.apple.developer.web-browser`
    /// entitlement: with it `WKWebView` handles passkeys for every site itself
    /// (`...web-browser.public-key-credential` is macOS only). Off, for a build signed without it,
    /// pages are told this browser has no passkey authenticator, so sites offer their password
    /// sign-in, and a request a site makes anyway gets one short toast that says why.
    public static let passkeysEnabled = true
    /// Passwords come from iOS AutoFill (the Passwords app and every password manager the user
    /// turned on in Settings), in the keyboard's suggestion bar, as in Safari. On web fields the
    /// system shows it only to apps with the web-browser entitlement. Plain keeps no password store
    /// of its own: a second place for passwords is one more to keep in sync.
    public static let passwordsFromSystemAutoFill = true

    // MARK: Page

    /// Page zoom steps, Safari's set: fine steps near 100% where people adjust, bigger ones past
    /// 150% where they only want "much larger". Every zoom lands on one of these, so a site's
    /// remembered zoom always matches a step.
    public static let pageZoomSteps: [Double] = [0.5, 0.75, 0.85, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    // MARK: Desktop or mobile across the fold (docs/research/content-mode.md)

    /// The page on screen follows the fold: open, it switches to the desktop site; closed, to the
    /// mobile site, by reloading in place when nothing would be lost (no typed text, form result,
    /// media, download, Find or translation). Otherwise it keeps its mode until the next
    /// navigation. A per-site choice from Desktop Site always wins. No setting: the wrong site on
    /// either screen looks broken, and nobody wants to pick per fold.
    public static let contentModeFollowsFold = true
    /// The check waits this long after a fold, unfold or pane change settles, so a fold then a
    /// quick unfold (or a rotation's several passes) reloads nothing, and the reload never
    /// competes with the fold's own animation. Longer feels like the page ignored the fold.
    public static let contentModeSettleDelay: Duration = .milliseconds(450)
    /// A tab coming on screen in the other mode (a background tab after a fold) is checked this
    /// long after it is attached: after the layout pass that sizes its pane.
    public static let contentModeAttachDelay: Duration = .milliseconds(150)
    /// The page's picture stays over it for at most this long while it reloads in the new mode,
    /// then fades: a slow network must not leave a frozen page. Its place is still put back when
    /// the page finishes, unless the user has scrolled since.
    public static let contentModeCoverLimit: Duration = .milliseconds(2500)
    /// The page's answer before a switch (does it hold typed text, a focused field?) may take
    /// this long. Nothing waits on it (the fold has settled), and a page that misses it keeps its
    /// mode, so it is longer than the engine's usual 400 ms reply limit.
    public static let contentModeProbeTimeout: Duration = .seconds(1)
    /// The picture's crossfade to the reloaded page: short enough to read as the same page, long
    /// enough that the change of layout is not a jump cut.
    public static let contentModeCrossfade: Double = 0.2
    /// No skipping the reload for pages that look responsive: many big sites serve another page to
    /// a desktop user agent at the same address, and a page with a device-width viewport can still
    /// sniff it. A needless reload costs a second behind the picture; a missed one leaves the phone
    /// site on the big screen.
    public static let contentModeSkipsResponsivePages = false

    // MARK: Dark pages (docs/research/dark-mode.md)

    /// Page appearance starts unchosen, which shows every site as it was made (docs/decisions.md,
    /// "Page appearance"): every converting engine gets some pages wrong, and a user who chose Dark
    /// or Light forgives a broken page and knows where the control is. The first page that could use
    /// it suggests it once (`DarkPagesSuggestion`).
    public static let defaultPageAppearance: PageAppearance? = nil
    /// The light check on a page dark pages doesn't apply to waits this long after the page's
    /// load event (ms), so it never competes with the page's own first work.
    public static let darkPagesCheckDelay = 250
    /// The light check's slices (ms of script each): the rule scan resumes in the next task, so a
    /// page with tens of thousands of rules never holds a frame for it.
    public static let darkPagesCheckSlice = 4.0
    /// Points of the viewport the light check samples (each the first opaque background up its
    /// ancestors): the center and the four quarter points. A picture, video or canvas leaves the
    /// vote. A page counts as mostly light when at least this many of the other points show a light
    /// background (all of them when fewer are left, and at least two), so a white root under a dark
    /// app shell, or a page that is all pictures, is not offered, while one with a full-width picture
    /// is. The darkening itself judges only the root, so anything this passes is darkened.
    public static let darkPagesLightSamplesNeeded = 3
    /// Toward dark, the site's own text on a surface it made dark or mid-toned stands when the
    /// pair reads at least this well (WCAG's 3:1 for large text and controls): white on a brand
    /// blue at 4.2:1 is the site's design, and "fixing" it to 4.5 can only flip it dark.
    public static let darkPagesAsMadeContrast = 3.0
    /// A gallery goes on: two pictures over the check points are one when a third of their size
    /// follows within their own gap plus this share of a picture's height (room for a caption).
    /// A third one further off (after an article's prose) is another illustration.
    public static let lightPagesGalleryGap = 0.25
    /// The suggestion waits this long after the page was checked, so it never shows during a
    /// load, and the page has a moment to be read first.
    public static let darkPagesSuggestionDelay = Duration.seconds(2)
    /// How long the suggestion stays: twice the toast's 4 s, since it asks a question with two
    /// answers. While VoiceOver runs it stays until answered or the page changes.
    public static let darkPagesSuggestionDuration = Duration.seconds(8)
    /// The crossfade between a page's light and dark rendering when the user switches it: long
    /// enough to read as one change, as short as the app's theme crossfade allows (0.3 s).
    public static let darkPagesCrossfade: TimeInterval = 0.25
    /// The longest the crossfade waits for the page to say it changed before fading anyway.
    public static let darkPagesCrossfadeTimeout = Duration.milliseconds(600)
    /// A page counts as light, and is darkened, when its background's relative luminance (0 for
    /// black, 1 for white) is at least this: about #BCBCBC. Mid greys and every dark or colored
    /// background a site chose stay as they are; a page with no background of its own shows on
    /// the browser's white canvas and counts as white.
    public static let darkPagesLightBackground = 0.5
    /// Style rules read per page when looking for `prefers-color-scheme: dark`. Large sites have
    /// 10–30 thousand; a dark design's rules sit in any of them, but reading more than this costs
    /// more than a frame on a slow phone, and the background check catches the rest.
    public static let darkPagesMaxRulesRead = 20_000
    /// Darkening works per color, by the role the color plays, in OKLab lightness (L, 0 black to
    /// 1 white), keeping hue and as much chroma as fits. Backgrounds lighter than
    /// `darkPagesBackgroundThreshold` turn dark, white landing on `darkPagesBackgroundLightness`;
    /// darker ones (a black hero, a saturated brand button) stay as the site made them. 0.21 is
    /// about #181818, a step off black so cards and shadows still read. 0.62 keeps mid-tone brand
    /// colors and catches every light grey section, card and tint.
    public static let darkPagesBackgroundLightness = 0.21
    public static let darkPagesBackgroundThreshold = 0.62
    /// Text darker than `darkPagesTextThreshold` turns light, black landing on
    /// `darkPagesTextLightness`; lighter text stays. The line between them is continuous (0.66 maps
    /// to itself), so greys keep their order. 0.94 is about #e8e6e3: bright, short of glaring white.
    public static let darkPagesTextLightness = 0.94
    public static let darkPagesTextThreshold = 0.66
    /// Borders and rules: light ones turn into a grey that still shows on the dark page (white
    /// becomes 0.30, a typical #d2d2d7 hairline 0.37); dark ones stay.
    public static let darkPagesBorderLightness = 0.30
    public static let darkPagesBorderThreshold = 0.55
    /// A dark box (a card, a panel) on a light section that dark pages darkened would melt into
    /// it: when the two differ by less than this contrast ratio, the box is lifted to the
    /// section's lightness plus `darkPagesLift` (OKLab L). 1.15 lifts a #1d1d1f card on a #f5f5f7
    /// section (1.03 once darkened) and leaves a black hero on a white page (1.19) black.
    public static let darkPagesLiftBelowContrast = 1.15
    public static let darkPagesLift = 0.05
    /// Text whose contrast with what is behind it falls under this (WCAG AA for body text) is made
    /// lighter or darker until it passes.
    public static let darkPagesMinimumContrast = 4.5
    /// Script time spent in the first frame on elements the style sheets can't reach (inline
    /// styles, legacy color attributes, sheets from another origin, icons, contrast fixes). The
    /// page's top is first in the document, so this covers the visible area; the rest is done in
    /// idle slices of `darkPagesSliceBudget`, which never hold a frame.
    public static let darkPagesFirstFrameBudget = 4.0
    public static let darkPagesSliceBudget = 5.0
    /// An inline SVG with a fill or stroke at least this colorful (0 grey, 1 a pure hue) is a
    /// logo or an illustration and keeps its colors; one in greys is an icon that flips with the
    /// text so it stays visible. 0.25 keeps brand colors and leaves near-greys to flip.
    public static let darkPagesColoredSVGChroma = 0.25
    /// Shapes read per inline SVG for that check: a logo shows its colors in its first few shapes.
    public static let darkPagesSVGShapesChecked = 24
    /// A black-and-white logo picture (a dark mark on a transparent ground) is inverted on a
    /// darkened page when it is at most this big on the page (CSS pixels): a wordmark or an icon,
    /// never a photo or an illustration.
    public static let darkPagesLogoMaxWidth = 640
    public static let darkPagesLogoMaxHeight = 240
    /// Pictures read per page for that check, each from a copy this many pixels across: a page
    /// has a few logos, and 64 pixels show whether a mark is grey on clear in well under 1 ms.
    public static let darkPagesLogosRead = 16
    public static let darkPagesLogoSample = 64
    /// How far the mark is inverted: black lands near the darkened text's light grey, not on
    /// pure white, which would glare next to it.
    public static let darkPagesLogoInvert = 0.92
    /// What counts as such a mark: at least this share of the picture see-through, of the rest
    /// at most these shares colored or white (a two-tone or colored picture is a design, not a
    /// wordmark), and showing under this contrast against what is behind it (it would vanish).
    public static let darkPagesLogoClearShare = 0.15
    public static let darkPagesLogoColoredShare = 0.04
    public static let darkPagesLogoWhiteShare = 0.15
    public static let darkPagesLogoVanishingContrast = 3.0
    /// Custom elements defined after the page's walk met them attach their shadow roots late;
    /// they are looked for again this many milliseconds after load (and on every batch and
    /// scroll), covering components that load with the page and the slow ones after.
    public static let darkPagesLateComponentChecks = [300, 1_500, 4_000]
    /// Content and style sheets a page adds after load are darkened in batches at most this many
    /// milliseconds apart, so an infinite-scroll page costs one pass per burst, not one per node.
    /// While the page is still loading, batches run every frame instead.
    public static let darkPagesWatchDelay = 100
    /// A page that drops Plain's style sheets without touching its DOM gets them back on the next
    /// scroll or touch, checked at most this many milliseconds apart (and once more after a
    /// burst).
    public static let darkPagesSheetCheckInterval = 500
    /// Cached CSS value rewrites kept per page (`scanCache` for plain values and `varScanCache`
    /// for values with `var()`, cleared when `kindsVersion` advances or the cap is reached). Covers
    /// large style sheets without letting dynamic pages grow memory without bound.
    public static let darkPagesScanCacheLimit = 20_000
    /// Longest CSS value (UTF-16 code units) and most unknown variable names a `var()` scan cache
    /// entry may retain. Only outermost `var()` scans under both limits are cached, so deeply nested
    /// fallbacks never retain quadratic copies.
    public static let darkPagesVarScanCacheMaxLength = 512
    public static let darkPagesVarScanCacheMaxUnknowns = 16

    // MARK: Page appearance, toward light (docs/research/notes.md, "Page appearance, both ways")

    /// Light lightens a page made only in dark with the same engine, mirrored. A page counts as
    /// dark, and is lightened, when its background's relative luminance is under this: about
    /// #505050. Mid greys and colored backgrounds (a red or a blue brand page) are a design, not
    /// a dark theme, and stay; the gap up to `darkPagesLightBackground` is neither light nor dark.
    public static let lightPagesDarkBackground = 0.08
    /// Backgrounds darker than `lightPagesBackgroundThreshold` (OKLab L) turn light, black landing
    /// on `lightPagesBackgroundLightness`: about #F0F0F0, a soft paper. 0.5 keeps mid-tone brand
    /// colors and catches every dark surface.
    public static let lightPagesBackgroundLightness = 0.955
    public static let lightPagesBackgroundThreshold = 0.5
    /// Dark surfaces keep their order: a dark design raises a card by making it lighter than the
    /// page, and so does a light one. From black's soft paper they rise to
    /// `lightPagesRaisedLightness` (nearly white) at `lightPagesRaisedAt` (about #353535, the
    /// lightest surface dark designs use). Mirrored instead, the page comes out lightest and every
    /// raised card greyer than it.
    public static let lightPagesRaisedLightness = 0.995
    public static let lightPagesRaisedAt = 0.34
    /// The ease of the curves' far ends: backgrounds between `lightPagesRaisedAt` and the
    /// threshold (mid greys) come back down to meet it, and dark borders spread up from it, both
    /// by this power, so the usual values land near the light end.
    public static let lightPagesCurvePower = 4.0
    /// A dark shadow keeps its color toward light and this share of its opacity: one drawn to
    /// show on a dark page (black at 50%) is a heavy grey smear on a light one.
    public static let lightPagesShadowAlpha = 0.3
    /// Text lighter than `lightPagesTextThreshold` turns dark, white landing on
    /// `lightPagesTextLightness`: about #1B1B1B, short of pure black. Greys keep their order.
    public static let lightPagesTextLightness = 0.22
    public static let lightPagesTextThreshold = 0.5
    /// Borders and rules: dark ones turn into a grey that still shows on the light page (black
    /// becomes 0.90, a typical #30363d hairline 0.87); light ones stay.
    public static let lightPagesBorderLightness = 0.90
    public static let lightPagesBorderThreshold = 0.6
    /// A dark background this see-through or more is a scrim over a picture or the dimmer behind
    /// a dialog, not a surface: it stays dark. Lightened, it would wash out the photo and the white
    /// caption on it.
    public static let lightPagesScrimAlpha = 0.75
    /// A page is dark for what it shows, not by design, and is left as made, when one video,
    /// canvas, embedded object or code editor covers this share of the screen, or pictures show at
    /// `lightPagesPicturePoints` of the five points the checks look at (a photo viewer, a gallery).
    /// Four, not three: a hero across the Duo's inner screen covers the center and the top two
    /// points of an ordinary article. One picture alone at those points is a viewer only on a page
    /// that doesn't scroll (under one and a half screens); a gallery shows three or more different
    /// pictures, or two on a page with a third of their size (within a tenth). A picture or player
    /// that shows nothing has no vote. The first `lightPagesContentRead` such elements are measured
    /// (layout reads only).
    public static let lightPagesContentShare = 1.0 / 3.0
    public static let lightPagesPicturePoints = 4
    public static let lightPagesContentRead = 300

    // MARK: Translate Page (docs/research/translate.md)

    /// Pages are translated on the device with Apple's Translation framework, never on a server:
    /// the page's text stays on the phone, and it works offline once a language is downloaded.
    public static let translationOnDevice = true
    /// "Translate Page" shows in the page menu only on a page in a language the user doesn't read
    /// (their preferred languages in iOS Settings); there is no setting for "always translate".
    /// Once a tab is translated, its next pages in the same language translate by themselves,
    /// until Show Original.
    public static let translationFollowsTab = true
    /// A foreign page gets one quiet hint, once ever: a toast naming the page's language with a
    /// Translate button. After that, the page menu is the only way (no banners, ui-reference).
    public static let translateHintShownOnce = true
    /// Characters of the page's text the language check reads: enough for the recognizer to be
    /// sure (it is reliable from a few hundred), small enough to cost nothing per page.
    public static let translateSampleLength = 2_000
    /// The recognizer's answer is used at this confidence or more; below it the page's own
    /// `<html lang>` decides, and with neither the page isn't offered for translation.
    public static let translateDetectionConfidence = 0.6
    /// One request to the translator holds at most this many characters and text pieces: a
    /// screenful of text comes back in one or two answers, and the first lands quickly.
    public static let translateBatchCharacters = 1_500
    public static let translateBatchCount = 40
    /// Requests waiting on the translator at once: enough to keep it busy, few enough that text
    /// near the screen is never stuck behind text far below it.
    public static let translateBatchesInFlight = 2
    /// Text a translated page adds (infinite scroll, a chat, a live score) is translated in
    /// batches at most this many milliseconds apart, not once per change.
    public static let translateMutationDelay = 250
    /// Text is translated once it is within this distance of the screen (a CSS margin): one and a
    /// half screens ahead, so scrolling at reading speed never shows the original.
    public static let translateLookahead = "150%"
    /// Translate Page gives up when the first screen of text has not come back this long after
    /// the translator started: the page shows its own text again and the tab says it couldn't
    /// translate, instead of staying on Translating with no way out. On-device translation answers
    /// a screenful in a second or two, so only a page that will never report waits this long.
    public static let translateFirstPassTimeout: Duration = .seconds(20)

    // MARK: Print and Save as PDF (docs/research/print-pdf.md)

    /// Regions whose standard paper is US Letter (ISO 3166 codes); everywhere else gets A4. A
    /// saved PDF should print on the paper in the drawer, and nobody wants to pick a size.
    public static let letterPaperRegions: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "GT", "CR", "PR"]
    /// Half an inch: what Safari and most printers leave, enough that no printer clips text.
    public static let exportMargin: Double = 36
    /// How long Print and Save as PDF wait for lazily loaded pictures before going ahead without
    /// the stragglers: enough for a normal connection, and the sheet still feels immediate.
    public static let exportImageWait = Duration.milliseconds(800)
    /// A saved PDF's name is the page title cut to this many characters: long titles stay
    /// recognizable in Files without becoming a paragraph.
    public static let exportFileNameLength = 100
    /// A PDF longer than this many pages says "Saving as PDF…" while it is made: about where the
    /// export passes 150 ms, the wait a person starts to notice.
    ///
    /// No delay before the cue: the page count is known early, and a timer could not fire while the
    /// main thread is held. The cue is committed to the screen before the hold instead, so it shows
    /// through it (`PageExport.pdf`).
    public static let exportProgressPages = 20

    // MARK: Cookie banners (docs/research/cookie-banners.md)

    /// Cookie consent banners are answered automatically, rejecting wherever the banner offers it:
    /// nobody reads them, and a banner covering the page is the opposite of "the page gets the
    /// screen". A site that breaks can be turned off in Site Settings, remembered for it.
    public static let cookieBannersHandled = true
    /// How many times the engine looks for a banner on a page (autoconsent's default): banners
    /// that load late are still found, and a page without one stops costing anything after it.
    public static let cookieBannerDetectRetries = 20
    /// How many generic rules the engine checks before it lets the page run. WebKit's pause between
    /// batches costs a few milliseconds: autoconsent's 25 makes about 40 of them and keeps a page
    /// that locks scrolling under its banner locked for longer. 100 avoids that without blocking the
    /// page longer (docs/decisions.md, "Cookie banners").
    public static let cookieBannerDetectionBatchSize = 100
    /// Known banners are hidden from the first frame while they are judged, so they never flash;
    /// after this many milliseconds a banner the engine could not answer shows again.
    public static let cookieBannerPrehideTimeout = 2_000
    /// A page is watched for signs of a consent manager until this many milliseconds after it
    /// loads; only then does the engine go into it. Consent managers load with the page or soon
    /// after, and the EasyList Cookie List still hides a banner that comes later.
    public static let cookieBannerWatchMilliseconds = 5_000
    /// A banner answered this many times on one site within `cookieBannerLoopWindow` (a page that
    /// reloads itself after each answer) means the answer doesn't stick: the site is left alone
    /// for the rest of the launch instead of reloading forever.
    public static let cookieBannerLoopLimit = 3
    public static let cookieBannerLoopWindow = Duration.seconds(60)

    // MARK: Address bar

    /// Suggestions older than this are useless while typing; give up and show what we have.
    public static let suggestionTimeout = Duration.milliseconds(1_000)
    /// When no cached answer fits a keystroke, the previous keystroke's engine rows stay this long
    /// while the new answer is on its way, so they change in one step instead of leaving and coming
    /// back. Longer than a warm connection's answer (about 90 ms), short enough that rows for the
    /// old text never linger.
    public static let suggestionHoldWindow = Duration.milliseconds(120)
    /// Engine suggestions kept per keystroke: enough to choose from, few enough to scan at a glance.
    public static let maxSearchSuggestions = 6
    /// History and favorite rows per keystroke, so pages never push search suggestions off screen.
    public static let maxPageSuggestions = 4
    /// One typed character means a site ("g" for github.com), not a word in a page title, so
    /// shorter input matches only addresses that start with it.
    public static let minTitleSearchLength = 2
    /// The address field completes a site from the first typed character ("g" + "ithub.com"): one
    /// letter already picks the top row, and the field and that row name the same page
    /// (`InlineCompletion`). Backspace takes a completion away.
    public static let inlineCompletionMinLength = 1
    /// The drawn completion's highlight: the field's tint at this strength, as UIKit draws a text
    /// selection, so it reads as selected text that the next key replaces.
    public static let inlineCompletionHighlightAlpha = 0.25
    /// How far (pt) the text's start may sit from the field's edge and still count as unscrolled
    /// and laid out from the leading edge: the caret's own width and rounding, never a scroll.
    public static let inlineCompletionEdgeSlack = 4.0
    /// Total rows in the suggestion list; fits above the keyboard on the Duo's outer screen.
    public static let maxAddressBarSuggestions = 8
    /// Open tabs the address bar offers as "Switch to Tab" rows while typing, nearest the field.
    /// They take page rows' places (`maxPageSuggestions`), so two leave room for the two best
    /// pages (docs/decisions.md, "Find an open tab").
    public static let maxTabSuggestions = 2
    /// Open tabs the Search Tabs sheet lists for one query: more than a screen, and past it the
    /// section says to type more.
    public static let tabSearchOpenLimit = 50

    /// Recently visited pages the focused address bar shows before typing. Four read at a glance and
    /// leave room for favorites, the page itself and a copied link above the keyboard on the Duo's
    /// outer screen.
    public static let focusRecentPages = 4
    /// How many of the newest visits `recentPages` reads to find that many distinct pages: enough
    /// for a few reloads and back-and-forth, bounded so the read stays an index scan.
    public static let recentPagesScan = 64
    /// Recently closed tabs the focused address bar offers to reopen: the last two batches, the
    /// ones people still remember closing.
    public static let focusClosedTabs = 2
    /// Unread Reading List pages the focused address bar offers: the two saved last, the ones
    /// still meant for "later today".
    public static let focusReadingList = 2
    /// How long the copy button in the address bar shows its check mark: long enough to read,
    /// short enough to copy again.
    public static let copiedConfirmation: TimeInterval = 1.2
    /// The open search sheet's top edge, as a share of the screen's height: high enough for rows
    /// over the keyboard, low enough that the page above stays a place to tap back to.
    public static let searchSheetTopShare = 0.187
    /// Under this height in points (a phone on its side) the search sheet starts right under the
    /// safe area: the keyboard takes more than half the screen there, and the rows need the rest.
    public static let searchSheetShortScreen = 560.0
    /// A drag released with the search sheet less open than this collapses it; more springs back.
    /// A little over a quarter of the way down: a deliberate pull, not a brush.
    public static let searchSheetCollapseProgress = 0.72
    /// A flick down this fast (points per second) collapses the search sheet from anywhere, and a
    /// flick up this fast keeps it: the tab cards' flick, so one hand speed means "throw" everywhere.
    public static let searchSheetFlickVelocity = 500.0
    /// Dictation in the search field stops after this long without a new word, before or after
    /// speech: the limit Apple documents for the keyboard's own dictation. A pause to think never
    /// ends it, and a forgotten microphone does not stay open.
    public static let dictationQuietEnd = Duration.seconds(30)
    /// Nothing heard at all for this long after the tap: the microphone swells once, to say that it
    /// still listens. About when people expect something to happen, and over twice the slowest pause
    /// Apple measured in people who stutter (3.84 s).
    public static let dictationNudge = Duration.seconds(8)
    /// A result this long after the one before it can start a new utterance; a correction of the
    /// words on screen comes sooner.
    public static let dictationPause = Duration.seconds(1)
    /// A recogniser that ends by itself is followed by a new one on the same microphone; two in a
    /// row that lasted less than this mean it cannot run.
    public static let dictationShortRun = Duration.seconds(1)
    /// How long haptics are let through the open microphone for the nudge's one.
    public static let dictationHapticWindow = Duration.milliseconds(400)
    /// Dictation that was stopped says when its recogniser and microphone are free; a summary loads
    /// its model then. Without word from the system Plain goes on after this long, while the pages
    /// are still being read.
    public static let dictationReleaseLimit = Duration.seconds(1)
    /// A web address on the pasteboard is offered ("Open Copied Link") only this long after Plain
    /// first sees it, as Chrome does: an old copy is no longer an intention.
    public static let copiedLinkFreshness: TimeInterval = 10 * 60
    /// Private tabs never send what is typed to the search engine: a private tab should leave no
    /// trace anywhere. History and favorites still suggest, from the device only.
    public static let remoteSuggestionsInPrivateTabs = false
    /// Engine answers kept in memory, newest used first. Enough for the keystrokes of a few
    /// queries, so backspacing and retyping never wait on the network; small enough to ignore.
    public static let suggestionCacheSize = 64
    /// A cached answer older than this is asked for again: suggestions follow the news.
    public static let suggestionCacheLifetime = Duration.seconds(600)
    /// Focusing the address bar warms the connection to the suggestion host at most this often.
    /// iOS keeps an idle HTTP/2 connection for about a minute, so a shorter wait would only add
    /// requests, and a longer one would let the connection go cold between focuses.
    public static let suggestionPreconnectInterval = Duration.seconds(45)

    // MARK: History

    /// Frecency halves every 30 days: last month's habits still count, last year's fade out.
    public static let frecencyHalfLife: TimeInterval = 30 * 24 * 3600
    /// Visits are buffered and written in one transaction at most this often, so page loads never
    /// wait on the database and SQLite does one write instead of many.
    public static let historyFlushInterval = Duration.seconds(2)
    /// A buffer this full is written right away, so a burst of loads stays bounded.
    public static let historyFlushBatchSize = 64
    /// Visits the History screen loads at a time; more load as the list scrolls to the end. A few
    /// days of browsing for most people, and cheap to group and show.
    public static let historyPageSize = 300
    /// Pause after the last keystroke before History searches, so fast typing runs one query.
    public static let historySearchDelay = Duration.milliseconds(150)
    /// A visit to an address the user typed (or picked in the address bar) counts this many link
    /// clicks in frecency: typing is intent, following a link is often incidental. 4x lets a site
    /// typed weekly outrank pages clicked through daily without letting one typed visit bury a
    /// month of habit.
    public static let typedVisitWeight: Double = 4
    /// Address-bar picks remembered per typed prefix decay by this factor every day, and a pick
    /// whose weight drops under `inputHistoryMinimumUse` is forgotten (about six months unused).
    /// Firefox's values for `moz_inputhistory`.
    public static let inputHistoryDailyDecay = 0.975
    public static let inputHistoryMinimumUse = 0.01
    /// Each new pick keeps this share of a page's earlier picks, then adds one (Firefox's
    /// update), so repeated picks approach 10 and a new habit overtakes an old one in a few picks.
    public static let inputHistoryPickRetention = 0.9
    /// Remembered picks offered per keystroke: the strongest becomes the top hit, and a second
    /// keeps a close runner-up in the list.
    public static let inputHistoryMatches = 2

    // MARK: Reading list (docs/research/bookmarks.md)

    /// No bookmark folders: Favorites are the one list of kept pages, History and the archive
    /// find the rest, and the reading list holds pages saved to read once.
    public static let bookmarkFolders = false
    /// Saving for later keeps a reader copy of the article (Readability), not a web archive: it is
    /// small, opens instantly in Plain's reader, and an article is what people save to read later. A
    /// page with no article is saved as its link only.
    public static let readingListKeepsReaderCopy = true
    /// A saved page opens live; when the network fails it (offline, the site gone or slow to
    /// answer), its saved copy opens in the reader on its own, with no setting or extra tap.
    public static let readingListOpensCopyWhenOffline = true
    /// Opening a page from the reading list marks it read, as in Safari and Chrome; a swipe
    /// marks it unread again.
    public static let readingListMarksReadOnOpen = true
    /// Reading speed for the "6 min" estimate: about 230 words a minute of about 5.5 characters
    /// with the space (adult silent reading, Brysbaert 2019).
    public static let readingCharactersPerMinute = 1_250
    /// Unread saved pages that match the typed text rank right after favorites in the address
    /// bar: the user saved them to come back to.
    public static let readingListRanksInSuggestions = true
    /// Rows the Reading List screen reads at most: years of saving for most people, and one cheap
    /// indexed read.
    public static let readingListLimit = 1_000

    // MARK: Storage maintenance

    /// Pages kept in history; the least frecent go first beyond this. 100k is the size the address
    /// bar's 16 ms p95 budget is tested on, so it holds for everyone.
    public static let historyMaxPlaces = 100_000
    /// Visits older than this are deleted, as in Safari: with a 30-day frecency half-life a year-old
    /// visit weighs 1/4096 of a fresh one, so ranking never misses it.
    public static let historyMaxAge: TimeInterval = 365 * 24 * 3600
    /// Site icons not refreshed in this long belong to sites no longer visited; a visit fetches
    /// the icon again.
    public static let faviconMaxAge: TimeInterval = 90 * 24 * 3600
    /// A stored icon is fetched again on a visit once it is this old, so a site's new icon shows
    /// within two weeks and a site still visited never reaches `faviconMaxAge`.
    public static let faviconRefreshAge: TimeInterval = 14 * 24 * 3600
    /// A site that gave no icon is asked again after this long (kept in memory only, so also on
    /// the next launch).
    public static let faviconRetryAge: TimeInterval = 24 * 3600
    /// The side, in pixels, a tab's tile shows a site icon at: 20 pt at 3x. Icons are picked for
    /// it (`FaviconRules.ranked`) and decoded at exactly the size a view shows.
    public static let faviconPixelSize = 60
    /// Icons are stored no larger than this, as PNG: the largest tile (28 pt at 3x) with room to
    /// spare, a few kilobytes a site.
    public static let faviconStoredPixelSize = 96
    /// The margin around a site icon of its plate, as a share of the icon's side: 2 pt around a
    /// 16 pt icon, so the plate is a small rounded square close to the mark, not a box around it.
    public static let siteIconPlateMargin = 0.125
    /// The corner radius of a square site icon and of its plate, as a share of the side: about
    /// an app icon's rounding, so a full square reads as an icon, not a cut photo.
    public static let siteIconCornerShare = 0.22
    /// The switcher keeps how each site icon it shows sits on its ground (`SiteIconStyle`) for at
    /// most this many icons (tab, revision and size each; under 100 bytes an entry). Far past any
    /// real session's: a style dropped while its image is still cached would draw a dark mark
    /// without its plate.
    public static let galleryIconStyleLimit = 4096
    /// An icon download stops past this size: real icons are a few kilobytes, a multi-size .ico
    /// a few hundred.
    public static let faviconMaxBytes = 768 * 1024
    /// How many of a page's icons are tried before giving up (`/favicon.ico` is always the last).
    public static let faviconAttempts = 4
    /// An icon request gives up after this long; the tile keeps the site's letter.
    public static let faviconTimeout: TimeInterval = 8
    /// Decoded icons kept in memory: about 300 at 60 px. The rest decode again from the database,
    /// off the main thread.
    public static let faviconMemoryBytes = 4 * 1024 * 1024
    /// Private tabs' icons live in memory only, for this many sites at most.
    public static let faviconPrivateSites = 64
    /// Hosts bound per `IN (?, ...)` lookup when batch-reading cached favicons: well below
    /// SQLite's parameter limit (999 on older builds), and thousands of imported favorites' hosts
    /// still take only a handful of queries.
    public static let faviconHostQueryChunkSize = 500
    /// Daily maintenance (pruning, FTS and SQLite `optimize`) runs at most this often.
    public static let maintenanceInterval: TimeInterval = 24 * 3600
    /// After a clear, compaction (VACUUM) waits this long, so Clear History and Data (history,
    /// then icons, then website data) compacts once at the end instead of after each step.
    public static let compactionDelay = Duration.milliseconds(500)
    /// Maintenance waits this long after launch, so it never competes with the first page load.
    public static let maintenanceLaunchDelay = Duration.seconds(20)
    /// A history this small moves into the frecency-ordered index inside its migration, at
    /// launch: a few tens of milliseconds off the main thread. A larger one moves in the
    /// background, so opening the database never waits on it.
    public static let searchIndexInlineLimit = 2_000
    /// Pages moved into the frecency-ordered index per write when it happens in the background:
    /// each write stays short, so a visit or a tab change never waits long behind one.
    public static let searchIndexBatch = 500
    /// The address bar's walk for addresses that start with the typed text reads at most this
    /// many matches per row it wants (8 rows: 64 matches) before it reads those addresses from
    /// the address index instead. Only punctuation the full-text index ignores ("github.com/a-")
    /// makes it skip many.
    public static let addressWalkScan = 8
    /// A walk that fills its window reads at most this many more rows from its last row's
    /// frecency quantum (pages within about 0.06 s of visit time of each other), so a page a
    /// hair more frecent still makes the list. Past this many, the pages are as good as tied.
    public static let quantumTailScan = 64

    // MARK: Tabs

    /// Tabs kept fully live besides the visible ones.
    public static let extraLiveTabs = 3
    /// Tab thumbnails are this wide in points: a phone's switcher card (two-thirds of a 393 pt
    /// page), so the card shows them at their own size, never upscaled and blurred. Full-size
    /// snapshots cost 70+ MiB.
    public static let thumbnailWidth: Double = 260
    /// Seconds after a change an empty tab's card shows (appearance, text size, a profile's name,
    /// the start screen's shortcuts) before its picture is drawn again, at idle, so a burst of
    /// changes draws once and never inside the change's own frames.
    public static let startPictureIdleDelay: Double = 1
    /// Panes per window: one, or two side by side on the Duo's inner screen. A third would leave
    /// each page narrower than the outer screen.
    public static let maxPanesPerWindow = 2
    /// Close actions Reopen Closed Tab can undo, newest first: more is never reached by hand, fewer
    /// loses a Close All Tabs.
    public static let recentlyClosedLimit = 25
    /// A page's links and popups open right after it, after the tabs it already opened, so a
    /// reading session stays together.
    public static let childTabsOpenNextToOpener = true
    /// Closing a tab another tab opened goes back to that opener when it is still open, so a
    /// quick look at a link returns where it started.
    public static let closingChildSelectsOpener = true
    /// New tabs without an opener go at the end of the list, so the order reads as the order they
    /// were opened.
    public static let newTabsOpenAtEnd = true
    /// Pinned means kept: Close All Tabs leaves pinned tabs open.
    public static let closeAllKeepsPinnedTabs = true
    /// Close Other Tabs on a split's half keeps the other half: the split is one thing to the
    /// user, and its partner is a pane the user did not pick out.
    public static let closeOthersKeepsSplitPartner = true
    /// Close Other Tabs asks first from this many tabs, in Close All's style: a single close never
    /// asks (docs/ui-reference.md, "Confirmations"), and two or more is a lot to lose to a mis-tap.
    public static let closeOthersAsksFrom = 2
    /// A closed private tab leaves no trace, not even in Reopen Closed Tab.
    public static let privateTabsSkipRecentlyClosed = true
    /// Tab changes are written this long after the last one, so a drag or a page's title changes
    /// cost one write. A crash loses at most this much; the app also writes on going to the
    /// background.
    public static let tabSaveDelay = Duration.milliseconds(500)
    /// A tab write that fails (disk full, a locked file) is tried this many times, a short pause
    /// apart, before it is dropped; later writes wait behind it so they never land first. Three
    /// rides out a passing lock without holding later saves for long.
    public static let tabWriteAttempts = 3
    public static let tabWriteRetryDelay = Duration.milliseconds(100)
    /// A write that failed (a full disk, an I/O error) and must not be lost (a per-site choice,
    /// iCloud's copy after a reset) goes again after this rest, until it lands: long enough not
    /// to spin while the disk stays full.
    public static let storeWriteRetryDelay = Duration.seconds(15)
    /// A launch read of what the person keeps (per-site choices, the settings, the Downloads list)
    /// that failed goes again after this rest, until it works (`LaunchRead`); meanwhile the store
    /// stays unloaded, never "nothing chosen". Shorter than a write's rest, since what was chosen
    /// does not apply until the read works.
    public static let storeReadRetryDelay = Duration.seconds(5)
    /// How long a tab stays in the archive before it clears itself, with its state file; the page
    /// stays in History. One archive that tidies itself, not a pile to clear by hand
    /// (docs/decisions.md, "The archive clears itself after 30 days").
    public static let archivedTabLifetime: TimeInterval = 30 * 24 * 3600
    /// The archive's safety net beside its 30 days: past this many tabs the oldest go, with their
    /// state files. Far more than 30 days of ordinary browsing, and what bounds every pruning pass.
    public static let archivedTabLimit = 1_000
    /// Archive search results shown per query: more than fits on screen, cheap to fetch.
    public static let archiveSearchLimit = 200

    // MARK: Profiles (docs/decisions.md, "Profiles, no tab groups")

    /// Profiles a person can have, Personal included. Each is a row in the switcher's menu and a
    /// website data store on the phone; six fit the menu on the Duo's outer screen without
    /// scrolling.
    public static let maxProfiles = 6
    /// A profile's name is a menu row and the switcher's title: about two short words.
    public static let profileNameLimit = 24

    // MARK: Tab gallery

    /// Tab gallery width, in points, from which it shows the wide grid. Below it the gallery is
    /// a phone-sized card list; above it there is room for twice the columns.
    public static let tabGalleryWideWidth: Double = 640
    /// Tab gallery columns below and above `tabGalleryWideWidth`. Always even, so on the Duo's
    /// inner screen no card straddles the fold.
    public static let tabGalleryColumns = (narrow: 2, wide: 4)
    /// A grid card is never narrower than this, in points: smaller, a page is hard to recognise
    /// and a title shows a word or two. Where the wide count would go under it, the grid keeps the
    /// narrow count: the Duo's inner screen gets two columns, one each side of the fold.
    public static let tabGalleryMinGridCardWidth: Double = 300
    /// A grid card's height over its width stays inside these bounds, whatever the page's shape
    /// (about 0.6 on the Duo's inner screen in landscape). Wider than 0.55 a card is a strip;
    /// taller than 1.1 a portrait grid fits only one row.
    public static let tabGalleryGridAspect = (min: 0.55, max: 1.1)
    /// A wide grid with this few tabs or fewer shows them as the narrow grid does, larger and
    /// centered: four small cards in the top left corner of a 13-inch screen read as a nearly
    /// empty page. Four is what the narrow grid's two rows hold, so nothing scrolls either way.
    public static let tabGallerySparseCount = 4
    /// The widest card of that sparse grid, in points: one and a half thumbnails
    /// (`thumbnailWidth`, captured at 3x), which a 2x screen still shows pixel for pixel.
    public static let tabGallerySparseCardWidth: Double = 390
    /// Decoded card previews kept in memory, in bytes. 100 phone-size previews at 3x are about
    /// 60 MB; the cache evicts under pressure, and the rest decode again in about a frame each.
    public static let tabGalleryPreviewCacheBytes = 64 * 1024 * 1024

    // MARK: Duo layouts (docs/plan.md, section 6)

    /// The narrowest page side tabs may leave: a sidebar is docked only when the page beside it
    /// keeps at least this width, measured in layout after the sidebar and the system's bars, not
    /// on the window. Below it the page reads as cramped, and sites switch to their mobile layout.
    public static let sideTabsMinimumPageWidth: Double = 640
    /// The narrowest page the sidebar's rail may leave. Lower than `sideTabsMinimumPageWidth`, so
    /// the rail stays in the Duo's inner portrait (a 617 pt page beside it) and Left or Right means
    /// the same thing in both orientations. Only the rail docks there; Expanded floats.
    public static let sidebarRailMinimumPageWidth: Double = 600
    /// A drag on the sidebar ticks once when the titles come in and once when they go: in past
    /// 0.6 of the way from the rail to the titled width (`SideTabMetrics.titleAlpha`), out under
    /// 0.4. The band between keeps a finger resting at the edge from ticking again and again.
    public static let sidebarTitlesTick: (on: Double, off: Double) = (0.6, 0.4)
    /// The narrowest lane the top bar keeps beside a floating expanded sidebar. With less (the
    /// Duo's inner portrait) the sidebar opens over the bar's leading end instead, as a drawer does,
    /// until a tab is picked.
    public static let topBarMinimumLane: Double = 520
    /// The longest the bar's changes wait for a press on the bar or one of its menus to end
    /// (`BarItemGate`): a press or a menu that never reports its end costs at most this. Long enough
    /// for a menu read at leisure, short enough that a stale bar is never seen long.
    public static let barChangeHoldLimit: TimeInterval = 8
    /// How long the bar's changes stay held after the system cancels a press on a bar
    /// (`BarItemGate`): a context menu's lift starts with that cancel, and the menu reports itself
    /// visible only once its lift has ended (about 0.3 s). Set at once, the bar would rebuild the
    /// lifting item and dissolve its menu. A cancel that starts no menu (a call, Control Center)
    /// costs the bar at most this.
    public static let barMenuLiftGrace: TimeInterval = 0.5
    /// The sidebar's rail: site tiles only, one 44 pt target plus a 4 pt margin each side. It is
    /// forced while a split shows or the screen is partly folded, where a wider sidebar would
    /// squeeze the pages.
    public static let sidebarRailWidth: Double = 52
    /// The expanded sidebar: favicon and title. Wide enough for about 25 characters of a title;
    /// where the page would drop under `sideTabsMinimumPageWidth` it floats over the page instead.
    public static let sidebarExpandedWidth: Double = 260
    /// The tab strip under the top bar (Tab Layout: Above): 30 pt tabs with 2 pt above and below.
    /// Each tab still takes a 44 pt touch.
    public static let tabStripHeight: Double = 34
    /// The narrowest a tab in the row gets. The tabs share the row's whole width equally (one tab
    /// spans the row; no widest) and shrink to this, about 14 characters of a title; past it the row
    /// scrolls sideways.
    public static let tabStripItemWidth: Double = 140
    /// How long the tabs keep their width after a close by × (touch), so the next tab slides under
    /// the finger and a run of × taps closes tab after tab in place; each × starts it again, a
    /// touch outside the row ends it, and with a pointer it lasts until the pointer leaves the row.
    public static let tabStripCloseHold: TimeInterval = 1.5
    /// A tab's site tile and title sit centered in the tab while the title fits, so a wide tab (one
    /// or two tabs across the row) does not read as a left-aligned label with empty glass after it.
    public static let tabStripTitlesCentered = true
    /// A 0.5 pt hairline between two flat tabs (none beside the lifted plate), so equal shares
    /// with no plate still read as separate tabs on the band.
    public static let tabStripDividers = true
    /// The tab on screen is a solid card (Paper's surface) ringed in Lagoon: a faint glass lift is
    /// too hard to see. False gives the veil the sidebar's rows use.
    public static let tabStripPlateSolid = true
    /// A flat tab's title in the strip (not on screen, a regular tab): the label's ink at this
    /// opacity, light and dark. One step over the system's secondary ink (0.6), which reads faint
    /// on the band. Dark matches Coal's inactive title (`Palette.privateInactiveTitle`, 0.8), so the
    /// two modes scan alike.
    public static let tabStripFlatTitleInk: (light: CGFloat, dark: CGFloat) = (0.62, 0.78)
    /// The hairlines that tell flat tabs apart in the strip and the sidebar: between two flat
    /// tabs, around a parked split's joined icons, around a parked split's row. Ink at this
    /// opacity (light, dark), a step over a plate's own edge (0.12, 0.14), which nearly
    /// disappears on the band and on light paper.
    public static let tabListHairlineInk: (light: CGFloat, dark: CGFloat) = (0.2, 0.24)
    /// On a wide screen with Tab Layout Above the tab row always shows, one tab too: the row is part
    /// of the bar, and never appears or vanishes as tabs open and close. The sidebar layouts keep
    /// `tabListStaysOnceShown`; false brings that rule back here.
    public static let tabRowShowsWithOneTab = true
    /// Tab Layout Left or Right: the sidebar shows from the first tab. The bar there holds no New
    /// Tab, Tabs or More, so the sidebar is the bar's tab half: New Tab, the private toggle, All Tabs
    /// and the tabs menu live in it, and it never comes or goes as tabs open and close. Its toggle on
    /// the bar hides it. False brings back the second-tab rule (`tabListStaysOnceShown`).
    public static let sidebarShowsWithOneTab = true
    /// The skinny bar's pill, drawn: 36 pt of glass centered in the row's 44 pt, which stays the
    /// pill's frame and touch target. It leaves the subheadline host at the largest
    /// non-accessibility sizes a line with room above and below.
    public static let compactPillHeight: Double = 36
    /// The compact pill's host inset at each end (16 pt on the full pill): the capsule's radius
    /// is 18, so 12 keeps the text inside its straight run.
    public static let compactPillEndInset: Double = 12
    /// Between the status items' bottom and the strip under them. The items' backing reaches about
    /// 6 pt below the region the system reports for them, so with the 4 pt used between the row and
    /// the strip, the strip's edge would slide under it.
    public static let tabStripStatusGap: Double = 10
    /// The Duo outer screen's side bar (the system's vertical bar): how much of the theme's color
    /// its ground is, over the page's own edge color (`VerticalBarGround`). High enough that the
    /// column keeps the theme's hue and the system's status items their contrast over any page; low
    /// enough that a white page lightens the paper and a dark one deepens it. Coal's is the densest:
    /// at 0.9 a white page would wash the column to a grey, and private has to read as black paper
    /// at arm's length.
    public static let verticalBarVeil: (light: Double, dark: Double, coal: Double) = (0.86, 0.86, 0.96)
    /// Beside the page the ground lets this much more of the page's color through, fading out
    /// over this width, so the page meets a short ramp rather than a hard step. Wider and stronger,
    /// it reads as a shadow along the bar.
    public static let verticalBarSeam: (width: Double, bleed: Double) = (16, 0.12)
    /// Beside the private start screen the same ramp starts at the start screen's own Coal (all
    /// of it) and eases into the column's lifted Coal: the page's faint bleed would leave a hard
    /// vertical line there.
    public static let verticalBarStartSeamBleed: Double = 1
    /// The top bar on a wide screen (the Duo's inner screen, iPad-size windows): one row of 44 pt
    /// controls under the status bar. It shrinks to the address while reading.
    public static let topBarHeight: Double = 44
    /// The page sheet's popover arrow on a wide screen, in points: height and base (sized to the
    /// 44 pt More button it points at), then the rounding of its shoulders and tip. Plain draws the
    /// arrow and card as one paper surface (`PaperPopoverBackground`): the system's glass arrow and
    /// rim read as a grey outline around the paper.
    public static let pageSheetPopoverArrow: (height: Double, base: Double, shoulder: Double, tip: Double) = (13, 30, 4, 3)
    /// The page sheet's spacing where it has less room than its rows need, popover or bottom sheet:
    /// the space above the first row and under the last, and the narrowest gap between rows (the
    /// gap is the widest that fits, up to the regular 12). The tallest page menu needs 611 pt at the
    /// regular spacing, and the Duo gives it 565 on the inner screen in landscape and 497 on the
    /// outer: closer rows keep every item in view, and 4 pt still parts the cards. On the outer
    /// screen its last row ends as far above the edge as from the sides, not `bottom`.
    public static let pageSheetTightSpacing: (top: Double, bottom: Double, minimumRows: Double) = (16, 12, 4)
    /// How far the page sheet's host shrinks before its front is cut: "en.wikipedia.org" is a few
    /// points wider than its room on a wide screen's popover. Under 0.8 it would be smaller than the
    /// "Not Secure" line under it.
    public static let pageSheetHostScale: Double = 0.8

    /// How far beside a sheet's card a swipe back may start, in points. The closed iPhone Duo keeps
    /// 8 pt of the page beside the card, where a finger coming in from the glass edge lands; twice
    /// that is still far less than the margin beside a centered sheet.
    public static let sheetEdgeSwipeReach: Double = 16

    /// The most a content-sized sheet takes of its room on a phone on its side (compact height),
    /// as a share of the most UIKit allows there: the page stays visible above the sheet, so it
    /// reads as a sheet over the page, and a tap there closes it. The page sheet would otherwise
    /// fill the window; its rows scroll inside it instead. Upright it is not used.
    public static let compactHeightSheetFraction: Double = 0.8
    /// The room a content-sized sheet leaves free above it upright, when its content would fill the
    /// screen (the largest text sizes). On an iPhone SE iOS takes a drag that starts above about
    /// y 40 as its own pull-down (Notification Center), so a sheet's handle there would not work.
    /// With 12 the sheet's top is at y 32 and the handle still fails; with 28 it is clear of that
    /// line, whether UIKit draws the sheet floating (y 66) or full width (y 48).
    public static let fittedSheetTopGap: Double = 28
    /// How far above the window's bottom edge UIKit floats a bottom sheet (measured on the Duo's
    /// outer screen). A sheet that must start below the system's clock and battery ring counts it.
    public static let floatingSheetInset: Double = 8
    /// The top bar's address pill at its widest. Wider, an address reads as a sentence across the
    /// screen and the buttons drift from it.
    public static let topBarPillMaxWidth: Double = 560
    /// Beside a status corner (the Duo's inner screen) the address keeps at least this much before the
    /// row's air goes. Narrower, a name of ten letters loses Reload.
    public static let topBarPillCenteredMinWidth: Double = 200
    /// Between Forward and Messages, and between Messages and Tabs by the pill, in points. With them the
    /// pill between its neighbours stands in the middle of the Duo's screen; 32 before Messages looks
    /// like a missing button. They stay beside a side pane, so no button there moves.
    public static let topBarPairLead: Double = 20
    public static let topBarPairGap: Double = 12
    /// How small the resting placeholder may draw in that pill before it is cut. Upright, "Search or
    /// enter address" after the private mark draws at about 0.91. Under 0.9 the private bar would look
    /// like another bar.
    public static let topBarPlaceholderMinScale: Double = 0.9
    /// `topBarPillCenteredMinWidth` for the open field: at least this wide before the sheet around
    /// it and Cancel leaves the middle. Only the Duo upright feels it: at 440 the field there would
    /// grow off the middle. At the accessibility text sizes the field's full width comes first
    /// instead (`arrangeTopBar`).
    public static let topBarFieldCenteredMinWidth: Double = 280
    /// The top bar's address while reading, relative to its resting size: the pill's text
    /// (Body, 17 pt by default) shrinks into the collapsed band's host (13 pt, Footnote's size).
    /// The host's font is the pill's times this, so the two match at every text size.
    public static let topBarCollapsedScale: Double = 13.0 / 17.0
    /// The collapsed top band's height under a status bar that spans the width (iPad-size windows):
    /// the host's row.
    public static let topBandHostRow: Double = 30
    /// Where the status items keep to a corner of the bar's own row (the Duo's inner screen), they
    /// fade out as the bar collapses and come back as it expands, so the collapsed band can shrink
    /// to the host alone. Under a status bar that spans the width (iPad) they stay.
    public static let topBarHidesStatusItemsWhileReading = true
    /// The collapsed band's bottom with the status items hidden: Safari's 45 pt on the inner
    /// screen.
    public static let topBandCollapsedWithoutStatus: Double = 45
    /// The collapse's progress at which the status items fade out (and back in below it): early,
    /// so they are gone before the band's bottom rises past them (at about 0.14). The system's own
    /// status bar fade carries it.
    public static let topBarStatusItemsHideAt: Double = 0.06
    /// The room Plain leaves for the status bar's time beside a camera the status items wrap, used
    /// only where the system reports the camera (an occlusion region inside the top safe area) but
    /// no corner-adaptive guide says how far the items reach. It is an allowance for the time's
    /// text, not a screen measurement: on the Duo's inner screen "11:08" starts 53 pt before the
    /// camera, plus 4 pt for a wider time ("10:58": the 1s are the narrow digits). The top bar's
    /// trailing capsule ends `statusItemsGap` before that.
    public static let statusItemsReach: Double = 57
    /// How far inside the status items' own occlusion region their left edge is taken to be,
    /// where the region's margins don't say more. The region pads the items for interactive
    /// content: on the Duo's inner screen the time starts 24 pt inside it, less 4 pt for a wider
    /// time. Taking the region's edge itself would leave the bar's buttons 32 pt from the clock.
    public static let statusRegionPadding: Double = 20
    /// How far above the bottom of the status items' own region the top bar's row ends, where
    /// the region's margins don't place the items: they sit low in it (Duo inner screen: region
    /// 0–82, items 27–69), so a 44 pt row ending 12 pt above the bottom is centered on them.
    /// Centered on the region instead, the row would sit 7 pt above the clock.
    public static let statusRegionBottomPadding: Double = 12
    /// How far past the safe area's top a status-zone region may end and still count as inside
    /// it: rounding, since the Duo's inner screen reports a safe area of 81 or 82 pt against a
    /// region ending at 82. Used both where the corner is read and where the lanes skip its regions.
    public static let statusZoneRounding: Double = 2
    /// The shortest top safe area that holds the status items in a corner of the bar's own row
    /// rather than in a status bar across the width: room for the 44 pt row above the region's
    /// `statusRegionBottomPadding`, and taller than any status bar that spans a regular-width
    /// window (iPad 24 to 32 pt; the Duo's inner screen has 81 or 82). Where the safe area is this
    /// tall and the system reports no status region yet (the first layout pass at launch, a
    /// rotation's passes), the bar assumes the region (`statusRegionAssumedWidth`): dropping its row
    /// under the safe area would make the top area far too tall.
    public static let statusZoneAssumedMinimumTop: Double = 64
    /// The status items' region assumed where the system has not reported it
    /// (`statusZoneAssumedMinimumTop`): at the top-right, as wide as the region the Duo's inner
    /// screen reports in both orientations, the safe area's height. The reported region replaces it
    /// as soon as it arrives; both give the same row.
    public static let statusRegionAssumedWidth: Double = 144
    /// The most the page's top may move down to clear an iPad window's controls in the phone's
    /// layout (`BrowserViewController.updateWindowControlsInset`), and the tab sidebar's first row
    /// under them (`placeSidebarRows`): the controls are a 44 pt row
    /// at most, so anything past this is a reading gone wrong, not a corner to clear.
    public static let windowControlsInsetLimit: Double = 60
    /// Between the top bar's end (Tabs, Share and More) and the status items' left edge (the
    /// clock) on the Duo's inner screen: the glass sits snug beside them without touching, at about
    /// the bar's own spacing (its capsules sit 6 pt from the address).
    public static let statusItemsGap: Double = 8
    /// The narrowest pane of a split: the narrowest current iPhone. Narrower panes get cramped
    /// mobile layouts, so the Duo's inner portrait (669 pt) shows one pane.
    public static let splitMinimumPaneWidth: Double = 375
    /// The side pane (Reader, Find, History next to the page) takes this share of the pages' width:
    /// 285 pt in the Duo's inner landscape leaves the page 666 pt, still a desktop-width page.
    public static let sidePaneFraction: Double = 0.3
    /// The side pane's narrowest width: a history row's title and address, or a reader line of
    /// about 30 characters, still read at the system's text size. In the Duo's inner portrait
    /// 30% would be 200 pt.
    public static let sidePaneMinimumWidth: Double = 250
    /// A list narrower than this puts a row's time after its address instead of beside its title.
    /// The narrowest phone's 320 pt, so only a side pane does: there the time would leave the title
    /// about 12 letters.
    public static let timedRowOneLineWidth: Double = 320
    /// Find in the side pane lists at most this many matches (the count says how many there are):
    /// past a few hundred a list stops helping, and each match keeps a DOM range in the page.
    public static let findResultLimit = 300
    /// Characters of context before a match in the side pane's Find (twice this after it): about
    /// a line of the pane either side, enough to tell matches apart.
    public static let findResultContext = 40
    /// Find in the side pane waits this long after a keystroke before it searches, so typing a
    /// word searches once, not per letter.
    public static let findDebounce: Duration = .milliseconds(150)
    /// Find in the side pane walks this many text nodes between pauses that hand the page's main
    /// thread back (a few milliseconds of walking on a phone), so a huge page keeps scrolling and a
    /// newer query stops the older one at the next pause.
    public static let findChunkNodes = 2000
    /// The edge swipe opens the side pane past this share of its width, as the sidebar's drag
    /// settles past a third: less is a touch that strayed in from the edge.
    public static let sidePaneOpenFraction = 1.0 / 3
    /// A swipe this fast (pt/s) opens the side pane however short it was; a swipe back half as
    /// fast cancels it. The sidebar's drag reads the same value for its flick (the bounce on its
    /// settle), so both edges feel the same.
    public static let sidePaneFlickVelocity = 500.0
    /// Past the pane's width the edge swipe moves it at this share of the finger's travel: it
    /// gives, so the end of the pane reads as an end.
    public static let sidePaneOverdragFactor = 0.25

    // MARK: The side pane's divider (docs/research/resizable-pane.md)

    /// The widths the divider rests at, as a share of the pages' width: Narrow (the opening width,
    /// `sidePaneFraction`), Half and Two Thirds. A rest shows only where it leaves the page
    /// `sidePanePageMinimumWidth` and sits `sidePaneSnapSpacing` past the one before it, so the
    /// inner screen gets Narrow and Half and a wide iPad window all three. No free widths: the
    /// divider always rests where a page and a pane both read, and a width survives a rotation.
    public static let sidePaneHalfFraction = 0.5
    public static let sidePaneWideFraction = 2.0 / 3
    /// The narrowest page beside the pane: a split pane's minimum (the narrowest current iPhone).
    /// Narrower, pages get cramped mobile layouts, so the divider offers no rest there and a drag
    /// on toward the edge hands the screen to the pane.
    public static let sidePanePageMinimumWidth: Double = splitMinimumPaneWidth
    /// Two rests closer than this are one: a rest that moves the page by less than a thumb's
    /// width is not worth a stop.
    public static let sidePaneSnapSpacing: Double = 64
    /// Dragged until the pane is this share of its minimum width, letting go closes it; dragged
    /// until the page is this share of its minimum, the pane takes the whole width. AppKit's split
    /// view collapses a pane at the same halfway point.
    public static let sidePaneDismissShare = 0.5
    /// A release faster than this (pt/s) goes on to the next rest in its direction; slower, the
    /// divider settles on the rest nearest its projected stop. The edge swipe's flick speed, so the
    /// pane's two drags feel the same.
    public static let sidePaneDividerFlick = sidePaneFlickVelocity
    /// A release this fast (pt/s) past the last rest, moving outward, closes the pane or hands it
    /// the width without reaching the line.
    public static let sidePaneDividerDismissFlick = 600.0
    /// How far ahead (seconds of the release velocity) a slow release is carried before the
    /// nearest rest is picked: the projected stop, not the finger. The sidebar's drag projects the
    /// same 0.18 s, so both edges agree.
    public static let sidePaneProjection = 0.18
    /// A finger still for this long (seconds) before it lifts throws nothing: the divider settles on
    /// the nearest rest, however fast it last moved (UIKit's pan reports the last move's speed).
    public static let sidePaneReleaseStillness = 0.06
    /// The divider takes touches this wide, centered on the seam (Apple's 44 pt target). The seam
    /// itself stays a hairline.
    public static let sidePaneDividerTarget: Double = 44
    /// The divider ticks when it passes a rest, not again until it has moved this far from it, so a
    /// finger resting on a rest never chatters.
    public static let sidePaneSnapTickHysteresis: Double = 4

    // MARK: Tab switching and toasts

    /// A bar swipe past the last tab shows a New Tab card; pulled this far, letting go opens a
    /// new tab. Far enough not to happen by accident.
    public static let newTabSwipeThreshold: Double = 80
    /// A swipe up from the address bar opens the gallery once it has covered this share of the
    /// screen's height, or at any speed upward past `galleryFlickSpeed` points per second.
    public static let gallerySwipeCommit: Double = 0.3
    public static let galleryFlickSpeed: Double = 600
    /// How fast a flick through the switcher's cascade slows down, per millisecond: the scroll
    /// view's own `.fast`. A medium flick moves one card, a hard one two or three, and the stack is
    /// still within about half a second; `.normal` (0.998) carries a medium flick three cards and
    /// then crawls. UIKit honors only its two rates: one between them acts as `.normal`. The grid
    /// keeps `.normal`: its pages move one at a time and a short projection would fight that.
    public static let galleryCascadeDeceleration: Double = 0.99
    /// A short toast (Reopen Tab after a close, a finished download) stays this long: time to
    /// read a few words and reach the button, gone before it is in the way. The gallery's Reopen
    /// toast uses it too.
    public static let toastDuration = Duration.seconds(4)
    /// A toast that says what to do ("Tap the mic on the keyboard to turn it on.") stays twice as
    /// long: two lines to read and a thing to find.
    public static let toastInstructionDuration = Duration.seconds(8)
    /// "3 tabs archived" and anything like it stays twice a toast's time too: Plain did it unasked,
    /// it took things out of view, and this is the only word of it.
    public static let toastUnaskedDuration = Duration.seconds(8)
    /// The widest toast: a line longer than this is slower to read than two shorter ones.
    public static let toastWidth: Double = 420
    /// Good news that waited behind a sheet or the switcher longer than this is not said any more:
    /// its place (Downloads, the page) shows it. A failure always is.
    public static let toastStaleAfter = Duration.seconds(120)
    /// A bar gesture with nothing to do (a sideways swipe with one tab, a swipe up with nothing to
    /// switch to) moves the page at most this far, rubber-banded, then springs back with the
    /// "nothing there" haptic: enough to read as an answer to the finger, never as a page moving.
    public static let nothingThereBumpTravel: Double = 24
    /// The edge swipe back to a link-opened tab's opener commits past this share of the page's
    /// width, or at `openerSwipeFlickSpeed` points per second toward the edge: a third, like the
    /// side pane's edge swipe (`sidePaneOpenFraction`), so the screen's two edges feel the same;
    /// the flick speed is the gallery's.
    public static let openerSwipeCommit = 1.0 / 3
    public static let openerSwipeFlickSpeed = galleryFlickSpeed
    /// Reader's swipe back starts within this many points of the leading edge: the width of the
    /// system's own edge for its swipe back, kept as a zone of a plain pan because the screen-edge
    /// recognizer misses a slow, deliberate swipe.
    public static let readerSwipeEdgeZone: Double = 24
    /// A finger held this long at Reader's edge without moving is a press: the swipe steps aside
    /// before a long press is due (0.5 s), so text selection and link menus there still work.
    public static let readerSwipeHoldLimit: Double = 0.3

    // MARK: Chrome while reading (docs/state-rules.md, "Chrome while reading")

    /// Page scroll that takes the bottom bar from expanded to the pill, 1:1 with the finger: about
    /// the pill's height plus the gap, so the bar shrinks as fast as the page moves under it.
    public static let chromeCollapseDistance: Double = 56
    /// Further downward travel past the pill, in one drag or several, before the bar hides: about
    /// five lines of body text more, so a short scroll to look something up keeps the pill.
    public static let chromeHideDistance: Double = 120
    /// Upward travel in one drag that brings a hidden bar back: a deliberate move, not a nudge to
    /// reread a line or a finger's jitter.
    public static let chromeRevealDistance: Double = 24
    /// An upward drag at least this fast (points per millisecond) brings it back sooner, after
    /// `chromeRevealMinimumTravel` points: a flick up means "show me the bar".
    public static let chromeRevealVelocity: Double = 0.3
    public static let chromeRevealMinimumTravel: Double = 8
    /// Upward travel in one drag, mid-page under the top bar (the Duo's inner screen, iPad), after
    /// which the tucked tab strip joins the address coming back. The address already follows the
    /// finger from the first point; the strip waits this long so a finger's jitter or a nudge to
    /// reread a line never pulls the tabs over the page, then rides the address's own progress and
    /// arrives with it. As `chromeRevealMinimumTravel`, the smallest move Plain reads as intent.
    public static let stripRevealDragTravel: Double = 8
    /// The collapsed pill's size against the expanded one: small enough to get out of the reading,
    /// large enough that its host still reads.
    public static let compactPillScale: Double = 0.75
    /// A release faster than this (points per millisecond) picks the snap's direction (pill or
    /// expanded); slower, the bar settles toward the nearer rest. About a slow, deliberate flick.
    public static let chromeSnapClearVelocity: Double = 0.2
    /// The fastest the snap starts (progress per second): a hard flick still eases into place
    /// instead of slamming into the end.
    public static let chromeSnapMaxVelocity: Double = 8
    /// How close the pill and button bar glass come before they merge: under the 6 pt gap, so at
    /// rest they stay two shapes and only flow together while they pass each other in a collapse.
    public static let chromeGlassMergeSpacing: Double = 4
    /// Pull to refresh arms at this pull, with the selection haptic; it disarms
    /// `hapticThresholdHysteresis` back. Far enough not to happen while scrolling up to the top,
    /// short enough for one thumb movement.
    public static let pullToRefreshThreshold: Double = 80
    /// The paper glow under the floating controls' glass (`ChromeScrim`): softened over this many
    /// points at the glass edge, drawn this far inside it. Any wider, it reads as a cream halo
    /// joining the capsules over a colored page.
    public static let chromeGlowFeather: Double = 2
    public static let chromeGlowInset: Double = 1
    /// The glow's opacity, light and dark: at 82% body text still ghosts under the host; 92% leaves
    /// the glass its light and the page a hint, no words. Denser in dark mode, where light text
    /// under the dark ground shows through more.
    public static let chromeGlowOpacity: (light: Double, dark: Double) = (0.92, 0.95)
    /// The progress bar moves on its own while the engine reports nothing, so a page waiting on
    /// its server never looks stuck: checked every `interval` seconds, after the engine has been
    /// quiet `quiet` seconds, each step `step` of the way to `ceiling`. About a third of the bar at
    /// most, eased, so real progress always has room.
    public static let progressCreep: (interval: Double, quiet: Double, ceiling: Double, step: Double) = (0.25, 0.5, 0.35, 0.12)
    /// Between the bar's lane and an active fold (book pose), on top of the lane's own 12 pt
    /// margin: with those 12 alone, the crease's slope makes the pill's end read as running into it.
    public static let chromeCreaseClearance: Double = 12

    // MARK: Frames

    /// The longest image address (UTF-16 units) an iframe sends with a press, so its link menu
    /// offers Save Image and Copy Image: any web address, and a small inline picture (64 KB). A
    /// larger `data:` picture would copy its bytes to the app on every finger down in the frame,
    /// so its menu has no image items.
    public static let subframeImageSourceLimit = 65_536
    /// The iframes Plain remembers per document, to run a script in the ones already loaded when
    /// a system switch changes; past it the oldest go first (an ad-heavy page makes and drops dozens
    /// of frames, and a real page's own frames are a handful).
    public static let subframesKept = 32

    // MARK: Privacy Report

    /// The report covers the last 30 days: long enough to show a pattern, short enough that it is
    /// about how you browse now. Older days are deleted.
    public static let privacyReportDays = 30
    /// The failed loads one page reports at most: a real page's blocked trackers are a few dozen
    /// addresses; past this a page can't make the app do more work.
    public static let blockedLoadsPerPage = 100
    /// The back-forward entries per tab whose Privacy Report count is kept, so a page back from
    /// the back-forward cache shows its count again: WebKit keeps a handful of cached pages per
    /// view, so 20 covers every one it can restore. Memory only.
    public static let trackerPagesKept = 20
    /// The longest address a page reports: tracker pixels carry long queries, but an address
    /// longer than this is not worth matching (it is left out, never cut: a cut address could
    /// match a rule the real one doesn't).
    public static let blockedLoadAddressLimit = 4_096
    /// A page's failed loads are sent together this long after the first one: one message for a
    /// burst instead of one per load, and time for a Content Security Policy report about the
    /// same load to arrive first (a load the page's own policy refused is not Plain's to count).
    public static let blockedLoadBatchDelay: Duration = .milliseconds(500)
    /// Compiled path-rule regular expressions kept in memory by `TrackerIndex`: the bundled index
    /// holds several thousand path rules, while a browsing session hits a small working set.
    public static let trackerRuleRegexCacheLimit = 256

    // MARK: Search sheet, find bar and tips

    /// The favorites strip fades its edge over this width where more favorites wait, so a cut tile
    /// reads as "scrolls": about half a tile, enough to see the cut without losing the tile.
    public static let favoritesEdgeFade: Double = 28
    /// UIKit tells no one when the system find bar closes, so while it is open Plain checks this
    /// often: under a quarter second reads as the bar coming back with the find bar's going, and
    /// one check is a property read.
    public static let findBarCloseCheck = Duration.milliseconds(250)
    /// The find bar rides in with the keyboard and can take a moment to show: the chrome stays
    /// hidden for it this long at most, then comes back if it never showed.
    public static let findBarShowWait = Duration.seconds(2)
    /// The tabs button's long-press tip shows once someone has opened the switcher by tapping Tabs
    /// this many times. Once is too soon (a first look around); later, the habit is set. TipKit's
    /// event rule takes only a literal, so `TabsMenuTip.rules` repeats this number.
    public static let tabsTipOpens = 2
    /// A private page in the phone bar's narrow pill keeps the word Private only while at least
    /// this many characters of the host fit beside it; with fewer the site would be unreadable
    /// ("Private …com"). The mark and the Coal glass still say private. The same floor holds the Page
    /// Appearance glyph there: the host is cut at its head first, so the glyph doesn't come and go
    /// by site.
    public static let privatePillKeepsHostCharacters = 10
    /// The pill asks for a host's site and subdomain on every chrome update, so the answers are
    /// kept (`HostDisplay`): this many hosts, far more than a session's open tabs, then the store
    /// starts over. An answer is a few short strings.
    public static let hostDisplayCacheLimit = 512
    /// A site's name that does not fit the resting pill, once every glyph has given it its room,
    /// is drawn smaller, down to this share of the text size: 90% still reads as the same text and
    /// buys one or two more characters. Smaller, the address would read as a caption
    /// (docs/decisions.md, "The pill shows the site").
    public static let pillHostMinimumScale: Double = 0.9
    /// A host still wider than its room fades at its head over this many points instead of an
    /// ellipsis: about two characters, so the fade reads as the text going on, and what is left
    /// of the name stays sharp.
    public static let pillHostFadeWidth: Double = 18
    /// The width of a strip of the small pill's host as its head is revealed at the glass's leading
    /// edge through the widening (`HostReveal`, points): the fade above moves with the glass in
    /// steps this wide, too small to see on moving text. A strip is a layer, and a point keeps a
    /// long host's head under 200 of them.
    public static let pillHostRevealStrip: Double = 1
    /// The phone bar keeps Forward in its row only from this window width (points): narrower (the
    /// SE and the mini, 375 pt), Back, the pill, Messages and More already fill it, and with
    /// Forward too the host would be cut to a few letters. There Forward is in Back's long press and
    /// the page sheet's address row (docs/decisions.md, "The SE's phone bar").
    public static let phoneBarForwardMinWidth: Double = 390

    // MARK: The phone bar's grabber (owner, 2026-12-11; docs/decisions.md, "The phone bar's grabber")

    /// The grabber inside the pill's glass: a sheet grabber's form.
    public static let pillGrabberWidth: Double = 36
    public static let pillGrabberHeight: Double = 4
    /// From the glass's top edge to the grabber: inside the surface, as a sheet's grabber is, clear
    /// of the glass's curved rim. 4 pt keeps it at every text size: the host's font stops growing at
    /// XXXL, where its line's top is 2.3 pt below the grabber (at 4.5 the grabber would hide).
    public static let pillGrabberInset: Double = 4.0
    /// The least room between the grabber and the top of the host's line. Tighter, the two read
    /// as one crowded mark: the grabber hides instead. With the 4 pt inset and the host's font
    /// capped at XXXL no size on the phone bar reaches it; it guards a taller font.
    public static let pillGrabberClearance: Double = 2
    /// A finger moving up from the bar starts the page toward its card after this much travel,
    /// before the pan's own start (about 10 pt): enough to ignore a tap's jitter, small enough
    /// that the first movement is answered.
    public static let barPreLiftStart: Double = 3
    /// The taught motion (the switcher's own first points, then back): at most this many times in
    /// all, once per launch, never again once a swipe up has opened the switcher. One glimpse can be
    /// missed; more than three would be a nag.
    public static let switcherHintMaxShows = 3
    /// How far along toward its card the taught motion takes the page, as a share of the way: the
    /// switcher's ground and the cards' edges show behind it (a bare gap teaches nothing), well
    /// short of the swipe's commit line (`gallerySwipeCommit`), so it never arms and never plays the
    /// threshold haptic.
    public static let switcherHintProgress: Double = 0.16
    /// The lift's rise, from rest to the top, on an ease out: a finger's pace, not a jump.
    public static let switcherHintRise: Double = 0.32
    /// The taught motion's one moment: this long after the menu that carried the act (Open in
    /// Background) has gone, or the tab the act brought to the front has settled, so the screen is
    /// still for a beat first and the motion reads as the answer to that act.
    public static let switcherHintSettle: Double = 0.3
    /// The longest the act's menu may take to go before the moment is lost (its dismissal takes
    /// about 0.4 s): later than this the motion would come from nowhere, so it skips.
    public static let switcherHintWindow: Double = 1.5
    /// The top bar's collapse hands the address from the pill to the slim band's host, which sits
    /// under the pill at its place and size. The host is whole by this share of the collapse, and
    /// the pill fades over `addressHandoffPillFade` above it, so the capsule never reads empty.
    /// Mirrored fades would leave it nearly empty for a frame or two, since the pill's glass hides
    /// what is under it until it is nearly gone.
    public static let addressHandoffHostWhole: Double = 0.2
    /// The pill's fade through the collapse: in effect a swap in one frame. While the pill's glass
    /// fades it still covers the host under it, so any longer fade thins the address. The host has
    /// the pill's place and size at every step, so the swap reads as one pill shrinking.
    public static let addressHandoffPillFade: ClosedRange<Double> = 0.39...0.4
    /// The tab strip's fade as it goes under the row band's line, by the share of it still below
    /// the line: gone with a sixth of it left, whole from three fifths. Faded later, the last tabs
    /// show as cut fragments under the pill. The clip does the hiding; this only softens the edge.
    public static let stripTuckFade: ClosedRange<Double> = (1.0 / 6)...0.6
    /// The tip shows this many times at most: it teaches one gesture, and every item in that menu
    /// is also in More, so nobody is stuck without it.
    public static let tabsTipDisplays = 1
    /// The link preview beside or above the link menu: kept this far from the screen's edges and
    /// the menu, never shorter than this (less is a sliver, and the menu needs the room more), and
    /// never taller than this times its width (UIKit's default pushes the menu's last item off an
    /// iPhone's screen).
    public static let linkPreviewMargin: Double = 16
    public static let linkPreviewMinimumHeight: Double = 120
    public static let linkPreviewMaximumAspect: Double = 1.3

    // MARK: On-device AI (docs/research/browse-for-me.md)

    /// Summaries are written by Apple's on-device model only, never Private Cloud Compute or any
    /// server: the pages read stay on the phone. Where the model can't run, the entries are not
    /// there at all (docs/state-rules.md §4, §6).
    public static let summariesOnDeviceOnly = true
    /// While Apple's model is still downloading or preparing (`modelNotReady`, which resolves by
    /// itself), Plain looks again this often while it is on screen, besides each return to the app.
    /// The check is one cheap read off the main thread.
    public static let aiNotReadyRecheck = Duration.seconds(30)
    /// The button of the line saying a feature is off for Plain (a site's camera, microphone or
    /// location request while iOS has it off): short enough for the narrowest toast. The line shows
    /// once per site until the switch changes, in memory only (`SystemAccessNoticeMemory`), so Plain
    /// keeps no record of which sites asked. The error page, which has room, says "Open Settings".
    public static let switchedOffToastButton = String(localized: "Settings")
    /// Browse for Me reads this many results: enough points of view to cross-check, few enough to
    /// read in a few seconds and to fit the model's context.
    public static let browseSources = 5
    /// Results kept beyond those five: a page that fails or is too slow early is replaced by the
    /// next result while the time budget lasts.
    public static let browseCandidates = 8
    /// The results page gets this long to load and show its results before Plain tries the next
    /// one (DuckDuckGo's lite page) or gives up. Results pages answer in well under a second on a
    /// good connection; four seconds covers a slow one without a long wait on a broken engine.
    public static let browseResultsTimeout = Duration.seconds(4)
    /// The sources are read in parallel within this budget, from the results arriving. Whatever
    /// was read by then is summarized; slower pages are skipped, and the screen says so.
    public static let browseReadBudget = Duration.seconds(7)
    /// Past the budget with nothing read, Plain waits this much longer for the first page before
    /// saying none could be read.
    public static let browseFirstSourceGrace = Duration.seconds(3)
    /// No replacement for a skipped source starts this close to the end of the read budget: it
    /// would not finish in time, and would only cost a page load.
    public static let browseReplacementCutoff = Duration.seconds(1)
    /// A results page whose list comes from script and is still empty when its HTML has parsed
    /// gets this long more, until its load event, before Plain reads it again.
    public static let browseResultsScriptWait = Duration.seconds(2)
    /// How often a hidden page is asked whether its HTML has parsed. Each answer is immediate (no
    /// promise a navigation could leave hanging); 50 ms is under the time a parse takes.
    public static let hiddenPageReadyPoll = Duration.milliseconds(50)
    /// Links read from a results page at most: far more than the eight results kept, enough to
    /// get past ads and the engine's own links.
    public static let browseResultsLinksRead = 40
    /// Summarize Page reads the page's text within this time; a page that takes longer (a script
    /// stuck in WebKit) says it has no text instead of leaving "Writing…" up.
    public static let summaryPageReadTimeout = Duration.seconds(5)
    /// A source with less readable text than this (characters) is a page without an article:
    /// a login wall, a video, an app shell. It is skipped.
    public static let browseMinimumText = 400
    /// Text read from one page at most (characters), before fitting: bounds memory and the work of
    /// the fit, and is more than any page's share of the context.
    public static let summaryMaxPageText = 24_000
    /// Sites whose result pages hold no article text, or only behind a login: videos and social
    /// posts. Skipped, so a source slot goes to a page that can be read.
    public static let browseSkippedSites: [String] = [
        "youtube.com", "youtu.be", "tiktok.com", "instagram.com", "facebook.com", "x.com", "twitter.com",
        "pinterest.com", "linkedin.com", "maps.google.com",
    ]
    /// Source pages load with their JavaScript off: an article's text is in its HTML, the page's
    /// own scripts (ads, analytics, trackers) never run, and each hidden page costs a fraction of
    /// the memory. Reader runs in its own world either way. A results page that may build its list
    /// with script (Bing) keeps it on.
    public static let browseSourcesWithoutJavaScript = true
    /// Tokens kept for the instructions and a margin.
    public static let summaryReservedTokens = 700
    /// The answer's room in tokens: a title and up to four sections of up to four points, with
    /// citations, is about 600.
    public static let summaryResponseTokens = 800
    /// Characters per token for the first fit, before the model counts the real prompt: English
    /// runs about 4, other languages less; 3 leaves room for both.
    public static let summaryCharactersPerToken = 3.0
    /// A prompt the model counts over its room is cut to this share of the room it would need:
    /// a tenth below the count, since cutting at paragraph ends removes less than asked.
    public static let summaryRefitMargin = 0.9
    /// The model still says the prompt is over its room (its count and the real prompt disagree):
    /// the text is fitted again to these shares of its room, in turn, before the page counts as
    /// too long. Half, then a quarter: each step costs one more model start, and a quarter of a
    /// page's share still holds its opening and a spread of its paragraphs.
    public static let summaryContextRetryScales: [Double] = [0.5, 0.25]
    /// A result's title read from a results page at most (characters): a long headline, never a
    /// whole snippet.
    public static let browseResultTitleLength = 300
    /// Summarize Page on a page longer than the context: this share of the room goes to the
    /// page's opening, the rest to paragraphs spread over the remainder.
    public static let summaryOpeningShare = 0.6
    /// A summary has at most this many sections, each with at most this many points: the
    /// instructions ask for it, and the parser holds to it. Four of four fits the answer's room
    /// with citations.
    public static let summaryMaxSections = 4
    public static let summaryMaxPoints = 4
    /// What the model writes, alone, when it won't summarize: the instructions define it, and a
    /// line that is only this is the model declining ("This page can't be summarized."). It reads the
    /// same in every language, unlike the model's own refusal wording.
    public static let summaryDeclineMark = "[[NO SUMMARY]]"
    /// Summarize Page on a page still loading whose text is too thin to summarize: Plain waits
    /// this long for the load to finish, then reads once more, all inside `summaryPageReadTimeout`.
    public static let summaryLoadWait = Duration.seconds(3)
    /// The model was busy (rate limited, another request running) or ran out of time before
    /// writing a point: Plain waits this long and asks once more, before saying so. A second
    /// is enough for a concurrent request to end and short enough to stay inside "Writing…".
    public static let summaryRetryBackoff = Duration.seconds(1)
    /// A model that sends nothing for this long is stuck: the run counts it as out of time (asked
    /// once more, then its line with Try Again). Over twice the slowest start expected: about 5 s to
    /// read a full 8,192-token context, at Apple's published 0.6 ms a token.
    public static let summaryModelSilence = Duration.seconds(12)
    /// The one retry starts only within this time from the run's start: past it, the user has
    /// waited long enough and the line shows, with Try Again.
    public static let summaryRecoveryWindow = Duration.seconds(20)
    /// The summary screen redraws the streaming text at most this often: smooth to the eye at
    /// a fraction of the layout work of a redraw per token.
    public static let summaryRedrawInterval = Duration.milliseconds(66)
    /// Browse for Me and Summarize Page write nothing to disk: no history, no tab, no website
    /// data. Hidden pages load in a non-persistent store made for each run, so the user's cookies
    /// and logins are never sent to pages they didn't choose to open.
    public static let summariesLeaveNoTrace = true

    // MARK: System integration (docs/research/system-integration.md)

    /// Plain puts no page in iPhone search (Spotlight) or Siri suggestions: no favorite, tab,
    /// history entry or Reading List page, by title, address or text, and no App Shortcut phrase
    /// that names one. One look at Spotlight on a shared or borrowed phone should not show what
    /// someone browses. `SystemSync` empties Spotlight once, for older builds that indexed
    /// favorites. Plain's actions (Search, New Tab, Open Favorite...) still show.
    public static let spotlightGetsNoPages = true
    /// The page on screen is offered to the user's other devices (Handoff), except in a private
    /// tab: a private page leaves no trace, on this phone or another.
    public static let handoffInPrivateTabs = false
    /// Private tabs lock when the app leaves the screen or the window leaves private, and Face ID,
    /// Touch ID, Optic ID or the passcode opens them again. No setting: a private page is worth one
    /// glance or touch.
    public static let privateTabsLock = true
    /// While a private tab plays audio or video (picture in picture and AirPlay too), leaving
    /// doesn't lock: the music or the podcast keeps going. The lock closes at the next return or
    /// leave once nothing plays. Only playback the user hears holds it (not muted, volume above
    /// zero), or a video in picture in picture: a news site's muted autoplay would leave private
    /// open on every return.
    public static let privateLockWaitsForMedia = true
    /// Private tabs come back after a relaunch, locked, as tabs only: each one's address, title
    /// and back/forward history, in one file with complete file protection; the sites' data
    /// (cookies, storage) never touches the disk, so pages come back signed out. The launch is
    /// still regular.
    public static let privateTabsSurviveRelaunch = true
    /// A private tab's change is written this long after the last one, so a burst of changes
    /// (a page that redirects twice, closing three tabs) writes once. Leaving the app writes at
    /// once.
    public static let privateTabsSaveDelay = Duration.seconds(1)
    /// The locked screen asks Face ID (Touch ID, Optic ID) by itself, once per appearance, when
    /// it comes up in the active window. A cancel or a failure never asks again by itself; the
    /// button is the retry.
    public static let privateUnlockAsksByItself = true
    /// The locked screen's column at most this wide: the Unlock capsule reads as one wide button
    /// on a phone and stays a button, not a bar, on the Duo's inner screen and an iPad.
    public static let privateLockColumnWidth: CGFloat = 360
    /// The locked screen's mark sits this far down the window's height (its centre), in the
    /// upper middle where the eye lands, leaving the lower part to the buttons in thumb reach.
    public static let privateLockMarkHeight: CGFloat = 0.36
    /// While the app is not active (the app switcher, Control Center, a call), a window showing
    /// private tabs is covered with the private Coal and the mark: the system's snapshot of the
    /// app shows nothing of them, locked or not.
    public static let privateCoverInSwitcher = true
    /// Search from Shortcuts, Siri and the widget uses the engine chosen in Settings, with no
    /// per-shortcut engine: one choice, made once.
    public static let intentsUseSettingsEngine = true
    /// The widget sync (and the one-time Spotlight clear) starts this long after launch, at
    /// background priority, so it never competes with the first frame or the first page load.
    public static let systemSyncLaunchDelay = Duration.seconds(5)
    /// Simultaneous network icon fetches across `SystemSync` for never-visited favorites: six
    /// keeps imports responsive without saturating the network or spawning unbounded task groups.
    public static let favoriteIconFetchConcurrency = 6
    /// Fetched favorite icons persisted per SQLite write and shared-file refresh: commits progress
    /// incrementally and bounds in-memory PNG retention even for 5,000 imported favorites.
    public static let favoriteIconSaveBatchSize = 16

    // MARK: Gestures and keys (docs/research/gestures.md)

    /// A long press on Back or Forward lists this many pages of the tab's history, nearest first.
    /// More scrolls off a phone's menu and is never reached by hand.
    public static let historyMenuLimit = 15
    /// A pinch in on a page already at its smallest zoom summarizes it: the fingers must close to
    /// this share of their start, where a tick says it is armed. Less is WebKit's own zoom bounce,
    /// which a reader makes all the time.
    public static let pagePinchArmScale = 0.7
    /// An armed pinch opened back past this share is disarmed (a lighter tick). The gap to
    /// `pagePinchArmScale` keeps fingers resting near the line from ticking again and again.
    public static let pagePinchDisarmScale = 0.78
    /// The pinch-to-summarize tip shows in the summary sheet when Summarize Page was chosen from
    /// the menu after this many earlier times: not the first time, while they are still finding the
    /// feature. TipKit's event rule takes only a literal, so `PinchToSummarizeTip.rules` repeats
    /// this number.
    public static let pinchTipMenuSummaries = 2
    /// The drag-to-split tip shows after this many tab drags in the strip or the sidebar on a
    /// screen where a split can show: the user moves tabs there, so dropping one on another is
    /// the next thing worth knowing. Three, so a single tidy-up doesn't bring it.
    /// `SplitDragTip.rules` repeats this number (TipKit takes a literal).
    public static let splitTipDrags = 3
    /// The trailing edge swipe on the Duo's inner screen goes forward while the page has somewhere
    /// forward, and opens the side pane only where forward has nothing to do. Back's edge works this
    /// way too (the opener swipe takes over only without history): the page's own history first.
    public static let forwardSwipeBeforeSidePane = true
    /// A tab closed by hand can be undone the system's way too: shake, three-finger swipe or ⌘Z
    /// ("Undo Close Tab"). One step, the last close, as the Reopen toast.
    public static let undoReopensClosedTab = true
    /// Pull to refresh's arrow runs through the brand's colors as the pull nears the threshold,
    /// faster the closer it gets, then rests on Lagoon once armed. Two turns of the cycle over
    /// the full pull: enough to read as alive, not a strobe.
    public static let pullTintTurns = 2.0
    /// After an armed release the arrow spins until the page's load ends, at most this long (s):
    /// the progress bar in the pill carries a slow load from there.
    public static let pullSpinnerLongest = 1.5
    /// Opening or leaving the tab switcher, the cards later than the page's (on top of it in the
    /// cascade) stand aside past the full-size page's right edge by this much of a card's width:
    /// they and the page move on one spring, so the margin is what clears them off the page well
    /// before it is full size, with no sliver left at its edge for the spring's tail.
    public static let switcherStandAsideClearance: CGFloat = 1.0 / 3

    // MARK: B4: split panes (the focus cue)

    /// A split's focus cue: the pane that is not focused dims under a black veil at this alpha.
    /// 0.10 leaves a white page 90% of its brightness: seen at a glance beside the focused pane, and
    /// the page stays as readable as it was.
    public static let paneUnfocusedDim = 0.10
    /// The veil in dark mode. A dark page moves less under the same veil, so it is a step
    /// stronger, yet a site that stays white at night still keeps 86%.
    public static let paneUnfocusedDimDark = 0.14
    /// Under Increase Contrast or Reduce Transparency the veil is a clearer step (80%), and the
    /// focused pane also keeps a hairline in the accent (`PaneSlot`).
    public static let paneUnfocusedDimHighContrast = 0.20
    /// The focused pane's accent hairline under Increase Contrast or Reduce Transparency (pt): the
    /// thinnest line that reads on every display, since there it backs the dim up, not replaces it.
    public static let paneFocusHairline = 1.0
    /// A change of focus eases the veil from one pane to the other over this long (s). Short: it
    /// answers the tap, and the page tapped is already the one being read.
    public static let paneFocusFade = 0.15
    /// The accent's share in the wash over the pane a dragged tab would land in: a tint that says
    /// "here" over any page without hiding it (the wash's 2 pt accent edge carries the shape).
    public static let paneDropTint = 0.12
    /// The wash's edge in the accent (pt): the weight of the system's own drop and focus outlines.
    public static let paneDropEdge = 2.0
    /// How far the lift of the strip's tab on screen reaches past its Lagoon ring (pt). UIKit cuts
    /// a lifted view to its own rounding of the visible path, not the layer's, which would thin the
    /// ring around each corner. One point clears that difference; the room is clear, so nothing
    /// shows in it.
    public static let liftedTabRingRoom = 1.0

    // MARK: B4: the side pane's measures

    /// From the side pane's edges to its header, its search fields, Clear… and its cards (pt): one
    /// margin, the lists' own, so everything lines up.
    public static let sidePaneMargin: Double = 16
    /// Between the side pane's header (its close button's 44 pt target) and the status items
    /// where the header shares their row on the Duo's inner screen (pt). Twice the top bar's
    /// `statusItemsGap`: the pane's × alone right beside the clock reads as one of the system's
    /// items.
    public static let sidePaneStatusItemsGap: Double = 16
    /// From the pane's trailing edge to the close button's 44 pt target (pt): its symbol, centered
    /// in the target, then ends on `sidePaneMargin`.
    public static let sidePaneHeaderTrailing: Double = 1
    /// The expand and close targets overlap by this much (pt): each stays 44 pt to the finger,
    /// their symbols sit as one group, and the picker gets the room at Narrow (250 pt).
    public static let sidePaneHeaderButtonOverlap: Double = 8
    /// The picker runs this far into the next button's target (pt), whose symbol sits about 13 pt
    /// inside it: the gap between the picker and the symbol reads as the gap between the symbols.
    public static let sidePanePickerOverlap: Double = 4
    /// The pane's search fields (Find's and History's are one field): the capsule's least height,
    /// its padding and the gap after the magnifying glass (pt), the system search field's own.
    public static let sidePaneFieldHeight: Double = 36
    public static let sidePaneFieldPadding: Double = 10
    public static let sidePaneFieldSymbolGap: Double = 6

    // MARK: Split tab entry (docs/research/split-tab-entry.md)

    /// Two tabs side by side are one entry in the strip and the sidebar, and stay one while
    /// another tab is on screen.
    public static let splitIsOneTabEntry = true
    /// The half of the entry on screen that does not have the focus: its tile and title at this
    /// opacity, the same language as the dim over the unfocused pane. Enough to tell the halves
    /// apart at a glance, with the title still readable.
    public static let splitEntryUnfocusedAlpha: CGFloat = 0.55
    /// The same in dark: a dimmed tile over a dark plate loses its letter much sooner than over a
    /// light one, and the sidebar's rail has no title to name the half.
    public static let splitEntryUnfocusedAlphaDark: CGFloat = 0.78

    /// Characters of a page's title in the entry's Close "<title>" items: two fit a menu's width
    /// on the Duo's inner screen without wrapping.
    public static let splitEntryMenuTitleLimit = 24

    // MARK: Sidebar: drag to split, pinch apart to separate (owner, 2026-12-02)
    // The strip uses the same values along its row (`TabStripCombine`).

    /// A tab dragged over another row combines onto it (one split) while the finger is in the
    /// middle of the row: this share of the row's height (22 of 44 pt). The quarters above and
    /// below are the gap between rows, where the drag reorders.
    public static let sidebarCombineBand: Double = 0.5
    /// The finger rests this long in a row's middle before the row arms to combine: a sweep across
    /// the list never arms a row on its way, and the wait is short enough not to feel like one.
    public static let sidebarCombineDwell: Double = 0.2
    /// A pinch apart on a split's row arms to separate it once the fingers are this many points
    /// further apart than they started: clearly more than a two-finger touch's wobble, and in
    /// points rather than scale, so fingers that land close together and fingers that land wide
    /// need the same travel. It disarms `hapticThresholdHysteresis` back.
    public static let sidebarSeparateTravel: Double = 28
    /// A trackpad's pinch reports no fingers, only a scale: it arms past this one and disarms 0.1
    /// back.
    public static let sidebarSeparateTrackpadScale: Double = 1.35
    /// A split takes one entry's space on every wide surface: one card in the switcher, its panes
    /// side by side at a whole page's scale; one tab's width in the strip and one row's height in
    /// the sidebar, its sites' icons joined. Phones and the outer screen keep two cards: a split
    /// cannot show there.
    public static let switcherSplitIsOneCard = true
    /// The gap between the two halves of a split card, in points: a hairline seam, so the pair
    /// reads as one card with two pages rather than two cards (the grid's gap is 16).
    public static let switcherSplitSeam: Double = 4
    /// Closing a half of a split ends the split: the page left takes the whole window, and no
    /// empty pane or empty tab stands where the closed one was.
    public static let closingAHalfEndsTheSplit = true
    /// The tab list (the strip, the sidebar) comes with a mode's second tab and then stays while
    /// that mode has a tab, so closing tabs never takes the bar away under the finger. A window
    /// that never had two tabs shows none: one tab with a whole bar looks out of place.
    public static let tabListStaysOnceShown = true
    /// The longest a page resting at its top is held there after its pane or window changed
    /// width, when WebKit's relayout never shows as landed (a page that stops fitting its width):
    /// a relayout lands within a few frames, and a page's own scroll at its top is never undone
    /// for longer than this. Only a backstop: the hold ends on the relayout itself, the reader's
    /// move or a move past the chrome (`PageScrollMark.holdsTop`).
    public static let pageTopHoldLimit: TimeInterval = 1
    /// Under the top bar a move that lands on WebKit's top from at most this far below (points)
    /// is the last frame of a page's smooth scroll to its top, and goes on to the page's rest
    /// under the bar in an animated move rather than one step (`UIScrollView.keepPageTopUnderBar`).
    /// A load, a history restore or an anchor jump moves farther and still lands at once.
    public static let pageTopEaseReach: Double = 120
    /// The longest gap (seconds) between two scroll callbacks for the earlier one's step to count
    /// as the same move under way (`pageTopEaseReach`): a smooth scroll reports every frame, so
    /// 0.1 s leaves room for a dropped frame or two, and a page that rested and then jumped to its
    /// top is never taken for one.
    public static let pageTopEaseFrameGap: Double = 0.1

    // MARK: Hide Distracting Items

    /// The largest share of the viewport an item may cover and still be hidden: past it the tap
    /// is refused, so the page itself (its body, main column or a full-screen dimmer) is never
    /// what goes. 0.8 leaves a full-width banner, a sidebar or a bottom sheet hideable on a phone.
    public static let hiddenItemMaxViewportShare: Double = 0.8
    /// How long the pick bar says "This item can't be hidden" after a refused tap before it reads
    /// what to do again: long enough to read four words, short enough for the next tap.
    public static let hiddenItemRefusalNote: Duration = .seconds(1.6)
    /// The most items kept per site: more than anyone hides by hand on one site; past it the
    /// oldest goes, so a site's rule stays small to parse at every page start.
    public static let hiddenItemsPerSite = 24
    /// The longest selector kept (characters). A robust one is a short id or class path; a longer
    /// one is a brittle position path that would hide something else on the next visit.
    public static let hiddenItemSelectorLimit = 300
    /// The most stored data (UTF-8 bytes of the sites' selectors) every page's start script
    /// carries: 16 KB parses in well under a millisecond. Past it the site changed longest ago
    /// is forgotten.
    public static let hiddenItemsTotalLimit = 16 * 1024
    /// How many ancestor steps a position path (`:nth-of-type`) may take from a stable id: farther
    /// and it depends on layout that changes between pages of a site, so the tap is refused.
    public static let hiddenItemPathSteps = 4

    // MARK: Import from another browser (docs/research/import.md)

    /// An imported page stands for the visits the other browser counted; its weight in frecency
    /// is that count (a site visited daily ranks like one), but no more than this, so one page
    /// visited thousands of times can't bury everything Plain sees later. 30: a month of daily
    /// visits.
    public static let importVisitWeightCap = 30
    /// Rows written per import transaction: short writes, so a page's visits and the address bar
    /// never wait long behind an import.
    public static let importBatchSize = 500
    /// An import or a read shows its progress only after this long: a quick one shows no bar at
    /// all (state rules: a local read shows no spinner).
    public static let importProgressDelay: TimeInterval = 0.5
    /// Favorites one import adds at most. Plain's favorites are one flat list
    /// (`bookmarkFolders`); a few thousand still search in under a millisecond per keystroke.
    public static let importMaxFavorites = 5_000
    /// Uncompressed bytes Plain reads from one file in a zip, and from everything picked at once:
    /// far above any real export (a year of Safari history is a few MB), low enough that a
    /// hostile zip can't fill memory.
    public static let importMaxEntryBytes = 256 * 1_024 * 1_024
    public static let importMaxTotalBytes = 512 * 1_024 * 1_024
    /// Files read from one zip at most; an export has five or so per profile.
    public static let importMaxZipEntries = 64
    /// Favorites one keystroke matches at most, best first: with an import's thousands a one-letter
    /// input would otherwise read them all. Far above what the bar shows, so variants of one page
    /// collapsing in the merge never empty it.
    public static let favoriteMatchLimit = 64
    /// Most typed ASCII words whose favorites-search SQL shape is kept in SQLite's statement
    /// cache: almost every address-bar query is one to four words, so four covers normal typing
    /// without letting rare multi-word queries grow the cache with one-off shapes.
    public static let favoriteSearchCachedWordLimit = 4
    /// A page's visit count from another browser is held to this: past it, the number means
    /// nothing more (the weight is capped at `importVisitWeightCap` anyway) and sums stay safe.
    public static let importMaxVisitCount = 1_000_000
    /// Records parsed from one file at most (history entries, bookmarks): beyond any real export.
    public static let importMaxRecords = 1_000_000
    /// Titles longer than this are cut; addresses longer than this are skipped (no real page has one).
    public static let importMaxTitleLength = 1_000
    public static let importMaxURLLength = 8_192

    // MARK: iCloud sync (docs/decisions.md, "iCloud sync")

    /// Sync starts this long after the database opens, at background priority: never on launch's
    /// critical path, after the system sync (5 s) so the two never start in the same moment.
    public static let cloudSyncLaunchDelay = Duration.seconds(8)
    /// History visits newer than this sync; older ones stay on the device that made them. A month
    /// covers "the page I saw on my phone last week" and keeps a first sync small.
    public static let historySyncWindow: TimeInterval = 30 * 24 * 3600
    /// The newest visits of one page that its record carries: frecency weighs recent visits most,
    /// and a page visited hundreds of times a month stays one small record.
    public static let historySyncVisitsPerPage = 50
    /// This device's open tabs are sent at most this often while they change: tabs change with
    /// every page load, other devices only need them when someone looks. Going to the background
    /// sends at once.
    public static let deviceTabsPublishInterval: TimeInterval = 60
    /// The most recent regular tabs a device shares; more would never be read from a menu.
    public static let deviceTabsLimit = 100
    /// A device that has not sent its tabs for this long is hidden (an old phone, a device signed
    /// out), and its local cache row is pruned. No phone deletes another phone's record from iCloud;
    /// a record nothing refreshes stays there unseen (a few KB).
    public static let otherDeviceLifetime: TimeInterval = 14 * 24 * 3600
    /// A device in use sends its record at least this often, even with no tab changed, so
    /// `otherDeviceLifetime` only ever hides a device that is gone. Daily: one small save per day of
    /// use.
    public static let otherDeviceRefreshInterval: TimeInterval = 24 * 3600
    /// Caps how far past the last confirmed server time this phone's clock may count when hiding
    /// other devices, so a fast clock hides nothing early. Two days covers a day of use between
    /// refreshes plus clock drift.
    public static let otherDeviceClockMargin: TimeInterval = 2 * 24 * 3600
    /// A Device record from a build that added a new one at every reinstall is hidden after this:
    /// those builds never refresh it, so most are deleted installs, and a device still on such a
    /// build shows again when it next sends its tabs. Two days: an old entry goes soon, and a device
    /// used every day or two never blinks out.
    ///
    /// Such an entry is recognised by `OtherDevice.isPreFixDeviceRecordName` (an uppercase record
    /// name; newer installs use lowercase): a new field would need a CloudKit Production schema
    /// change.
    public static let legacyOtherDeviceLifetime: TimeInterval = 2 * 24 * 3600
    /// Records per batch sent to iCloud: CloudKit takes at most 400 per request.
    public static let syncBatchSize = 300

    // MARK: The lost page (the error page's small game)

    /// After a lost round nothing on the page answers for this long: the last tap was still meant
    /// for the plane, and must press neither Reload nor Play Again.
    public static let lostPageRestDelay: TimeInterval = 0.4
    /// The world comes up behind the sentence this quickly, once its pictures are made: a change of
    /// light, not something to wait for. The sentence and its buttons never fade with it.
    public static let lostPageWorldFade: TimeInterval = 0.12
    /// The hill's part of the ground's speed: far away, so it only just moves.
    public static let lostPageHillSpeed: CGFloat = 0.1

    // MARK: Messages

    /// Measured gallery header and status heights kept in memory: about 2 widths x 2 categories x 60 months, enough for one screen's life.
    public static let messagesGalleryHeightCacheLimit = 256
    /// Idle main-run-loop slices that warm up `MediaViewerController`'s first-use UIKit caches
    /// (glyphs, button configuration, fonts, paper backdrop, viewer collection view and page cell)
    /// once per Info visit so the first viewer open stays under a frame.
    public static let messagesViewerWarmUpSlices = 5
    /// Main-thread CPU budget per idle viewer warm-up slice: a quarter of a 120 Hz frame (8.3 ms),
    /// so running at most one slice per idle turn never contends with scrolling or taps.
    public static let messagesViewerWarmUpSliceBudget: Duration = .milliseconds(2)
}
