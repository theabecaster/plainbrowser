import Foundation

/// Every value Plain decides instead of asking the user, in one place, each with the reason.
/// See AGENTS.md ("Opinionated and simple") and docs/ui-reference.md ("Fixed choices").
/// Changing one of these is a product decision; a new user-facing setting is not the fix.
public enum FixedChoices {
    // MARK: Setting defaults

    /// Most people already search with Google; it is the first-launch default.
    public static let defaultSearchEngine = SearchEngine.google
    /// Tabs above the page, as Safari does on the Duo's inner screen: the strip costs 34 pt, hides
    /// with the bar while reading and leaves the page its full width.
    public static let defaultTabLayout = TabLayout.above
    /// A week keeps the tabs people still mean to come back to; the rest waits in the Archive. The
    /// migration `v21.archiveOneWeek` sets older installs to it once; a choice made after that
    /// stays.
    public static let defaultArchiveAfter = ArchiveAfter.oneWeek
    /// Follow iOS: people set light or dark once for every app, often on a schedule.
    public static let defaultAppearance = Appearance.system

    // MARK: Decided for the user, no setting

    /// Almost nobody wants ads, trackers and cookie banners. A page that breaks can be turned off
    /// in its page menu, remembered for that site.
    public static let contentBlockingAlwaysOn = true
    /// Compiled first on first launch and after an update changes it: trackers leak data on every
    /// page, so their network rules must not wait for every list. Filled to the rule limit by
    /// tools/blocklists.
    public static let priorityBlocklist = "blocklist-01"
    /// Every cosmetic (element-hiding) rule, compiled second: hiding ads matters less than stopping
    /// the requests. One list means one `display: none` stylesheet per frame.
    public static let cosmeticBlocklist = "blocklist-02"
    /// HTTPS is always tried first; nobody wants plain HTTP when HTTPS works.
    public static let httpsUpgradeAlwaysOn = true
    /// No second switch to find. The one exception is the intro's haptic music (`introHaptics…`
    /// below), which has its own glyph.
    public static let hapticsFollowSystem = true
    /// Text size follows Dynamic Type, which people already set once for every app.
    public static let textFollowsDynamicType = true
    /// Reduce Motion swaps zooms and slides for a short crossfade.
    public static let motionFollowsReduceMotion = true
    /// Page zoom and desktop/mobile site are remembered per site, automatically.
    public static let perSiteChoicesRemembered = true
    /// A `history_out` row that CryptoKit cannot seal for Sign Out is dropped, with a content-free
    /// log line, after this many failures of the same kind in a row: Sign Out must not wait forever
    /// on a row that can never be sent.
    public static let unsendableHistoryRowSealAttempts = 3

    /// The search sheet comes over a new tab's start screen this long after the tap, so the start
    /// screen is seen. The keyboard does not wait, and any key, paste, dictation or tap brings the
    /// sheet at once.
    public static let newTabSheetDelay: TimeInterval = 0.5
    /// The soft generator as the shortcuts sink: a dull press under the sheet.
    public static let imprintHapticSoft = 0.45
    /// The light generator as the last shape breaks through on the way back: softer than a system
    /// toggle, since search closes many times a day.
    public static let imprintHapticLight = 0.5
    /// Someone who makes tabs in a row wants the field: within this long of the last one made, a
    /// new tab opens straight to search.
    public static let startMakingRest: TimeInterval = 10

    // MARK: Haptics (docs/ui-reference.md, "Haptics")

    /// Two haptics closer than this are one event: the first, synced to the visual, wins. 60 ms is
    /// under one tap's duration and over the gap between two calls for the same moment.
    public static let hapticMinimumGap: TimeInterval = 0.06
    /// A refusal repeated faster than this stays silent, so a held or repeated press never buzzes.
    public static let hapticNothingThereGap: TimeInterval = 1
    /// Hysteresis on a gesture threshold, in points, so a finger resting on the line never chatters.
    public static let hapticThresholdHysteresis: CGFloat = 10
    /// The same for a threshold measured in progress (0 to 1): about 10 pt of a bar's travel.
    public static let hapticProgressHysteresis: CGFloat = 0.03
    /// A download's start is felt this long after it starts, and only while it still runs: most
    /// small files are done sooner, and then their success is the one haptic.
    public static let hapticDownloadStartDelay: Duration = .milliseconds(150)

    // MARK: Launch and return

    /// Away this long, Plain opens to a fresh search over the last tab: a short break comes back to
    /// the page being read, the next morning is a new errand. Well inside the shortest auto-archive
    /// interval (12 hours), so the last tab is still there.
    public static let freshSearchAfter: TimeInterval = 4 * 3600
    /// The longest the first frame waits for the last tab's picture to finish decoding. Bare paper
    /// reads as "empty"; 40 ms is under three frames, and the launch screen is still up meanwhile.
    public static let launchPictureWait: Duration = .milliseconds(40)
    /// A remembered page's picture gives way only once the live page has painted, failed or been
    /// left (`LaunchHoldRules`). Past this long it eases to about half strength, so it reads as
    /// remembered, not as a frozen live page.
    public static let launchPictureMaxHold: Duration = .seconds(3)
    /// The longest a picked card's face stays over a page that has drawn nothing. Unlike the launch
    /// picture it then goes: the person just asked for this page, so its own state is the answer,
    /// blank or not.
    public static let cardFaceMaxHold: Duration = .seconds(3)
    /// WebKit parses each content-rule list on the main thread, for several frames, so compiles
    /// after the priority list wait until no touch came for this long (`MainThreadQuiet`). One
    /// second covers a tap, a swipe and most of a scroll's deceleration.
    public static let mainThreadQuietAfterTouch: Duration = .seconds(1)
    /// The longest a compile waits for quiet: blocking stays incomplete meanwhile.
    public static let mainThreadQuietLongestWait: Duration = .seconds(5)

    // MARK: Launch splash (docs/decisions.md, "Launch splash: through the P")

    /// The app is built and interactive underneath from its first frame; the splash only covers it.
    public static let launchSplashEnabled = true
    /// In points: a little under half the narrowest phone, so the icon's field shows around the P.
    public static let splashMarkWidth: Double = 152
    /// The dive starts no sooner than this after the process started, so the mark is seen for a
    /// moment on a fast launch and never lingers on a slow one.
    public static let splashMinimumTime: TimeInterval = 0.55
    /// The dive starts no sooner than this after the first frame: iOS crossfades from the launch
    /// screen to it, and a dive begun inside the fade would show both at once.
    public static let splashHandoff: TimeInterval = 0.3
    /// Short: the dive is the way in, not a show.
    public static let splashDive: TimeInterval = 0.66
    /// The GPU renderer must be ready this long before the dive starts, or Core Animation plays the
    /// plain iris instead. The dive never waits for a shader.
    public static let splashRendererLead: TimeInterval = 0.08
    /// A touch (or a link from another app) ends the splash with this fade: no hard cut. The touch
    /// itself already went to the app underneath.
    public static let splashSkipFade: TimeInterval = 0.12
    /// A search-first launch keeps its keyboard down until this far into the dive: iOS draws the
    /// keyboard above every window of the app, so it would lie over the splash. Its first rows show
    /// 0.1 to 0.25 s after it is asked for, as the dive's last edge leaves the screen.
    public static let splashKeyboardAt: TimeInterval = 0.45
    /// The start screen's pictures are made once the launch's keyboard is up, or this long after it
    /// was asked for where none comes (a hardware keyboard).
    public static let launchReliefDelay: TimeInterval = 1.3
    /// The status bar turns to the app's color this far into the dive, as the opening's edge passes
    /// the top. Left to the splash window's removal, dark text would sit over a dark app for about
    /// 0.3 s.
    public static let splashStatusBarAt: TimeInterval = 0.45
    /// The app starts this much larger under the hole, so the page comes up toward the viewer
    /// instead of sitting flat behind a growing circle.
    public static let splashContentZoom: Double = 1.08

    // MARK: Private's ink, felt (docs/ui-reference.md, "Haptics", signature motions)

    /// The soft generator as the ink starts to rise or runs out. The same both ways, so the two
    /// differ by order and not by strength.
    public static let inkHapticPour = 0.4
    /// The light generator as the ink settles or lets go: lighter still, since it is felt many
    /// times a day.
    public static let inkHapticSettle = 0.3

    // MARK: Private's ink, seen (docs/decisions.md, "Private pours in as ink")

    /// In seconds. The surface crosses the window in about 0.4 s of it, the rest is the ink
    /// clearing to the page.
    public static let inkPour = 0.66
    /// Over a page the window fills first, then the ink thins over all of it at once. Clearing from
    /// the surface down while it still rises reads as smoke over a white page.
    public static let inkThins = 0.18
    /// The whole drain: a touch quicker, nobody waits to leave.
    public static let inkDrain = 0.48
    /// In whole ways a second: off at once under the finger, then a clear ease into the top.
    public static let inkPourSpeeds = (starts: 3.2, ends: 0.3)
    /// A drain's: it hangs for a frame or two, falls faster and faster, and runs out.
    public static let inkDrainSpeeds = (starts: 0.1, ends: 3.0)
    /// The main wave's height midway up, in points: higher reads as choppy water, lower as a wipe.
    public static let inkWave = 9.0
    /// A longer, lower one that is never noticed: only that no two crests are alike.
    public static let inkSecondWave = 4.0
    /// The main wave's length in points, on a phone and at most in a wide window: a wide one shows
    /// more waves, never a pattern and never one stretched swell.
    public static let inkWaveLength = 320.0 ... 464.0
    /// How many of its own lengths each wave travels sideways in one change; it slows as the surface does.
    public static let inkTravel = (main: 0.62, second: 0.35)
    /// The rock's strength in points at the sides, a phone's and a wide window's. At its first turn
    /// one side leads by about 26 points on a phone and 36 in a wide window.
    public static let inkLean = 22.0 ... 31.0
    /// The rock's period and how fast it settles, in seconds: once through level, then level.
    public static let inkRock = (period: 0.62, settles: 0.26)
    /// The ink's part of the GPU is made again this long after a memory warning took it: a key or a
    /// shortcut changes the mode with no press before it to make it on.
    public static let inkReturns: TimeInterval = 10
    /// Shares of full: the rim along the crest, the shade on the page over it, the highlight under
    /// the crest. More of them reads as chrome or plastic.
    public static let inkLight = (rim: 0.5, shade: 0.24, highlight: 0.06)

    // MARK: Frameless's fold, felt

    /// Turned back within this share of the way, nothing is felt: nothing was seen to turn.
    public static let paperHapticsMinimumWay = 0.1

    // MARK: Launch splash: the fold first (docs/decisions.md, "Launch splash: the fold first")

    /// The P's corner turns over to the icon's fold before the dive, on cold launches only
    /// (`SplashGate`). Not with Reduce Motion.
    public static let splashFolds = true
    /// The haptic music's rules apply (`HapticCuePlayer`: the music glyph, Low Power Mode, a hot
    /// phone) but one: another app's audio or a call does not silence the opening. Reduce Motion
    /// has none.
    public static let splashHaptics = true
    /// A call can refuse or reset the haptic engine. Once, as in the haptic music: the opening
    /// lasts two seconds.
    public static let splashHapticsEngineRestarts = 1
    /// Long enough for the haptic server to be back from a reset, short enough that the burst, 0.55
    /// s after the first frame, is still felt.
    public static let splashHapticsRestartDelay: TimeInterval = 0.05
    /// The crackle, always under the burst. A phone held in the hand takes the edge off a short
    /// tap: below about half strength little is left.
    public static let splashCrackleHapticIntensity: (from: Double, to: Double) = (0.55, 0.8)
    /// The burst: full strength and a tail that dies away within `body` seconds, since a tap alone
    /// is over in an instant. Shorter is a click again; longer is heard as a buzz.
    public static let splashBurstHaptic: (intensity: Double, sharpness: Double, body: Double) = (1.0, 0.45, 0.06)
    /// The mark lying down after it: noticed, but an echo.
    public static let splashSettleHaptic: (intensity: Double, sharpness: Double) = (0.65, 0.35)
    /// A splash that folds starts turning the corner this long after its first frame, sooner than
    /// `splashHandoff`: iOS's fade takes 0.13 to 0.17 s, and the turn starts slowly, so it never
    /// shows inside the fade. A longer still mark reads as waiting.
    public static let splashFoldHandoff: TimeInterval = 0.2
    /// First-run launch only: the most the first frame waits for the splash's and the fold's
    /// pictures. The intro is up far sooner than the browser, so without it a fresh install outruns
    /// them and has no fold and no haptics.
    public static let splashFirstRunWait: Double = 0.35
    /// The mark starts to push at the paper this long after the first frame's callback. iOS's fade
    /// is nearly over by then, so the imprint stands whole for about 0.15 s; at 0.1 s the paper is
    /// not seen.
    public static let splashRiseHandoff: TimeInterval = 0.2
    /// The corner's roll over the crease (`SplashFold.curve`): long enough to read the paper
    /// turning over, coral side up.
    public static let splashFoldDuration: TimeInterval = 0.36
    /// The beat between the fold landing and the dive, so they read as two events. The renderer
    /// swaps in here, so this is never shorter than `splashRendererLead`.
    public static let splashFoldSettle: TimeInterval = 0.1
    /// One crisp tap, a touch under the dive's peak, which is the moment the app arrives.
    public static let splashFoldHaptic: (intensity: Double, sharpness: Double) = (0.95, 0.7)
    /// Taps from the camera's first movement to the opening clearing the screen. Their times go as
    /// `(i / (n - 1))^spacing`, never under `hapticMinimumGap`. The strength rises in even steps
    /// from half: lower, the first half of the dive is hardly felt.
    public static let splashDiveHapticTaps = 7
    public static let splashDiveHapticSpacing: Double = 0.75
    public static let splashDiveHapticIntensity: (from: Double, to: Double) = (0.5, 1.0)
    public static let splashDiveHapticSharpness: (from: Double, to: Double) = (0.3, 0.9)

