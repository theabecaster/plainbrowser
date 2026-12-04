# Intro haptics: the music, felt

Status: plan, revision 1, 2026-12-04, branch `msg-intro-haptics` (based on `messages`). Research
and plan only; no app code. Companion to `docs/research/intro-sound.md` (branch
`msg-intro-sound`, revision 1, commit `bcd7ce93`), whose clock and score this plan consumes.

Owner, 2026-12-04: "I saw videos of someone using a MacBook trackpad to make human voice sounds.
Can we do something similar when the iPhone is muted: use haptics to play the highest-quality
equivalent of the music, or something that complements the music so it can also be played along
... giving the user the ability to turn it off with a small switch on the screen where it is used;
a glyph is good enough."

## Bottom line

- **Audible music from the Taptic Engine: no.** The MacBook trick drives the trackpad's actuator
  thousands of times a second through a private macOS framework. iOS gives apps no waveform access
  to the Taptic Engine: Core Haptics takes events with an intensity and a "sharpness" only. Apple
  built the engine for low frequencies "that you can only feel". The result would be a faint,
  buzzy, out-of-tune hum at best, and private APIs are rejected by App Review. Not built.
- **What Plain builds: the music, felt.** A haptic companion generated from the soundtrack's own
  notes. The upright bass becomes soft, round plucks. The brushes' cross-stick rhythm becomes
  light, crisp taps. The vibraphone stinger on each slide change becomes four small rising taps
  that land with the arriving parts. About two touches a second, never a buzz, always under
  Plain's own UI haptics, which keep their meaning and win.
- **When it plays: whenever the soundtrack's clock runs, Silent or not.** iOS has no public way to
  read the Silent switch (Apple QA1417), so "only when muted" cannot be built honestly. The
  companion is designed to be the music when the phone is silent and to play along when it is
  not. It goes quiet with the soundtrack when the user's own audio or a page's sound is playing.
- **The control: one glyph.** `apple.haptics.and.music.note` (on) and
  `apple.haptics.and.music.note.slash` (off), white on the dawn window's sky beside Skip, and in
  the Passport header. On by default. One remembered choice for all three screens. VoiceOver:
  "Haptic Music", value On or Off. Hidden where the companion cannot play (no Taptic Engine, Low
  Power Mode, a hot phone).
- **Cost:** no work before the first frame. One `CHHapticEngine` started during the splash,
  stopped and released when the intro ends. Patterns are a few hundred events, built once off the
  main thread. No new dependency, no new asset (the notes come from the soundtrack's
  `score.json`).
- **Needs from the sound lane:** six items, §4.4.

---

## 1. Can the Taptic Engine play the music? (verdict)

### 1.1 Facts

