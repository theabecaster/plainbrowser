# Intro haptics: the music, felt

Status: **built** (2026-12-04, branch `msg-intro-haptics`, based on `messages`), from plan
revision 4 (after Codex plan reviews 1 to 3). What was built and where it differs from the plan:
"As built". What the owner checks on the phone: "Device check list". Companion to
`docs/research/update-intro.md` (the reusable update intro, 1 to N slides) and
`docs/research/intro-sound.md`, whose clock, events and score this consumes.

Owner, 2026-12-04: "I saw videos of someone using a MacBook trackpad to make human voice sounds.
Can we do something similar when the iPhone is muted: use haptics to play the highest-quality
equivalent of the music, or something that complements the music so it can also be played along
... giving the user the ability to turn it off with a small switch on the screen where it is used;
a glyph is good enough."

## Bottom line

- **Audible music from the Taptic Engine: no.** The MacBook trick drives the trackpad's actuator
  thousands of times a second through a private macOS framework. iOS gives apps no waveform access
  to the Taptic Engine: Core Haptics takes events with an intensity and a "sharpness" only, and
  Apple built the engine for low frequencies "that you can only feel". At best a faint, buzzy,
  untuned hum; private APIs are rejected by App Review. Not built.
- **What Plain builds: the music, felt.** A haptic companion generated from the soundtrack's own
  notes. The upright bass becomes short, round plucks. The brushes' cross-stick rhythm becomes
  light, crisp taps. Each slide change's vibraphone stinger becomes four small rising taps that
  land with the arriving parts. About two touches a second, never a buzz, always softer than
  Plain's UI haptics, which keep their meaning and are never delayed for it.
- **When it plays: whenever the music's clock runs, Silent or not.** iOS has no public way to read
  the Silent switch (Apple QA1417), so "only when muted" cannot be built honestly. The companion
  is the music when the phone is silent and plays along when it is not. It stays out while the
  user's own audio or a page's sound plays.
- **The control: the music's one glyph** (owner, 2026-12-05: "music and haptics mute should be
  one button, not two separate controls"). `speaker.wave.2` / `speaker.slash` before Skip and in
  the Passport header turns the music and the haptic music off and on together: off fades the
  feel out with the sound (1.2 s), on brings both in (1.6 s). On at every launch, never saved.
  VoiceOver: "Music", On or Off. With no Taptic Engine it is the music's alone. The haptic
  music's own glyph (`apple.haptics.and.music.note`) and its saved `PlainIntroHapticsOff` are
  gone; the tables below that describe them are history (§6 notes it).
- **Cost:** nothing before the first frame. One `CHHapticEngine` started when the music begins,
  released when it ends. One pattern at a time (40 s ahead, refreshed every 30 s while a scene plays), scheduled
  once on the scene's beat. No dependency, no
  asset: the notes come from the soundtrack's `score.json`.
- **Needs from the sound lane:** six items, §4.4. Most are already in its revision 5.

---

## 1. Can the Taptic Engine play the music? (verdict)

### 1.1 Facts