    // MARK: First run: one logo (docs/decisions.md, "First run: one logo")

    /// On a first run there is no dive: the icon's paper opens outward from under the mark's ring
    /// onto the intro. About the dive's 0.66 s, so the way in takes as long as on every other
    /// start.
    public static let introSheetOpening: TimeInterval = 0.62
    /// The mark starts for its place this long after the paper started to open, so the ring of new
    /// paper round it is seen first. At once, on the open Duo, the mark would run out of the hole
    /// to the left.
    public static let introSheetLead: TimeInterval = 0.16
    /// The hole comes out from behind the mark and is past the stem's foot this long after: longer,
    /// its edge seems to cut the stem.
    public static let introSheetClearsMark: TimeInterval = 0.08
    /// The dawn starts as a narrow band all round the ring, and comes in within two frames.
    public static let introDawnFade: TimeInterval = 2.0 / 60
    /// The splash's picture of the mark gives way to the intro's own, which differs only in its
    /// softer shadow, while the mark moves, so the change is not seen.
    public static let introMarkChange: TimeInterval = 0.4
    /// Fewer taps than the dive's for the shorter way, closing up by the same rule
    /// (`splashDiveHapticSpacing`), the last and strongest as the hole's edge passes the screen's
    /// farthest edge.
    public static let introSheetHapticTaps = 6
    public static let introSheetHapticIntensity: (from: Double, to: Double) = (0.45, 1.0)
    public static let introSheetHapticSharpness: (from: Double, to: Double) = (0.3, 0.8)

    // MARK: First run

    /// On first launch only, never again after it is finished or skipped. No permission prompts in
    /// it: those wait until a site needs them.
    public static let introShownOnce = true
    /// Twice the intro's 24 pt side margin, so the words and the picture read as two pages. On the
    /// Duo's crease the gap is at least the crease plus `chromeCreaseClearance` on each side.
    public static let introColumnGutter: Double = 48
    /// Where the window is regular both ways: a button that spans a 440 pt column reads as a
    /// banner. Phones keep the full column.
    public static let introButtonMaxWidth: Double = 320
    /// Past this width (an iPad Pro 13-inch in landscape) the words and the picture drift into two
    /// islands, so the pair keeps to the middle.
    public static let introWideMaxWidth: Double = 1000
    /// Past this height the picture, the headline and the buttons drift apart over empty paper.
    public static let introWideMaxHeight: Double = 760
    /// The spread's outer margin from the screen's safe edge: the phone's side margin. On an iPad
    /// the spread's centering adds to it.
    public static let introWideMargin: Double = 24
    // MARK: Intro soundtrack

    /// The intros and Passport's sign-up play music whether the ringer is on or off. The volume
    /// buttons set its level, and one glyph turns it and the haptic music off or on for the app's
    /// session, never saved.
    public static let soundtrackEnabled = true
    /// On an equal-power curve from the first rendered sample, so the engine's warm-up sits in the
    /// quiet start. Longer, the music seems gone.
    public static let soundtrackFadeIn: Double = 1.6
    /// The glyph or Settings turning the music Off: out over this long, equal-power.
    public static let soundtrackMuteFade: Double = 1.2
    /// Another app's audio began: out over this long.
    public static let soundtrackOtherAudioFade: Double = 0.8
    /// A link or a page takes over: out over this long instead of a cut.
    public static let soundtrackTakeoverFade: Double = 0.3
    /// A slide change's mix ends as the new step's parts settle (`IntroMotion.stepSettle`, 0.72 s).
    public static let soundtrackSceneFade: Double = 0.6
    /// The step's lift (0.22 s) plus the dissolve (0.5 s): silent when the intro is gone.
    public static let soundtrackEndFade: Double = 0.7
    /// Out when Plain is no longer in front. iOS may suspend Plain before it ends, which is fine.
    public static let soundtrackDuckFade: Double = 0.5
    /// While VoiceOver runs: about 8 dB down, so speech sits clearly on top.
    public static let soundtrackVoiceOverLevel: Double = 0.4
    public static let soundtrackVoiceOverFade: Double = 0.8
    public static let soundtrackReturnFade: Double = soundtrackFadeIn
    /// Short enough to read as a cut, long enough not to click. Also the least time before an
    /// ending chord, so a cleared stinger is gone before it lands.
    public static let soundtrackCutFade: Double = 0.06
    /// The players' shared start is set this far ahead, so every player is told its first sample
    /// before that sample comes.
    public static let soundtrackStartLead: Double = 0.05
    /// A one-shot is scheduled two I/O buffers plus this margin ahead (never more than the cut
    /// fade), so it is never asked for a moment already rendered.
    public static let soundtrackSchedulingMargin: Double = 0.01
    /// Moving levels are stepped this often; the mixer smooths between steps.
    public static let soundtrackLevelStep: Double = 0.005
    /// While an intro is silent for anything but the user's own Off, Plain looks this often whether
    /// that is over. Also how long another app must be reported before the music button shows Off:
    /// iOS can report an app that has just stopped for about a second.
    public static let soundtrackLook: Double = 2.0
    /// The engine is released this long after a fade has ended, so its last buffer is out.
    public static let soundtrackReleasePadding: Double = 0.03
    /// A slide change's figure is skipped when the last one began under this many beats before:
    /// tapping Next quickly gives a moving mix, not a pile of figures.
    public static let soundtrackStingerGapBeats: Double = 2

    // MARK: Intro haptic music

    /// The intro's music is also felt, made from the soundtrack's own notes, only while the music
    /// is heard (`introHapticsSilentVolume`). The music's one glyph turns both off and on.
    public static let introHapticsEnabled = true
    /// The tail under a bass note's sharp tap, so the beat is clearly defined and never a swell. A
    /// note held a beat or more gets the longer tail, the pickup notes between the shorter one.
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
    /// The most of any 20 s the motor is on: felt as music, not as a phone that keeps vibrating. A
    /// transient counts as `introHapticsTransientLength`.
    public static let introHapticsMaxDuty: Double = 0.20
    public static let introHapticsDutyWindow: Double = 20
    public static let introHapticsTransientLength: Double = 0.03
    /// Two touches this close read as one. A touch also never starts while a pluck still sounds, so
    /// two never stack into something stronger than either.
    public static let introHapticsMinimumGap: TimeInterval = hapticMinimumGap
    /// One pattern covers this far ahead (more than the 16-bar loop's 40 s). A fresh one replaces
    /// it a lead before each loop's start, and never later than `introHapticsRefresh`, so the
    /// engine never holds an endless pattern and every loop starts from the clock.
    public static let introHapticsPatternLength: Double = 50
    public static let introHapticsRefresh: Double = 45
    /// The bass note on each bar's first beat is the chord change: struck at the full motor, so the
    /// bar is felt.
    public static let introHapticsDownbeat: (intensity: Double, sharpness: Double) = (1.0, 0.15)
    /// Where the brushes rest, the guitar's strums are the rhythm that is felt (one tap a strum,
    /// its first string). Not where the bass doubles it: the bass's pluck is that note.
    public static let introHapticsGuitarStrumBeats: Double = 0.1
    /// After a UI haptic the music is quiet this long, so the UI haptic is felt alone.
    public static let introHapticsDuckHold: Double = 0.18
    /// How long a resolve waits for the ending's clip to be scheduled before it just ends.
    public static let introHapticsEndingWait: Double = 0.5
    /// A new pattern starts this far ahead, so its first touch is never asked for the past.
    public static let introHapticsLead: Double = 0.025
    /// The Taptic Engine's own delay, taken off every touch's time. Apple publishes no figure, and
    /// Core Haptics' clock already includes its output path: 0 unless a device measurement says
    /// otherwise (`-PlainIntroHapticsOffsetMs`).
    public static let introHapticsTapticLatency: Double = 0
    /// The design target for felt against heard (judged on the device).
    public static let introHapticsSyncTarget: Double = 0.02
    /// One recovery of the haptic engine per run; after that the intro matters more.
    public static let introHapticsEngineRestarts = 1
    /// The user asked the phone to save power: decorative haptics are the first thing to drop.
    public static let introHapticsOffInLowPower = true
    /// The haptic music stops at once at this device volume or when the sound is lost: with no
    /// sound the taps follow nothing and read as a fault. Zero, since iOS's lowest step (1/16) is
    /// quiet but heard. Until the volume is first read, it counts as not heard. The splash's
    /// haptics and the intros' opening tap play whatever the volume.
    public static let introHapticsSilentVolume: Float = 0
    /// Muted by the device's volume, the music glyph's tap opens the system's own volume slider (no
    /// API sets the volume). It stays this long after its last change, so it never leaves from
    /// under a finger still sliding.
    public static let introVolumeSliderLinger: Double = 1.2
    /// The same for a hot phone: off at `ProcessInfo.ThermalState.serious` and above.
    public static let introHapticsOffAtSeriousThermal = true
    /// iOS cannot tell an app the Silent switch's state (Apple QA1417), so the companion plays
    /// along with the music instead of only when it is muted.
    public static let introHapticsFollowSilentSwitch = false
    /// Scenes with no companion though their bass plays: typing a handle (the keyboard has its own
    /// key haptics, which Plain cannot observe), and the splash, which has its own `tap`.
    public static let introHapticsQuietScenes: Set<String> = ["passportHandle", "splash"]

    /// The prompts need Apple's default-browser entitlement (`com.apple.developer.web-browser`):
    /// without it they would point at a choice that is not there.
    public static let defaultBrowserPromptsEnabled = true
    /// How old the system's "not the default" gets before Plain asks again: someone who picked
    /// Plain in Settings on their own stops seeing the asks within a month.
    public static let defaultBrowserRecheckInterval: TimeInterval = 30 * 24 * 60 * 60
    /// The scheduled asks run only while fewer answers than this came in the last year. The system
    /// answers an app at most four times a year (`UIApplication.isDefault(_:)`), so at least two
    /// stay for the return from Settings after an offer's button (the ask that matters most).
    public static let defaultBrowserScheduledAnswers = 2
    /// How long "Plain is the default" is believed with no new proof (a web link from another app).
    /// Five days is longer than a quiet weekend, and soon enough to notice another browser within
    /// the week. If the system refuses, Plain stops claiming to know, and the offers show.
    public static let defaultBrowserProofLasts: TimeInterval = 5 * 24 * 60 * 60
    /// The same after the system said "still the default": few links are normal for this person.
    public static let defaultBrowserQuietProofLasts: TimeInterval = 30 * 24 * 60 * 60
    /// Those later checks run only while fewer answers than this came in the last year, so one
    /// stays for the return from Settings. The first check may use the last answer: a switch nobody
    /// notices offers nothing, and then there is no return to keep an answer for.
    public static let defaultBrowserQuietAnswers = 3
    /// The intro's default page asks the system after at most this many trips to Settings. With the
    /// ask after the splash that is three of the year's four answers. A third trip still opens
    /// Settings; its return only offers the way on.
    public static let defaultBrowserIntroTrips = 2
    /// And only while fewer answers than this came in the last year: someone who used Plain before
    /// the page existed may have spent some.
    public static let defaultBrowserIntroAnswers = 3
    /// The wait after a rate-limit error without a retry date, or any other failure, so failures
    /// don't repeat on every return to the app. The last answer, or else the card, stands
    /// meanwhile.
    public static let defaultBrowserRetryFallback: TimeInterval = 24 * 60 * 60
    /// The system's limit (`UIApplication.isDefault(_:)`): a later ask's trip past it opens
    /// Settings and asks nothing.
    public static let defaultBrowserYearlyAnswers = 4
    /// Calendar days after the intro (or an update intro with the default-browser page): never
    /// twice on the day someone met Plain, and soon enough that they still remember why it matters.
    public static let defaultBrowserFirstAskDays = 1
    /// Two weeks of browsing is a new reason to say yes (docs/decisions.md, "Two later asks for the
    /// default browser").
    public static let defaultBrowserSecondAskDays = 14
    /// A reminder: it never stops while Plain is not the default, and once a month in an empty
    /// field is easy to pass over.
    public static let defaultBrowserAskEveryDays = 30
    /// An ask nobody answers ends after 3 different days on screen: seen, and passed over.
    public static let defaultBrowserAskDaysSeen = 3
    /// A day counts once the ask has been in sight this long, so one that flashes by on the way to
    /// a page doesn't use up the days.
    public static let defaultBrowserAskInSight: Duration = .seconds(1)

    // MARK: Sign-in

    /// With the `com.apple.developer.web-browser` entitlement `WKWebView` handles passkeys for
    /// every site itself (`...web-browser.public-key-credential` is macOS only). Off, for a build
    /// signed without it, pages are told this browser has no passkey authenticator, so sites offer
    /// their password sign-in.
    public static let passkeysEnabled = true
    /// Passwords come from iOS AutoFill, in the keyboard's suggestion bar. On web fields the system
    /// shows it only to apps with the web-browser entitlement. Plain keeps no password store of its
    /// own: one more to keep in sync.
    public static let passwordsFromSystemAutoFill = true

    // MARK: Page

