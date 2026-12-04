# Intro soundtrack

Status: plan, revision 1, 2026-12-04, branch `msg-intro-sound` (based on `messages`).

Owner, 2026-12-04: the onboarding intro, the Messages update intro and the Passport sign-up get
a premium background soundtrack: real instruments, soft jazz such as bossa nova, matched to the
screens' animations, and it holds musically while the user stays on a slide. "Research the most
performant, pleasant way to do something like this and implement it properly with proper checks."

## Bottom line

- **Music:** a slow bossa in D major, 96 BPM, one 8-bar loop of exactly 20 s, played by five
  sampled instruments: nylon guitar, upright bass, brushes and shaker, Rhodes, vibraphone.
- **Adaptive by layers.** The five stems play in sample sync for the whole intro. A slide is a mix
  of them (a *scene*). A slide change ramps the mix at once and lands a short vibraphone figure
  (a *stinger*) on the next eighth note, at most 0.31 s after the tap. The UI never waits.
- **Holds forever.** Every scene is the same seamless loop; a slide can stay up for an hour.
- **Ending:** Let's Go lands a resolving D6/9 chord with the dissolve. Skip and Not Now fade out.
- **No mute control.** The Silent switch and the volume buttons are the controls (`.ambient`).
- **Silent when it should be:** Silent switch, the user's own audio playing, VoiceOver, a call,
  Plain not active, headphones pulled, a page playing sound.
- **Cost:** about 1.8 MB of AAC in the app (budget 2 MB). Nothing runs before the first frame.
  The engine streams from disk (about 2 MB of memory) and is torn down when the intro ends.
- **Engine:** `AVAudioEngine` with one `AVAudioPlayerNode` per stem and one for stingers, in a
  new leaf module `Soundtrack`. No dependency.
- **Sources:** rendered offline with FluidSynth 2.6.3 from MuseScore_General.sf3 (MIT). Only the
  rendered clips ship. The soundfont's acknowledgements ship in Settings > About.

## 1. How adaptive music is done

| Technique | What it is | Fits here? |
|---|---|---|
| Horizontal re-sequencing | One mixed loop per section; a change waits for a bar or beat line, often with a transition clip | Partly. Waiting for a bar is 2.5 s at this tempo. Crossfading two unrelated mixes mid-bar sounds like a cut |
| Vertical layering | Stems in sync; sections are mixes of them | **Chosen.** A change can start at once, in any place, and is always in time and in key because the harmony never stops |
| Stingers | A short one-shot on a beat line over the change | **Chosen**, on the eighth-note grid |

Game audio middleware (Wwise, FMOD) offers both and recommends layering where a change must
answer at once, and re-sequencing where the music's form must change. Plain's rule is "motion
that answers at once" (`decisions.md`, 2026-11-28), so the music follows the same rule: the mix
starts to move on the tap and the stinger lands inside the step's own entrance (parts arrive
0.12 to 0.72 s after the tap, `IntroMotion`).

**A stinger that fits any bar.** The loop's chords are Dmaj9, Dmaj9, Em9, A13, F#m7, Bm9, Em9,
A13 (I, I, ii, V, iii, vi, ii, V; all diatonic). The notes A, C#, E, F# are a chord tone or a
soft extension of every one of them, so a figure built only from those four notes is in key at
any eighth note of the loop. No per-chord variants are needed.

### Apple's playback APIs

| API | Sync between clips | Looping | Verdict |
|---|---|---|---|
| `AVAudioPlayer` | `play(atTime:)` on `deviceCurrentTime`, close but not sample-exact; no shared clock between players | `numberOfLoops`, gapless only for PCM/ALAC and careful AAC | Aloud uses one for a fixed timeline. Not enough for stems plus beat-exact stingers |
| `AVAudioEngine` + `AVAudioPlayerNode` | All nodes render on one clock; `play(at:)` starts them on the same sample; `scheduleBuffer`/`scheduleSegment(at:)` is sample-exact in the player's timeline | Back-to-back scheduled segments play with no gap | **Chosen** |
| `AVQueuePlayer` / `AVPlayerLooper` | Not sample-exact | Yes | No |

### Buffers or streaming

| | Memory | CPU | Seam |
|---|---|---|---|
| Decode each stem to a PCM buffer, `.loops` | 5 x 7.7 MB (20 s, 48 kHz, stereo, float) = 38 MB | Lowest | Exact |
| **Stream each stem with `scheduleSegment`, two loop passes always queued** | About 2 MB | Five AAC decoders, well under 1% of a core, off the render thread | Exact: queued segments are contiguous |