| Fact | Source | Verified |
|---|---|---|
| The MacBook trick ("NO SPEAKER", Cody Collier, Nov 2026) drives the Force Touch trackpad's haptic motor directly, "up to 4,000 times a second", through `MultitouchSupport`, a private macOS framework. Speech is "quiet and robotic"; music and app audio do not route through it. An older project, ForceTouchPlayer, plays 8-bit tunes the same way | [MacRumors, 2026-11-23](https://www.macrumors.com/2026/11/23/macbook-trackpad-turns-into-a-speaker), [Tom's Hardware](https://www.tomshardware.com/laptops/macbooks/macbook-modder-turns-apples-force-touch-trackpad-into-a-speaker-using-haptic-engine-macbook-talks-using-only-vibrations-from-the-motor-can-play-speech-tones-and-even-music), [Notebookcheck](https://www.notebookcheck.net/New-free-open-source-tool-turns-your-MacBook-s-haptic-motor-not-its-speakers-into-a-voice.1457489.0.html) | Press, 2026-12-04 |
| Core Haptics, the only public way to drive the iPhone's actuator beyond the system patterns, is "an event-based audio and haptic rendering API or synthesizer". A haptic event is a **transient** ("momentary and instantaneous") or a **continuous** event with a duration, each with `HapticIntensity` and `HapticSharpness` (0 to 1), and envelope parameters (`AttackTime`, `DecayTime`, `ReleaseTime`, `Sustained`) | WWDC19 223 "Expanding the Sensory Experience with Core Haptics"; [Representing haptic patterns in AHAP files](https://developer.apple.com/documentation/corehaptics/representing-haptic-patterns-in-ahap-files) | Apple docs, fetched 2026-12-04 |
| Sharpness has "no physical analog ... and also no audio analog": a perceptual axis from "round and organic" (0) to "crisp and precise" (1). Values are "normalized ... to represent the minimum and maximum the system supports" | WWDC19 223 (Michael Diu); AHAP doc | Apple, fetched |
| "We designed a taptic engine specifically to play these low frequencies that you can only feel." "This should be felt and not heard." | WWDC19 223 (Hugo Verweij, Camille Moussette) | Apple, fetched |
| Apple's patents on the API give an example mapping of sharpness to a sine frequency, Hz = 80 + 220 × sharpness (80 to 300 Hz), and say "device-specific frequencies and mixes may be used" | US 11726568, US 12504821 | Patent text, not an API contract |
| Audio events in a pattern (`AudioContinuous`, `AudioCustom` with `EventWaveformPath`) play through the **speaker**, not the actuator; the engine's `playsAudioOnly` / `playsHapticsOnly` split the two | AHAP doc; [CHHapticEngine](https://developer.apple.com/documentation/corehaptics/chhapticengine) | Apple, fetched |
| The maximum duration of a continuous haptic event is 30 s | [CHHapticEvent.duration](https://developer.apple.com/documentation/corehaptics/chhapticevent/duration) | Apple, fetched |
| A developer asked on Apple's forums for low-level access to the Taptic Engine's drive signal; no answer offers one | [forums 763627](https://developer.apple.com/forums/thread/763627) | Forum |
| App Store: no app plays a recognizable melody through the iPhone's actuator. Closest: Apple's own Music Haptics (taps and textures to catalog songs, iOS 18+, iPhone 12 and later), "Hapticly" (a beat maker you feel), "Haptic Strings" (strings felt as vibration) | [MAMusicHapticsManager](https://developer.apple.com/documentation/mediaaccessibility/mamusichapticsmanager); App Store listings | Apple docs + store, fetched |
| Music Haptics' public API (`MAMusicHapticsManager`) only reports whether the system setting is on and whether a haptic track exists for an ISRC. Apps cannot supply their own haptic track to it | MAMusicHapticsManager | Apple, fetched |

### 1.2 Verdict

**Not viable, and not attempted.**

1. **No waveform access.** The trick needs per-sample control of the actuator. On iPhone the
   public surface is events with intensity and sharpness; the system synthesizes the drive signal.
   A private-API route would be rejected (App Review Guideline 2.5.1) and could harm the part.
2. **The band is the wrong one.** Even reading sharpness as a frequency (the patent's 80 to 300 Hz,
   about E2 to D4, under two octaves) it is a bass register, device-specific, perceptual and not
   tuned. The tune (vibraphone, around A4 to A5) is above it. The actuator is a resonant motor:
   off its resonance it gets weaker, so a "melody" would also change loudness note by note.
3. **It would sound bad and feel worse.** An audible actuator is a buzz. Driving it hard enough
   to be heard for 20 s loops is the "constant buzz" this plan rules out (§2.5), and the HIG
   warns that long-running haptics "dilute the meaning of the feedback".

What the actuator does well is the opposite: the felt, low part of music. That is the design.

---

## 2. Design: the music, felt

### 2.1 What is felt

The soundtrack (`intro-sound.md` §2) is a 96 BPM bossa in D: a beat is 625 ms, a bar 2.5 s, one
8-bar loop 20.000 s, five stems (guitar, bass, brushes, rhodes, vibes) mixed per scene. The
companion takes **two voices and one accent** from the same notes, and nothing else:

| Voice | From | Felt as | Intensity | Sharpness | Shape |
|---|---|---|---|---|---|
| **Bass** | `bass` stem: root on 1, fifth on the "and" of 2, approach notes | A soft, round pluck: `HapticContinuous`, `Sustained` 0, attack 0, decay to nothing | 0.30 to 0.45 by velocity | 0.05 to 0.30 by pitch (D2 low, D3 higher): the line's contour is felt, not its pitch | Length = min(note, 0.35 s) |
| **Rhythm** | `brushes` stem's cross-stick hits only (the bossa's clave-like figure; not the shaker, not the ride) | A light, crisp tap: `HapticTransient` | 0.22 to 0.35 by velocity | 0.55 to 0.65 | — |
| **Stinger** | `step-1/2/3` one-shots (four rising notes of A, C#, E, F#) | Four small taps rising in sharpness, on the stinger's own onsets | 0.40 | 0.35, 0.45, 0.55, 0.65 | — |

Not felt: the guitar's comping (its thumb doubles the bass, its fingers would double the rhythm
into a blur), the shaker and ride (constant eighths are the buzz this plan rules out), the Rhodes
(held chords) and the vibraphone tune (above the actuator's band, §1.2). The `ending` chord is felt
as one bass pluck on D (§2.4). The `stamp` is felt through the UI's own `tap`, not the companion.

**Density.** Per 8-bar pass: about 24 bass plucks and about 20 rhythm taps, roughly 2.2 touches a
second, never two onsets within 60 ms (`hapticMinimumGap`; a later one is dropped, the bass wins
over the rhythm). Total actuator-on time is under 20 % of a pass.

### 2.2 Scenes

The companion follows the soundtrack's scenes, so the feel grows as the band does:

| Cue | Sound (intro-sound §2) | Felt |
|---|---|---|
| `splash` | Guitar fades in | Nothing of the companion's. The mark's landing `tap` is the splash's only haptic (haptics.md §4.11) |
| `promise` | + bass | Bass |
| `inside`, `icon`, `blocking`, `browseForMe`, `defaultBrowser` | + brushes (+ rhodes, vibes) | Bass + rhythm |
| `messages` (intro step, update intro, Passport's offer) | Full, tune low | Bass + rhythm |
| `passportHandle` (typing a handle) | Thinner | **Nothing.** The keyboard plays its own key haptics; ours would muddy them (§2.6) |
| `passportPrint` | Full | Bass + rhythm; the stamp is the UI's `tap` |
| Every slide change (`move(to:)`) | Stinger on the next eighth | The stinger's four taps, on its onsets |

### 2.3 Holding a slide (fatigue)

The music holds forever; the companion does not. On one slide:

| Pass on the slide (20 s each) | Felt |
|---|---|
| 1st | The scene's full companion |
| 2nd | Bass on beat 1 of each bar only (8 plucks in 20 s) |
| 3rd and after | Nothing, until the next slide change, a return from the background, or the glyph turned on again |

So a slide is felt for at most 40 s. The HIG: "Sometimes a haptic can feel just right when it
happens occasionally, but become tiresome when it plays frequently."

### 2.4 Endings

| Ending | Sound | Felt |
|---|---|---|
| Let's Go, Done (`end(.resolve)`) | Stems fade 0.5 s; the D6/9 chord lands on the next eighth | The UI's `success` plays on the tap (haptics.md §4.11). The companion's loop stops at once. One bass pluck on D (intensity 0.40, decay long) lands with the chord **only if** the chord lands 150 ms or more after `success`; otherwise nothing |
| Skip, Not Now, Set as Default (`end(.fade)`) | 0.5 s fade, no chord | Loop stops at once. Nothing |

### 2.5 Never

- A continuous event longer than 0.35 s, or any event sustained across beats (the buzz).
- An onset closer than 60 ms to another onset of the companion's, or to a UI haptic.
- Intensity above 0.45 in a loop, or above 0.50 anywhere (UI `tap` is a light impact at 1.0, the
  companion always sits under it).
- Anything during the splash, while the keyboard is up, under a sheet, while the app is not active,
  or after the intro ended.
- Parameter curves for note shapes. Curves apply to the whole pattern
  ([CHHapticParameterCurve](https://developer.apple.com/documentation/corehaptics/chhapticparametercurve));
  each note's shape comes from its own envelope parameters. Curves are only for the master level
  (ducks and fades, §2.6).
- Audio events. The engine is haptics only (`playsHapticsOnly = true`), so it never touches the
  speaker or the soundtrack's session.

### 2.6 Plain's UI haptics win

The intro keeps every haptic it has (haptics.md §4.11): the mark's `tap`, the icon tile's
`selection`, the demos' `selection`, a refused icon's `nothingThere`, Let's Go's `success`, the
print's `tap`. Two things make them win:

1. **Duck.** While the companion runs, every `Haptic.play` that passes Haptic's gates also calls
   the companion's duck: the master level (`HapticIntensityControl`, applied multiplicatively to
   every event of the player) drops to 0 at once, holds 180 ms, and returns over 120 ms, by one
   `scheduleParameterCurve` on each active player (3 control points). The UI haptic is felt alone
   and clean; the music comes back on the next note.
2. **Clear the grid.** The generator keeps nothing at the instant of a known UI haptic: the stinger
   starts on the eighth after the tap, never on it (the soundtrack already schedules it so), and
   the ending pluck has its 150 ms rule.

Mechanism: Haptic gets a second observer beside its test `recorder`, `Haptic.onPlay`, set by
FeatureUI only while a companion runs and cleared when it stops. DesignSystem does not import the
companion; FeatureUI wires one to the other. The keyboard is the one surface whose haptics Plain
cannot observe, hence silence in `passportHandle`.

### 2.7 Silent or always (decided: always, with the clock)

The owner framed it as "when muted". iOS gives apps no way to read the Ring/Silent switch or the
Action Button's Silent mode ("Your application cannot programmatically determine the state of the
Ring/Silent switch", Apple QA1417; no API has been added since). The known workaround plays a
short system sound and times its completion: undocumented behavior that can break with any
release and plays a sound to find out. Plain does not ship guesses.

So the companion plays whenever the soundtrack's clock runs and the glyph is on:

- **Silent on:** the system mutes the `.ambient` soundtrack; the companion *is* the music.
- **Silent off:** the companion plays along with the music it was made from. This is the second
  thing the owner asked for ("something that complements the music so it can also be played
  along"), and the HIG's ideal: "When visual, auditory, and tactile feedback are in harmony ...
  the user experience is more coherent."

The sound lane's `Soundtrack.silentSwitchOn` input stays `nil` (unknown) forever. The sound lane
should drop it or leave it unused (§4.4, item 6).

Per the soundtrack's `Audibility`:

| Audibility | Companion | Why |
|---|---|---|
| `.playing` | Plays | Plays along |
| `.silent(.voiceOver)` | **Plays** | The sound steps aside for speech; a felt rhythm does not compete with it, and for a blind user it is the music |
| `.silent(.otherAudio)` | Off | A rhythm in the hand against the user's own song is two songs at once |
| `.silent(.pageAudio)` | Off | Same, against the page's sound |
| `.silent(.inactive)` | Muted, keeping its place; back on the next bar when active | A system sheet or Control Center is over Plain |
| `.silent(.interrupted)` | Off; back with the soundtrack's next `began` | A call |
| `.silent(.routeLost)` | Plays | Headphones pulled: the sound stops for the rest of the intro, the feel carries it (as on Silent) |
| `.silent(.failed)` | Plays, if a timeline exists (§4.4, item 3) | The music is broken, the feel need not be |
| `.off` | Off | No soundtrack, no clock |

---

## 3. Device conditions and edge cases

| Condition | Behavior | Notes |
|---|---|---|
| No Taptic Engine (every iPad, the simulator): `CHHapticEngine.capabilitiesForHardware().supportsHaptics == false` | No engine is made, no glyph | Unlike Plain's UI haptics (haptics.md §1, no gate), the companion gates: an engine costs a start and a server connection for nothing |
| Low Power Mode (`ProcessInfo.isLowPowerModeEnabled`, `NSProcessInfoPowerStateDidChange`) | Off; glyph hidden. Turning it off mid-intro brings both back at the next bar | Decided: the user asked the phone to save power, and a decorative 40 s actuator loop is exactly what to drop |
| Thermal state `.serious` or `.critical` (`ProcessInfo.thermalState`) | Off; glyph hidden; back at `.fair` or lower | Same reason |
| Settings > Sounds & Haptics > System Haptics off | Unknown whether iOS mutes Core Haptics for it (no Apple statement found). No API reads it. The glyph is the way out | Duo proof P5 logs the engine with the setting off; the owner's demo answers the feel |
| Sounds & Haptics > Haptics: "Don't Play in Silent Mode" / "Never Play" | Whatever iOS does, Plain follows; no API reads it | Same proof |
| Accessibility > Touch > Vibration off | iOS turns off "all the vibrations"; no API reads it. The engine plays to nothing | Costs one idle engine for the intro; accepted |
| VoiceOver | Plays (§2.7). The glyph is a button with a value | — |
| Reduce Motion | Plays. Haptics are not motion (haptics.md rule 9) | — |
| Background | `stoppedHandler(.applicationSuspended)` or `sceneDidEnterBackground`: players and engine stopped. On return: rebuilt with the soundtrack's next `began` (it restarts from bar 1) | — |
| App inactive (fold that resigns briefly, a system sheet, Control Center, Face ID for a passkey) | Master level to 0 (curve, 40 ms), players keep their place; back on the next bar | Matches the soundtrack's duck-and-keep-place |
| Duo fold or unfold, rotation | Nothing changes: the companion is owned by the model, not by views; the glyph is rebuilt from the stored choice | intro.md: the rebuild suppresses arrivals, keeps state |
| Interruption (`.audioSessionInterrupt`) | Off; follow the soundtrack's next `began` | — |
| Engine reset (`resetHandler`, haptic server restarted) | Rebuild players from the cached patterns; restart at the next bar line | Apple: the reset handler is called "after recovering from a haptic server error" |
| `stoppedHandler(.systemError / .engineDestroyed)` | Off for the rest of this intro, no retry | The intro matters more (as the soundtrack) |
| Engine start or player error | Off for the rest of this intro; glyph hidden; logged | — |
| Keyboard up (`passportHandle`, the invite field) | Silent (§2.2) | — |
| A sheet over the step (sign-in sheet, a dialog) | Silent while it is up (the app is inactive for system sheets; Plain's own sheets are observed by the step) | — |
| Camera or microphone (none on these screens today) | If a future step captures, the companion stops first | HIG: haptics can disturb "the camera, gyroscope, or microphone" |
| Passport when signed in | No companion, no glyph (the soundtrack does not play there) | intro-sound §7 |
| Music Haptics (system accessibility setting) | Unaffected: it acts on Now Playing catalog songs; Plain's soundtrack is not Now Playing | — |
| UI tests | Off unless `-PlainIntroHaptics fake` (records the plan, plays nothing) | Test runs stay still |

---

## 4. Architecture

### 4.1 Where it lives

In the sound lane's leaf module `Soundtrack` (depends on BrowserCore and PerfSignposts only), as
a second consumer of the same score and clock. It imports CoreHaptics. It never imports UIKit,
DesignSystem or WebKit. FeatureUI wires it to the screens, the glyph and `Haptic.onPlay`.

| Piece | What | Tested where |
|---|---|---|
| `HapticScore` | Pure: `score.json`'s notes for a cue → an AHAP value (Codable, Sendable) per variant (full, thin) and per stinger and ending. §5 | `swift test` (macOS) |
| `HapticCompanionRules` | Pure state machine: inputs (toggle, hardware, Low Power, thermal, audibility, scene, app active, keyboard, sheet, pass count, end) → commands (start pass at beat n, stinger at beat, mute, unmute, duck at t, stop, teardown) | `swift test` |
| `HapticCompanionPlayer` | An actor on its own serial queue. Owns the `CHHapticEngine` and players; turns commands into `start(atTime:)`, `stop(atTime:)`, parameter curves | Duo proofs (the simulator has no engine) |
| `HapticCompanion` | `@MainActor` facade: `isAvailable` (observable, drives the glyph), `isOn` (the stored choice), `duck()`. Listens to `Soundtrack.events()` and `audibility` | `swift test` with a fake player |

### 4.2 Engine settings

| Setting | Value | Why |
|---|---|---|
| Initializer | `CHHapticEngine(audioSession: nil)` | Apple: "pass nil when you need the engine only for playing haptics". Keeps it off the soundtrack's session entirely |
| `playsHapticsOnly` | `true`, set before `start` | "Ignores all audio events ... also reduces latency of starting haptic playback"; changing it on a running engine does nothing until a restart |
| `isAutoShutdownEnabled` | `false` | The companion stops the engine itself when the intro ends; auto shutdown waits "approximately two minutes" |
| Players | `makeAdvancedPlayer(with:)`; looping **off** | Each pass is started at an exact clock time instead (§4.3), so the feel can never drift from the sound over a long hold |
| Start | `start(completionHandler:)` on the actor's queue, at `Soundtrack.prepare()` time (after the first frame) | The splash lasts 1.12 s; the first felt note is the promise step's bass |
| Stop | `stop(completionHandler:)`, engine released, when the soundtrack's `ended` arrives and the last scheduled event has passed | Apple: "save power by stopping the engine when it's not in use" |

Swift 6: `CHHapticEngine` and players are not Sendable; they never leave the actor. Its handlers
run on an arbitrary queue and only send a message into the actor. The patterns are built from the
Sendable AHAP values inside the actor.

### 4.3 Sync with the music clock

The soundtrack's `Timeline` gives the host time of beat 0, the tempo and the loop length;
`events()` reports every transition with the beat it lands on (intro-sound §6, "The clock").

- **Two clocks.** Apple: "The Core Haptics engine time doesn't correlate to time used in media
  playback classes from other frameworks" ([currentTime](https://developer.apple.com/documentation/corehaptics/chhapticengine/currenttime)).
  So the player maps explicitly: when the engine starts, and again at each pass, it reads
  `engine.currentTime` and the host clock (`AVAudioTime.seconds(forHostTime: mach_absolute_time())`)
  back to back and keeps `offset = engineNow − hostNow`. Each start is
  `player.start(atTime: hostTimeOfBeat(n) + latency + offset)`.
- **Heard time, not render time.** With AirPods, audio reaches the ear 100+ ms after it is
  rendered; haptics in the hand do not wait. The companion adds the output latency the sound lane
  reports (§4.4, item 2), so the pluck lands with the heard note. With Silent on, the speaker's
  small latency is added the same way (the companion lines up with where the note would be).
- **Passes.** A pass is one 8-bar pattern (20 s, under the 30 s limit for any continuous event,
  and our events are 0.35 s at most). The next pass is started at the next loop boundary, 1 s
  before it, re-reading the timeline and the offset. No `loopEnabled`: a re-anchored start every
  20 s absorbs drift between the audio device's clock and the host clock.
- **Mid-pass entry.** A scene that starts mid-loop (a slide change) starts its pattern with
  `seek(toOffset:)` to the loop position of the next eighth, so the bass is in the same place in
  the bar as the ear hears it.
- **Stinger.** On `moved(cue, atBeat:)`, a one-shot player for the stinger is started at that
  beat's heard time. The scene's new pattern starts on the same beat; the old pattern stops on it.
- **Late.** If a computed time is already past, the event is dropped, not played late (a late
  pluck is worse than a missing one). Every drop is logged (proof P3).
- **Tolerance.** Plain's target: the felt onset within 20 ms of the heard onset; the plan is
  checked from logs (P3), the feel by the owner (§9).

### 4.4 What this lane needs from the sound lane

From `intro-sound.md` revision 1. Items 1 and 6 are already in its plan; the rest are asks.

1. **The note data in `score.json`** (in its plan, §5): every event of every stem's loop and
   every one-shot, with onset in beats, instrument, MIDI pitch, velocity and duration in beats,
   after humanization. Plus, per cue, which stems are in (the scene table) and the gains, so the
   companion's scene table is read, not copied.
2. **Heard time on `Timeline`**: `outputLatency` (`AVAudioSession.outputLatency` +
   `ioBufferDuration`, updated on route change), or a `heardHostTime(ofBeat:)`. Either way the
   timeline must say which it is: does `hostTime(ofBeat:)` mean "rendered" or "heard"?
3. **A timeline whenever the cue sequence runs**, including `.silent(.failed)`,
   `.silent(.voiceOver)` and `.silent(.routeLost)`: if the audio engine is not running, a
   host-clock timeline started at `begin` (beat 0 = the moment `begin` asked for). The plan says it
   is published "even when the audio is silent"; this asks that it also exists when the audio
   engine failed or never started.
4. **A fresh `Timeline` value per loop pass** (re-anchored from the stem player's
   `lastRenderTime` / `playerTime(forNodeTime:)`), or a statement that the published one never
   drifts (then the companion re-anchors only its own offset).
5. **Events with exact times, ahead of time**: `began(cue, timeline)`, `moved(cue, atBeat,
   stinger: clip id?)` (which stinger clip, or none when the 2-beat gap skipped it), `accent`,
   `ended(kind, chordAtBeat?)`, published at least 30 ms (`soundtrackSchedulingLead`) before the
   beat, as soon as the beat is chosen. Also the `passportHandle` cue's start and end.
6. **The Silent switch input**: drop `Soundtrack.silentSwitchOn`, or keep it permanently nil. This
   research found no supported way to read it (§2.7), and the companion does not need it.

Also agreed with the sound lane's "No mute control": the haptics glyph is the only control on these
screens. If the owner later takes the sound lane's alternative (a speaker glyph beside Skip), the
two become **one** glyph, not two (fewest controls). That merge is designed then, not now.

### 4.5 Cost to Haptic.swift

`public static var onPlay: (@MainActor (Haptic) -> Void)?`, called after the recorder in the gate
path (only plays that passed the throttle and suppression). One optional call per UI haptic; nil
outside the intro. One new row in haptics.md §4 ("companion duck").

---

## 5. Generation pipeline (score → AHAP)

At runtime, once per intro, on the companion's actor queue, from the soundtrack's parsed score (no
second parse; §4.4 item 1). Output is AHAP as a Codable value, turned into `CHHapticPattern(dictionary:)`.

1. **Select.** For cue c: bass notes if `bass` is in c's scene; cross-stick hits (by MIDI note in
   the brush kit, the sound lane names it) if `brushes` is in. Nothing else.
2. **Time.** onset seconds = onset beats × 0.625 (from the score's tempo, never a constant).
3. **Map.** Bass: `HapticContinuous`, duration min(note, 0.35 s), intensity
   0.30 + 0.15 × (velocity / 127), sharpness 0.05 + 0.25 × clamp((pitch − 38) / 12, 0, 1),
   `Sustained` 0, `AttackTime` 0, `DecayTime` 0.3. Rhythm: `HapticTransient`, intensity
   0.22 + 0.13 × (velocity / 127), sharpness 0.60. Stinger notes: `HapticTransient`, 0.40,
   sharpness 0.35 + 0.10 × index.
4. **Thin.** The `thin` variant keeps only the bass note nearest each bar's beat 1.
5. **Space.** Sort by onset; drop any onset within 60 ms of the previous kept one (bass kept over
   rhythm at a tie).
6. **Cap.** Clamp intensities to the loop cap (0.45); assert actuator-on time ≤ 20 % of the pass.
7. **Emit.** `{"Version": 1, "Pattern": [...]}` with one `Parameter` entry for
   `HapticIntensityControl` at 1.0 (the master level that ducks and fades curve).

Golden files: a unit test writes each cue's AHAP JSON and compares it with
`Tests/SoundtrackTests/Fixtures/haptics/<cue>-<variant>.ahap`. They are real AHAP files: the owner
or a designer can open them in any AHAP previewer, and a score change shows up as a diff.
`swift test -- --regenerate-haptics` rewrites them on purpose.

---

## 6. The control

| | Decision | Why |
|---|---|---|
| What | One glyph button | The owner: "a glyph is good enough" |
| Symbol | `apple.haptics.and.music.note` (on), `apple.haptics.and.music.note.slash` (off), SF Symbols 2024 (iOS 18+), monochrome | It is the system's own glyph for music felt as haptics (Music Haptics), so it means exactly this. **Check first:** in the SF Symbols app's inspector, the symbol must carry no usage restriction. If it does, use `iphone.radiowaves.left.and.right` / `iphone.slash` (the system's vibrate glyphs) |
| Where: intro | The top row on the sky, immediately leading Skip: rings … glyph, Skip. White, 17 pt symbol, 44 × 44 pt target | The step's controls live there; it stays on screen across steps without moving |
| Where: update intro | The same row, trailing (no Skip there; "New in Plain" leads) | Same place in both flavors |
| Where: Passport (signed out) | The pinned header, trailing, leading the header's close control; ink, not white | On the screen it acts on (ui-reference "Options live ... on the thing they act on") |
| When shown | From the first step after the splash (the promise) to the end, only while the companion is available (§3). Hidden, not dimmed, when unavailable | state-rules: "every control earns its place in the current state" |
| States | On: the symbol. Off: the slash symbol. No color change, no badge | Two states, said by shape |
| Tap | Flips and stores the choice. Off: master level to 0 over 80 ms, players stopped at the next bar. On: the companion re-enters on the next eighth. No haptic of its own: turning it on is answered by the music in the hand within 312 ms; turning it off is answered by stillness | haptics rule 1; owner: show state with motion, no nags |
| Motion | `.contentTransition(.symbolEffect(.replace))`; under Reduce Motion a crossfade. No pulsing with the beat | intro.md: "Nothing drifts while a step is still" |
| VoiceOver | Label "Haptic Music"; value "On" / "Off"; traits button + toggle (`.isToggle`); no hint. Large Content Viewer shows the label | A glyph with no visible text needs both |
| Persistence | One `UserDefaults` bool, `PlainIntroHapticsOff` (default false), beside `IntroGate`'s keys and through `TestIsolation.defaults`. The same choice on all three screens and on every later run of them | One remembered choice; not in Settings, because it acts only here |
| Default | **On** | The owner asked for it, it is the point of the screens, and the glyph to stop it is in view from the first step. The HIG's "make haptics optional" is met on the spot |

Fit with "fewest settings": the glyph is not a setting. It is a control on the only screens it
affects, as Page Appearance's glyph is on the pill (ui-reference.md, "Settings").

---

## 7. Performance and energy

| Item | Plan | Budget / check |
|---|---|---|
| Before the first frame | Nothing: no engine, no score read, no defaults read for the glyph until the first step's view is built | `launchMs`, `searchFieldMs` unchanged (the sound lane's A/B covers the same window) |
| Main thread | Only the facade: a bool, an observer call, a message into the actor. Engine creation, start, pattern build, scheduling: the actor's queue | No `intro.step` regression in the sound lane's A/B; Time Profiler on the Duo shows no CoreHaptics frames on the main thread (P2) |
| Engine start | Async, during the splash | Logged; must finish before the promise step's first bass (≥ 1.1 s) |
| Pattern build | Under 300 events per cue, about 12 cues and variants: built once, cached | Logged per build (P2), target < 5 ms in total |
| CPU while playing | One scheduling call per 20 s pass, one per slide change | Haptics server work is the system's; Plain's actor is idle between passes |
| Energy | Actuator on under 20 % of a pass; 40 s per slide at most; off in Low Power Mode and when hot; engine released at the end | Duo P4: Power Profiler (`xctrace`) on one held slide, companion on vs off |
| Memory | Patterns: tens of KB | — |
| End | Engine stopped and released after the last event (≤ 1.5 s after `ended`) | P2: engine count 0 after the intro |

Signposts (`PerfSignposts`): `introHaptics.start` (interval: engine start), `introHaptics.pass`
(event: cue, variant, scheduled lead in ms), `introHaptics.stinger` (event), `introHaptics.duck`
(event: the UI haptic's kind), `introHaptics.drop` (event: late), `introHaptics.stop` (interval:
`ended` to engine released). The glyph's tap is a user-visible interaction:
`introHaptics.toggle` (event).

---

## 8. Tests (simulator and `swift test`)

| What | How |
|---|---|
| Generator | Per cue: only bass/rhythm/stinger voices; every intensity ≤ cap; every continuous ≤ 0.35 s; onsets ≥ 60 ms apart; the thin variant has ≤ 8 events per pass; onset seconds equal beats × the score's beat length; golden AHAP files match; `CHHapticPattern(dictionary:)` accepts every output (works without an engine) |
| Rules | Every row of §2.7 and §3 in and out, in each phase: splash, steps, keyboard, sheet, inactive, background, end; pass counting (full, thin, rest) and its reset on a slide change; toggle off and on at each phase |
| Scheduling math | Beat → heard host time → engine time with a fake offset; the next-eighth seek offset; drop when late; the stinger at the reported beat; the ending pluck's 150 ms rule |
| Duck | A fake player records the curve: 0 at t, held 180 ms, back over 120 ms; none when the companion is not running; `Haptic.onPlay` is nil after the intro |
| Toggle | Default on; the stored choice is read on all three screens; persists across relaunch (`-PlainRespectIntroSeen` style isolated defaults); hidden when unavailable |
| UI | `-PlainShowIntro -PlainIntroHaptics fake`: the glyph exists (`introHapticsToggle`), says "Haptic Music" / "On", flips to "Off", stays off on the next step and in the update intro; absent without `fake` in the simulator (no Taptic Engine) |
| Layout | `scripts/matrix.sh --quick` for the intro's top row and the Passport header with the glyph (phones, SE, Duo outer/inner, iPad shows none) |

---

## 9. Duo proofs (unattended, lead-run)

Run with `scripts/proofs-duo.sh` (docs/research/messages-proofs.md). A UI test drives the intro
on the Duo with `-PlainShowIntro -PlainIntroHapticsLog`; the app writes one log line per event to
the test's result bundle. Pass criteria:

| # | Proof | Pass |
|---|---|---|
| P1 | Engine starts, every pattern is accepted, every player starts | 0 errors, 0 `stoppedHandler` calls except the final stop |
| P2 | Threading and lifecycle | No CoreHaptics call on the main thread (log carries the thread); pattern builds < 5 ms total; engine released ≤ 1.5 s after `ended` |
| P3 | Timing | For every pass and stinger: `scheduled − (heard host time + offset)` within ±2 ms; 0 drops on a normal run; offset re-read per pass changes by < 1 ms over 3 passes |
| P4 | Energy | Power Profiler, 60 s on one slide, companion on vs off: no thermal state change; Plain's CPU difference under 1 % of a core |
| P5 | System settings (lead flips them once, then unattended) | Log the engine and players with System Haptics off, and with Accessibility Vibration off: no errors either way. Records whether `isMutedForHaptics` or start errors change (the feel itself is the owner's) |
| P6 | Interruptions | Background and return mid-step; Control Center over a step: companion mutes and returns on the next bar, logged |

**Feel**: judged once by the owner from a demo build (Silent on, then off; a held slide; tapping
through fast; Let's Go). Tuning changes only §5's numbers.

---

## 10. FixedChoices (proposed)

| Name | Value | Reason |
|---|---|---|
| `introHapticsEnabled` | true | The owner's ask |
| `introHapticsDefaultOn` | true | The point of these screens; the glyph to stop it is in view (§6) |
| `introHapticsLoopIntensityCap` | 0.45 | Always under Plain's UI `tap` (light impact at 1.0), so a tap reads as a tap |
| `introHapticsPeakIntensity` | 0.50 | Stinger and ending stay soft too |
| `introHapticsMaxContinuous` | 0.35 s | A pluck, never a buzz |
| `introHapticsMinimumGap` | = `hapticMinimumGap` (0.06 s) | The same "two touches this close are one" rule as the UI |
| `introHapticsFullPasses` / `introHapticsThinPasses` | 1 / 1 | A held slide is felt for at most 40 s (HIG: overuse becomes tiresome) |
| `introHapticsDuckHold` / `introHapticsDuckReturn` | 0.18 s / 0.12 s | A UI haptic is felt alone, the music comes back on the next note |
| `introHapticsEndingGap` | 0.15 s | The ending pluck never blurs into `success` |
| `introHapticsPassLead` | 1 s | The next pass is scheduled well before its boundary |
| `introHapticsOffInLowPower` | true | The user asked the phone to save power |
| `introHapticsOffAtThermal` | `.serious` | Same, for a hot phone |
| `introHapticsFollowSilentSwitch` | false | iOS cannot tell an app the switch's state (QA1417); the companion is made to play along |

## 11. Strings

| String | Where | Note |
|---|---|---|
| "Haptic Music" | The glyph's VoiceOver label and Large Content Viewer title | Not "Music Haptics": that is Apple's system feature's name |
| "On", "Off" | The glyph's accessibility value | The system's own words for a toggle's value |

No visible text. No toast, no hint, no first-time explanation: the feel is the explanation.

## 12. Open items

1. The symbol's usage restriction (§6, a one-minute check in the SF Symbols app before building).
2. Whether System Haptics and Vibration off mute Core Haptics (P5 logs the engine side; nothing
   reads the settings, so nothing in the plan depends on the answer).
3. The sound lane's answers to §4.4 items 2 to 5.

## Sources

- Apple: [Core Haptics, CHHapticEngine](https://developer.apple.com/documentation/corehaptics/chhapticengine), [init(audioSession:)](https://developer.apple.com/documentation/corehaptics/chhapticengine/init(audiosession:)), [currentTime](https://developer.apple.com/documentation/corehaptics/chhapticengine/currenttime), [playsHapticsOnly](https://developer.apple.com/documentation/corehaptics/chhapticengine/playshapticsonly), [isAutoShutdownEnabled](https://developer.apple.com/documentation/corehaptics/chhapticengine/isautoshutdownenabled), [StoppedReason](https://developer.apple.com/documentation/corehaptics/chhapticengine/stoppedreason), [CHHapticEvent](https://developer.apple.com/documentation/corehaptics/chhapticevent), [duration](https://developer.apple.com/documentation/corehaptics/chhapticevent/duration), [CHHapticAdvancedPatternPlayer](https://developer.apple.com/documentation/corehaptics/chhapticadvancedpatternplayer), [CHHapticParameterCurve](https://developer.apple.com/documentation/corehaptics/chhapticparametercurve), [AHAP](https://developer.apple.com/documentation/corehaptics/representing-haptic-patterns-in-ahap-files), [MAMusicHapticsManager](https://developer.apple.com/documentation/mediaaccessibility/mamusichapticsmanager), [HIG: Playing haptics](https://developer.apple.com/design/human-interface-guidelines/playing-haptics), WWDC19 [223](https://developer.apple.com/videos/play/wwdc2019/223) and [520](https://developer.apple.com/videos/play/wwdc2019/520), WWDC21 [10278](https://developer.apple.com/videos/play/wwdc2021/10278), [Support 127222 (Haptics in Silent Mode)](https://support.apple.com/en-gb/127222), Technical Q&A QA1417 (Ring/Silent switch), [Touch accessibility (Vibration)](https://support.apple.com/en-asia/guide/iphone/touch-iph77bcdd132/13.0/ios).
- Patents: US 11726568 and US 12504821, "Haptics application programming interface".
- Press: MacRumors, Tom's Hardware, Notebookcheck on NO SPEAKER (Nov 2026).
- Plain: `docs/research/haptics.md`, `haptics-checklist.md`, `intro.md`, `messages-update-intro.md`, `ui-reference.md`, and `intro-sound.md` (branch `msg-intro-sound`).