    /// Safari's set: fine steps near 100% where people adjust, bigger ones past 150%. Every zoom
    /// lands on one of these, so a site's remembered zoom always matches a step.
    public static let pageZoomSteps: [Double] = [0.5, 0.75, 0.85, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    /// The most UTF-16 units of a page dialog's text, and of its default answer: iOS lays the whole
    /// text out on the main thread before the dialog shows. Several screens of text, far above any
    /// honest dialog.
    public static let dialogTextLimit = 10_000

    // MARK: Desktop or mobile across the fold

    /// Open, the page switches to the desktop site; closed, to the mobile site, reloading in place
    /// only when nothing would be lost, else at the next navigation. A per-site choice from Desktop
    /// Site always wins. No setting: the wrong site on either screen looks broken.
    public static let contentModeFollowsFold = true
    /// A fold then a quick unfold (or a rotation's several passes) reloads nothing, and the reload
    /// never competes with the fold's own animation. Longer feels like the page ignored the fold.
    public static let contentModeSettleDelay: Duration = .milliseconds(450)
    /// For a tab coming on screen in the other mode: after the layout pass that sizes its pane.
    public static let contentModeAttachDelay: Duration = .milliseconds(150)
    /// The page's picture stays over it at most this long while it reloads: a slow network must not
    /// leave a frozen page. Its place is still put back when the page finishes, unless the user has
    /// scrolled since.
    public static let contentModeCoverLimit: Duration = .milliseconds(2500)
    /// How long the page may take to say whether it holds typed text or a focused field. Nothing
    /// waits on it, and a page that misses it keeps its mode, so it is longer than the engine's
    /// usual 400 ms.
    public static let contentModeProbeTimeout: Duration = .seconds(1)
    /// Short enough to read as the same page, long enough that the change of layout is not a jump
    /// cut.
    public static let contentModeCrossfade: Double = 0.2
    /// Many big sites serve another page to a desktop user agent at the same address, and a page
    /// with a device-width viewport can still sniff it. A needless reload costs a second behind the
    /// picture; a missed one leaves the phone site on the big screen.
    public static let contentModeSkipsResponsivePages = false

    // MARK: Dark pages

    /// Unchosen shows every site as it was made (docs/decisions.md, "Page appearance"): every
    /// converting engine gets some pages wrong, and a user who chose Dark or Light knows where the
    /// control is. The first page that could use it suggests it once.
    public static let defaultPageAppearance: PageAppearance? = nil
    /// In ms after the page's load event, so the light check never competes with the page's first
    /// work.
    public static let darkPagesCheckDelay = 250
    /// In ms of script: the rule scan resumes in the next task, so a page with tens of thousands of
    /// rules never holds a frame.
    public static let darkPagesCheckSlice = 4.0
    /// The light check samples the viewport's center and four quarter points; a picture, video or
    /// canvas leaves the vote. A page is mostly light when this many of the others are (all of them
    /// when fewer are left, and at least two), so a white root under a dark app shell, or a page
    /// that is all pictures, is not offered.
    public static let darkPagesLightSamplesNeeded = 3
    /// Toward dark, the site's own text on a surface it made dark or mid-toned stands at this
    /// contrast (WCAG's 3:1 for large text): white on a brand blue at 4.2:1 is the site's design,
    /// and "fixing" it can only flip it dark.
    public static let darkPagesAsMadeContrast = 3.0
    /// Two pictures over the check points are a gallery when a third of their size follows within
    /// their own gap plus this share of a picture's height (room for a caption). Further off, it is
    /// another illustration.
    public static let lightPagesGalleryGap = 0.25
    /// After the page was checked: never during a load, and the page is read first.
    public static let darkPagesSuggestionDelay = Duration.seconds(2)
    /// Twice the toast's 4 s, since it asks a question with two answers. While VoiceOver runs it
    /// stays until answered or the page changes.
    public static let darkPagesSuggestionDuration = Duration.seconds(8)
    /// Long enough to read as one change, and no longer than the app's own theme crossfade (0.3 s).
    public static let darkPagesCrossfade: TimeInterval = 0.25
    /// The longest the crossfade waits for the page to say it changed before fading anyway.
    public static let darkPagesCrossfadeTimeout = Duration.milliseconds(600)
    /// A page is darkened when its background's relative luminance (0 black, 1 white) is at least
    /// this, about #BCBCBC. Mid greys and dark or colored backgrounds are the site's choice; a page
    /// with no background of its own counts as white.
    public static let darkPagesLightBackground = 0.5
    /// When looking for `prefers-color-scheme: dark`. Large sites have 10–30 thousand rules;
    /// reading more costs over a frame on a slow phone, and the background check catches the rest.
    public static let darkPagesMaxRulesRead = 20_000
    /// OKLab lightness (0 black to 1 white), keeping hue and as much chroma as fits. Backgrounds
    /// lighter than `darkPagesBackgroundThreshold` turn dark, white landing here, about #181818: a
    /// step off black so cards and shadows still read. The threshold 0.62 keeps mid-tone brand
    /// colors and catches every light grey section, card and tint.
    public static let darkPagesBackgroundLightness = 0.21
    public static let darkPagesBackgroundThreshold = 0.62
    /// Text darker than `darkPagesTextThreshold` turns light, black landing here, about #e8e6e3:
    /// short of glaring white. The line is continuous (0.66 maps to itself), so greys keep their
    /// order.
    public static let darkPagesTextLightness = 0.94
    public static let darkPagesTextThreshold = 0.66
    /// Light borders turn into a grey that still shows on the dark page (white becomes 0.30, a
    /// typical #d2d2d7 hairline 0.37); dark ones stay.
    public static let darkPagesBorderLightness = 0.30
    public static let darkPagesBorderThreshold = 0.55
    /// A dark box on a section that dark pages darkened would melt into it: under this contrast the
    /// box is lifted to the section's lightness plus `darkPagesLift`. 1.15 lifts a #1d1d1f card on
    /// a #f5f5f7 section (1.03 once darkened) and leaves a black hero on a white page (1.19) black.
    public static let darkPagesLiftBelowContrast = 1.15
    public static let darkPagesLift = 0.05
    /// WCAG AA for body text: text under it is made lighter or darker until it passes.
    public static let darkPagesMinimumContrast = 4.5
    /// Script time (ms) in the first frame on elements the style sheets can't reach. The page's top
    /// is first in the document, so this covers the visible area; the rest is done in idle slices
    /// of `darkPagesSliceBudget`.
    public static let darkPagesFirstFrameBudget = 4.0
    public static let darkPagesSliceBudget = 5.0
    /// An inline SVG at least this colorful (0 grey, 1 a pure hue) is a logo or an illustration and
    /// keeps its colors; one in greys is an icon that flips with the text.
    public static let darkPagesColoredSVGChroma = 0.25
    /// A logo shows its colors in its first few shapes.
    public static let darkPagesSVGShapesChecked = 24
    /// A black-and-white logo picture is inverted when it is at most this big (CSS pixels): a
    /// wordmark or an icon, never a photo.
    public static let darkPagesLogoMaxWidth = 640
    public static let darkPagesLogoMaxHeight = 240
    /// Per page, each from a copy this many pixels across: a page has a few logos, and 64 pixels
    /// show whether a mark is grey on clear in well under 1 ms.
    public static let darkPagesLogosRead = 16
    public static let darkPagesLogoSample = 64
    /// Black lands near the darkened text's light grey: pure white would glare next to it.
    public static let darkPagesLogoInvert = 0.92
    /// A mark is at least this share see-through, at most these shares of the rest colored or white
    /// (a two-tone or colored picture is a design, not a wordmark), and shows under this contrast
    /// against what is behind it.
    public static let darkPagesLogoClearShare = 0.15
    public static let darkPagesLogoColoredShare = 0.04
    public static let darkPagesLogoWhiteShare = 0.15
    public static let darkPagesLogoVanishingContrast = 3.0
    /// Custom elements defined after the page's walk met them attach their shadow roots late, so
    /// they are looked for again this many ms after load (and on every batch and scroll).
    public static let darkPagesLateComponentChecks = [300, 1_500, 4_000]
    /// In ms: an infinite-scroll page costs one pass per burst, not one per node. While the page is
    /// still loading, batches run every frame instead.
    public static let darkPagesWatchDelay = 100
    /// In ms. A page that drops Plain's style sheets without touching its DOM gets them back on the
    /// next scroll or touch, checked at most this often (and once more after a burst).
    public static let darkPagesSheetCheckInterval = 500
    /// Per page, for `scanCache` and `varScanCache`: covers large style sheets without letting
    /// dynamic pages grow memory without bound.
    public static let darkPagesScanCacheLimit = 20_000
    /// The longest value (UTF-16 code units) and most unknown variable names a `var()` cache entry
    /// may retain. Only outermost scans under both limits are cached, so deeply nested fallbacks
    /// never retain quadratic copies.
    public static let darkPagesVarScanCacheMaxLength = 512
    public static let darkPagesVarScanCacheMaxUnknowns = 16

    // MARK: Page appearance, toward light

    /// A page is lightened when its background's relative luminance is under this, about #505050.
    /// Mid greys and colored backgrounds are a design, not a dark theme; the gap up to
    /// `darkPagesLightBackground` is neither light nor dark.
    public static let lightPagesDarkBackground = 0.08
    /// Backgrounds darker than `lightPagesBackgroundThreshold` (OKLab L) turn light, black landing
    /// here, about #F0F0F0, a soft paper. The threshold 0.5 keeps mid-tone brand colors and catches
    /// every dark surface.
    public static let lightPagesBackgroundLightness = 0.955
    public static let lightPagesBackgroundThreshold = 0.5
    /// A dark design raises a card by making it lighter than the page, and so does a light one, so
    /// dark surfaces keep their order: from black's soft paper up to this at `lightPagesRaisedAt`
    /// (about #353535, the lightest surface dark designs use). Mirrored instead, every raised card
    /// would come out greyer than the page.
    public static let lightPagesRaisedLightness = 0.995
    public static let lightPagesRaisedAt = 0.34
    /// The ease of the curves' far ends: mid grey backgrounds come back down to meet the threshold,
    /// and dark borders spread up from it, so the usual values land near the light end.
    public static let lightPagesCurvePower = 4.0
    /// A shadow drawn to show on a dark page (black at 50%) is a heavy grey smear on a light one,
    /// so it keeps this share of its opacity.
    public static let lightPagesShadowAlpha = 0.3
    /// Text lighter than `lightPagesTextThreshold` turns dark, white landing here, about #1B1B1B.
    /// Greys keep their order.
    public static let lightPagesTextLightness = 0.22
    public static let lightPagesTextThreshold = 0.5
    /// Dark borders turn into a grey that still shows on the light page (black becomes 0.90, a
    /// typical #30363d hairline 0.87); light ones stay.
    public static let lightPagesBorderLightness = 0.90
    public static let lightPagesBorderThreshold = 0.6
    /// A dark background this see-through or more is a scrim over a picture or a dialog's dimmer,
    /// and stays dark: lightened, it would wash out the photo and the white caption on it.
    public static let lightPagesScrimAlpha = 0.75
    /// A page is dark for what it shows, not by design, and is left as made, when one video,
    /// canvas, embedded object or code editor covers this share of the screen, or pictures show at
    /// `lightPagesPicturePoints` of the five check points. Four, not three: a hero across the Duo's
    /// inner screen covers three points of an ordinary article. One picture alone is a viewer only
    /// on a page that doesn't scroll. The first `lightPagesContentRead` such elements are measured.
    public static let lightPagesContentShare = 1.0 / 3.0
    public static let lightPagesPicturePoints = 4
    public static let lightPagesContentRead = 300

    // MARK: Translate Page

    /// The page's text stays on the phone, and it works offline once a language is downloaded.
    public static let translationOnDevice = true
    /// "Translate Page" shows only on a page in a language the user doesn't read (their preferred
    /// languages in iOS Settings). Once a tab is translated, its next pages in the same language
    /// translate by themselves, until Show Original.
    public static let translationFollowsTab = true
    /// One quiet toast with a Translate button, once ever. After that, the page menu is the only
    /// way.
    public static let translateHintShownOnce = true
    /// Enough for the recognizer to be sure, small enough to cost nothing per page.
    public static let translateSampleLength = 2_000
    /// Below this the page's own `<html lang>` decides, and with neither the page isn't offered for
    /// translation.
    public static let translateDetectionConfidence = 0.6
    /// The most characters and text pieces in one request: a screenful comes back in one or two
    /// answers, and the first lands quickly.
    public static let translateBatchCharacters = 1_500
    public static let translateBatchCount = 40
    /// Enough to keep the translator busy, few enough that text near the screen is never stuck
    /// behind text far below it.
    public static let translateBatchesInFlight = 2
    /// In ms: text a translated page adds (infinite scroll, a chat, a live score) goes in batches,
    /// not once per change.
    public static let translateMutationDelay = 250
    /// A CSS margin: one and a half screens ahead, so scrolling at reading speed never shows the
    /// original.
    public static let translateLookahead = "150%"
    /// With no first screen of text after this long, the page shows its own text again and the tab
    /// says it couldn't translate. On-device translation answers a screenful in a second or two, so
    /// only a page that will never report waits this long.
    public static let translateFirstPassTimeout: Duration = .seconds(20)

    // MARK: Print and Save as PDF

    /// Regions whose standard paper is US Letter (ISO 3166 codes); everywhere else gets A4. Nobody
    /// wants to pick a size.
    public static let letterPaperRegions: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "GT", "CR", "PR"]
    /// Half an inch: what Safari and most printers leave, enough that no printer clips text.
    public static let exportMargin: Double = 36
    /// How long Print and Save as PDF wait for lazily loaded pictures: enough for a normal
    /// connection, and the sheet still feels immediate.
    public static let exportImageWait = Duration.milliseconds(800)
    /// Long titles stay recognizable in Files without becoming a paragraph.
    public static let exportFileNameLength = 100
    /// From this many pages "Saving as PDF…" shows: about where the export passes 150 ms, the wait
    /// a person starts to notice. No delay before the cue: a timer could not fire while the main
    /// thread is held, so the cue is committed to the screen before the hold (`PageExport.pdf`).
    public static let exportProgressPages = 20