| Fact | Source | Kind |
|---|---|---|
| The MacBook trick ("NO SPEAKER", Cody Collier, Nov 2026) drives the Force Touch trackpad's haptic motor directly, "up to 4,000 times a second", through `MultitouchSupport`, a private macOS framework. Speech is "quiet and robotic"; music and app audio do not route through it. ForceTouchPlayer, older, plays 8-bit tunes the same way | [MacRumors, 2026-11-23](https://www.macrumors.com/2026/11/23/macbook-trackpad-turns-into-a-speaker), [Tom's Hardware](https://www.tomshardware.com/laptops/macbooks/macbook-modder-turns-apples-force-touch-trackpad-into-a-speaker-using-haptic-engine-macbook-talks-using-only-vibrations-from-the-motor-can-play-speech-tones-and-even-music), [Notebookcheck](https://www.notebookcheck.net/New-free-open-source-tool-turns-your-MacBook-s-haptic-motor-not-its-speakers-into-a-voice.1457489.0.html) | Press |
| Core Haptics, the public way to drive the iPhone's actuator beyond the system patterns, is "an event-based audio and haptic rendering API or synthesizer". A haptic event is a **transient** ("momentary and instantaneous") or a **continuous** event with a duration, with `HapticIntensity` and `HapticSharpness` (0 to 1) and envelope parameters (`AttackTime`, `DecayTime`, `ReleaseTime`, `Sustained`) | WWDC19 223; [AHAP](https://developer.apple.com/documentation/corehaptics/representing-haptic-patterns-in-ahap-files) | Apple |
| Sharpness has "no physical analog ... and also no audio analog": a perceptual axis from "round and organic" (0) to "crisp and precise" (1). Values are "normalized ... to represent the minimum and maximum the system supports" | WWDC19 223; AHAP | Apple |
| "We designed a taptic engine specifically to play these low frequencies that you can only feel." "This should be felt and not heard." | WWDC19 223 | Apple |
| Apple's patents on the API give an example mapping of sharpness to a sine frequency, Hz = 80 + 220 × sharpness (80 to 300 Hz), and say device-specific frequencies and mixes may be used | US 11726568, US 12504821 | Patent example, not an API contract |
| Audio events in a pattern (`AudioContinuous`, `AudioCustom`) are rendered as audio, not on the actuator; `playsHapticsOnly` makes the engine "ignore all audio events" | AHAP; [playsHapticsOnly](https://developer.apple.com/documentation/corehaptics/chhapticengine/playshapticsonly) | Apple |
| "The maximum duration of a continuous haptic event is 30 seconds." | [CHHapticEvent.duration](https://developer.apple.com/documentation/corehaptics/chhapticevent/duration) | Apple |
| A developer asked on Apple's forums for access to the signal that drives the Taptic Engine; no answer offers one | [forums 763627](https://developer.apple.com/forums/thread/763627) | Forum |
| Music Haptics (iOS 18+, iPhone 12 and later) plays Apple-made haptic tracks for catalog songs. Its API (`MAMusicHapticsManager`) only reports whether the setting is on and whether a track exists for an ISRC; apps cannot supply their own track | [MAMusicHapticsManager](https://developer.apple.com/documentation/mediaaccessibility/mamusichapticsmanager) | Apple |
| App Store search (2026-12-04) found no app that plays a recognizable melody through the iPhone's actuator; nearest: "Hapticly" (a beat maker you feel), "Haptic Strings" (strings felt as vibration) | App Store listings | A search, not proof of absence |

### 1.2 Verdict

**Not viable, and not attempted.**

1. **No waveform access.** The trick needs per-sample control of the actuator. On iPhone the
   public surface is events with intensity and sharpness; the system synthesizes the drive signal.
   A private-API route would be rejected (App Review Guideline 2.5.1) and could wear the part.
2. **The wrong band.** Even reading sharpness as a frequency (the patent example: 80 to 300 Hz,
   about E2 to D4, under two octaves), it is a bass register, device-specific, perceptual and
   untuned. The tune (vibraphone, around A4 to A5) is above it. The actuator is a resonant motor,
   so a "melody" would also change strength from note to note.
3. **It would sound bad and feel worse.** An audible actuator is a buzz. Driving it hard enough to
   be heard through 20 s loops is the constant buzz this plan forbids (§2.5); the HIG warns that
   long-running haptics "can dilute the meaning of the feedback".

What the actuator does well is the felt, low part of music. That is the design.

---

## 2. Design: the music, felt

### 2.1 What is felt

The soundtrack (intro-sound §2): 96 BPM bossa in D, a beat 625 ms, a bar 2.5 s, one 8-bar loop of
20.000 s, five stems (guitar, bass, brushes, rhodes, vibes) mixed per scene. The companion takes
**two voices and their accents** from the same notes, nothing else:

| Voice | From `score.json` | Felt as | Intensity | Sharpness | Length |
|---|---|---|---|---|---|
| **Bass** | `bass` stem notes, every one | A struck pluck: a `HapticTransient` on the onset, with a brief `HapticContinuous` tail under it (`Sustained` 0, `AttackTime` 0, `DecayTime` 0.06) at 0.6 of the tap | 0.75 to 0.95 by velocity | 0.25 to 0.55 by pitch (D2 low, D3 higher): the line's contour, not its pitch | tail 0.06 s (held notes), 0.04 s (pickups) |
| **Downbeat** | the bass note on each bar's beat 1: the chord change (one chord a bar; the Rhodes lands there too) | The same struck pluck, harder and crisper | 1.0 | +0.15 | as the bass |
| **Rhythm** | `brushes` stem, cross-stick hits only (the drum name in `score.json`; not the shaker, not the ride). Where the brushes rest (`promise`, `update-1`): the guitar's strums the bass does not double, one tap a strum | A crisp tap: `HapticTransient` | 0.60 to 0.80 by velocity | 0.80 | — |
| **Stinger** | `step-1/2/3` one-shots, their four notes | Four taps rising in sharpness, on the notes' onsets | 0.90 | 0.60, 0.70, 0.80, 0.90 | — |
| **Ending** | `ending` one-shot: the onset of its chord (one beat after the clip starts) | One pluck, longer decay | 1.0 | 0.10 | 0.20 s |

Strength and definition (owner, on the Duo, 2026-12-05: "more strong, better felt and defined";
"push the limits of the haptics for this feature, but keep it high quality and good haptics that
match the music"). Every hit is a transient on an audible note's onset, so it is crisp and lines
up with the sound; the bass's tail adds body without turning into a swell.

Not felt: the guitar (its thumb doubles the bass, its fingers would double the rhythm into a
blur), the shaker and ride (constant eighths are the buzz), the Rhodes (held chords), the tune
(above the actuator's band, §1.2), the ending's pickup (it lands too close to Let's Go's
`success`). The Passport `stamp` is felt through the UI's own `tap`, not the companion.

**Density and duty.** Per 16-bar pass of the A/A′ score (40 s, `intro-live-music`): 55 bass
notes (16 of them downbeats, the chord changes) and 38 cross-stick taps (or the guitar's strums
where the brushes rest), merged to 38 to 44 touches in any 20 s: about 2 a second, never more than
0.95 s apart, never closer than 0.28 s. The sparser bass line is filled by the cross-stick and
the strums, so no extra accents were needed. Measured from the goldens: the motor is on **about
10 %** of any 20 s (tails of 0.06 s and 0.04 s, transients counted as 30 ms). The limits stay:
20 % of any 20 s and 60 ms spacing. The owner allowed up to about 35 % and 40 ms; the score does
not need them, and every extra touch would have no note under it.

**Energy (an estimate, not measured).** The companion now plays as long as a slide is up, at up
to the full motor. With the motor on about 10 % of the time and a Taptic Engine drawing on the
order of 1 W while driven hard, that is about 0.1 W while the intro is open: under 1 % of an
iPhone battery for an hour on one slide, and nothing once the intro ends. P4 (§9) measures it on
the Duo.

The intensities are relative design targets, tuned on the device by the owner: Core Haptics
intensity and UIKit's impact intensity are not one calibrated scale. UI haptics still win: the
music is quiet for 180 ms after each one (§4.11), so they are felt alone however strong it is.

### 2.2 Scenes

The companion reads each scene's stems from `score.json`: bass is felt where the `bass` stem is
in, rhythm where `brushes` is in. So the feel grows with the band, and update intros of any slide
count (the `update-1` to `update-5` rungs) need nothing new.

| Cue | Sound | Felt |
|---|---|---|
| `splash` | Guitar fades in | Nothing of the companion's (a quiet scene). The mark's landing `tap` is the splash's haptic (haptics.md §4.11) |
| `promise`, `update-1` | Guitar, bass | Bass + the guitar's strums |
| `inside`, `icon`, `blocking`, `browseForMe`, `messages`, `defaultBrowser`, `passportPrint`, `update-2` to `update-5` | Brushes and more | Bass + rhythm |
| `passportHandle` (typing a handle) | Thinner | **Nothing.** The keyboard plays its own key haptics, which Plain cannot observe; ours would muddy them |
| A slide change with a stinger (`oneShot(step-n)`) | Stinger on the next eighth | The stinger's four taps |
| A slide change whose stinger was skipped (the 2-beat gap) | `scene` only | The new scene's voices, no accent |

### 2.3 Holding a slide

The companion plays as long as the music plays on a slide (owner, on the Duo, 2026-12-05: "keep
them going the whole time, it feels like it goes away"). The earlier rule (20 s full, 20 s of
one pluck a bar, then nothing, after the HIG's "a haptic ... can become tiresome") is gone: the
owner judged the fading feel as the music leaving, and the glyph turns it off for anyone who
tires of it.

One pattern covers 50 s (`introHapticsPatternLength`, more than the 40 s loop). A lead before each loop's first beat (at
most 45 s, `introHapticsRefresh`), a fresh pattern from now replaces it, as any other decision
does (§4.3): it starts a lead from now, carries the touches already handed over, and so keeps
the spacing and the duty across the swap. A newer decision (a slide change, a figure) makes its
own refresh; an older one's does nothing.

### 2.3a Timing (owner, on the Duo, 2026-12-05: "not in time with the music")

Each touch is scheduled at the host time its note leaves the speaker: beat 0's render host time,
the beat on the tempo grid (`beat × 60 / bpm`, never summed intervals), and the route's output
path (`outputLatency` plus one `ioBufferDuration`, read again on every route change: AirPods add
150 to 250 ms), minus the Taptic Engine's own delay (`introHapticsTapticLatency`: 0, since Apple
publishes no figure and Core Haptics schedules on its own clock; to be tuned on the Duo). Beat 0
is re-read from the audio engine's clock after the first buffer and once a loop; a move over
0.5 ms re-anchors every later touch (`reanchored`), and each loop's pattern is made fresh from
that clock, so nothing drifts over the 8-bar loop or the 16-bar A/A′ form. Fades and the warm-up
change levels only, never times. Debug builds take `-PlainIntroHapticsOffsetMs <n>` (for
example −40, −20, 0, +20) to compare variants on the device, and `-PlainSoundtrackTrace` logs
each touch's scheduled time against its sound's output time (intro-sound.md, "Device trace").

### 2.3b Envelopes (owner, 2026-12-05: haptics follow the music's fades)

The feel follows the sound's fades by intensity (Core Haptics' `HapticIntensityControl`, which
scales every touch), on the same equal-power curves and lengths (intro-sound.md, "Fades"): in
over 1.6 s at each start and return, out over 0.5 s when Plain resigns, 0.8 s when another app's
audio begins, 0.3 s when a link takes over, the sound's 0.7 s on Skip, 1.2 s when the haptics
glyph turns it off (and in over 1.6 s when it turns it back on). A new pattern carries the level
as its curve; the one playing gets it scheduled. On a fade-out the last hits get softer and the
engine stops only once the level is at zero. A call, headphones pulled or a page taking the
session stay cuts, as the sound's do. The UI-haptic duck, a sheet and the keyboard stay an
on-off mute.

### 2.4 Endings

The companion has three phases: **live**, **resolving** (after `end(.resolve)`, only the ending
pluck may still play), **ended** (nothing plays, the engine is released).

**Input.** The soundtrack publishes no event when an ending *begins* (`stopped` comes after its
teardown). So the presenter that calls `run.end(mode)` calls `companion.end(mode)` on the same
line, for every exit (finish, skip, Not Now, the sheet closing, `.cut` on a link or disconnection,
and `.cut` escalating a ringing end). `companion.end` acts at once: the player is muted and
stopped (§4.3). In resolving, the pluck's beat comes from the `oneShot` for the
`ending` clip that follows; if none arrives within 0.5 s, the companion goes to ended.

| Ending | Sound | Felt |
|---|---|---|
| Let's Go, Done (`end(.resolve)`) | Stems fade 0.7 s; the `ending` clip starts on the next eighth: one beat of pickup, then the chord | `success` plays on the tap (haptics.md §4.11). The companion's scene pattern stops at once. One pluck on the chord's onset, which is one beat (625 ms) after the clip starts, so always ≥ 625 ms after `success`. Then ended |
| Skip, Not Now, Set as Default (`end(.fade)`) | 0.7 s fade, no chord | Stops at once. Ended |
| A link, scene disconnection (`end(.cut)`), or `cancelled` with the ending's id | Silent within 60 ms | Any pending pluck is stopped (`stop(atTime: now)`). Ended |

### 2.5 Never

- A continuous event longer than 0.20 s, or anything sustained across beats (the buzz).
- Two companion onsets within 60 ms of each other, across every source (loop wrap, scene swap,
  stinger, ending). One pattern sounds at a time, so this is checked on its merged events (§4.3).
- Intensity above 0.95 in a loop (the downbeat's accent excepted) or 1.0 anywhere.
- Anything during the splash, while `passportHandle` is the scene, while Plain is inactive, during
  the soundtrack's `ducked(true)`, or after the ending's pluck.
- Parameter curves. Curves apply to the whole pattern
  ([CHHapticParameterCurve](https://developer.apple.com/documentation/corehaptics/chhapticparametercurve)),
  so each note's shape comes from its own envelope parameters, and every hold, duck and toggle
  uses the player's `isMuted` (§4.3).
- Audio events: the engine is haptics only (`playsHapticsOnly`).
- Delaying or dropping a UI haptic for the companion's sake.

### 2.6 Plain's UI haptics come first

The intro keeps every haptic it has (haptics.md §4.11): the mark's `tap`, the icon tile's
`selection`, the demos' `selection`, a refused icon's `nothingThere`, Let's Go's `success`, the
print's `tap`. The companion makes room for them, best effort:

1. **Duck.** Every `Haptic.play` that passes Haptic's gates also tells the companion, which mutes
   its players (`isMuted`) until 180 ms after the latest UI haptic; repeated UI haptics extend it.
   The music comes back with its next note. The message crosses into the companion's actor, so
   the duck starts a little after the UI haptic: its latency is measured (§9, P3), and the UI
   haptic is never delayed to wait for it. A companion onset already under way when the UI haptic
   fires is not undone.
2. **No accents on taps.** Stingers start on the eighth after the tap (the soundtrack's
   scheduling), and the ending pluck is a beat after the clip starts.

Mechanism: Haptic gets `Haptic.observe(_:) -> Haptic.ObserverToken`, a second observer beside its
test `recorder`, called after the recorder for plays that passed the throttle and suppression.
The companion's facade installs it when a run goes live and removes it with its own token, so a
stale run's cleanup cannot remove a newer run's observer. DesignSystem does not know the
companion; FeatureUI wires the two.

### 2.7 Silent or always (decided: always, with the clock)

The owner framed it as "when muted". iOS gives apps no way to read the Ring/Silent switch or the
Action Button's Silent mode: "Your application cannot programmatically determine the state of the
Ring/Silent switch" (Apple QA1417); `AVAudioSession.isOutputMuted` (iOS 26) is the app's own mute
(intro-sound §6). The known workaround times a short system sound's completion: undocumented,
breakable by any release, and it plays a sound to find out. Plain does not ship guesses.

So the companion plays whenever the music's clock runs and the glyph is on:

- **Silent on:** the system mutes the `.ambient` soundtrack; the companion is the music.
- **Silent off:** it plays along with the music it was made from: the owner's second option
  ("something that complements the music so it can also be played along"), and the HIG's ideal
  ("When visual, auditory, and tactile feedback are in harmony ... the user experience is more
  coherent").

`Soundtrack.silentSwitchOn` stays nil (§4.4, item 6).

Since 2026-12-05 one glyph drives both the sound and the companion (intro-sound, "The music
glyph"): the music is felt and heard, or neither. `HapticCompanion` follows `Soundtrack.music`
and has no choice of its own.

Per the soundtrack's `Audibility`:

| Audibility | Companion | Why |
|---|---|---|
| `.playing` | Plays | Plays along |
| `.silent(.silentSwitch)` | Plays | Never reported (nil input), listed for completeness |
| `.silent(.voiceOver)` | **Plays**, on a graphless transport (§4.4, item 2) | The sound steps aside for speech; a felt rhythm does not compete with speech, and for a blind user it is the music |
| `.silent(.otherAudio)`, `.silent(.pageAudio)` | Off for the run | A rhythm in the hand against the user's song or the page's sound is two songs at once |
| `.silent(.inactive)` / `ducked(true)` | Muted, keeping its place; back with `ducked(false)` | A system sheet, Control Center |
| `.silent(.interrupted)` | Off; back with the next `started` | A call; the soundtrack restarts from bar 1 |
| `.silent(.routeLost)` | Plays | Headphones pulled: the sound is gone for the run, the engine still runs, the feel carries it (as on Silent) |
| `.silent(.muted)` | Fades out with the sound (1.2 s), then stops; back in with it (1.6 s) | The music glyph Off turns off the music and its feel together (owner, 2026-12-05) |
| `.silent(.failed)` | Plays if a timeline exists (§4.4, item 2), else off | The music broke; the feel need not |
| `.off` | Off | No soundtrack, no clock |

---

## 3. Device conditions and edge cases

| Condition | Behavior | Notes |
|---|---|---|
| No Taptic Engine (every iPad, the simulator): `CHHapticEngine.capabilitiesForHardware().supportsHaptics == false` | No engine, no glyph | Unlike UI haptics (haptics.md §1: no gate), the companion gates: an engine costs a start and a server connection for nothing |
| Low Power Mode (`ProcessInfo.isLowPowerModeEnabled`, `NSProcessInfoPowerStateDidChange`) | Off; glyph hidden. Back at the next bar when it turns off | Decided: the user asked the phone to save power; a decorative loop is the first thing to drop |
| Thermal state `.serious` or `.critical` | Off; glyph hidden; back at `.fair` or lower | Same |
| Sounds & Haptics > System Haptics off; Haptics "Don't Play in Silent Mode" / "Never Play" | Whatever iOS does to Core Haptics, Plain follows. No API reads these, and Apple documents no effect on Core Haptics | P5 logs the engine side; the glyph is the way out |
| Accessibility > Touch > Vibration off | iOS turns off all vibration; no API reads it; the engine plays to nothing | One idle engine for the intro; accepted |
| VoiceOver | Plays (§2.7). The glyph is a toggle button | — |
| Reduce Motion | Plays: haptics are not motion (haptics.md rule 9) | — |
| Background | Players and engine stopped on the `stopped` event (or `stoppedHandler(.applicationSuspended)`, whichever comes first). On return: rebuilt on the next `started` | — |
| Plain inactive (a system sheet, Face ID for a passkey, Control Center, a fold that resigns) | Muted (the players' `isMuted`), keeping their place; unmuted on `ducked(false)` | Matches the soundtrack |
| Duo fold or unfold, rotation | Nothing: the companion belongs to the run, not to views; the glyph is rebuilt from the stored choice | intro.md: the rebuild keeps state |
| The haptic engine stops by itself (`stoppedHandler`: `.audioSessionInterrupt`, `.systemError`, `.engineDestroyed`, `.idleTimeout`) or resets (`resetHandler`) | If the run is still live: re-read every gate, restart the engine once, re-make the player, take a new clock offset, schedule from the next bar of the current timeline. A second failure in the run: off for the run, glyph hidden | Apple: the reset handler runs "after recovering from a haptic server error". `init(audioSession: nil)` gives "default UIKit audio behavior", not the soundtrack's session, so the haptic engine's stops are handled on their own, not inferred from the soundtrack's |
| Engine start or player error | Off for the run; glyph hidden; logged | The intro matters more |
| Late engine start (no splash: the update intro, Passport; a tapped-through or Reduce Motion splash) | Nothing waits. The scene's pattern starts as a suffix from the first eighth at least the scheduling lead after the engine is ready | — |
| A sheet of Plain's over the step | Muted while it is up | — |
| Camera or microphone (none on these screens today) | A future step that captures stops the companion first | HIG: haptics can disturb "the camera, gyroscope, or microphone" |
| Passport when signed in, or a second Passport visit in a launch | No music (intro-sound §7), so no companion, no glyph | — |
| Music Haptics (system setting) | Unaffected: it follows Now Playing catalog songs; the soundtrack is not Now Playing | — |
| Tests | `-PlainIntroHaptics fake`: the whole companion runs with a recording player, no engine. `-PlainIntroHaptics live-log`: the real engine, with a log (Duo proofs). Neither: off in isolated runs | Test runs stay still |

---

## 4. Architecture

### 4.1 Where it lives

In the sound lane's leaf module `Soundtrack` (depends on BrowserCore and PerfSignposts only), as
a second consumer of the same score and clock. It imports CoreHaptics; never UIKit, DesignSystem
or WebKit. FeatureUI wires it to the screens, the glyph and `Haptic.observe`.

| Piece | What | Tested where |
|---|---|---|
| `HapticScore` | Pure: notes → AHAP values (Codable, Sendable): a scene's pattern from any start beat, stingers merged in, the ending (§5) | `swift test` |
| `HapticCompanionRules` | Pure state machine. Inputs: toggle, hardware, Low Power, thermal, audibility, soundtrack events (with generation), app active, Plain sheet, engine stops, terminal ends. Outputs: commands (schedule segment, set level, duck until, stop at, teardown) and `isAvailable` | `swift test` |
| `HapticCompanionPlayer` | An actor whose executor is its own `DispatchSerialQueue`. Owns the `CHHapticEngine` and the one current player; runs commands | Duo proofs (no engine in the simulator) |
| `HapticCompanion` | `@MainActor` facade: `isAvailable` (observable, for the glyph). Follows `Soundtrack.music` (the music glyph), `audibility` and `Soundtrack.events()`; installs the Haptic observer | Soundtrack |

### 4.2 Engine settings

| Setting | Value | Why |
|---|---|---|
| Initializer | `CHHapticEngine(audioSession: nil)` | Apple: "pass nil when you need the engine only for playing haptics". Its interruptions are handled on their own (§3) |
| `playsHapticsOnly` | `true`, set before `start` | "Ignores all audio events ... also reduces latency of starting haptic playback". This says nothing about session behavior, which is why §3 handles its stops separately |
| `isAutoShutdownEnabled` | `false` | The companion stops the engine itself |
| Players | `makeAdvancedPlayer(with:)`, looping off, no `seek`, one at a time, each rebuilt from now (§4.3) | Each pattern is built to start exactly where it should. One sounding pattern makes the 60 ms rule checkable |
| Start | `start(completionHandler:)` on the actor's queue, on the run's first `started` | Nothing before the first frame; the soundtrack's `prepare` already waits for it |
| Stop | `stop(completionHandler:)` and release, when the run is ended (§2.4) | Apple: "save power by stopping the engine when it's not in use" |

**Swift 6.** `CHHapticEngine` and its players are not Sendable and never leave the actor. Its
handlers run on an arbitrary queue and only send a message (with the engine generation) into the
actor. Patterns are built from Sendable AHAP values inside the actor.

**Generations.** Every asynchronous step carries two numbers: the soundtrack's run generation
(from its events) and the companion's engine generation (incremented on every engine (re)start).
A completion, handler, scheduled segment or teardown whose numbers are not current does nothing.
After the run is ended, nothing schedules again.

### 4.3 Sync and scheduling

The soundtrack publishes (intro-sound §6, "The clock"): `Timeline` (generation, host time of beat
0 in mach time, tempo, loop length in beats, the route's output latency), and events with the
generation: `started(Timeline)`, `scene(cue, atBeat)`, `oneShot(id, clip, atBeat, hostTime)`,
`cancelled(ids)`, `ducked(Bool)`, `stopped(reason)`.

- **Two clocks.** Apple: "The Core Haptics engine time doesn't correlate to time used in media
  playback classes from other frameworks"
  ([currentTime](https://developer.apple.com/documentation/corehaptics/chhapticengine/currenttime)).
  The actor reads `engine.currentTime` and the host clock back to back (three samples, the one with
  the smallest gap kept) and keeps `offset`. It takes a new offset on every engine (re)start, every
  `started`, and before every pattern is scheduled.
- **Heard time.** target(engine) = `timeline.hostSeconds(ofBeat: b)` + `outputLatency` + `offset`.
  With AirPods the latency is 100+ ms; the pluck lands with the note heard, not the note rendered.
  The soundtrack's sentence "adds the timeline's output latency so taps land with the sound heard"
  is the same rule.
- **One pattern at a time.** A pattern covers 40 s from its start (§2.3), the loop unrolled
  across its boundary, the stinger merged in; a fresh one replaces it after 30 s while the scene
  plays. 40 s of events is under 120 events, and every continuous event is 0.20 s at most (far under Apple's 30 s
  limit for one event). Started with `player.start(atTime: target(startBeat))`. Clock drift over
  40 s is far under a millisecond, so nothing re-anchors mid-scene.
- **Suffix.** A late start, the glyph turned on, or a rebuild (below) uses the same function from
  a later beat: only events at or after it, re-based to 0, ages kept. No `seek`: Apple documents
  seeking only on a playing player.
- **One player, rebuilt from now.** Every decision (a `scene`, a stinger's `oneShot`, a
  `cancelled`, the toggle turned on, a late engine start, a restart) builds **one** pattern that
  starts at `now + lead` (the soundtrack's lead, 20 to 30 ms): the outgoing scene's events until the
  new scene's beat, then the new scene's life with the stinger merged. The new player is started
  at that instant and the old one is stopped with `stop(atTime:)` at the same instant. A submitted
  stop is never taken back: if another decision arrives before that instant, the stop stands and
  the next pattern starts at its own `now + lead`, covering everything from there. So no player is
  ever pending for more than the lead, no stop is ever moved, and at most the events inside one
  lead (under 30 ms) can be lost to a second decision; each loss is logged as a drop. Each
  decision carries a **revision** (within an engine generation); work tagged with an old one does
  nothing.
- **Merging rules.** All sources go through one merge: sort by onset, then drop any onset within
  60 ms of the one kept before it. Priority at a clash: stinger, then bass, then rhythm. The last
  onset the outgoing pattern plays before the swap beat is carried into the check, so swaps obey
  the rule too.
- **Stinger.** A `oneShot` for a stinger arrives with the `scene` it belongs to (or alone, when
  the stinger figure plays without a scene change): the pattern for that beat is (re)built with the
  stinger's notes merged.
- **Cancelled.** `cancelled(ids)` rebuilds the pattern from the next eighth without those clips'
  notes (a suffix, ages kept).
- **Ending.** `companion.end(mode)` mutes the player and stops it at once (`stop(atTime: now)`); the ending pluck is a
  pattern of its own, scheduled from the ending clip's `oneShot`.
- **Mute, the only level.** One owner, the actor. `muted = holds non-empty || now < duckUntil`,
  where holds are inactive or `ducked(true)`, a Plain sheet, `passportHandle`. The value is applied
  to every player the moment it is created, before its `start(atTime:)` is sent, and to the
  current player whenever it changes, so a new pattern's first onset can never escape a duck or a
  hold. Toggle off: `isMuted = true`, then the player is stopped and nothing more is scheduled.
  No intensity curves are used (§2.5).
- **Late.** If a target is already in the past when scheduled, that event is dropped from the
  pattern, not played late. Drops are logged (P3).
- **Target.** Felt onset within 20 ms of heard onset: a design target, judged by the owner's demo.
  The logs prove the scheduling, not the physical sync (§9).

### 4.4 What this lane needs from the sound lane

Checked against intro-sound revision 5. Items marked **in** are already in its plan. Item 2 is the
one real addition; the companion ships without it (then it is off under VoiceOver and `.failed`).

1. **in** `score.json` note data: per stem and one-shot, each note's onset and length in beats,
   instrument, MIDI pitch, the kit's drum name, velocity, `wraps`; and each scene's gains. Ask:
   name the cross-stick drum in the kit stably (e.g. `"drum": "sideStick"`), and give the ending
   clip's chord onset (or the companion takes the first guitar note's onset in `ending`).
2. **Ask: a graphless transport** under VoiceOver and after an engine or file error (`.failed`):
   `started(Timeline)` with beat 0 at `begin`'s host time, and the same `scene`, `oneShot`
   (stingers chosen as if they sounded, so the feel keeps its accents) and `stopped` events, with
   no audio. Not under `otherAudio` or `pageAudio` (the companion is off there). The plan offers
   it ("a small addition if the haptics lane wants haptics there"): wanted.
3. **in** `Timeline` with `outputLatency`. Ask: publish a new `started` (or a `timeline` event)
   when the route's latency changes mid-run (AirPods connected), since §6 rebuilds the engine on
   a configuration change anyway; say whether `hostTime(ofBeat:)` is the render time (the
   companion then adds the latency) — this plan assumes render time.
4. **in** Events tagged with generation, `oneShot` sent when scheduled (before it sounds),
   `cancelled(ids)`. Ask: `oneShot` and `scene` are published at least the soundtrack's lead
   (20 to 30 ms) before their beat, as soon as the beat is chosen; and `scene` for
   `passportHandle` and back to the slide's cue (already how `move` is called).
5. **Optional:** an `ending(mode)` event when `Run.end` is accepted. The companion does not wait
   for it (the presenter calls `companion.end` directly, §2.4); it would only let the companion
   check that both agree.
6. **Decision for the sound lane:** this research found no supported way to read the Silent switch
   (§2.7). Keep `silentSwitchOn` nil permanently, or remove it. `muted` stays false (the glyph
   does not drive it, §2.7).

### 4.5 Changes outside the module

- `DesignSystem/Haptic.swift`: `observe(_:) -> ObserverToken` and `removeObserver(_:)` (main
  actor; one optional call per UI haptic; no observer outside a run). One row in haptics.md §4:
  "companion duck".
- `FixedChoices`: §10.
- `docs/ui-reference.md`, "Fixed choices": "haptics follow iOS (System Haptics, no switch of
  Plain's)" gains one exception: "except the intro's haptic music, which has its own glyph on the
  screens it plays on". The UI-feedback policy is unchanged.
- `docs/state-rules.md`: the glyph's row (§6).

---

## 5. Generation pipeline (score → AHAP)

At runtime, on the companion's actor queue, from the soundtrack's parsed score (no second parse).
Each output is an AHAP value (Codable), turned into `CHHapticPattern(dictionary:)`.

1. **Select.** For scene c: bass notes if `bass` has a gain above 0 in c; cross-stick hits if
   `brushes` does. Stingers and the ending from their clips.
2. **Time.** onset s = onset beats × 60 / tempo (from the score, never a constant).
3. **Map.** Bass: a `HapticTransient` at `HapticIntensity` min(0.95, 0.75 + 0.25 × (velocity /
   127)) and `HapticSharpness` 0.25 + 0.30 × clamp((pitch − 38) / 12, 0, 1), plus a
   `HapticContinuous` tail at the same time and sharpness, 0.6 of the intensity, `Duration` 0.06
   (held notes) or 0.04 (pickups), `Sustained` 0, `AttackTime` 0, `DecayTime` 0.06. The bass note
   on each bar's beat 1: intensity 1.0, sharpness +0.15. Rhythm: `HapticTransient`, intensity
   0.60 + 0.20 × (velocity / 127), sharpness 0.80; from the guitar's strums (first onset of each
   0.1-beat cluster, not within 0.1 beat of a bass note) where the brushes rest. Stinger note k
   (0 to 3): transient, 0.90, sharpness 0.60 + 0.10 × k. Ending: continuous 0.20 s, 1.0,
   sharpness 0.10, decay 0.8.
4. **Unroll.** For a scene from beat b0 (or from now, if later): unroll the loop for 40 s.
5. **Merge and space.** §4.3's merge (60 ms, stinger > bass > rhythm), including the wrap from the
   loop's end to its start.
6. **Check.** Every intensity ≤ cap; every continuous ≤ 0.20 s; the union of event intervals
   (transients counted as 30 ms) ≤ 20 % of any 20 s window; a generator that breaks one fails its
   test.
7. **Emit.** `{"Version": 1, "Pattern": [...]}`. The level is not in the file; it is sent by the
   player (§4.3).

Suffixes and merges (§4.3) are the same function from a later beat: filter by onset, re-base,
merge.

**Golden files.** A unit test writes each scene's life from its loop's beat 0, each stinger and the ending
as AHAP JSON and compares them with `Tests/SoundtrackTests/Fixtures/haptics/*.ahap`. They are
real AHAP files: anyone can open them in an AHAP previewer, and a score change shows as a diff.
Rewriting them is an explicit test argument.

---

## 6. The control

| | Decision | Why |
|---|---|---|
| What | One glyph button | The owner: "a glyph is good enough" |
| Symbol | `apple.haptics.and.music.note` (on), `apple.haptics.and.music.note.slash` (off), SF Symbols 2024 (iOS 18+), monochrome | The system's own glyph for music felt as haptics, so it means exactly this. **Check first** in the SF Symbols app's inspector that it carries no usage restriction; if it does, `iphone.radiowaves.left.and.right` / `iphone.slash` (the system's vibrate glyphs) |
| Where: intro | The top row on the sky, immediately leading Skip (rings … glyph, Skip). White, 17 pt symbol, 44 × 44 pt target | The step's controls live there; it stays put across steps |
| Where: update intros (any feature, 1 to N slides; `update-intro.md`) | The same top row. With two or more slides, immediately leading Skip, as in onboarding; on the last slide Skip's slot stays empty so the glyph does not jump. With one slide, trailing. White on the sky (phone, regular); in the wide layout (`duo-inner`, iPad landscape), ink on paper at the top of the words column. Its 44 pt target is kept before the rings take what is left (`update-intro.md` §5.1); at accessibility text sizes it stays in the row | One place on every intro screen |
| Where: Passport (signed out, first visit in the launch) | The pinned header, trailing, leading the header's close control; ink | On the screen it acts on |
| Shown | From the first step after the splash to the end, while the companion is available: hardware, not Low Power, not hot, not off for the run (other audio, a page's audio, a failed engine). Hidden, not dimmed, when unavailable | state-rules: every control earns its place |
| Kept, in its state | During `passportHandle`, fatigue rest, a Plain sheet, inactive: the choice still holds and comes back by itself | Hiding it there would make it jump on and off within a slide |
| States | On: the symbol. Off: the slash symbol. No color, no badge | Two states, said by shape |
| Tap | Flips and stores the choice. Off: muted at once, then stopped. On: the companion re-enters from the next eighth; the next felt note may be a beat or two away | No haptic of its own (haptics rule 1). The answer is in the hand |
| Motion | `.contentTransition(.symbolEffect(.replace))`; Reduce Motion: a crossfade. No pulsing with the beat | intro.md: "Nothing drifts while a step is still" |
| VoiceOver | Label "Haptic Music"; value "On" / "Off"; traits button + `.isToggle`; no hint. Large Content Viewer shows the label | A glyph with no visible text |
| Persistence | One `UserDefaults` bool, `PlainIntroHapticsOff` (default false), through `TestIsolation.defaults`, beside `IntroGate`'s key. The same choice on onboarding, every update intro and Passport, and on every later showing | One remembered choice |
| Default | **On** | The owner's ask and the point of these screens; the glyph that stops it is in view from the first step, which meets the HIG's "Make haptics optional" |
| Signpost | `introHaptics.toggle` (event) | A user-visible interaction |

**Superseded 2026-12-05.** The table above was the haptic music's own glyph. Now the music's one
glyph controls it (`MusicToggle`, intro-sound "The music glyph"): the symbol is the speaker, the
VoiceOver label "Music", nothing is stored, and the only signpost is `introMusic.toggle`.
Placement, the hidden-never-dimmed rule and the fades are unchanged.

**Fit with "fewest settings"** (before 2026-12-05). The stored bool was a setting, narrowly: the owner asked for this
control, and it lives only on the screens it acts on (ui-reference: options live on the thing
they act on), not in Settings. It is the one exception to "haptics follow iOS", scoped to
decorative music haptics; every UI haptic still follows System Haptics with no switch of Plain's
(§4.5).

---

## 7. Performance and energy

| Item | Plan | Check |
|---|---|---|
| Before the first frame | Nothing: no engine, no score read, no glyph defaults read until the first step's view is built | `launchMs`, `searchFieldMs` in the sound lane's A/B, run with the companion on |
| Main thread | The facade only: a bool, an observer call, a message. Engine, patterns, scheduling: the actor's queue | No `intro.step` regression in the A/B; Time Profiler on the Duo shows no CoreHaptics frames on the main thread (P2) |
| Engine start | Async, on the first `started` | Logged; nothing waits (§3, late start) |
| Patterns | Under 100 events per scene life; one per scene change, stinger or rebuild, built when needed | Logged; target < 2 ms each |
| CPU while playing | One pattern scheduled per slide change; idle between. The engine stays started (idle) through a rest until the run ends | P4 |
| Energy | Duty under 20 % (estimate, §2.1); 40 s per scene at most; off in Low Power and when hot; engine released at the end | P4 measures it and sets the budget |
| End | Engine stopped and released ≤ 1.5 s after the run ended (the ending pluck is ≤ 0.97 s after the tap plus its decay) | P2 |
| Perf gate | `scripts/perf-gate.sh` on the Duo before the merge to `dev` | AGENTS.md |

Signposts (`PerfSignposts`): `introHaptics.start` (interval: engine start),
`introHaptics.segment` (event: kind, scene, variant, lead in ms), `introHaptics.duck` (event:
the UI haptic's kind, actor latency in ms), `introHaptics.drop` (event), `introHaptics.stop`
(interval: run ended to engine released), `introHaptics.toggle` (event).

---

## 8. Tests (simulator and `swift test`)

| What | How |
|---|---|
| Generator | For every scene: only bass/rhythm, as the scene's stems say; intensities ≤ caps; continuous ≤ 0.20 s; onsets ≥ 60 ms apart including the loop wrap; duty ≤ 20 %; thin ≤ 8 events; onset s = beats × 60 / tempo; golden AHAP files match; `CHHapticPattern(dictionary:)` accepts each (no engine needed) |
| Patterns | Scene entry at every eighth of the loop: full for the whole pattern, the same music ten minutes in; refreshed patterns keep the gap and the duty across swaps; suffix at every eighth; stinger merge at every eighth, including across the loop boundary; the 60 ms rule across swaps; cancelled rebuild |
| Rebuilds | A fake that keeps every submitted command (starts, stops, mutes) in order: every decision at every moment of a lead window gives one stop per old player at the new player's start, never a moved stop; two decisions inside one lead lose only the events inside it, logged; old revisions do nothing |
| Endings | `end(.fade)` with no one-shot pending stops at once; `end(.resolve)` then the ending's `oneShot` plays one pluck; no `oneShot` in 0.5 s ends; `.cut` during resolving retires the pluck |
| Rules | Every row of §2.7 and §3, alone and combined, in every phase (before engine, live, resolving, ended); stale generations (old run, old engine) do nothing; engine stop → one restart → second failure off; fatigue counting and its resets |
| Scheduling math | Beat → host → heard → engine time with a fake offset and latency; offset sampling picks the tightest pair; late events dropped |
| Mute | A new player is muted before its start when a duck or hold is active, including a stinger at its time 0 during a duck; ducks extend; holds stack (inactive + duck); unmuted only when no hold and the duck has passed |
| Observer | Installed when live, removed with its token; a stale removal leaves a newer observer; none after the run |
| Toggle | Default on; one choice across the three screens; persists across relaunch (isolated defaults); hidden when unavailable; kept during `passportHandle` and rest |
| UI | `-PlainShowIntro -PlainIntroHaptics fake`: the music glyph (`introMusicToggle`) says "Music" / "On", flips to "Off" (the feel stops with the sound), stays off on the next step, is On again after a relaunch (`IntroTests.testMusicGlyphTurnsMusicAndHapticsTogether`, `testMusicChoiceIsNotSaved`) |
| Layout | `scripts/matrix.sh --quick` for the intro's top row and the Passport header with the glyph (phones, SE, Duo outer and inner; iPad shows none) |

---

## 9. Duo proofs (unattended, lead-run)

With `scripts/proofs-duo.sh` (docs/research/messages-proofs.md). A UI test drives each journey on
the Duo with `-PlainShowIntro -PlainIntroHaptics live-log`; the app logs every command, engine
call, handler and segment, with times, to the result bundle. Conditions that cannot be flipped
unattended (Low Power, thermal) are injected by Debug arguments through the same rule inputs
(`-PlainIntroHapticsInject lowPower,serious`).

| # | Proof | Pass |
|---|---|---|
| P1 | The full intro, the update intro and Passport sign-up, each to its end | Engine starts; every pattern accepted; every segment started; 0 errors; 0 handler stops except ours |
| P2 | Threads and lifetime | No CoreHaptics call on the main thread (the log records the thread); engine released ≤ 1.5 s after every kind of end: Let's Go, Skip, Not Now, a link (`.cut`) |
| P3 | Scheduling | Every segment scheduled with ≥ 0 lead (the engine's `currentTime` at the call is before the target); 0 drops on a normal run; the offset, sampled every 20 s on one held slide (through its rest), moves < 1 ms over 60 s; duck latency (UI haptic to the level command on the actor) logged, p95 < 5 ms |
| P4 | Energy | Power Profiler (`xctrace`), 60 s on one held slide, companion on vs off, Low Power off: recorded; no thermal state change. The first run sets `introHapticsEnergy` in `perf/budgets.json`; later changes are gated against it |
| P5 | Stress | Background and return mid-step; Control Center over a step; 10 glyph taps in 2 s; Next tapped twice inside one eighth; injected Low Power on and off; a link mid-scene; a fold mid-step | Logged behavior equals §3's row for each; no errors |
| P6 | System settings (the lead flips each once before an unattended run) | With System Haptics off, and with Vibration off: logs engine start, errors, `isMutedForHaptics`. Records the facts; the plan does not depend on them |

What the logs cannot prove: the felt onset against the heard onset (speaker and Bluetooth). That
is the owner's, once, from a demo build: Silent on, then off; AirPods; a held slide; tapping fast
through the steps; Let's Go. Tuning changes only §5's numbers and §10's values.

---

## 10. FixedChoices (proposed)

Musical values (tempo, loop length, notes, scene stems) stay in `score.json`, owned by the
soundtrack. The companion's own decisions:

| Name | Value | Reason |
|---|---|---|
| `introHapticsEnabled` | true | The owner's ask |
| `introHapticsBass` | tap + tail 0.06 s (pickups 0.04 s) at 0.6 of the tap, intensity 0.75 + 0.25 × velocity, sharpness 0.25 to 0.55 over D2 to D3, decay 0.06 | A defined beat, not a swell; the contour follows the bass line (owner, on the Duo, 2026-12-05) |
| `introHapticsDownbeat` | intensity 1.0, sharpness +0.15 | The chord change on each bar's beat 1, felt as the bar |
| `introHapticsRhythm` | intensity 0.60 + 0.20 × velocity, sharpness 0.80 | Crisp, clearly not the bass |
| `introHapticsGuitarStrumBeats` | 0.1 beat | One tap a strum where the guitar's comping is the rhythm heard |
| `introHapticsStinger` | 0.90, sharpness 0.60 rising 0.10 a note | A rise that marks the change |
| `introHapticsEnding` | 0.20 s, 1.0, sharpness 0.10, decay 0.8 | One warm, full close on the chord |
| `introHapticsLoopIntensityCap` / `introHapticsPeakIntensity` | 0.95 / 1.0 | Strong and defined (owner, on the Duo, 2026-12-05); the downbeats, figures and ending use the full motor |
| `introHapticsMaxContinuous` | 0.20 s | A pluck, never a buzz |
| `introHapticsMaxDuty` | 20 % | Felt as music, not as a phone that keeps vibrating |
| `introHapticsMinimumGap` | = `hapticMinimumGap` (0.06 s) | Two touches this close read as one, as in the UI |
| `introHapticsPatternLength` / `introHapticsRefresh` | 40 s / 30 s | A held scene is felt as long as it plays (owner, 2026-12-05); a fresh pattern before each runs out |
| `introHapticsDuckHold` | 0.18 s | The UI haptic is felt alone; the music is back on its next note |
| `introHapticsEndingWait` | 0.5 s | How long resolving waits for the ending's `oneShot` before it ends |
| `introHapticsSyncTarget` | 0.02 s | The design target for felt vs heard (judged by the demo) |
| `introHapticsEngineRestarts` | 1 | One recovery per run; then the intro matters more |
| `introHapticsOffInLowPower` | true | The user asked the phone to save power |
| `introHapticsOffAtThermal` | `.serious` | Same, for a hot phone |
| `introHapticsFollowSilentSwitch` | false | iOS cannot tell an app the switch's state (QA1417); the companion plays along |

## 11. Strings

| String | Where | Note |
|---|---|---|
| "Haptic Music" | The glyph's VoiceOver label and Large Content Viewer title | Not "Music Haptics": that is Apple's system feature |
| "On", "Off" | The glyph's accessibility value | The system's words for a toggle |

No visible text, no toast, no hint, no first-time explanation: the feel is the explanation.

## 12. Open items

1. The symbol's usage restriction (§6: a one-minute check in the SF Symbols app before building).
2. The sound lane's answers to §4.4 items 2 to 4.
3. P6's facts (whether System Haptics or Vibration off silence Core Haptics). Nothing in the plan
   depends on them.

## 13. Plan reviews (Codex, read-only, adversarial)

| Round | Blocking | What changed |
|---|---|---|
| 1 | 7 | Rebased the contract on intro-sound revision 5 (`started`, `scene`, `oneShot`, `cancelled`, `ducked`, `stopped`); suffix patterns instead of `seek` before start; one owner for level and holds; one merge for the 60 ms rule across all sources; run and engine generations; bass plucks shortened to 0.12 s so the duty is under 20 %; proofs split into scheduling logs (device) and feel (owner); claims qualified |
| 2 | 3 | Direct `companion.end(mode)` beside `run.end(mode)`; fatigue by each onset's scene age; active and pending players with revisions |
| 3 | 2 | One player rebuilt from `now + lead`, submitted stops never moved; `isMuted` as the only level, set before a player starts, so no onset escapes a duck. Fixed in revision 4; the round limit (3) was reached, so these fixes were not reviewed again |

Also after round 3: the reusable update intro (`update-intro.md`, 1 to N slides) puts the glyph
before Skip; §6 follows it.

## As built (2026-12-04)

| Piece | Where |
|---|---|
| Notes to touches, the merge, the limits, AHAP | `Soundtrack/HapticScore.swift` |
| The decisions (pure) | `Soundtrack/HapticCompanionRules.swift` |
| The engine, on its own queue; the recorder | `Soundtrack/HapticCompanionPlayer.swift` |
| The main actor's face: `isAvailable`, `begin`, `end` | `Soundtrack/HapticCompanion.swift` |
| One run for sound and feel, the UI-haptic observer | `FeatureUI/Intro/IntroMusic.swift` (`IntroMusic.begin`, `IntroMusicRun`) |
| The glyph | The music's one glyph, `FeatureUI/Intro/MusicToggle.swift`; in the intro's top row (`IntroSteps.swift`) |
| `Haptic.observe` | `DesignSystem/Haptic.swift` |
| Values | `FixedChoices` `introHaptics…` |
| Tests | `SoundtrackTests/HapticScoreTests`, `HapticCompanionRulesTests`, `HapticCompanionTests`, golden AHAP in `Fixtures/haptics`; `DesignSystemTests/HapticTests`; `PlainUITests/Features/Launch/IntroTests` (`testHapticMusic…`) |

**For the update intros and Passport (not built yet).** Start the music with
`IntroMusic.begin(cue)` and keep the `IntroMusicRun`: `move(to:)` on a slide change,
`setSheetUp(_:)` around a sheet of Plain's, `end(.resolve | .fade | .cut)` from the exit taken.
That is the whole wiring: the companion, its ducking under UI haptics and its ending come with it.
Put `HapticMusicToggle(on: .sky)` immediately before Skip in the top row (`.paper` in a wide
layout's words column and in Passport's header, before the close control). It shows and hides
itself.

**Where the build differs from the plan above.**

1. **The symbol is restricted, and kept.** The SF Symbols catalog
   (`CoreGlyphs.bundle/symbol_restrictions.strings`) says of `apple.haptics.and.music.note` and
   its slash: "This symbol may not be modified and may only be used to refer to music based
   haptic feedback for software that is compatible with the Core Haptics API." That is this use
   exactly, so the build keeps it, unmodified (a tint only). The fallback named in §6
   (`iphone.radiowaves.left.and.right` / `iphone.slash`) is restricted as well ("may only be used
   to refer to Apple's iPhone") and fits less exactly. An owner pick.
2. **Bass pickups are shorter.** Notes held a beat or more get the longer tail (0.06 s); the
   pickups between get 0.04 s. Measured on the 16-bar score: 38 to 44 touches per 20 s (about 2 a
   second), about 10 % duty (it was under 18 % with the earlier 0.12 s swells).
3. **No touch while a pluck still sounds.** The merge keeps the 60 ms rule and also drops a touch
   that would start inside the pluck before it, so two never stack into something stronger than
   either (the "softer than UI haptics" rule would otherwise depend on luck).
4. **A pattern starts 25 ms from now, not on the next eighth.** Same events, exact to the touch;
   there is nothing to wait for.
5. **The glyph turned off keeps the engine idle** until the run ends; only the pattern stops. Ten
   taps on the glyph never start ten engines. The engine is not started at all when a run begins
   with the glyph off.
6. **The keyboard up is a hold of its own**, beside the `passportHandle` scene (which makes no
   touches at all, figures included, `FixedChoices.introHapticsQuietScenes`). One exception: the
   keyboard that rises as the intro ends (the search field's) does not mute the ending's pluck;
   nobody is typing on it yet.
7. **The notes are read by the companion itself**, on its queue, from the same `score.json` (the
   soundtrack's manifest reader does not decode notes). Only on a device with a Taptic Engine.
8. **The soundtrack's `ending` event is honored too**, so a presenter that forgot
   `companion.end` still ends cleanly; `IntroMusicRun.end` calls both on one line anyway.
9. **The glyph follows Skip's text size** (body, semibold) up to the largest plain size, then
   the Large Content Viewer shows it; §6 said a fixed 17 pt.
10. **Review fixes (Codex round 1).** The level never comes back in the middle of a pluck (it
    waits for the pluck to die, so the next thing felt is an onset). Touches handed over are
    remembered in host time for 20 s, so the 60 ms rule and the duty limit hold across pattern
    swaps and a change of the route's latency. Figures in a row over a full scene are kept
    whole and rhythm taps, then bass plucks, give way to stay under 20 %. A replaced pattern is
    still muted and stopped with the rest until its stop time. A run has a token: an older
    run's end never ends a newer run's feel, and a transport start that arrives after the run's
    end does nothing. An ending's pluck does not outlive the glyph turned off, Low Power or heat.
11. **Not run in this round:** the Duo proofs of §9 (this round was simulator only). The
    `-PlainIntroHaptics live-log` mode and `-PlainIntroHapticsInject lowPower,serious` are built
    for them; `introHapticsEnergy` has no budget yet.

**Measured (simulator, iPhone 17, Debug, 2026-12-04).** A/B against `messages`, three
interleaved rounds, medians of 5 iterations, on a shared test Mac (load average 5 to 32). The
intro rows run the soundtrack (output at zero) and, on this branch, the whole companion with a
recorder in place of the Taptic Engine, and the glyph.

| | `messages` (rounds 1 to 3) | this branch |
|---|---|---|
| No intro: `launch.firstFrame` | 659, 780, 609 ms | 597, 645, 629 ms |
| No intro: `launch` (search field ready) | 250, 378, 277 ms | 870, 276, 258 ms |
| Intro: first frame | 289, 434, 207 ms | 233, 270, 187 ms |
| Intro: `intro.splash` | 1124, 1128, 1123 ms | 1123, 1124, 1125 ms |
| Intro: `intro.step` (two step changes) | 793, 840, 806 ms | 808, 809, 819 ms |

No difference outside the noise. Round 1 of this branch's `launch` ran at a load average of 32
(its first two iterations took 1571 and 1897 ms, the last two 614 and 563); rounds 2 and 3 are
level with the base. The device gate at the merge is the real measure.

## Device check list (owner, at home)

Haptics do not play in the simulator, so everything felt is unproven until this is done once on
the phone. A Debug build, `-PlainShowIntro` (or a fresh install). About ten minutes. The numbers
to tune, if something is off, are all `introHaptics…` in `FixedChoices`.

**Feel**

- [ ] Silent on. First step: soft, round plucks, about one a beat. It reads as a bass line, not
      as a phone vibrating. Never a buzz.
- [ ] Next step: light, crisp taps join the plucks, and they are clearly lighter and different.
- [ ] Every touch is lighter than the tap when the mark lands on the splash. If any is as
      strong, lower `introHapticsLoopIntensityCap`.
- [ ] Tap Next: four small rising taps, once, just after the tap.
- [ ] Let's Go: the success haptic, then one warm pluck about a second later, then nothing.
      Skip: it just stops.
- [ ] Hold one step for two minutes: it plays on with the music, with no gap or doubled hit at
      the 30 s pattern swaps.

**Timing against the music**

- [ ] Silent off, speaker, volume up: each pluck lands on a bass note and each tap on the click
      of the cross-stick. Nothing flams (felt before or after it is heard).
- [ ] The same with AirPods in: still together. (Bluetooth is late by 100 ms or more; the
      companion follows the sound heard.)
- [ ] Tap Next five times fast: no pile-up, no buzz, and it is in time again within a beat.
- [ ] Swipe down Control Center over a step and back: it stops, then comes back in time.

**The glyph**

- [ ] It sits just before Skip, white, and is not there during the splash.
- [ ] Tap it: the feel stops at once and the glyph gets its slash. Tap again: back within a beat
      or two. Tapping it plays no haptic of its own.
- [ ] Off, then quit and open the intro again: still off.
- [ ] Low Power Mode on (Control Center): the glyph fades out and the feel stops. Off again:
      both come back.
- [ ] Music playing in another app before opening Plain: no glyph, no feel.
- [ ] VoiceOver on: no sound, the feel plays, and the glyph reads "Haptic Music, On, toggle
      button".
- [ ] The splash's tap, an icon tile's tick and Let's Go's success are each felt clearly, alone.

## Sources

- Apple: [CHHapticEngine](https://developer.apple.com/documentation/corehaptics/chhapticengine), [init(audioSession:)](https://developer.apple.com/documentation/corehaptics/chhapticengine/init(audiosession:)), [currentTime](https://developer.apple.com/documentation/corehaptics/chhapticengine/currenttime), [playsHapticsOnly](https://developer.apple.com/documentation/corehaptics/chhapticengine/playshapticsonly), [isAutoShutdownEnabled](https://developer.apple.com/documentation/corehaptics/chhapticengine/isautoshutdownenabled), [StoppedReason](https://developer.apple.com/documentation/corehaptics/chhapticengine/stoppedreason), [CHHapticEvent](https://developer.apple.com/documentation/corehaptics/chhapticevent), [duration](https://developer.apple.com/documentation/corehaptics/chhapticevent/duration), [CHHapticAdvancedPatternPlayer](https://developer.apple.com/documentation/corehaptics/chhapticadvancedpatternplayer), [CHHapticParameterCurve](https://developer.apple.com/documentation/corehaptics/chhapticparametercurve), [AHAP](https://developer.apple.com/documentation/corehaptics/representing-haptic-patterns-in-ahap-files), [MAMusicHapticsManager](https://developer.apple.com/documentation/mediaaccessibility/mamusichapticsmanager), [HIG: Playing haptics](https://developer.apple.com/design/human-interface-guidelines/playing-haptics), WWDC19 [223](https://developer.apple.com/videos/play/wwdc2019/223) and [520](https://developer.apple.com/videos/play/wwdc2019/520), WWDC21 [10278](https://developer.apple.com/videos/play/wwdc2021/10278), [Support 127222](https://support.apple.com/en-gb/127222) (Haptics in Silent Mode), Technical Q&A QA1417 (Ring/Silent switch), [iPhone User Guide: Touch (Vibration)](https://support.apple.com/en-asia/guide/iphone/touch-iph77bcdd132/13.0/ios).
- Patents: US 11726568 and US 12504821, "Haptics application programming interface".
- Press: MacRumors, Tom's Hardware, Notebookcheck on NO SPEAKER (Nov 2026).
- Plain: `docs/research/haptics.md`, `haptics-checklist.md`, `intro.md`, `messages-update-intro.md`, `ui-reference.md`, `state-rules.md`, and `intro-sound.md` (branch `msg-intro-sound`, revision 5).