Streaming is chosen: 38 MB for background music is not in keeping with Plain. A unit test renders
the real graph offline (`enableManualRenderingMode`) and checks the seam sample by sample.

### AAC and seams

AAC is a lapped transform: the first and last frames of a file decode without their neighbors,
so a loop cut exactly at the file's ends can tick. The fix used by game engines: each stem file
holds **0.5 s of the loop's end, the loop, then 0.5 s of its start**, and the engine plays only
the middle (`scheduleSegment(startingFrame:frameCount:)`). Both ends of the loop then decode with
their real neighbors. The check decodes the shipped file and tests the seam it will really play.

## 2. The music

| | Choice | Why |
|---|---|---|
| Key | D major | Sits in the nylon guitar's open, warm register; bright without being sharp |
| Tempo | 96 BPM, eighth-note bossa feel | Slow and unhurried, in the owner's 80 to 96 range. A beat is exactly 625 ms and 30 000 samples at 48 kHz, so every bar line is a whole millisecond, a whole sample and a whole FluidSynth block (64 samples): each loop pass renders identically, which makes the seam exact |
| Loop | 8 bars = 20.000 s = 960 000 samples | Long enough not to feel like a loop on one slide; a 4-bar loop is heard three times in 30 s |
| Feel | Straight eighths (bossa does not swing), timing humanized by a few ms and velocities varied, from a seeded generator, the same on every pass | Not a stock loop, and still periodic |

### Stems

| Stem | Instrument (GM program in MuseScore_General) | Part |
|---|---|---|
| `guitar` | Nylon guitar (24) | The bossa comping: thumb on the bass strings on 1 and 3, fingers on the two-bar partido alto rhythm, rootless four-note voicings with the 9th or 13th on top, small voice leading between chords |
| `bass` | Acoustic bass (32) | Root on 1, fifth on the "and" of 2 into 3, an approach note into each new chord |
| `brushes` | Brush kit (bank 128, 40) plus shaker | Shaker eighths with the offbeats softer, a brushed snare on the cross-stick rhythm, a quiet ride on 2 and 4. No kick |
| `rhodes` | Electric piano 1 (4) | Held shell voicings, one per bar, arriving just after the downbeat |
| `vibes` | Vibraphone (11) | The tune: a slow eight-bar line, mostly chord tones and long notes, rests in bars 4 and 8 so the loop breathes |