    // MARK: Cookie banners

    /// Answered automatically, rejecting wherever the banner offers it: nobody reads them. A site
    /// that breaks can be turned off in Site Settings.
    public static let cookieBannersHandled = true
    /// autoconsent's default: banners that load late are still found, and a page without one stops
    /// costing anything after it.
    public static let cookieBannerDetectRetries = 20
    /// Generic rules checked before the engine lets the page run. WebKit's pause between batches
    /// costs a few milliseconds: autoconsent's 25 makes about 40 of them and keeps a page that
    /// locks scrolling under its banner locked for longer (docs/decisions.md, "Cookie banners").
    public static let cookieBannerDetectionBatchSize = 100
    /// Known banners are hidden from the first frame, so they never flash; after this many ms a
    /// banner the engine could not answer shows again.
    public static let cookieBannerPrehideTimeout = 2_000
    /// A page is watched for signs of a consent manager until this long after it loads; only then
    /// does the engine go into it. The EasyList Cookie List still hides a banner that comes later.
    public static let cookieBannerWatchMilliseconds = 5_000
    /// A banner answered this many times on one site within `cookieBannerLoopWindow` means the
    /// answer doesn't stick: the site is left alone for the rest of the launch instead of reloading
    /// forever.
    public static let cookieBannerLoopLimit = 3
    public static let cookieBannerLoopWindow = Duration.seconds(60)

    // MARK: Address bar

    /// Suggestions older than this are useless while typing; give up and show what we have.
    public static let suggestionTimeout = Duration.milliseconds(1_000)
    /// The previous keystroke's engine rows stay this long while the new answer is on its way, so
    /// they change in one step. Longer than a warm connection's answer (about 90 ms), short enough
    /// that rows for the old text never linger.
    public static let suggestionHoldWindow = Duration.milliseconds(120)
    /// Enough to choose from, few enough to scan at a glance.
    public static let maxSearchSuggestions = 6
    /// History and favorite rows, so pages never push search suggestions off screen.
    public static let maxPageSuggestions = 4
    /// One typed character means a site ("g" for github.com), not a word in a page title, so
    /// shorter input matches only addresses that start with it.
    public static let minTitleSearchLength = 2
    /// One letter already picks the top row, and the field and that row name the same page
    /// (`InlineCompletion`).
    public static let inlineCompletionMinLength = 1
    /// As UIKit draws a text selection, so it reads as selected text that the next key replaces.
    public static let inlineCompletionHighlightAlpha = 0.25
    /// How far (pt) the text's start may sit from the field's edge and still count as unscrolled:
    /// the caret's own width and rounding.
    public static let inlineCompletionEdgeSlack = 4.0
    /// Total rows in the suggestion list; fits above the keyboard on the Duo's outer screen.
    public static let maxAddressBarSuggestions = 8
    /// "Switch to Tab" rows while typing. They take page rows' places (`maxPageSuggestions`), so
    /// two leave room for the two best pages (docs/decisions.md, "Find an open tab").
    public static let maxTabSuggestions = 2
    /// More than a screen; past it the section says to type more.
    public static let tabSearchOpenLimit = 50

    /// Before typing. Four read at a glance and leave room for favorites, the page itself and a
    /// copied link above the keyboard on the Duo's outer screen.
    public static let focusRecentPages = 4
    /// Visits read to find that many distinct pages: enough for a few reloads and back-and-forth,
    /// bounded so the read stays an index scan.
    public static let recentPagesScan = 64
    /// The last two batches, the ones people still remember closing.
    public static let focusClosedTabs = 2
    /// The two saved last, the ones still meant for "later today".
    public static let focusReadingList = 2
    /// How long the copy button shows its check mark: long enough to read, short enough to copy
    /// again.
    public static let copiedConfirmation: TimeInterval = 1.2
    /// A share of the screen's height: high enough for rows over the keyboard, low enough that the
    /// page above stays a place to tap back to.
    public static let searchSheetTopShare = 0.187
    /// Under this height in points (a phone on its side) the search sheet starts right under the
    /// safe area: the keyboard takes more than half the screen there.
    public static let searchSheetShortScreen = 560.0
    /// A drag released with the sheet less open than this collapses it: a deliberate pull, not a
    /// brush.
    public static let searchSheetCollapseProgress = 0.72
    /// In points per second: the tab cards' flick, so one hand speed means "throw" everywhere.
    public static let searchSheetFlickVelocity = 500.0
    /// Dictation stops after this long without a new word: the limit Apple documents for the
    /// keyboard's own dictation. A pause to think never ends it, and a forgotten microphone does
    /// not stay open.
    public static let dictationQuietEnd = Duration.seconds(30)
    /// Nothing heard for this long after the tap: the microphone swells once, to say that it still
    /// listens. Over twice the slowest pause Apple measured in people who stutter (3.84 s).
    public static let dictationNudge = Duration.seconds(8)
    /// A result this long after the one before it can start a new utterance; a correction of the
    /// words on screen comes sooner.
    public static let dictationPause = Duration.seconds(1)
    /// A recogniser that ends by itself is followed by a new one on the same microphone; two in a
    /// row shorter than this mean it cannot run.
    public static let dictationShortRun = Duration.seconds(1)
    /// How long haptics are let through the open microphone for the nudge's one.
    public static let dictationHapticWindow = Duration.milliseconds(400)
    /// A summary loads its model once stopped dictation says its recogniser and microphone are
    /// free. Without word from the system Plain goes on after this long.
    public static let dictationReleaseLimit = Duration.seconds(1)
    /// "Open Copied Link" is offered only this long after Plain first sees the address, as Chrome
    /// does: an old copy is no longer an intention.
    public static let copiedLinkFreshness: TimeInterval = 10 * 60
    /// Private tabs never send what is typed to the search engine. History and favorites still
    /// suggest, from the device only.
    public static let remoteSuggestionsInPrivateTabs = false
    /// Enough for the keystrokes of a few queries, so backspacing and retyping never wait on the
    /// network.
    public static let suggestionCacheSize = 64
    /// A cached answer older than this is asked for again: suggestions follow the news.
    public static let suggestionCacheLifetime = Duration.seconds(600)
    /// How often focusing the address bar warms the connection to the suggestion host. iOS keeps an
    /// idle HTTP/2 connection for about a minute: a shorter wait only adds requests, a longer one
    /// lets it go cold.
    public static let suggestionPreconnectInterval = Duration.seconds(45)

    // MARK: History

    /// Frecency halves every 30 days: last month's habits still count, last year's fade out.
    public static let frecencyHalfLife: TimeInterval = 30 * 24 * 3600
    /// Visits are buffered and written together, so page loads never wait on the database and
    /// SQLite does one write instead of many.
    public static let historyFlushInterval = Duration.seconds(2)
    /// A buffer this full is written right away, so a burst of loads stays bounded.
    public static let historyFlushBatchSize = 64
    /// A few days of browsing for most people, and cheap to group and show.
    public static let historyPageSize = 300
    /// Pause after the last keystroke before History searches, so fast typing runs one query.
    public static let historySearchDelay = Duration.milliseconds(150)
    /// A typed (or picked) address counts this many link clicks in frecency: typing is intent. 4x
    /// lets a site typed weekly outrank pages clicked through daily without letting one typed visit
    /// bury a month of habit.
    public static let typedVisitWeight: Double = 4
    /// Firefox's values for `moz_inputhistory`: a pick whose weight drops under
    /// `inputHistoryMinimumUse` is forgotten (about six months unused).
    public static let inputHistoryDailyDecay = 0.975
    public static let inputHistoryMinimumUse = 0.01
    /// Firefox's update: repeated picks approach 10, and a new habit overtakes an old one in a few
    /// picks.
    public static let inputHistoryPickRetention = 0.9
    /// Per keystroke: the strongest becomes the top hit, and a second keeps a close runner-up in
    /// the list.
    public static let inputHistoryMatches = 2

    // MARK: Reading list

    /// Favorites are the one list of kept pages, History and the archive find the rest, and the
    /// reading list holds pages saved to read once.
    public static let bookmarkFolders = false
    /// A reader copy (Readability), not a web archive: small, and it opens instantly in Plain's
    /// reader. A page with no article is saved as its link only.
    public static let readingListKeepsReaderCopy = true
    /// A saved page opens live; when the network fails it, its saved copy opens in the reader on
    /// its own.
    public static let readingListOpensCopyWhenOffline = true
    /// As in Safari and Chrome; a swipe marks it unread again.
    public static let readingListMarksReadOnOpen = true
    /// About 230 words a minute of about 5.5 characters with the space (adult silent reading,
    /// Brysbaert 2019).
    public static let readingCharactersPerMinute = 1_250
    /// Unread saved pages rank right after favorites in the address bar: the user saved them to
    /// come back to.
    public static let readingListRanksInSuggestions = true
    /// Years of saving for most people, and one cheap indexed read.
    public static let readingListLimit = 1_000

    // MARK: Storage maintenance

    /// The least frecent go first beyond this. The size the address bar's 16 ms p95 budget is
    /// tested on.
    public static let historyMaxPlaces = 100_000
    /// As in Safari: with a 30-day frecency half-life a year-old visit weighs 1/4096 of a fresh
    /// one, so ranking never misses it.
    public static let historyMaxAge: TimeInterval = 365 * 24 * 3600
    /// Site icons not refreshed in this long belong to sites no longer visited; a visit fetches
    /// the icon again.
    public static let faviconMaxAge: TimeInterval = 90 * 24 * 3600
    /// A site's new icon shows within two weeks, and a site still visited never reaches
    /// `faviconMaxAge`.
    public static let faviconRefreshAge: TimeInterval = 14 * 24 * 3600
    /// A site that gave no icon is asked again after this long (kept in memory only, so also on the
    /// next launch).
    public static let faviconRetryAge: TimeInterval = 24 * 3600
    /// In pixels: 20 pt at 3x. Icons are picked for it (`FaviconRules.ranked`) and decoded at
    /// exactly the size a view shows.
    public static let faviconPixelSize = 60
    /// The largest tile (28 pt at 3x) with room to spare, a few kilobytes a site.
    public static let faviconStoredPixelSize = 96
    /// As a share of the icon's side: 2 pt around a 16 pt icon, a plate close to the mark, not a
    /// box around it.
    public static let siteIconPlateMargin = 0.125
    /// Of a square site icon and its plate, as a share of the side: about an app icon's rounding,
    /// so a full square reads as an icon, not a cut photo.
    public static let siteIconCornerShare = 0.22
    /// `SiteIconStyle`s the switcher keeps (tab, revision and size each; under 100 bytes an entry).
    /// Far past any real session's: a style dropped while its image is still cached would draw a
    /// dark mark without its plate.
    public static let galleryIconStyleLimit = 4096
    /// Real icons are a few kilobytes, a multi-size .ico a few hundred.
    public static let faviconMaxBytes = 768 * 1024
    /// How many of a page's icons are tried before giving up (`/favicon.ico` is always the last).
    public static let faviconAttempts = 4
    /// An icon request gives up after this long; the tile keeps the site's letter.
    public static let faviconTimeout: TimeInterval = 8
    /// About 300 icons at 60 px. The rest decode again from the database, off the main thread.
    public static let faviconMemoryBytes = 4 * 1024 * 1024
    /// Private tabs' icons live in memory only, for this many sites at most.
    public static let faviconPrivateSites = 64
    /// Hosts per `IN (?, ...)` lookup: well below SQLite's parameter limit (999 on older builds).
    public static let faviconHostQueryChunkSize = 500
    /// Daily maintenance (pruning, FTS and SQLite `optimize`) runs at most this often.
    public static let maintenanceInterval: TimeInterval = 24 * 3600
    /// Compaction (VACUUM) waits this long, so Clear History and Data (history, then icons, then
    /// website data) compacts once at the end instead of after each step.
    public static let compactionDelay = Duration.milliseconds(500)
    /// So maintenance never competes with the first page load.
    public static let maintenanceLaunchDelay = Duration.seconds(20)
    /// A history this small moves into the frecency-ordered index inside its migration, at launch
    /// (a few tens of milliseconds off the main thread); a larger one in the background, so opening
    /// the database never waits on it.
    public static let searchIndexInlineLimit = 2_000
    /// Pages per background write: each stays short, so a visit or a tab change never waits long
    /// behind one.
    public static let searchIndexBatch = 500
    /// The walk for addresses that start with the typed text reads at most this many matches per
    /// row it wants before it turns to the address index. Only punctuation the full-text index
    /// ignores ("github.com/a-") makes it skip many.
    public static let addressWalkScan = 8
    /// A walk that fills its window reads at most this many more rows from its last row's frecency
    /// quantum, so a page a hair more frecent still makes the list.
    public static let quantumTailScan = 64

    // MARK: Tabs

    /// Tabs kept fully live besides the visible ones.
    public static let extraLiveTabs = 3
    /// In points: a phone's switcher card, never upscaled and blurred. Full-size snapshots cost 70+
    /// MiB.
    public static let thumbnailWidth: Double = 260
    /// Seconds after a change an empty tab's card shows before its picture is drawn again, at idle,
    /// so a burst of changes draws once and never inside the change's own frames.
    public static let startPictureIdleDelay: Double = 1
    /// Two side by side on the Duo's inner screen. A third would leave each page narrower than the
    /// outer screen.
    public static let maxPanesPerWindow = 2
    /// More is never reached by hand, fewer loses a Close All Tabs.
    public static let recentlyClosedLimit = 25
    /// Right after the page and the tabs it already opened, so a reading session stays together.
    public static let childTabsOpenNextToOpener = true
    /// A quick look at a link returns where it started.
    public static let closingChildSelectsOpener = true
    /// The order reads as the order the tabs were opened.
    public static let newTabsOpenAtEnd = true
    /// Pinned means kept: Close All Tabs leaves pinned tabs open.
    public static let closeAllKeepsPinnedTabs = true
    /// On a split's half, Close Other Tabs keeps the other half: the split is one thing to the
    /// user.
    public static let closeOthersKeepsSplitPartner = true
    /// A single close never asks (docs/ui-reference.md, "Confirmations"); two or more is a lot to
    /// lose to a mis-tap.
    public static let closeOthersAsksFrom = 2
    /// A closed private tab leaves no trace, not even in Reopen Closed Tab.
    public static let privateTabsSkipRecentlyClosed = true
    /// After the last change, so a drag or a page's title changes cost one write. A crash loses at
    /// most this much; the app also writes on going to the background.
    public static let tabSaveDelay = Duration.milliseconds(500)
    /// A failed tab write (disk full, a locked file) is tried this many times before it is dropped;
    /// later writes wait behind it so they never land first. Three rides out a passing lock without
    /// holding later saves for long.
    public static let tabWriteAttempts = 3
    public static let tabWriteRetryDelay = Duration.milliseconds(100)
    /// A failed write that must not be lost (a per-site choice, iCloud's copy after a reset) goes
    /// again after this rest, until it lands: long enough not to spin while the disk stays full.
    public static let storeWriteRetryDelay = Duration.seconds(15)
    /// A failed launch read of what the person keeps goes again after this rest, until it works
    /// (`LaunchRead`); meanwhile the store stays unloaded, never "nothing chosen". Shorter than a
    /// write's rest, since what was chosen does not apply until the read works.
    public static let storeReadRetryDelay = Duration.seconds(5)
    /// A tab then leaves the archive with its state file; the page stays in History. One archive
    /// that tidies itself, not a pile to clear by hand (docs/decisions.md, "The archive clears
    /// itself after 30 days").
    public static let archivedTabLifetime: TimeInterval = 30 * 24 * 3600
    /// Past this many the oldest go, with their state files. Far more than 30 days of ordinary
    /// browsing, and what bounds every pruning pass.
    public static let archivedTabLimit = 1_000
    /// Archive search results shown per query: more than fits on screen, cheap to fetch.
    public static let archiveSearchLimit = 200

    // MARK: Profiles (docs/decisions.md, "Profiles, no tab groups")

    /// Personal included. Each is a website data store on the phone; six fit the switcher's menu on
    /// the Duo's outer screen without scrolling.
    public static let maxProfiles = 6
    /// A profile's name is a menu row and the switcher's title: about two short words.
    public static let profileNameLimit = 24

    // MARK: Tab gallery

    /// In points, from which the gallery shows the wide grid: room for twice the columns.
    public static let tabGalleryWideWidth: Double = 640
    /// Always even, so on the Duo's inner screen no card straddles the fold.
    public static let tabGalleryColumns = (narrow: 2, wide: 4)
    /// In points: smaller, a page is hard to recognise. Where the wide count would go under it, the
    /// grid keeps the narrow count: the Duo's inner screen gets two columns, one each side of the
    /// fold.
    public static let tabGalleryMinGridCardWidth: Double = 300
    /// Height over width, whatever the page's shape. Wider than 0.55 a card is a strip; taller than
    /// 1.1 a portrait grid fits only one row.
    public static let tabGalleryGridAspect = (min: 0.55, max: 1.1)
    /// A wide grid with this few tabs shows them larger and centered: four small cards in the
    /// corner of a 13-inch screen read as a nearly empty page. Four is what the narrow grid's two
    /// rows hold, so nothing scrolls either way.
    public static let tabGallerySparseCount = 4
    /// One and a half thumbnails (`thumbnailWidth`, captured at 3x), which a 2x screen still shows
    /// pixel for pixel.
    public static let tabGallerySparseCardWidth: Double = 390
    /// 100 phone-size previews at 3x are about 60 MB; the rest decode again in about a frame each.
    public static let tabGalleryPreviewCacheBytes = 64 * 1024 * 1024

    // MARK: Duo layouts

    /// A sidebar is docked only when the page beside it keeps this width, measured in layout after
    /// the sidebar and the system's bars, not on the window. Below it sites switch to their mobile
    /// layout.
    public static let sideTabsMinimumPageWidth: Double = 640
    /// Lower than `sideTabsMinimumPageWidth`, so the rail stays in the Duo's inner portrait (a 617
    /// pt page beside it) and Left or Right means the same thing in both orientations. Only the
    /// rail docks there; Expanded floats.
    public static let sidebarRailMinimumPageWidth: Double = 600
    /// A drag on the sidebar ticks once when the titles come in and once when they go, as shares of
    /// the way from the rail to the titled width (`SideTabMetrics.titleAlpha`). The band between
    /// keeps a finger resting at the edge from ticking again and again.
    public static let sidebarTitlesTick: (on: Double, off: Double) = (0.6, 0.4)
    /// The narrowest lane the top bar keeps beside a floating sidebar. With less (the Duo's inner
    /// portrait) the sidebar opens over the bar's leading end, as a drawer does, until a tab is
    /// picked.
    public static let topBarMinimumLane: Double = 520
    /// The longest the bar's changes wait for a press on the bar or one of its menus to end
    /// (`BarItemGate`), in case the end is never reported. Long enough for a menu read at leisure.
    public static let barChangeHoldLimit: TimeInterval = 8
    /// How long the bar's changes stay held after the system cancels a press on a bar
    /// (`BarItemGate`): a context menu's lift starts with that cancel, and the menu reports itself
    /// visible only about 0.3 s later. Set at once, the bar would rebuild the lifting item and
    /// dissolve its menu.
    public static let barMenuLiftGrace: TimeInterval = 0.5
    /// One 44 pt target plus a 4 pt margin each side. Forced while a split shows or the screen is
    /// partly folded, where a wider sidebar would squeeze the pages.
    public static let sidebarRailWidth: Double = 52
    /// About 25 characters of a title; where the page would drop under `sideTabsMinimumPageWidth`
    /// it floats over the page instead.
    public static let sidebarExpandedWidth: Double = 260
    /// 30 pt tabs with 2 pt above and below. Each tab still takes a 44 pt touch.
    public static let tabStripHeight: Double = 34
    /// Tabs share the row's width equally and shrink to this, about 14 characters of a title; past
    /// it the row scrolls sideways.
    public static let tabStripItemWidth: Double = 140
    /// Tabs keep their width this long after a close by × (touch), so a run of × taps closes tab
    /// after tab in place. Each × starts it again, a touch outside the row ends it, and with a
    /// pointer it lasts until the pointer leaves the row.
    public static let tabStripCloseHold: TimeInterval = 1.5
    /// While the title fits, so a wide tab does not read as a left-aligned label with empty glass
    /// after it.
    public static let tabStripTitlesCentered = true
    /// A 0.5 pt hairline between two flat tabs (none beside the lifted plate), so equal shares with
    /// no plate still read as separate tabs.
    public static let tabStripDividers = true
    /// A solid card ringed in Lagoon: a faint glass lift is too hard to see. False gives the veil
    /// the sidebar's rows use.
    public static let tabStripPlateSolid = true
    /// A flat tab's title ink, light and dark. One step over the system's secondary ink (0.6),
    /// which reads faint on the band; dark matches Coal's inactive title
    /// (`Palette.privateInactiveTitle`, 0.8).
    public static let tabStripFlatTitleInk: (light: CGFloat, dark: CGFloat) = (0.62, 0.78)
    /// The hairlines that tell flat tabs apart in the strip and the sidebar (light, dark): a step
    /// over a plate's own edge (0.12, 0.14), which nearly disappears on the band and on light
    /// paper.
    public static let tabListHairlineInk: (light: CGFloat, dark: CGFloat) = (0.2, 0.24)
    /// With Tab Layout Above the row is part of the bar, and never appears or vanishes as tabs open
    /// and close. False brings back `tabListStaysOnceShown`.
    public static let tabRowShowsWithOneTab = true
    /// The bar holds no New Tab, Tabs or More with Tab Layout Left or Right: they live in the
    /// sidebar, so it shows from the first tab. Its toggle on the bar hides it. False brings back
    /// the second-tab rule (`tabListStaysOnceShown`).
    public static let sidebarShowsWithOneTab = true
    /// Drawn glass, centered in the row's 44 pt, which stays the pill's frame and touch target.
    public static let compactPillHeight: Double = 36
    /// The capsule's radius is 18, so 12 keeps the text inside its straight run.
    public static let compactPillEndInset: Double = 12
    /// Between the status items' bottom and the strip under them. The items' backing reaches about
    /// 6 pt below the region the system reports, so with the usual 4 pt the strip's edge would
    /// slide under it.
    public static let tabStripStatusGap: Double = 10
    /// How much of the theme's color the Duo outer screen's side bar has over the page's own edge
    /// color (`VerticalBarGround`). High enough to keep the theme's hue and the status items'
    /// contrast over any page, low enough that the page tints it. Coal's is the densest: at 0.9 a
    /// white page would wash it to a grey.
    public static let verticalBarVeil: (light: Double, dark: Double, coal: Double) = (0.86, 0.86, 0.96)
    /// Beside the page the ground lets this much more of the page's color through, fading out over
    /// this width: a short ramp, not a hard step. Wider and stronger, it reads as a shadow along
    /// the bar.
    public static let verticalBarSeam: (width: Double, bleed: Double) = (16, 0.12)
    /// Beside the private start screen the ramp starts at the start screen's own Coal: the page's
    /// faint bleed would leave a hard vertical line there.
    public static let verticalBarStartSeamBleed: Double = 1
    public static let topBarHeight: Double = 44
    /// The page sheet's popover arrow on a wide screen, in points; the base is sized to the 44 pt
    /// More button. Plain draws arrow and card as one paper surface (`PaperPopoverBackground`): the
    /// system's glass arrow and rim read as a grey outline around the paper.
    public static let pageSheetPopoverArrow: (height: Double, base: Double, shoulder: Double, tip: Double) = (13, 30, 4, 3)
    /// The page sheet's spacing where it has less room than its rows need: above the first row,
    /// under the last, and the narrowest gap between rows (up to the regular 12). The tallest page
    /// menu needs 611 pt and the Duo gives it 565 on the inner screen in landscape and 497 on the
    /// outer. On the outer screen the last row ends as far above the edge as from the sides, not
    /// `bottom`.
    public static let pageSheetTightSpacing: (top: Double, bottom: Double, minimumRows: Double) = (16, 12, 4)
    /// How far the page sheet's host shrinks before its front is cut. Under 0.8 it would be smaller
    /// than the "Not Secure" line under it.
    public static let pageSheetHostScale: Double = 0.8

    /// How far beside a sheet's card a swipe back may start, in points: twice the 8 pt of page the
    /// closed Duo keeps beside the card, still far less than the margin beside a centered sheet.
    public static let sheetEdgeSwipeReach: Double = 16