Polish, offline: high-pass on everything but the bass, a gentle presence dip on the guitar, one
shared plate-style reverb (Apple's `AVAudioUnitReverb`, low mix) rendered per stem so the stems
still sum to the mix. No bus compressor: the level is gentle and the peaks are checked instead.

### Scenes

The sun climbs a little on each step of the intro; the band grows with it.

| Cue | Surface | guitar | bass | brushes | rhodes | vibes | Reads as |
|---|---|---|---|---|---|---|---|
| `splash` | The mark assembles | in | | | | | One guitar, fading in over 1.2 s |
| `promise` | "The web, plainly." | in | in | | | | The dawn opens: the bass joins |
| `inside` | What's inside | in | in | in | | | It starts to move |
| `icon` | Pick your icon | in | in | in | in | | Color |
| `blocking` | The page, minus the junk | in | in | in | | in | The tune, over a clear band (the Rhodes steps out, as the clutter does) |
| `browseForMe` | Browse for Me | in | in | in | in | in | Everyone |
| `messages` | The Messages step, the update intro, Passport's offer | in | in | in | in | low | Warm, with the tune behind |
| `passportHandle` | Typing a handle | in | in | | low | | Thinner while the user types |
| `passportPrint` | The print | in | in | in | in | in | Everyone, for the stamp |
| `defaultBrowser` | Make Plain your default | in | in | in | in | in | Everyone |

Exact gains per scene come from the render script, which trims each scene so its loudness lands
in the target window (§4), and are written to the manifest. The engine reads them.

### One-shots

| Clip | Sound | When | Timing |
|---|---|---|---|
| `step-1`, `step-2`, `step-3` | Vibraphone with a quiet guitar harmonic: four notes of A, C#, E, F#, rising, each a different inversion | A scene change, in rotation | Next eighth note |
| `ending` | Guitar strum, bass D and vibraphone: D6/9, let ring 3.5 s | Let's Go, Done | Next eighth note, while the stems fade over the dissolve |
| `stamp` | One low soft vibraphone note (A) with a brushed tap | The Passport print's stamp | At once: one note is free of the grid, and the stamp must not wait |

A stinger is skipped when the last one began under two beats (1.25 s) earlier, so tapping Next
quickly gives a moving mix, not a pile of figures.

## 3. Music and motion

The music follows the UI. Nothing in `IntroMotion` or `Motion` changes, and no animation reads
the music's clock.

| Moment | Motion today | Music |
|---|---|---|
| Splash starts (`playSplash`) | The mark assembles, 1.12 s | `begin(.splash)`: the guitar fades in over 1.2 s. Starts when the engine is ready (about 0.1 to 0.2 s later); the splash never waits for it |
| First step (the dawn opens, 0.85 s spring) | `IntroMotion.dawn` | `move(to: .promise)`: mix ramps over 0.6 s, stinger on the next eighth |
| Next (exit 0.3 s, parts from 0.12 s, settled 0.72 s) | `IntroMotion.exit`, `.enter` | `move(to:)`: the ramp starts on the tap and ends as the parts settle; the stinger lands 0 to 0.31 s after the tap, inside the entrance |
| Fold, unfold, rotation | Parts rebuilt in place | Nothing: same scene |
| Let's Go (dissolve 0.5 s, `success` haptic) | `dissolve` | `end(.resolve)`: stems fade over 0.5 s, the ending chord lands on the next eighth and rings out over the search field. The engine is torn down when it has rung out |
| Skip, Not Now, Set as Default | Dissolve, no haptic | `end(.fade)`: 0.5 s fade, no chord, as the haptics rule (completion only) |
| Reduce Motion | 0.2 s crossfades | The same music: sound is not motion |

Why the eighth note and not the beat or the bar: the wait is at most 312 ms and 156 ms on
average, shorter than a step's entrance, so the figure always lands with the arriving parts. A
beat (625 ms) could land after they settle; a bar (2.5 s) would be a different moment.

## 4. Levels and size

| Check | Target |
|---|---|
| Integrated loudness of each scene's mix | -22 to -18 LUFS; the full band at about -19. Below system sounds and well below music apps (-14) |
| True peak of every scene mix, and of any scene plus any one-shot | Under -1 dBTP |
| Clipping | No sample at full scale in any shipped file |
| Loop seam, on the decoded shipped file | The step across the seam and the high-frequency energy around it are within the file's own normal range (no click) |
| Stem length | Exactly 960 000 frames between the pre-roll and post-roll |
| Size of everything shipped | 2 MB or less |

Format: AAC-LC in `.m4a`, 48 kHz. Stems 96 to 128 kbps stereo (bass may be mono); decided by
the size budget once rendered. Hardware decoding is not needed: five software AAC decoders cost
far less than 1% of a core.

## 5. Render pipeline

`scripts/make-soundtrack.swift` (run by hand when the music changes; never in the build):

1. Writes one MIDI file per stem and per one-shot from the score in the script (seeded
   humanization). The loop is written three times in a row.
2. Renders each with `fluidsynth -ni -F … -r 48000`, reverb and chorus off.
3. Polish with `AVAudioEngine` offline (EQ, reverb).
4. Cuts the middle pass with its 0.5 s pre-roll and post-roll on exact sample positions.
5. Measures each scene (ITU-R BS.1770 loudness, true peak), trims scene gains into the window.
6. Encodes with `afconvert` into `Packages/PlainKit/Sources/Soundtrack/Resources/Soundtrack/`.
7. Writes `score.json` beside the clips: the manifest (tempo, sample rate, loop start and
   length, stems, scenes and gains, one-shots) and **the note data** (see below).

`scripts/check-soundtrack.swift` decodes the shipped files and fails on any miss of §4. It runs
without the soundfont, so anyone can run it.

The soundfont is never committed. Temporary MIDI and WAV go to a temp folder and are removed.
Same inputs give the same MIDI; the audio is the same on the same FluidSynth and macOS versions.

### Note data for other consumers (lead, 2026-12-04)

A haptic companion for the Silent switch is planned in a later lane (Core Haptics on the same
clock). It needs the score, so `score.json` carries every event of every stem's loop and of
every one-shot: onset in beats (from the loop's or clip's start), instrument, MIDI pitch,
velocity (0 to 127) and duration in beats, after humanization, exactly as rendered. Haptic
patterns can then be generated from the same notes the ear hears.

## 6. The engine

A new leaf target `Soundtrack` (depends on `BrowserCore` for `FixedChoices` and on
`PerfSignposts`). It imports AVFAudio only. FeatureUI calls it; nothing below the UI does.

```swift
@MainActor public final class Soundtrack {
    public static let shared: Soundtrack
    public func prepare()                       // after the first frame: opens files off the main thread
    public func begin(_ cue: Cue, pageAudioPlaying: Bool = false)
    public func move(to cue: Cue)               // a slide change: mix ramp + stinger
    public func accent(_ accent: Accent)        // .stamp
    public func end(_ ending: Ending)           // .resolve, .fade
    public func pageAudioBegan()                // a page started to play sound: go silent

    public private(set) var audibility: Audibility   // observable, see below
    public var timeline: Timeline? { get }           // the shared clock, see below
    public func events() -> AsyncStream<Event>       // began, moved(cue, at beat), accent, ended
}
```

- **Three pieces.** `SoundtrackRules` (a pure state machine: events in, commands out; unit
  tested), `SoundtrackGraph` (the engine, nodes, loop scheduling and one-shot scheduling; used
  in real time and offline in tests) and `SoundtrackPlayer` (an actor on its own serial queue
  that owns the graph, the audio session and the fades). The main thread only sends messages.
- **Start.** `prepare()` opens the five files and decodes the one-shots (about 1 MB) on the
  actor's queue. `begin` sets the session, starts the engine, starts every node with one
  `play(at:)` time and ramps to the scene. All off the main thread.
- **Loop.** Each stem node always has two passes queued; a pass's completion queues the next.
- **Clock.** Every node starts on the same sample, so player time is the music's clock: the
  loop's position is `playerTime mod 960 000`. A one-shot is scheduled at a sample time on that
  clock: the next multiple of an eighth (15 000 samples) at least 30 ms ahead.
- **Ramps.** Stem volumes step every 16 ms on the actor's queue; the mixer smooths each step.
- **End.** After the fade or the ending's ring-out: nodes stopped, engine stopped and released,
  session deactivated with `notifyOthersOnDeactivation`, the previous category put back.

### The clock, for a second consumer (lead, 2026-12-04)

`Timeline` is a small `Sendable` value: the host time of beat 0, the tempo and the loop length.
From it anyone computes "which beat is it now" and "the host time of beat n". The stems are
started at a host time and one-shots are placed on the same grid, and `events()` reports every
transition with the beat it lands on. A `CHHapticAdvancedPatternPlayer` can therefore start its
pattern at `timeline.hostTime(ofBeat:)` and place its transients for a stinger at the reported
beat. The timeline is published even when the audio is silent, so haptics can play alone.

`Audibility` says why sound is or is not coming out: `.playing`, `.silent(reason)` with reasons
`voiceOver`, `otherAudio`, `inactive`, `interrupted`, `routeLost`, `pageAudio`, `failed`, and
`.off`. **The Silent switch has no public API**: with `.ambient` the system mutes the output and
tells the app nothing. So the engine takes it as an input, `Soundtrack.silentSwitchOn: Bool?`
(nil: unknown), set by whoever can measure it (the haptics lane's research decides how), and
reports `.silent(.silentSwitch)` when set. This lane does not detect it.

### Conditions

| Condition | Behavior | Why |
|---|---|---|
| Silent switch on | Silent (the system mutes `.ambient`) | The switch is the control |
| The user's audio is playing (`secondaryAudioShouldBeSilencedHint`) | Never starts; stops if it begins, returns if it ends | Never over their music; `.ambient` never interrupts or ducks it |
| VoiceOver running | Silent, at start and if it turns on | Speech must be clear; there is no mute to find |
| Call, Siri, alarm (interruption) | The system stops the engine. When it ends and Plain is active: starts again from bar 1 with the fade-in | A fresh phrase is the natural re-entry |
| Plain not active (system alert, Apple's sign-in sheet, Control Center, the app switcher) | Mix fades to nothing in 0.4 s, the engine keeps its place; fades back in 0.6 s on return | Music only while Plain is in front; a fold that briefly resigns loses nothing |
| Background | Engine torn down. On return: from bar 1, fade-in | No background audio |
| Headphones pulled (`oldDeviceUnavailable`) | Silent for the rest of this intro | Sound must not jump to the speaker |
| Route or format change otherwise | Engine rebuilt, fade-in | AVAudioEngine stops on a configuration change |
| A page is playing sound (update intro, Passport over a tab) | Never starts, and never touches the session | WebKit owns the session while media plays (`media-playback.md`) |
| The fold | Nothing | Same scene |
| Reduce Motion | Plays | Sound is not motion |
| Engine or session error | Silent, no retry | The intro matters more |
| UI tests (isolated runs) | Off. `-PlainSoundtrack silent` runs the whole engine with the output at zero | Test Macs and the owner's Mac must stay quiet |

### No mute control

Decided: none. Plain adds a control only when no default can be right (`AGENTS.md`). The Silent
switch silences it, the volume buttons set its level from the first note (an active `.ambient`
session), it fades in rather than starting at full level, and it ends with the intro. A mute
glyph would be one more thing on every slide for a sound that lasts under a minute, once.
Alternative for the owner: a small speaker glyph beside Skip.

### Fixed values (`FixedChoices`)

| Name | Value | Reason |
|---|---|---|
| `soundtrackEnabled` | true | The owner's ask |
| `soundtrackFadeIn` | 1.2 s | Never starts at full level; time to reach the volume buttons |
| `soundtrackSceneFade` | 0.6 s | Ends as a step's parts settle (0.72 s) |
| `soundtrackEndFade` | 0.5 s | The dissolve's length |
| `soundtrackDuckFade` / `soundtrackReturnFade` | 0.4 s / 0.6 s | Out faster than in |
| `soundtrackStingerGapBeats` | 2 | One figure per tap at most when tapping fast |
| `soundtrackSchedulingLead` | 30 ms | Three render cycles: a one-shot is never scheduled into the past |
| `soundtrackSilentUnderVoiceOver` | true | Above |

Musical values (tempo, loop length, gains) live in `score.json`, written with the clips, so the
code and the audio cannot disagree.

### Signposts

| Name | Kind | What |
|---|---|---|
| `soundtrack.start` | Interval | `begin` to the nodes started |
| `soundtrack.scene` | Event | The cue, and the stinger's delay in ms |
| `soundtrack.end` | Interval | `end` to the engine released |

## 7. Wiring

| Surface | Calls | Built |
|---|---|---|
| First-run intro | `prepare` when the first frame has committed; `begin(.splash)` in `playSplash`; `move(to:)` in `stepChanged`; `end(.resolve / .fade)` in `finished` | This lane |
| Update intro (`flavor: .messagesOnly`) | `begin(.messages, pageAudioPlaying:)` when its window shows; `move` to `.passportHandle`, `.passportPrint`; `accent(.stamp)`; `end` | Phase 1 of Messages |
| Passport sign-up from the chip | The same cues, only while signed out, ending when the sheet closes. Not on Passport when signed in | Phase 1 of Messages |

Journeys: a new user (the whole intro); a new user who skips (fade); an updater (the Messages
scene alone, once); someone with music playing (silence throughout); the Silent switch (silence);
VoiceOver (silence); the Duo folded and unfolded mid-step (unchanged music); iPad; a call during
the intro; leaving for Settings from the Browse for Me step and coming back (fade-in from bar 1).

## 8. Checks

| What | How |
|---|---|
| Audio | `scripts/check-soundtrack.swift`: §4, on the shipped files |
| Scheduler math | Unit tests: next eighth with the lead, loop position, the stinger gap, timeline round trips |
| State machine | Unit tests: every condition in §6 in and out, in each phase |
| Manifest | Unit test: every cue has a scene, every file exists and has the manifest's length |
| The real graph | Unit test, offline render: stems stay in sync over two loop passes, the seam equals the file's own samples, a one-shot lands on the asked sample |
| The intro, sound on and off | UI tests: the full path with `-PlainSoundtrack silent` (state reaches playing, then off) and with it off |
| Launch and intro timings | Simulator A/B against `messages`, 3 interleaved Release rounds: `launchMs`, `searchFieldMs`, `intro.splash`, `intro.step` |
| Memory | Footprint while a full scene plays against the same step with sound off |
| Looks the same | Captures of the intro's steps, before and after |
| The lead, on the Duo | Listening; Silent switch; music playing; a call; fold mid-step; the device perf gate |

## 9. Licenses

MuseScore_General.sf3 is MIT (FluidR3 by Frank Wen, FluidR3Mono by Michael Cowgill, adapted by
S. Christian Collins, with samples from Ethan Winer and Michael Schorsch). Its acknowledgements
must ship with derivatives: the rendered clips are derivatives, so the notice ships as
`Soundtrack/NOTICE.txt`, shown in Settings > About with the other notices. FluidSynth (LGPL) is a
render tool only and is not linked or shipped. Recorded in `docs/decisions.md`.