    /// The most a content-sized sheet takes of the room UIKit allows on a phone on its side: the
    /// page stays visible above it, and a tap there closes it. The rows scroll inside it instead.
    public static let compactHeightSheetFraction: Double = 0.8
    /// The room a content-sized sheet leaves free above it upright. On an iPhone SE iOS takes a
    /// drag that starts above about y 40 as its own pull-down (Notification Center), so the sheet's
    /// handle would not work there: with 12 it still fails, with 28 it is clear of that line.
    public static let fittedSheetTopGap: Double = 28
    /// How far above the window's bottom edge UIKit floats a bottom sheet (measured on the Duo's
    /// outer screen).
    public static let floatingSheetInset: Double = 8
    /// Wider, an address reads as a sentence across the screen and the buttons drift from it.
    public static let topBarPillMaxWidth: Double = 560
    /// Beside a status corner (the Duo's inner screen) the address keeps this much before the row's
    /// air goes. Narrower, a name of ten letters loses Reload.
    public static let topBarPillCenteredMinWidth: Double = 200
    /// Around Messages, by the pill, in points: it puts the pill in the middle of the Duo's screen;
    /// 32 looks like a missing button. Kept beside a side pane, so no button there moves.
    public static let topBarPairLead: Double = 20
    public static let topBarPairGap: Double = 12
    /// How small the resting placeholder may draw before it is cut. After the private mark,
    /// upright, it draws at about 0.91; under 0.9 the private bar would look like another bar.
    public static let topBarPlaceholderMinScale: Double = 0.9
    /// `topBarPillCenteredMinWidth` for the open field, before the sheet around it and Cancel
    /// leaves the middle. Only the Duo upright feels it. At the accessibility text sizes the
    /// field's full width comes first instead (`arrangeTopBar`).
    public static let topBarFieldCenteredMinWidth: Double = 280
    /// The pill's text (Body, 17 pt) shrinks into the collapsed band's host (Footnote, 13 pt). The
    /// host's font is the pill's times this, so the two match at every text size.
    public static let topBarCollapsedScale: Double = 13.0 / 17.0
    /// The collapsed band's height under a status bar that spans the width (iPad-size windows).
    public static let topBandHostRow: Double = 30
    /// Where the status items keep to a corner of the bar's own row (the Duo's inner screen), they
    /// fade out so the collapsed band can shrink to the host alone. Under a status bar that spans
    /// the width (iPad) they stay.
    public static let topBarHidesStatusItemsWhileReading = true
    /// With the status items hidden: Safari's 45 pt on the inner screen.
    public static let topBandCollapsedWithoutStatus: Double = 45
    /// The collapse's progress at which the status items fade: gone before the band's bottom rises
    /// past them (at about 0.14).
    public static let topBarStatusItemsHideAt: Double = 0.06
    /// The room left for the status bar's time beside a camera, used only where the system reports
    /// the camera but no corner-adaptive guide says how far the items reach. On the Duo's inner
    /// screen "11:08" starts 53 pt before the camera, plus 4 pt for a wider time.
    public static let statusItemsReach: Double = 57
    /// How far inside the status items' own occlusion region their left edge is taken to be, where
    /// the region's margins don't say more: on the Duo's inner screen the time starts 24 pt inside
    /// it, less 4 pt for a wider time.
    public static let statusRegionPadding: Double = 20
    /// How far above the bottom of the status items' region the top bar's row ends, where the
    /// region's margins don't place the items. They sit low in it (Duo inner screen: region 0–82,
    /// items 27–69); centered on the region, the row would sit 7 pt above the clock.
    public static let statusRegionBottomPadding: Double = 12
    /// How far past the safe area's top a status-zone region may end and still count as inside it:
    /// the Duo's inner screen reports a safe area of 81 or 82 pt against a region ending at 82.
    public static let statusZoneRounding: Double = 2
    /// The shortest top safe area that holds the status items in a corner of the bar's own row:
    /// taller than any status bar that spans a regular-width window (iPad 24 to 32 pt; the Duo's
    /// inner screen has 81 or 82). Where the system reports no status region yet (the first layout
    /// pass, a rotation's passes), the bar assumes one (`statusRegionAssumedWidth`): dropping its
    /// row under the safe area would make the top area far too tall.
    public static let statusZoneAssumedMinimumTop: Double = 64
    /// That assumed region, at the top-right: as wide as the one the Duo's inner screen reports in
    /// both orientations. The reported region replaces it as soon as it arrives; both give the same
    /// row.
    public static let statusRegionAssumedWidth: Double = 144
    /// The most the page's top or the sidebar's first row moves down to clear an iPad window's
    /// controls (`updateWindowControlsInset`, `placeSidebarRows`): the controls are a 44 pt row at
    /// most, so anything past this is a reading gone wrong.
    public static let windowControlsInsetLimit: Double = 60
    /// Between the top bar's end and the clock on the Duo's inner screen: snug beside it without
    /// touching, at about the bar's own spacing.
    public static let statusItemsGap: Double = 8
    /// The narrowest current iPhone. Narrower panes get cramped mobile layouts, so the Duo's inner
    /// portrait (669 pt) shows one pane.
    public static let splitMinimumPaneWidth: Double = 375
    /// Of the pages' width: 285 pt in the Duo's inner landscape leaves the page 666 pt, still a
    /// desktop-width page.
    public static let sidePaneFraction: Double = 0.3
    /// A history row's title and address, or a reader line of about 30 characters, still read. In
    /// the Duo's inner portrait 30% would be 200 pt.
    public static let sidePaneMinimumWidth: Double = 250
    /// A list narrower than this puts a row's time after its address instead of beside its title.
    /// The narrowest phone's 320 pt, so only a side pane does.
    public static let timedRowOneLineWidth: Double = 320
    /// Past a few hundred a list stops helping, and each match keeps a DOM range in the page.
    public static let findResultLimit = 300
    /// Characters before a match (twice this after it): about a line of the pane either side.
    public static let findResultContext = 40
    /// So typing a word searches once, not per letter.
    public static let findDebounce: Duration = .milliseconds(150)
    /// Text nodes walked between pauses that hand the page's main thread back, so a huge page keeps
    /// scrolling and a newer query stops the older one at the next pause.
    public static let findChunkNodes = 2000
    /// As the sidebar's drag settles past a third: less is a touch that strayed in from the edge.
    public static let sidePaneOpenFraction = 1.0 / 3
    /// In pt/s: opens the side pane however short the swipe; a swipe back half as fast cancels it.
    /// The sidebar's flick reads the same value, so both edges feel the same.
    public static let sidePaneFlickVelocity = 500.0
    /// Share of the finger's travel past the pane's width: it gives, so the end of the pane reads
    /// as an end.
    public static let sidePaneOverdragFactor = 0.25

    // MARK: The side pane's divider

    /// The divider rests at Narrow (`sidePaneFraction`), Half and Two Thirds, where the page keeps
    /// `sidePanePageMinimumWidth` and the rest sits `sidePaneSnapSpacing` past the one before it.
    /// No free widths: the divider always rests where a page and a pane both read, and a width
    /// survives a rotation.
    public static let sidePaneHalfFraction = 0.5
    public static let sidePaneWideFraction = 2.0 / 3
    /// Narrower, pages get cramped mobile layouts, so the divider offers no rest there and a drag
    /// on toward the edge hands the screen to the pane.
    public static let sidePanePageMinimumWidth: Double = splitMinimumPaneWidth
    /// Two rests closer than this are one: less than a thumb's width is not worth a stop.
    public static let sidePaneSnapSpacing: Double = 64
    /// Letting go with the pane at this share of its minimum width closes it; with the page at this
    /// share of its minimum, the pane takes the whole width. AppKit's split view collapses at the
    /// same halfway point.
    public static let sidePaneDismissShare = 0.5
    /// A release faster than this (pt/s) goes on to the next rest in its direction; slower, the
    /// divider settles on the rest nearest its projected stop.
    public static let sidePaneDividerFlick = sidePaneFlickVelocity
    /// A release this fast (pt/s) outward past the last rest closes the pane or hands it the width
    /// without reaching the line.
    public static let sidePaneDividerDismissFlick = 600.0
    /// Seconds of the release velocity a slow release is carried before the nearest rest is picked.
    /// The sidebar's drag projects the same.
    public static let sidePaneProjection = 0.18
    /// A finger still this long (seconds) before it lifts throws nothing: UIKit's pan reports the
    /// last move's speed.
    public static let sidePaneReleaseStillness = 0.06
    /// Centered on the seam (Apple's 44 pt target), which stays a hairline.
    public static let sidePaneDividerTarget: Double = 44
    /// The divider ticks when it passes a rest, not again until it has moved this far from it, so a
    /// finger resting there never chatters.
    public static let sidePaneSnapTickHysteresis: Double = 4

    // MARK: Tab switching and toasts

    /// Pull past the last tab that opens a new one: far enough not to happen by accident.
    public static let newTabSwipeThreshold: Double = 80
    /// A share of the screen's height, or any speed upward past `galleryFlickSpeed` points per
    /// second.
    public static let gallerySwipeCommit: Double = 0.3
    public static let galleryFlickSpeed: Double = 600
    /// Per millisecond, the scroll view's own `.fast`: a medium flick moves one card, a hard one
    /// two or three. UIKit honors only its two rates: one between them acts as `.normal`, which
    /// crawls. The grid keeps `.normal`: its pages move one at a time and a short projection would
    /// fight that.
    public static let galleryCascadeDeceleration: Double = 0.99
    /// Time to read a few words and reach the button, gone before it is in the way.
    public static let toastDuration = Duration.seconds(4)
    /// A toast that says what to do: two lines to read and a thing to find.
    public static let toastInstructionDuration = Duration.seconds(8)
    /// "3 tabs archived" and the like: Plain did it unasked, and this is the only word of it.
    public static let toastUnaskedDuration = Duration.seconds(8)
    /// The widest toast: a line longer than this is slower to read than two shorter ones.
    public static let toastWidth: Double = 420
    /// Good news that waited longer than this is not said any more: its place (Downloads, the page)
    /// shows it. A failure always is.
    public static let toastStaleAfter = Duration.seconds(120)
    /// A bar gesture with nothing to do moves the page at most this far, then springs back: enough
    /// to read as an answer to the finger, never as a page moving.
    public static let nothingThereBumpTravel: Double = 24
    /// A share of the page's width, or `openerSwipeFlickSpeed` points per second toward the edge:
    /// as the side pane's edge swipe (`sidePaneOpenFraction`), so the screen's two edges feel the
    /// same.
    public static let openerSwipeCommit = 1.0 / 3
    public static let openerSwipeFlickSpeed = galleryFlickSpeed
    /// The width of the system's own edge for its swipe back, kept as a zone of a plain pan because
    /// the screen-edge recognizer misses a slow, deliberate swipe.
    public static let readerSwipeEdgeZone: Double = 24
    /// A finger held this long at Reader's edge is a press: the swipe steps aside before a long
    /// press is due (0.5 s), so text selection and link menus there still work.
    public static let readerSwipeHoldLimit: Double = 0.3

    // MARK: Chrome while reading (docs/state-rules.md, "Chrome while reading")

    /// Page scroll from expanded to the pill, 1:1 with the finger: about the pill's height plus the
    /// gap, so the bar shrinks as fast as the page moves under it.
    public static let chromeCollapseDistance: Double = 56
    /// Further downward travel before the bar hides: about five lines of body text, so a short
    /// scroll to look something up keeps the pill.
    public static let chromeHideDistance: Double = 120
    /// Upward travel in one drag: a deliberate move, not a nudge to reread a line.
    public static let chromeRevealDistance: Double = 24
    /// In points per millisecond, after `chromeRevealMinimumTravel` points: a flick up means "show
    /// me the bar".
    public static let chromeRevealVelocity: Double = 0.3
    public static let chromeRevealMinimumTravel: Double = 8
    /// Upward travel in one drag, mid-page, after which the tucked tab strip joins the address
    /// coming back. The address follows the finger from the first point; the strip waits, so a
    /// finger's jitter never pulls the tabs over the page.
    public static let stripRevealDragTravel: Double = 8
    /// Small enough to get out of the reading, large enough that its host still reads.
    public static let compactPillScale: Double = 0.75
    /// A release faster than this (points per millisecond) picks the snap's direction; slower, the
    /// bar settles toward the nearer rest.
    public static let chromeSnapClearVelocity: Double = 0.2
    /// Progress per second: a hard flick still eases into place instead of slamming into the end.
    public static let chromeSnapMaxVelocity: Double = 8
    /// Under the 6 pt gap, so at rest the pill and button bar stay two shapes and only flow
    /// together while they pass each other in a collapse.
    public static let chromeGlassMergeSpacing: Double = 4
    /// Far enough not to happen while scrolling up to the top, short enough for one thumb movement.
    /// It disarms `hapticThresholdHysteresis` back.
    public static let pullToRefreshThreshold: Double = 80
    /// The paper glow under the floating controls' glass (`ChromeScrim`). Any wider, it reads as a
    /// cream halo joining the capsules over a colored page.
    public static let chromeGlowFeather: Double = 2
    public static let chromeGlowInset: Double = 1
    /// Light and dark: at 82% body text still ghosts under the host. Denser in dark mode, where
    /// light text under the dark ground shows through more.
    public static let chromeGlowOpacity: (light: Double, dark: Double) = (0.92, 0.95)
    /// The progress bar moves on its own while the engine reports nothing, so a page waiting on its
    /// server never looks stuck: every `interval` seconds, once the engine has been quiet `quiet`
    /// seconds, `step` of the way to `ceiling`. About a third at most, so real progress always has
    /// room.
    public static let progressCreep: (interval: Double, quiet: Double, ceiling: Double, step: Double) = (0.25, 0.5, 0.35, 0.12)
    /// Between the bar's lane and an active fold, on top of the lane's own 12 pt margin: with those
    /// alone, the crease's slope makes the pill's end read as running into it.
    public static let chromeCreaseClearance: Double = 12

    // MARK: Frames

    /// The longest image address (UTF-16 units) an iframe sends with a press: any web address, and
    /// a small inline picture (64 KB). A larger `data:` picture would copy its bytes to the app on
    /// every finger down, so its menu has no image items.
    public static let subframeImageSourceLimit = 65_536
    /// Iframes remembered per document, to run a script in the ones already loaded when a system
    /// switch changes. An ad-heavy page makes and drops dozens; a real page's own are a handful.
    public static let subframesKept = 32

    // MARK: Privacy Report

    /// Long enough to show a pattern, short enough that it is about how you browse now. Older days
    /// are deleted.
    public static let privacyReportDays = 30
    /// A real page's blocked trackers are a few dozen addresses; past this a page can't make the
    /// app do more work.
    public static let blockedLoadsPerPage = 100
    /// Per tab, so a page back from the back-forward cache shows its count again: WebKit keeps a
    /// handful of cached pages per view, so 20 covers every one it can restore. Memory only.
    public static let trackerPagesKept = 20
    /// Tracker pixels carry long queries. A longer address is left out, never cut: a cut address
    /// could match a rule the real one doesn't.
    public static let blockedLoadAddressLimit = 4_096
    /// The work one address may cost `TrackerIndex`, in calls of the matcher's progress block
    /// (10,000 steps, about 0.12 ms each). Counted, not timed, so a busy phone gives the same
    /// answers. An ordinary address takes none or a few; this many is about 6 ms, and 100 such loads
    /// are 0.6 s off the main thread.
    public static let blockedLoadMatchCalls = 50
    /// One message for a burst, and time for a Content Security Policy report about the same load
    /// to arrive first (a load the page's own policy refused is not Plain's to count).
    public static let blockedLoadBatchDelay: Duration = .milliseconds(500)
    /// For `TrackerIndex`: the bundled index holds several thousand path rules, while a browsing
    /// session hits a small working set.
    public static let trackerRuleRegexCacheLimit = 256

    // MARK: Search sheet, find bar and tips

    /// About half a tile, so a cut tile reads as "scrolls" without being lost.
    public static let favoritesEdgeFade: Double = 28
    /// UIKit tells no one when the system find bar closes, so while it is open Plain checks this
    /// often. One check is a property read.
    public static let findBarCloseCheck = Duration.milliseconds(250)
    /// The find bar rides in with the keyboard and can take a moment: the chrome stays hidden for
    /// it this long at most, then comes back if it never showed.
    public static let findBarShowWait = Duration.seconds(2)
    /// Switcher openings by tapping Tabs before the long-press tip shows. Once is too soon; later,
    /// the habit is set. TipKit's event rule takes only a literal, so `TabsMenuTip.rules` repeats
    /// this number.
    public static let tabsTipOpens = 2
    /// In the phone bar's narrow pill the word Private (and the Page Appearance glyph) stays only
    /// while this many characters of the host fit beside it; with fewer the site would be
    /// unreadable. The mark and the Coal glass still say private.
    public static let privatePillKeepsHostCharacters = 10
    /// The pill asks for a host's site and subdomain on every chrome update, so the answers are
    /// kept (`HostDisplay`): far more than a session's open tabs, then the store starts over.
    public static let hostDisplayCacheLimit = 512
    /// A site's name that does not fit the resting pill is drawn down to this share of the text
    /// size. Smaller, the address would read as a caption (docs/decisions.md, "The pill shows the
    /// site").
    public static let pillHostMinimumScale: Double = 0.9
    /// A host still wider than its room fades at its head instead of an ellipsis: about two
    /// characters, so the fade reads as the text going on.
    public static let pillHostFadeWidth: Double = 18
    /// The width of a strip of the small pill's host as its head is revealed through the widening
    /// (`HostReveal`, points): too small to see on moving text. A strip is a layer, and a point
    /// keeps a long host's head under 200 of them.
    public static let pillHostRevealStrip: Double = 1
    /// The phone bar keeps Forward only from this window width (points): on the SE and the mini
    /// (375 pt) the host would be cut to a few letters. There Forward is in Back's long press and
    /// the page sheet's address row (docs/decisions.md, "The SE's phone bar").
    public static let phoneBarForwardMinWidth: Double = 390

    // MARK: The phone bar's grabber (docs/decisions.md, "The phone bar's grabber")

    /// The grabber inside the pill's glass: a sheet grabber's form.
    public static let pillGrabberWidth: Double = 36
    public static let pillGrabberHeight: Double = 4
    /// From the glass's top edge, clear of its curved rim. 4 pt keeps the grabber at every text
    /// size: the host's font stops growing at XXXL, where its line's top is 2.3 pt below the
    /// grabber (at 4.5 the grabber would hide).
    public static let pillGrabberInset: Double = 4.0
    /// Between the grabber and the top of the host's line. Tighter, the two read as one crowded
    /// mark, so the grabber hides. No size on the phone bar reaches it; it guards a taller font.
    public static let pillGrabberClearance: Double = 2
    /// Upward travel that starts the page toward its card, before the pan's own start (about 10
    /// pt): enough to ignore a tap's jitter.
    public static let barPreLiftStart: Double = 3
    /// In all, once per launch, never again once a swipe up has opened the switcher. One glimpse
    /// can be missed; more than three would be a nag.
    public static let switcherHintMaxShows = 3
    /// A share of the way toward the card: the switcher's ground and the cards' edges show behind
    /// the page, well short of `gallerySwipeCommit`, so it never arms and never plays the threshold
    /// haptic.
    public static let switcherHintProgress: Double = 0.16
    /// The lift's rise, from rest to the top, on an ease out: a finger's pace, not a jump.
    public static let switcherHintRise: Double = 0.32
    /// After the menu that carried the act has gone, or the tab the act brought to the front has
    /// settled: the screen is still for a beat, so the motion reads as the answer to that act.
    public static let switcherHintSettle: Double = 0.3
    /// The longest the act's menu may take to go (about 0.4 s normally): later than this the motion
    /// would come from nowhere, so it skips.
    public static let switcherHintWindow: Double = 1.5
    /// The top bar's collapse hands the address from the pill to the slim band's host under it. The
    /// host is whole by this share, and the pill fades over `addressHandoffPillFade` above it:
    /// mirrored fades would leave the capsule nearly empty for a frame or two, since the pill's
    /// glass hides what is under it.
    public static let addressHandoffHostWhole: Double = 0.2
    /// In effect a swap in one frame: while the pill's glass fades it still covers the host, so any
    /// longer fade thins the address. The host has the pill's place and size at every step.
    public static let addressHandoffPillFade: ClosedRange<Double> = 0.39...0.4
    /// The tab strip's fade as it goes under the row band's line, by the share still below the
    /// line. Faded later, the last tabs show as cut fragments under the pill.
    public static let stripTuckFade: ClosedRange<Double> = (1.0 / 6)...0.6
    /// It teaches one gesture, and every item in that menu is also in More.
    public static let tabsTipDisplays = 1
    /// The link preview is kept this far from the screen's edges and the menu, never shorter than
    /// this (less is a sliver), and never taller than this times its width (UIKit's default pushes
    /// the menu's last item off an iPhone's screen).
    public static let linkPreviewMargin: Double = 16
    public static let linkPreviewMinimumHeight: Double = 120
    public static let linkPreviewMaximumAspect: Double = 1.3

    // MARK: On-device AI

    /// Apple's on-device model only, never Private Cloud Compute or any server: the pages read stay
    /// on the phone. Where the model can't run, the entries are not there at all
    /// (docs/state-rules.md §4, §6).
    public static let summariesOnDeviceOnly = true
    /// `modelNotReady` resolves by itself, so Plain looks again this often while it is on screen,
    /// besides each return to the app. One cheap read off the main thread.
    public static let aiNotReadyRecheck = Duration.seconds(30)
    /// Short enough for the narrowest toast (the error page says "Open Settings"). The line shows
    /// once per site until the switch changes, in memory only (`SystemAccessNoticeMemory`), so
    /// Plain keeps no record of which sites asked.
    public static let switchedOffToastButton = String(localized: "Settings")
    /// Enough points of view to cross-check, few enough to read in a few seconds and to fit the
    /// model's context.
    public static let browseSources = 5
    /// Results beyond those five replace a page that fails or is too slow, while the time budget
    /// lasts.
    public static let browseCandidates = 8
    /// For the results page to show its results before Plain tries the next one (DuckDuckGo's lite
    /// page) or gives up. Covers a slow connection without a long wait on a broken engine.
    public static let browseResultsTimeout = Duration.seconds(4)
    /// For the sources, read in parallel, from the results arriving. Whatever was read by then is
    /// summarized; the screen says slower pages were skipped.
    public static let browseReadBudget = Duration.seconds(7)
    /// Past the budget with nothing read, Plain waits this much longer for the first page.
    public static let browseFirstSourceGrace = Duration.seconds(3)
    /// No replacement for a skipped source starts this close to the end of the read budget: it
    /// would not finish in time.
    public static let browseReplacementCutoff = Duration.seconds(1)
    /// A results page whose list comes from script and is still empty when its HTML has parsed gets
    /// this long more, until its load event.
    public static let browseResultsScriptWait = Duration.seconds(2)
    /// How often a hidden page is asked whether its HTML has parsed. Each answer is immediate: no
    /// promise a navigation could leave hanging.
    public static let hiddenPageReadyPoll = Duration.milliseconds(50)
    /// Enough to get past ads and the engine's own links.
    public static let browseResultsLinksRead = 40
    /// A page that takes longer (a script stuck in WebKit) says it has no text instead of leaving
    /// "Writing…" up.
    public static let summaryPageReadTimeout = Duration.seconds(5)
    /// In characters. Less is a page without an article: a login wall, a video, an app shell.
    public static let browseMinimumText = 400
    /// In characters, before fitting: bounds memory and the work of the fit, and is more than any
    /// page's share of the context.
    public static let summaryMaxPageText = 24_000
    /// No article text, or only behind a login: a source slot goes to a page that can be read.
    public static let browseSkippedSites: [String] = [
        "youtube.com", "youtu.be", "tiktok.com", "instagram.com", "facebook.com", "x.com", "twitter.com",
        "pinterest.com", "linkedin.com", "maps.google.com",
    ]
    /// An article's text is in its HTML, the page's own scripts (ads, trackers) never run, and each
    /// hidden page costs a fraction of the memory. Reader runs in its own world either way. A
    /// results page that may build its list with script (Bing) keeps it on.
    public static let browseSourcesWithoutJavaScript = true
    /// Tokens kept for the instructions and a margin.
    public static let summaryReservedTokens = 700
    /// The answer's room: a title and up to four sections of up to four points, with citations, is
    /// about 600.
    public static let summaryResponseTokens = 800
    /// For the first fit, before the model counts the real prompt: English runs about 4, other
    /// languages less.
    public static let summaryCharactersPerToken = 3.0
    /// A prompt the model counts over its room is cut to a tenth below the count, since cutting at
    /// paragraph ends removes less than asked.
    public static let summaryRefitMargin = 0.9
    /// When the model still says the prompt is over its room, the text is fitted again to these
    /// shares, in turn, before the page counts as too long. Each step costs one more model start.
    public static let summaryContextRetryScales: [Double] = [0.5, 0.25]
    /// In characters: a long headline, never a whole snippet.
    public static let browseResultTitleLength = 300
    /// Of a page longer than the context: this share of the room goes to its opening, the rest to
    /// paragraphs spread over the remainder.
    public static let summaryOpeningShare = 0.6
    /// Sections, and points in each: the instructions ask for it, and the parser holds to it. Four
    /// of four fits the answer's room with citations.
    public static let summaryMaxSections = 4
    public static let summaryMaxPoints = 4
    /// What the model writes, alone, when it won't summarize, as the instructions define it: the
    /// same in every language, unlike the model's own refusal wording.
    public static let summaryDeclineMark = "[[NO SUMMARY]]"
    /// A page still loading whose text is too thin: Plain waits this long for the load to finish,
    /// then reads once more, all inside `summaryPageReadTimeout`.
    public static let summaryLoadWait = Duration.seconds(3)
    /// The model was busy or ran out of time before writing a point: Plain waits this long and asks
    /// once more. Enough for a concurrent request to end.
    public static let summaryRetryBackoff = Duration.seconds(1)
    /// A model that sends nothing for this long is stuck: the run counts it as out of time. Over
    /// twice the slowest start expected: about 5 s to read a full 8,192-token context, at Apple's
    /// published 0.6 ms a token.
    public static let summaryModelSilence = Duration.seconds(12)
    /// The one retry starts only within this time from the run's start: past it, the user has
    /// waited long enough, and the line shows with Try Again.
    public static let summaryRecoveryWindow = Duration.seconds(20)
    /// Smooth to the eye at a fraction of the layout work of a redraw per token.
    public static let summaryRedrawInterval = Duration.milliseconds(66)
    /// No history, no tab, no website data. Hidden pages load in a non-persistent store made for
    /// each run, so the user's cookies and logins are never sent to pages they didn't choose to
    /// open.
    public static let summariesLeaveNoTrace = true

    // MARK: System integration

    /// No page in Spotlight or Siri suggestions, by title, address or text, and no App Shortcut
    /// phrase that names one: a look at Spotlight on a borrowed phone should not show what someone
    /// browses. `SystemSync` empties Spotlight once, for older builds that indexed favorites.
    public static let spotlightGetsNoPages = true
    /// The page on screen goes to the user's other devices (Handoff), but a private page leaves no
    /// trace, on this phone or another.
    public static let handoffInPrivateTabs = false
    /// They lock when the app leaves the screen or the window leaves private; Face ID, Touch ID,
    /// Optic ID or the passcode opens them. No setting: a private page is worth one glance or
    /// touch.
    public static let privateTabsLock = true
    /// While a private tab plays media, leaving doesn't lock; the lock closes at the next return or
    /// leave once nothing plays. Only playback the user hears holds it, or picture in picture: a
    /// news site's muted autoplay would leave private open on every return.
    public static let privateLockWaitsForMedia = true
    /// They come back locked, as tabs only (address, title, back/forward history), in one file with
    /// complete file protection. The sites' data never touches the disk, so pages come back signed
    /// out.
    public static let privateTabsSurviveRelaunch = true
    /// After the last change, so a burst writes once. Leaving the app writes at once.
    public static let privateTabsSaveDelay = Duration.seconds(1)
    /// Once per appearance, when the locked screen comes up in the active window. A cancel or a
    /// failure never asks again by itself; the button is the retry.
    public static let privateUnlockAsksByItself = true
    /// The Unlock capsule stays a button, not a bar, on the Duo's inner screen and an iPad.
    public static let privateLockColumnWidth: CGFloat = 360
    /// The mark's centre, down the window's height: where the eye lands, leaving the lower part to
    /// the buttons in thumb reach.
    public static let privateLockMarkHeight: CGFloat = 0.36
    /// While the app is not active, a window showing private tabs is covered, locked or not, so the
    /// system's snapshot of the app shows nothing of them.
    public static let privateCoverInSwitcher = true
    /// No per-shortcut engine: one choice, made once.
    public static let intentsUseSettingsEngine = true
    /// At background priority, so the widget sync never competes with the first frame or the first
    /// page load.
    public static let systemSyncLaunchDelay = Duration.seconds(5)
    /// For never-visited favorites across `SystemSync`: keeps imports responsive without saturating
    /// the network.
    public static let favoriteIconFetchConcurrency = 6
    /// Per SQLite write and shared-file refresh: bounds the PNGs held in memory even for 5,000
    /// imported favorites.
    public static let favoriteIconSaveBatchSize = 16

    // MARK: Gestures and keys

    /// More scrolls off a phone's menu and is never reached by hand.
    public static let historyMenuLimit = 15
    /// A pinch in on a page already at its smallest zoom must close to this share of its start.
    /// Less is WebKit's own zoom bounce, which a reader makes all the time.
    public static let pagePinchArmScale = 0.7
    /// The gap to `pagePinchArmScale` keeps fingers resting near the line from ticking again and
    /// again.
    public static let pagePinchDisarmScale = 0.78
    /// The tip shows after this many summaries from the menu: not the first time, while they are
    /// still finding the feature. TipKit's event rule takes only a literal, so
    /// `PinchToSummarizeTip.rules` repeats this number.
    public static let pinchTipMenuSummaries = 2
    /// The tip shows after this many tab drags in the strip or the sidebar where a split can show.
    /// Three, so a single tidy-up doesn't bring it. `SplitDragTip.rules` repeats this number
    /// (TipKit takes a literal).
    public static let splitTipDrags = 3
    /// On the Duo's inner screen the trailing edge swipe opens the side pane only where forward has
    /// nothing to do: the page's own history first, as at Back's edge.
    public static let forwardSwipeBeforeSidePane = true
    /// Shake, three-finger swipe or ⌘Z. One step, the last close, as the Reopen toast.
    public static let undoReopensClosedTab = true
    /// Turns of the brand's colors over the full pull, faster the closer it gets: enough to read as
    /// alive, not a strobe.
    public static let pullTintTurns = 2.0
    /// In seconds, at most: the progress bar in the pill carries a slow load from there.
    public static let pullSpinnerLongest = 1.5
    /// As the switcher opens or closes, the cards on top of the page stand aside past its right
    /// edge by this much of a card's width. They and the page move on one spring, so the margin is
    /// what clears them off the page before it is full size, with no sliver left for the spring's
    /// tail.
    public static let switcherStandAsideClearance: CGFloat = 1.0 / 3

    // MARK: B4: split panes (the focus cue)

    /// A black veil over the pane that is not focused: seen at a glance, and the page stays as
    /// readable as it was.
    public static let paneUnfocusedDim = 0.10
    /// A dark page moves less under the same veil, so it is a step stronger.
    public static let paneUnfocusedDimDark = 0.14
    /// Under Increase Contrast or Reduce Transparency; the focused pane also keeps a hairline in
    /// the accent (`PaneSlot`).
    public static let paneUnfocusedDimHighContrast = 0.20
    /// That hairline (pt): the thinnest line that reads on every display, since it backs the dim
    /// up, not replaces it.
    public static let paneFocusHairline = 1.0
    /// In seconds. Short: it answers the tap, and the page tapped is already the one being read.
    public static let paneFocusFade = 0.15
    /// The accent's share in the wash over the pane a dragged tab would land in: it says "here"
    /// over any page without hiding it.
    public static let paneDropTint = 0.12
    /// The wash's edge in the accent (pt): the weight of the system's own drop and focus outlines.
    public static let paneDropEdge = 2.0
    /// How far the lift of the strip's tab on screen reaches past its Lagoon ring (pt). UIKit cuts
    /// a lifted view to its own rounding of the visible path, not the layer's, which would thin the
    /// ring around each corner.
    public static let liftedTabRingRoom = 1.0

    // MARK: B4: the side pane's measures

    /// One margin (pt) for the pane's header, fields and cards: the lists' own, so everything lines
    /// up.
    public static let sidePaneMargin: Double = 16
    /// Between the pane's close button and the status items on the Duo's inner screen (pt). Twice
    /// the top bar's `statusItemsGap`: the pane's × right beside the clock reads as one of the
    /// system's items.
    public static let sidePaneStatusItemsGap: Double = 16
    /// To the close button's 44 pt target (pt): its symbol, centered in the target, then ends on
    /// `sidePaneMargin`.
    public static let sidePaneHeaderTrailing: Double = 1
    /// The expand and close targets overlap by this much (pt): each stays 44 pt to the finger, and
    /// the picker gets the room at Narrow (250 pt).
    public static let sidePaneHeaderButtonOverlap: Double = 8
    /// The picker runs this far into the next button's target (pt), whose symbol sits about 13 pt
    /// inside it, so the gaps read as equal.
    public static let sidePanePickerOverlap: Double = 4
    /// The least height, padding and gap after the magnifying glass (pt): the system search field's
    /// own.
    public static let sidePaneFieldHeight: Double = 36
    public static let sidePaneFieldPadding: Double = 10
    public static let sidePaneFieldSymbolGap: Double = 6

    // MARK: Split tab entry

    /// Two tabs side by side are one entry in the strip and the sidebar, and stay one while
    /// another tab is on screen.
    public static let splitIsOneTabEntry = true
    /// The tile and title of the half without the focus, as the dim over the unfocused pane: the
    /// halves are told apart, with the title still readable.
    public static let splitEntryUnfocusedAlpha: CGFloat = 0.55
    /// In dark a dimmed tile loses its letter much sooner, and the sidebar's rail has no title to
    /// name the half.
    public static let splitEntryUnfocusedAlphaDark: CGFloat = 0.78

    /// Two Close "<title>" items fit a menu's width on the Duo's inner screen without wrapping.
    public static let splitEntryMenuTitleLimit = 24

    // MARK: Sidebar: drag to split, pinch apart to separate
    // The strip uses the same values along its row (`TabStripCombine`).

    /// A dragged tab combines onto a row while the finger is in its middle: this share of the row's
    /// height. The quarters above and below are where the drag reorders.
    public static let sidebarCombineBand: Double = 0.5
    /// The finger rests this long in a row's middle before the row arms to combine, so a sweep
    /// across the list never arms a row on its way.
    public static let sidebarCombineDwell: Double = 0.2
    /// A pinch apart on a split's row arms once the fingers are this many points further apart: in
    /// points rather than scale, so fingers that land close together and fingers that land wide
    /// need the same travel. It disarms `hapticThresholdHysteresis` back.
    public static let sidebarSeparateTravel: Double = 28
    /// A trackpad's pinch reports no fingers, only a scale. It disarms 0.1 back.
    public static let sidebarSeparateTrackpadScale: Double = 1.35
    /// One card in the switcher, one tab's width in the strip, one row's height in the sidebar.
    /// Phones and the outer screen keep two cards: a split cannot show there.
    public static let switcherSplitIsOneCard = true
    /// In points: a hairline, so the pair reads as one card with two pages (the grid's gap is 16).
    public static let switcherSplitSeam: Double = 4
    /// The page left takes the whole window; no empty pane or empty tab stands where the closed one
    /// was.
    public static let closingAHalfEndsTheSplit = true
    /// The tab list comes with a mode's second tab and then stays while that mode has a tab, so
    /// closing tabs never takes the bar away under the finger.
    public static let tabListStaysOnceShown = true
    /// The longest a page resting at its top is held there after its pane or window changed width,
    /// when WebKit's relayout never shows as landed (a page that stops fitting its width). Only a
    /// backstop: the hold ends on the relayout itself, the reader's move or a move past the chrome
    /// (`PageScrollMark.holdsTop`).
    public static let pageTopHoldLimit: TimeInterval = 1
    /// A move that lands on WebKit's top from at most this far below (points) is the last frame of
    /// a page's smooth scroll, and goes on to the rest under the bar in an animated move
    /// (`UIScrollView.keepPageTopUnderBar`). A load, a history restore or an anchor jump moves
    /// farther and lands at once.
    public static let pageTopEaseReach: Double = 120
    /// The longest gap (seconds) between two scroll callbacks of one move (`pageTopEaseReach`):
    /// room for a dropped frame or two, and a page that rested and then jumped to its top is never
    /// taken for one.
    public static let pageTopEaseFrameGap: Double = 0.1

    // MARK: Hide Distracting Items

    /// Past this share of the viewport the tap is refused, so the page itself is never what goes.
    /// 0.8 leaves a full-width banner, a sidebar or a bottom sheet hideable on a phone.
    public static let hiddenItemMaxViewportShare: Double = 0.8
    /// How long the pick bar says "This item can't be hidden": long enough to read four words,
    /// short enough for the next tap.
    public static let hiddenItemRefusalNote: Duration = .seconds(1.6)
    /// More than anyone hides by hand on one site; past it the oldest goes, so a site's rule stays
    /// small to parse at every page start.
    public static let hiddenItemsPerSite = 24
    /// In characters. A robust selector is a short id or class path; a longer one is a brittle
    /// position path that would hide something else on the next visit.
    public static let hiddenItemSelectorLimit = 300
    /// UTF-8 bytes of selectors every page's start script carries: 16 KB parses in well under a
    /// millisecond. Past it the site changed longest ago is forgotten.
    public static let hiddenItemsTotalLimit = 16 * 1024
    /// Ancestor steps a position path (`:nth-of-type`) may take from a stable id: farther, it
    /// depends on layout that changes between pages of a site, so the tap is refused.
    public static let hiddenItemPathSteps = 4

    // MARK: Import from another browser

    /// An imported page weighs the visits the other browser counted, but no more than this (a month
    /// of daily visits), so one page visited thousands of times can't bury everything Plain sees
    /// later.
    public static let importVisitWeightCap = 30
    /// Rows per import transaction: a page's visits and the address bar never wait long behind an
    /// import.
    public static let importBatchSize = 500
    /// A quick import or read shows no bar at all.
    public static let importProgressDelay: TimeInterval = 0.5
    /// Favorites are one flat list (`bookmarkFolders`); a few thousand still search in under a
    /// millisecond per keystroke.
    public static let importMaxFavorites = 5_000
    /// Uncompressed bytes, from one file in a zip and from everything picked at once: far above any
    /// real export, low enough that a hostile zip can't fill memory.
    public static let importMaxEntryBytes = 256 * 1_024 * 1_024
    public static let importMaxTotalBytes = 512 * 1_024 * 1_024
    /// Files read from one zip at most; an export has five or so per profile.
    public static let importMaxZipEntries = 64
    /// Per keystroke, best first: with an import's thousands a one-letter input would otherwise
    /// read them all. Far above what the bar shows, so variants of one page collapsing in the merge
    /// never empty it.
    public static let favoriteMatchLimit = 64
    /// Most typed ASCII words whose favorites-search SQL stays in SQLite's statement cache: four
    /// covers normal typing without letting rare long queries grow the cache.
    public static let favoriteSearchCachedWordLimit = 4
    /// Past it the number means nothing more (the weight is capped at `importVisitWeightCap`) and
    /// sums stay safe.
    public static let importMaxVisitCount = 1_000_000
    /// Records parsed from one file at most (history entries, bookmarks): beyond any real export.
    public static let importMaxRecords = 1_000_000
    /// Titles longer than this are cut; addresses longer than this are skipped (no real page has one).
    public static let importMaxTitleLength = 1_000
    public static let importMaxURLLength = 8_192

    // MARK: iCloud sync (docs/decisions.md, "iCloud sync")

    /// Never on launch's critical path, and after the system sync (5 s) so the two never start in
    /// the same moment.
    public static let cloudSyncLaunchDelay = Duration.seconds(8)
    /// Older visits stay on the device that made them. A month covers "the page I saw on my phone
    /// last week" and keeps a first sync small.
    public static let historySyncWindow: TimeInterval = 30 * 24 * 3600
    /// The newest ones: frecency weighs recent visits most, and a page visited hundreds of times a
    /// month stays one small record.
    public static let historySyncVisitsPerPage = 50
    /// At most this often while tabs change: other devices only need them when someone looks. Going
    /// to the background sends at once.
    public static let deviceTabsPublishInterval: TimeInterval = 60
    /// The most recent regular tabs a device shares; more would never be read from a menu.
    public static let deviceTabsLimit = 100
    /// A device silent this long is hidden, and its local cache row is pruned. No phone deletes
    /// another phone's record from iCloud; a record nothing refreshes stays there unseen (a few
    /// KB).
    public static let otherDeviceLifetime: TimeInterval = 14 * 24 * 3600
    /// A device in use sends its record at least this often, even with no tab changed, so
    /// `otherDeviceLifetime` only ever hides a device that is gone.
    public static let otherDeviceRefreshInterval: TimeInterval = 24 * 3600
    /// Caps how far past the last confirmed server time this phone's clock may count when hiding
    /// other devices, so a fast clock hides nothing early. Covers a day between refreshes plus
    /// clock drift.
    public static let otherDeviceClockMargin: TimeInterval = 2 * 24 * 3600
    /// A Device record from a build that added a new one at every reinstall is hidden after this:
    /// those builds never refresh it, and a device still on one shows again when it next sends its
    /// tabs. Such a record is told by its uppercase name (`OtherDevice.isPreFixDeviceRecordName`):
    /// a new field would need a CloudKit Production schema change.
    public static let legacyOtherDeviceLifetime: TimeInterval = 2 * 24 * 3600
    /// Records per batch sent to iCloud: CloudKit takes at most 400 per request.
    public static let syncBatchSize = 300

    // MARK: The lost page (the error page's small game)

    /// After a lost round nothing on the page answers for this long: the last tap was still meant
    /// for the plane, and must press neither Reload nor Play Again.
    public static let lostPageRestDelay: TimeInterval = 0.4
    /// A change of light, not something to wait for. The sentence and its buttons never fade with
    /// it.
    public static let lostPageWorldFade: TimeInterval = 0.12
    /// The hill's part of the ground's speed: far away, so it only just moves.
    public static let lostPageHillSpeed: CGFloat = 0.1

    // MARK: Messages

    /// Gallery header and status heights: about 2 widths x 2 categories x 60 months.
    public static let messagesGalleryHeightCacheLimit = 256
    /// Idle main-run-loop slices that warm up `MediaViewerController`'s first-use UIKit caches once
    /// per Info visit, so the first viewer open stays under a frame.
    public static let messagesViewerWarmUpSlices = 5
    /// Main-thread CPU per slice: a quarter of a 120 Hz frame, so a slice never contends with
    /// scrolling or taps.
    public static let messagesViewerWarmUpSliceBudget: Duration = .milliseconds(2)
}
