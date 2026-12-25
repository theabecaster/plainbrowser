# Intro soundtrack

Status: built, 2026-12-04, branch `msg-intro-sound` (based on `messages`). Plan revision 5 passed three
Codex plan reviews; "As built" at the end lists what changed while building and the measured numbers.
**Redone 2026-12-05** (branch `intro-live-music`) after the owner heard it on the Duo: "too MIDI; I
want something more like live music." Same piece, key, tempo, scenes, one-shots and engine; now
played by a quartet of multisampled instruments in one room, 16 bars long. §11 has what changed
and the numbers; the sections above it are updated in place.

Owner, 2026-12-04: the onboarding intro, the Messages update intro and the Passport sign-up get
a premium background soundtrack: real instruments, soft jazz such as bossa nova, matched to the
screens' animations, and it holds musically while the user stays on a slide. "Research the most
performant, pleasant way to do something like this and implement it properly with proper checks."

## Bottom line

- **Music:** a slow bossa in D major, 96 BPM, one 16-bar loop (A A') of exactly 40 s, played by
  five multisampled instruments: nylon guitar, upright bass, brushes and shaker, Rhodes, vibraphone.
- **Played, not sequenced** (§11): measured bossa timing, a lag per player, a slow shared drift,
  pushed chords, no two-bar cell played twice the same way, one real room.
- **Adaptive by layers.** The five stems play in sample sync for the whole intro. A slide is a mix
  of them (a *scene*). A slide change ramps the mix at once and lands a short vibraphone figure
  (a *stinger*) on the next eighth note, at most about 0.34 s after the tap. The UI never waits.
- **Holds forever.** Every scene is the same seamless loop; a slide can stay up for an hour.
- **Ending:** Let's Go lands a resolving D6/9 chord with the dissolve. Skip and Not Now fade out.
- **One music glyph** before Skip: On by default, a toggle for the music and the haptic music
  together, held for the app's session and never saved. The ringer does not matter: `.playback`
  mixed with others, always (owner, 2026-12-05: "by default play unless user toggles it, and it
  shouldn't save its state on restart; this simplifies the music thing"; "The music glyph"
  below).
- **Silent when it should be:** the glyph Off, the user's own audio playing, a call, Plain not
  active, headphones pulled, a page playing sound.
- **Update intros of any length:** a five-rung ladder of scenes, picked from the slide count at
  run time; a new update intro needs no new render (§2).
- **Ready for haptics:** the score's notes ship as JSON beside the clips, and the engine
  publishes its clock and every transition, for a later Core Haptics companion (§5, §6).
- **Cost:** 3.1 MB of AAC in the app (budget 3.5 MB; owner, 2026-12-05). Nothing runs before the first frame.
  The engine streams from disk (about 10 MB while it plays, measured in §10) and is torn down when the intro ends.
- **Engine:** `AVAudioEngine` with one `AVAudioPlayerNode` per stem and one for stingers, in a
  new leaf module `Soundtrack`. No dependency.
- **Sources:** rendered offline with sfizz from free sample libraries (CC0, one CC BY; §9). Only
  the rendered clips ship. Credits are in Settings > About > Intro Music.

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
A13 (I, I, ii, V, iii, vi, ii, V; all diatonic). The notes E, F#, A, B are each a chord tone or the
9th, 11th or 13th of every one of them (C# is left out: over Em9 it sits a semitone under the
chord's D). A figure built only from those four notes is in key at any eighth
note of the loop. No per-chord variants are needed. Diatonic is not yet pleasant: the tune's
long notes are kept off the stinger's register, and the lead listens to every entry (§8).

### Apple's playback APIs

| API | Sync between clips | Looping | Verdict |
|---|---|---|---|
| `AVAudioPlayer` | `play(atTime:)` on `deviceCurrentTime`, close but not sample-exact; no shared clock between players | `numberOfLoops`, gapless only for PCM/ALAC and careful AAC | Aloud uses one for a fixed timeline. Not enough for stems plus beat-exact stingers |
| `AVAudioEngine` + `AVAudioPlayerNode` | All nodes render on one clock; `play(at:)` starts them on the same sample; `scheduleBuffer`/`scheduleSegment(at:)` is sample-exact in the player's timeline | Back-to-back scheduled segments play with no gap | **Chosen** |
| `AVQueuePlayer` / `AVPlayerLooper` | Not sample-exact | Yes | No |

### Buffers or streaming

| | Memory | CPU | Seam |
|---|---|---|---|
| Decode each stem to a PCM buffer, `.loops` | 5 x 15.4 MB (40 s, 48 kHz, stereo, float) = 77 MB | Lowest | Exact |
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
| Tempo | 96 BPM, eighth-note bossa feel | Slow and unhurried, in the owner's 80 to 96 range. A beat is exactly 625 ms and 30 000 samples at 48 kHz, so every bar line is a whole millisecond and a whole sample |
| Loop | 16 bars (A A') = 40.000 s = 1 920 000 samples | The eight chords twice, played differently the second time: a held slide hears the loop half as often (owner, 2026-12-05; it was 8 bars and 20 s) |
| Feel | Straight eighths (bossa does not swing). Timing and dynamics are a player's, not chance (§11), from a seeded generator, the same on every pass | Not a stock loop, and still periodic |

### Stems

| Stem | Instrument (library, §9) | Part |
|---|---|---|
| `guitar` | Nylon guitar (FreePats, with Shinyguitar's hand noises) | The bossa comping: thumb on the bass strings on 1 and 3 (the accent on 3), three fingers pinching rootless voicings with the 9th or 13th on top; every chord change lands an eighth early |
| `bass` | Upright bass, fingered (Sneakybass) | Root on 1, fifth on 3 (the accent); half notes in one bar, a dotted quarter and an eighth in the next; a step into each new chord; bars 8 and 16 walk |
| `brushes` | Brushed snare (Swirly Drums, close microphones) and small shaker (VCSL) | Shaker eighths, down on the beat and up off it; brush taps that answer the guitar; ghost taps; the other brush stirring the head all the time, leaning into 2 and 4. No kick |
| `rhodes` | Rhodes Mark I (jRhodes3d) | Short stabs, pushed an eighth early with the guitar, and an answer on the "and" of 2 |
| `vibes` | Vibraphone, soft mallets, motor off (VCSL) | The tune: a slow line of chord tones and long notes, rests in bars 4, 8, 12 and 16. The second eight bars turn it around |

Mix, offline: high-pass on everything, a gentle presence dip on the guitar; each player's first
reflections and **one real room** (a convolved impulse response, the same for every stem, so the
stems still sum to the mix); gentle glue (Apple's dynamics processor, 0.2 to 3 dB at the loudest
moment); a little saturation. Panned as a 1960s combo: guitar left of center, bass center,
brushes right, vibraphone left, Rhodes right.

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
| `messages` | Onboarding's Messages step, Passport's offer from the chip | in | in | in | in | low | Warm, with the tune behind (the same mix as `update-4`) |
| `passportHandle` | Typing a handle | in | in | | low | | Thinner while the user types |
| `passportPrint` | The print | in | in | in | in | in | Everyone, for the stamp |
| `defaultBrowser` | Make Plain your default | in | in | in | in | in | Everyone |

Exact gains per scene come from the render script, which trims each scene so its loudness lands
in the target window (§4), and are written to the manifest. The engine reads them.

### Update intros: any number of slides (owner, 2026-12-04)

The update intro becomes a reusable "what's new" screen: Messages today, later one for each
feature the owner picks, each with 1 to N slides, each shown once. The music must work for any
of them **with no new render**. Layers make that free: every slide plays the same loop, so
slides can come in any number and any order. Onboarding keeps its own fixed score (the table
above).

- **A ladder of five scenes**, `update-1` to `update-5`, from guitar and bass up to the whole
  band, each trimmed to the loudness window by the render script like any scene.
- **The slide count picks the rungs at run time.** `Cue.update(slide: i, of: n)` (i from 0) is
  rung `round(i / (n - 1) x 4)`: the first slide is always rung 1 and the last always rung 5,
  with the rungs between spread evenly. With more than five slides, neighbors share a rung (the
  stinger still marks the change). One slide (Messages today) plays rung 4: warm, the tune low.
- **Opening:** the fade-in on the first slide's scene. **Transitions:** the stingers, as in
  onboarding; going back a slide is the same call. **Ending:** `end(.resolve)` or `.fade`.
- **Within a slide** a feature may still use a named cue for a state of its own (Messages:
  `passportHandle`, `passportPrint`) and the `stamp` accent. A scene holds until the next
  `move`: leaving such a state, the caller moves back to the slide's own cue.

| Slides | Rungs played |
|---|---|
| 1 | 4 |
| 2 | 1, 5 |
| 3 | 1, 3, 5 |
| 4 | 1, 2, 4, 5 |
| 5 | 1, 2, 3, 4, 5 |
| 8 | 1, 2, 2, 3, 3, 4, 4, 5 |

| Rung | guitar | bass | brushes | rhodes | vibes |
|---|---|---|---|---|---|
| `update-1` | in | in | | | |
| `update-2` | in | in | in | | |
| `update-3` | in | in | in | in | |
| `update-4` | in | in | in | in | low |
| `update-5` | in | in | in | in | in |

The pure function that maps (slide, count) to a rung is unit tested for every count from 1 to 12.

### One-shots

| Clip | Sound | When | Timing |
|---|---|---|---|
| `step-1`, `step-2`, `step-3` | Vibraphone with a quiet guitar harmonic: four notes of E, F#, A, B, rising, each a different inversion | A scene change, in rotation | Next eighth note |
| `ending` | One beat of pickup (bass D, three vibraphone notes), then a guitar strum and vibraphone on D6/9, let ring 3.5 s | Let's Go, Done | Next eighth note, while the stems fade over 0.7 s |
| `stamp` | One low soft vibraphone note (A) with a brushed tap, on its own voice | The Passport print's stamp | At once: one note is free of the grid, and the stamp must not wait |

A stinger is skipped when the last one began under two beats (1.25 s) earlier, so tapping Next
quickly gives a moving mix, not a pile of figures. Stingers alternate between two voices, and the
stamp and the ending each have their own, so no clip cuts another's ring (§6).

## 3. Music and motion

The music follows the UI. Nothing in `IntroMotion` or `Motion` changes, and no animation reads
the music's clock.

| Moment | Motion today | Music |
|---|---|---|
| Splash starts (`playSplash`; `openSheet` on a first run with the launch splash, whose mark goes on) | The mark assembles, 1.12 s, or the icon's paper opens | `begin(.splash)`: the guitar fades in over 1.2 s. Starts when the engine is ready (about 0.1 to 0.2 s later); the splash never waits for it |
| First step (the dawn opens, 0.85 s spring) | `IntroMotion.dawn` | `move(to: .promise)`: mix ramps over 0.6 s, stinger on the next eighth |
| Next (exit 0.3 s, parts from 0.12 s, settled 0.72 s) | `IntroMotion.exit`, `.enter` | `move(to:)`: the ramp starts on the tap and ends as the parts settle; the stinger lands 0.02 to 0.34 s after the tap, inside the entrance |
| Fold, unfold, rotation | Parts rebuilt in place | Nothing: same scene |
| Let's Go (dissolve 0.5 s, `success` haptic) | `dissolve` | `end(.resolve)` on the tap: stems fade over 0.7 s (the lift plus the dissolve), the ending starts on the next eighth and rings out over the search field. The engine is torn down when it has rung out |
| Skip, Not Now, Set as Default | Dissolve, no haptic | `end(.fade)`: 0.7 s fade, no chord, as the haptics rule (completion only) |
| Reduce Motion | 0.2 s crossfades | The same music: sound is not motion |

Why the eighth note and not the beat or the bar: the wait is at most about 340 ms and 170 ms on
average, shorter than a step's entrance, so the figure always lands with the arriving parts. A
beat (625 ms) could land after they settle; a bar (2.5 s) would be a different moment.

## 4. Levels and size

| Check | Target |
|---|---|
| Integrated loudness of each scene's mix | -22 to -18 LUFS; the full band at about -19. Below system sounds and well below music apps (-14) |
| True peak of every scene mix, and of any scene plus any one-shot | Under -1 dBTP |
| Clipping | No sample at full scale in any shipped file |
| Loop seam, on the decoded shipped file | The step across the seam and the high-frequency energy around it are within the file's own normal range (no click) |
| Stem length | Exactly 1 920 000 frames between the pre-roll and post-roll |
| Size of everything shipped | 3.5 MB or less (owner, 2026-12-05; it was 2 MB with the 8-bar loop) |

Format: AAC-LC in `.m4a`, 48 kHz. Stems 96 to 128 kbps stereo (bass may be mono); decided by
the size budget once rendered. Hardware decoding is not needed: five software AAC decoders cost
far less than 1% of a core.

## 5. Render pipeline

`scripts/soundtrack-samples.sh DIR` fetches the sample libraries and builds sfizz (about 2.5 GB,
on a test Mac, deleted afterwards). `scripts/make-soundtrack.sh --samples DIR` (run by hand when
the music changes; never in the build) then:

1. Plays the score in the script: every note gets its place (§11) and its velocity, seeded.
2. Turns every note into one sample to play: which recording, how far retuned, how bright, how
   far into its attack. All of it is drawn from the seed in the script; nothing is left to the
   sampler's own chance.
3. Writes SFZ files (one region per different sound, a voice per guitar string and for the bass)
   and MIDI files, and renders them with `sfizz_render`. The loop is rendered three times in a row.
4. EQ (Apple's, offline), the player's first reflections, the room (an FFT convolution with vDSP),
   glue (Apple's dynamics processor), saturation.
5. Cuts the middle pass with its 0.5 s pre-roll and post-roll on exact sample positions.
6. Measures each scene (ITU-R BS.1770 loudness, true peak), trims scene gains into the window.
7. Encodes with `afconvert` into `Packages/PlainKit/Sources/Soundtrack/Resources/Soundtrack/`.
8. Writes `score.json` beside the clips: the manifest (tempo, sample rate, loop start and
   length, stems, scenes and gains, one-shots) and **the note data** (see below).

`scripts/check-soundtrack.sh` decodes the shipped files and fails on any miss of §4. It runs
without the samples, so anyone can run it. `scripts/soundtrack-guitarset.py` prints the timing
measurements the guitar is played by (§11).

No sample library is committed. Temporary SFZ, MIDI and WAV go to a temp folder and are removed.
Same inputs give the same notes and the same choice of samples; the audio is the same on the
same sfizz and macOS versions.

### Note data for other consumers (lead, 2026-12-04)

A haptic companion for the Silent switch is planned in a later lane (Core Haptics on the same
clock). It needs the score, so `score.json` carries every event of every stem's loop and of
every one-shot: onset in beats (from the loop's or clip's start), instrument, MIDI pitch,
velocity (0 to 127) and duration in beats, as played (after the timing of §11), exactly as rendered. The
players' noises (a damped string, a hand moving) are rendered but are not notes, and are not in it. Haptic
patterns can then be generated from the same notes the ear hears.

## 6. The engine

A new leaf target `Soundtrack` (depends on `BrowserCore` for `FixedChoices` and on
`PerfSignposts`). It imports AVFAudio only. FeatureUI calls it; nothing below the UI does.

```swift
@MainActor @Observable public final class Soundtrack {
    public static let shared: Soundtrack
    public func prepare()                        // after the first frame; opens files off the main thread
    public func begin(_ cue: SoundtrackCue, pageAudioPlaying: Bool = false) -> SoundtrackRun
    public func pageAudioBegan()                 // any tab in any window became audible: hand the session over
    public private(set) var audibility: SoundtrackAudibility
    public func events() -> AsyncStream<SoundtrackEvent>
}
@MainActor public final class SoundtrackRun {    // one presentation's music
    public func move(to cue: SoundtrackCue)      // a slide change: mix ramp + stinger. .update(slide:of:) for update intros
    public func accent(_ accent: SoundtrackAccent)   // .stamp
    public func end(_ ending: SoundtrackEnding)  // .resolve, .fade, .cut
}
```

### Ownership and lifetime

- **A run is one presentation's music** (the intro, the update slice, one Passport sign-up).
  `begin` returns it; the presenting view controller keeps it and calls `end` once from the
  exit the user or the system took: finish, skip or the sheet closing (`.resolve` or `.fade`), a
  link's `dismissForCommand` or scene disconnection (`.cut`).
  `.cut` is for a command or a disconnection: silent within 60 ms, no ending.
- **The ring-out belongs to `Soundtrack`, not to the screen.** After `end(.resolve)` or
  `end(.fade)` the run is *ending*: the player finishes the fade or the ending's ring and tears
  down by itself, whether or not the `Run` or its window still exist. An ordinary window teardown
  or `deinit` calls nothing, so the ending is never cut 0.72 s in. `end` only escalates: on an
  ending run, `.cut` (a link arriving, the scene disconnecting, a new `begin`) silences it at
  once; `.resolve` or `.fade` again do nothing. A `Run` released without any `end` is cut.
- **Generations.** Every `begin` takes the next generation number. Everything asynchronous
  carries it and returns at once when it is stale: preparation, the engine start, loop refills
  (a stopped node also calls its completions), ramps, one-shot scheduling, system notifications
  and teardown. A `Run` whose generation is not current does nothing. A new `begin` while an old
  run is ringing out cuts the old one first; the old run's teardown can never stop the new one.
- **Terminal states.** After `end`, a run never sounds again: an interruption ending, a return
  to the foreground or a late preparation finds the generation ended and does nothing.

### The audio session

- Category `.playback` with `.mixWithOthers`, mode default, set before the engine starts:
  heard whether the ringer is on or off, mixed with the user's audio, never interrupting or
  ducking it (owner, 2026-12-05). Starting the engine activates the session. Until 2026-12-05
  the default was `.ambient` (the Silent switch muted it) with a glyph that moved the category to
  `.playback`; the category never changes now.
- **Plain never deactivates the session and never puts a category back.** An idle mixed
  session interrupts nobody, so there is nothing to give back, and stale cleanup can then never
  undo a session WebKit took in the meantime. WebKit sets `.playback` itself when a page plays
  (`media-playback.md`); dictation sets its own, and puts back what it found once it ends and its
  session is inactive (`FieldDictation.SessionLoan`): left on record, every later run of the launch
  took the session for someone else's and stayed silent.
- **Handing over to a page.** `begin(pageAudioPlaying: true)` never touches the session or the
  engine. `pageAudioBegan()` (the shell calls it when any tab in any window becomes audible, also
  during preparation or the ending's ring-out) cuts the run and marks it handed over: it changes
  nothing until no page sounds (`PageAudio.isSounding`, asked every 2 s), then the music comes
  back with its fade-in (2026-12-24; it was for good before). As a second guard, before the engine is started or restarted the category is
  read: if it is no longer Plain's mixed `.playback` (a page's `.playback` does not mix), someone
  else owns the session and the run goes silent, until the same question says it is free.

### Pieces

- `SoundtrackRules`: a pure state machine. Events in (begin, move, accent, end, every condition
  below), commands out (start, ramp, schedule, stop). Unit tested.
- `SoundtrackGraph`: the engine, the nodes, loop and one-shot scheduling, gains. Not `Sendable`;
  it knows nothing about time of day. Used by the player in real time and by tests offline.
- `SoundtrackPlayer`: an actor whose executor is its own `DispatchSerialQueue` (a custom
  `unownedExecutor`), so blocking audio calls never run on the main thread or the shared pool,
  and commands run in the order sent. It owns the graph and the session. Only `Sendable` values
  cross: commands in, `Audibility`, `Timeline` and events out.
- `Soundtrack` and `Run`: the main-actor face. They only send messages.

### The graph

- Nine player nodes into the main mixer: five stems and four one-shot voices. Every connection
  uses the files' format (48 kHz, stereo, float); the mixer converts to the hardware's rate.
- **One epoch.** All nine nodes are started with the same `play(at:)` host time (offline: all
  before the first render). Their player times are then one clock, in 48 kHz samples: the
  *music clock*. Three clocks are kept apart in the code: player time (the music clock), node
  time (the engine's, in hardware samples; only used to read "now") and file frames (the stem
  file's own, offset by the pre-roll).
- **Loop.** Each stem node gets `scheduleSegment(file, startingFrame: preRoll, frameCount:
  1 920 000, at: nil, completionCallbackType: .dataConsumed)`. Two passes are queued at the start;
  each completion (checked against the generation) queues one more, so one to two passes (40 to
  80 s) are always ahead.
- **One-shots.** Decoded once to PCM buffers. Scheduled with `scheduleBuffer(at:)` at a
  player-time sample: the next multiple of an eighth (15 000 samples) that is at least the lead
  ahead of now. The lead is two I/O buffers plus 10 ms, read from the running configuration
  (about 20 to 30 ms). So a stinger starts at most an eighth plus the lead (about 0.34 s) after
  the tap, plus the route's output latency, which also delays everything else heard.
- **Voices.** Four: two for stingers (alternating), one for `stamp`, one for `ending`. A stinger
  clip is 2.5 s at most and the gap rule keeps starts 1.25 s apart, so at most two ring at once
  and two voices always suffice. The stamp and the ending each have their own, so Done right
  after the stamp neither waits nor cuts. `end` clears pending and ringing stingers (those
  voices ramp out in 60 ms) before the ending is scheduled.
- **Ramps.** A ramp is a value (from, to, start, duration, smoothstep). While any ramp runs, a
  timer on the player's queue sets node volumes every 5 ms; a new target starts from the current
  value. The shortest musical ramp is 0.4 s (80 steps, each under 2% of full level); the cut is
  60 ms (12 steps), where a faint edge is acceptable because the sound is being removed for a
  link. Offline, the test steps the same ramp values between 5 ms render chunks, so the shape is
  tested without wall time. **Criterion:** a 0.4 s ramp on a steady 1 kHz tone, against the same
  tone multiplied by the ideal smooth ramp: the RMS of the difference over the ramp's 0.4 s is at least 40 dB under the RMS of the
  full-level tone. If the mixer's
  own smoothing does not meet it, the steps go to every render chunk (2.5 ms) before any other
  change.
- **End.** After the fade or the ending's ring-out: nodes stopped, engine stopped and released,
  files closed. The session is left alone (above).

### The clock, for a second consumer (lead, 2026-12-04; `intro-haptics.md` §4.4)

A haptic companion (Core Haptics, the next lane) follows the same music. What it gets:

- **A transport is the clock, with or without sound.** While a run is live and in front, the
  clock runs. With the glyph Off from the start, after an engine or file failure and after
  headphones are pulled it runs **with no audio engine** (`hasAudio: false`): the same `started`, `scene`, `oneShot`
  and `stopped` events, stingers chosen as if they sounded, so a follower keeps its accents.
  With the user's own audio or a page's audio there is no transport at all.
- **`SoundtrackTimeline`**, a `Sendable` value in `started`: `generation`, the host time of beat
  0 (mach ticks), tempo, loop length in beats, the route's output latency, `hasAudio`. It
  converts beat to host time and back. **Beat times are render times**, before output latency:
  a follower that wants to land with the sound heard adds `outputLatency`.
- **`SoundtrackEvent`s**, in order, each with the generation: `started(timeline)`,
  `scene(scene, atBeat)`, `oneShot(id, clip, atBeat, hostTime)`, `cancelled(ids)` (one-shots
  cleared before or while they sound), `ducked(Bool)`, `latency(seconds)` (a new route changed
  the output latency without restarting the engine; a route that restarts it gives `stopped`
  then a new `started` with the new latency), `ending(mode)` (an ending was accepted) and
  `stopped(reason)`. `scene` and `oneShot` are sent as soon as their beat is chosen, at least
  the scheduling lead (two I/O buffers plus 10 ms, about 20 to 30 ms) before it. A suppressed
  stinger sends only `scene`. Every restart is `stopped` then a new `started` from bar 1 with a
  new generation, so a follower never extrapolates across a gap.
- **Clock conversion is the follower's job.** Core Haptics has its own clock
  (`CHHapticEngine.currentTime`, seconds). The follower samples it together with the host clock
  to get an offset, converts host times through it, and takes a new offset whenever either
  engine restarts.
- **`SoundtrackAudibility`**: `.playing`, `.silent(reason)` (`muted`, `otherAudio`,
  `inactive`, `interrupted`, `routeLost`, `pageAudio`, `failed`) or `.off`. `muted` is the glyph
  Off.
- **The Silent switch is not in it.** `.playback` is heard whatever the switch says, and iOS
  has no supported API that reads it (`AVAudioSession.isOutputMuted`, iOS 26, is the app's own
  mute). The music glyph's choice is an input (`SoundtrackMusic`).
- **`score.json`** (§5) has `"version": 1`; for every stem and one-shot, each note's onset and
  length in beats (exact MIDI ticks) and in samples, instrument, MIDI pitch, velocity, and for
  the kit the piece's stable name (`shaker`, `sideStick` for the tap that answers the guitar,
  `brushGhost`, `brushSwirl`, `brushTap`); `wraps: true` on a note that rings past the loop's end; each one-shot's
  `accentBeats` (the ending's chord lands 1 beat into its clip); and each scene's gains.

### Conditions

Every condition is an input to `SoundtrackRules`. The engine runs only when the run is live and
none of the stopping conditions holds; each time one clears, **all** of them are read again.

| Condition | Behavior | Why |
|---|---|---|
| Silent switch (ringer off) | Heard: `.playback` ignores it | Owner, 2026-12-05: the ringer does not matter; the glyph is the control |
| The glyph Off | At `begin`: no sound and no feel, the clock runs alone (a live run: the glyph stays). Mid-run: the sound fades out over 1.2 s on the same clock (the engine keeps running, so the clock is unbroken), the haptic music fading with it. The session is not touched | The user's choice |
| The glyph On | Mid-run with sound: the sound fades back in over 1.6 s. Mid-run with the clock alone (began Off): the sound starts from bar 1 with the fade-in, a new transport (`stopped(.music)`, then `started`) | The user's choice |
| Other audio at `begin` (`isOtherAudioPlaying`) | Silent while it plays; the glyph hides. Asked again every 2 s (one property read) and on a return to the front; when it stops, the music comes back with the fade-in and the glyph returns | Never over their music, and always back (owner, 2026-12-05) |
| Other audio begins mid-run (`silenceSecondaryAudioHintNotification`, begin) | Believed only if `isOtherAudioPlaying` says another app plays, and never within 1 s of Plain's own audio change (its engine, the haptic engine): then only a reason to ask again after that second. Fades out over 0.8 s; back as above. The hint's end asks at once. **Limit:** the hint is only sent for audio that does not mix; mixable audio from another app is not reported, and the two mix, as `.ambient` is meant to | The owner's Duo, 2026-12-05: Plain's own change was taken as other audio and the run stayed silent with both glyphs gone. "Its end is not waited for" was the old rule; it left no way back |
| VoiceOver running | Heard, as for everyone; the glyph ("Music, On") is the first control in the top row's trailing end. Until 2026-12-05 Automatic was silent under VoiceOver; with Automatic gone that rule went with it. While VoiceOver runs the music plays about 8 dB lower (`soundtrackVoiceOverLevel`), moving there or back over 0.8 s when VoiceOver is turned on or off, so speech stays on top; the haptics are unchanged | Owner, 2026-12-05: plays unless the user turns it off |
| Session became inactive (`didBecomeInactiveNotification`; a call, Siri, an alarm) | The run stops (iOS has already silenced it). On `resumptionRecommendationNotification` with `shouldResume`, or when Plain is active or in front again (a notice that never came cannot strand the run): from bar 1 with the fade-in. In front all the while without that notice, it stays silent: an activation that works proves nothing, since iOS allows it during a call. A call says itself when it is over: next row | iOS 27's lifecycle; the owner's Duo, 2026-12-05: after a lock nothing came back |
| A call is going on (`CallWatch`: CallKit's `CXCallObserver`, which needs no permission and says only that there is a call; ringing, dialled, talking or held) | Silent until the last call ends, also with Plain in front and for a run that begins meanwhile; then from bar 1 with the fade-in, whether or not iOS reports the interruption's end | Plain can be active again with the call still going |
| Plain not active (a system alert, Apple's sign-in sheet, Control Center, the app switcher, a lock, a fold if the system makes it one) | The mix fades to nothing over 0.5 s from `willResignActive` (iOS may suspend Plain first; fine) and the engine keeps its place; back over 1.6 s on return | Music only while Plain is in front; nothing is lost |
| A link or a page takes over (a command arrived, the scene ended the run) | Fades out over 0.3 s | A fade, never a click |
| Headphones pulled | Cut at once (60 ms) | The sound must never reach the speaker |
| Background | Engine torn down. On return, if every condition allows: from bar 1, fade-in | No background audio |
| Headphones pulled (`oldDeviceUnavailable`) | Silent until another output than the phone's own speaker comes (`newDeviceAvailable`) and neither other audio nor a page sounds, then from bar 1; the clock runs alone meanwhile | Sound must not jump to the speaker |
| `AVAudioEngineConfigurationChange` (another route or rate) | Engine rebuilt, from bar 1, fade-in | The engine stops itself on a change |
| Media services reset | As an engine error | The service is back in a second or two |
| The engine stopped without a word (looked at every 2 s from its start) | As an engine error | A silence with "playing" on it had no way back |
| A page is playing sound | "Handing over to a page", above | WebKit owns the session |
| A fold, a rotation, Reduce Motion | Nothing | Not a scene change; sound is not motion |
| Engine or file error | Silent; tried again every 2 s, `soundtrackFailureRetries` (3) times a run; the clock runs alone meanwhile | A passing failure must not silence the run for good (2026-12-24); a broken file does |
| UI tests (isolated runs) | Off. `-PlainSoundtrack silent` runs the whole engine with the main mixer at zero | Test Macs and the owner's Mac stay quiet |

### The music glyph

Owner, 2026-12-05 (replacing the same day's three-choice glyph, its haptics twin and Settings >
Music): "by default play unless user toggles it, and it shouldn't save its state on restart;
this simplifies the music thing", and "music and haptics mute should be one button, not two
separate controls."

- **One glyph, two states.** `MusicToggle` (`speaker.wave.2` On, `speaker.slash` Off),
  immediately before Skip (trailing where there is no Skip) and before Passport's close control,
  on the top row's spacing rules (12 pt gaps, targets reaching `IntroLayout.targetOutset` past
  the drawn symbol). The same glyph on onboarding, every update intro and Passport sign-up
  reached from one.
- **The music and the haptic music together.** Off fades both out over `soundtrackMuteFade`
  (1.2 s), the haptics on the music's envelope, then the pattern stops; On fades both in over
  `soundtrackFadeIn` (1.6 s). `HapticCompanion` follows `Soundtrack.music`; it has no choice of
  its own. With no Taptic Engine (an iPad) the glyph is the music's alone.
- **On at every launch, never saved.** `Soundtrack.music` lives in memory for the app's session:
  an intro, an update intro and Passport in the same session share it; the next launch starts
  On. The keys earlier builds saved (`PlainIntroMusic`, `PlainIntroHapticsOff`) are deleted the
  first time the soundtrack is made (`Soundtrack.retiredKeys`).
- **VoiceOver:** label "Music", value "On" or "Off", a toggle. No hint: the value says it all.
  The Large Content Viewer shows it past the largest text size.
- **Motion:** the symbol's replace effect on `Motion.quick` (a crossfade under Reduce Motion).
  The glyph comes and goes in a short fade and never moves Skip. No tap haptic: the music and
  its feel changing are the answer.
- **Mid-intro:** a run that began Off has no engine, so On starts the sound from bar 1 with the
  fade-in; the clock (and the haptic music on it) runs either way.
- **Never hidden for a choice:** Off shows Off, and one tap brings it back. Hidden only while it
  changes nothing heard or felt: another app's audio (asked every 2 s) or a page's sound
  (`Soundtrack.canChooseMusic` or `HapticCompanion.isAvailable`). Hidden, never dimmed.
Decided by the owner on the Duo, 2026-12-05, over this lane's first answer (no control: the
Silent switch and the volume buttons): someone on Silent should be able to tap to hear the
music, and someone with sound to tap to mute it. `MusicToggle`, beside the haptics glyph through
`IntroMusicGlyphs` (sound, haptics, then Skip), on the same size, color and placement rules.

- **Three choices.** Automatic (the default, today's behavior: `.ambient`, the Silent switch
  decides), Off (never heard), On (`.playback` with `.mixWithOthers`: heard even on Silent, still
  mixed with the user's audio and silent under it, as before).
- **One saved choice** (`FixedChoices.soundtrackMusicKey`), on disk across restarts: every
  glyph (onboarding, the update intros and Passport's sign-up from an intro; the lobby music was
  withdrawn on 2026-12-05) and
  Settings > Music > Sound change the same value. The owner briefly chose glyphs local to the
  screen showing (2026-12-05) and reversed it the same day ("too complicated"); that rule is
  dropped.
- **Two looks, one cycle.** iOS gives apps no Silent switch API, so the glyph cannot show what
  is heard. Automatic shows as sound (`speaker.wave.2`): it plays wherever the phone is not on
  Silent. The first tap goes to Off (`speaker.slash`), the next to On (`speaker.wave.2`), then
  Off again. Automatic never comes back. Every tap changes the glyph, so no tap looks
  unanswered: whoever hears the music mutes it with one tap; whoever is on Silent sees Off and
  taps once more to hear it. The other order (Automatic to On first) would give the person who
  hears the music a first tap that changes nothing they can see or hear.
- **VoiceOver:** label "Music", value "Automatic", "On" or "Off"; a button (three states, not a
  toggle). Hints tell the two alike-looking states apart: "Follows Silent Mode" (Automatic),
  "Plays even in Silent Mode" (On). No on-screen toast: the symbol's change is the answer
  (design review, 2026-12-05). The Large Content Viewer shows it past the largest text size.
- **Motion and haptic:** the symbol's replace effect on `Motion.quick` (a crossfade under Reduce
  Motion); the selection tick on each tap (on Silent the first tap changes nothing heard). The
  glyph comes and goes in a short fade and never moves Skip.
- **Mid-intro:** Off fades out over `soundtrackMuteFade` (1.2 s) and On fades in over
  `soundtrackFadeIn` (1.6 s), the engine and the clock running on; a run that began Off has no
  engine, so On starts the sound from bar 1 with the fade-in. The haptic music follows the
  music's clock either way: the sound's level is not the feel's.
- **Never hidden for a choice:** Off shows Off, and one tap brings it back. Hidden only for an
  outside cause, and back when it ends: another app's audio playing (asked every 2 s), a page's
  sound, a failed engine, headphones pulled (`Soundtrack.canChooseMusic`). Hidden, never dimmed.

### Fades (owner, 2026-12-05: "longer than expected, not so long it seems gone")

Every user-caused or recoverable change is a fade on an equal-power curve (a sine in: clearly
there within 0.2 s; a cosine out: gentle at first, gone at the end). Scene moves keep their
smoothstep. The haptic music follows each fade by intensity (intro-haptics.md, "Envelopes").

| Change | Fade | `FixedChoices` |
|---|---|---|
| The first start, unmute, a return to the front, a call ended, another app's audio ended | In, 1.6 s, from the first rendered sample | `soundtrackFadeIn`, `soundtrackReturnFade` |
| Mute (the glyph) | Out, 1.2 s, the haptic music with it | `soundtrackMuteFade` |
| Another app's audio began | Out, 0.8 s | `soundtrackOtherAudioFade` |
| Plain resigns (a lock, Control Center, the app switcher) | Out, 0.5 s | `soundtrackDuckFade` |
| A link or a page takes over | Out, 0.3 s | `soundtrackTakeoverFade` |
| A call or Siri | None: iOS has silenced it | — |
| Headphones pulled | Cut, 60 ms | `soundtrackCutFade` |

**Warm-up hidden in the fade-in.** The engine starts at the run's begin (after the first frame,
off the main thread) at zero gain. The fade-in's curve runs on the music clock from frame 0, the
first sample the players render, so a late first buffer only delays the quiet start: never a
jump. The trace records the first buffer's delay ("first buffer N ms"), and the UI tests' log
`firstBuffer:<ms>`.

**Timing.** The music clock's beat 0 is re-read from the audio engine's own clock after the
first buffer and once a loop (`reanchored` when it moved over 0.5 ms); followers take every time
from it, never from summed intervals. The output path added to it is the route's
`outputLatency` plus one `ioBufferDuration`, read again on every route change.

### Settings

No music section (removed 2026-12-05 with the saved choice): the glyph on the screens with music
is the only control, and nothing is kept across launches.

### Device trace (Debug)

Debug builds (Plain Dev) always append, except in isolated test runs, and `-PlainSoundtrackTrace`
adds a line per haptic touch. The log is kept across launches up to 256 KB, as
`tmp/PlainSoundtrackTrace.log` in the app's container. It holds each
audibility change with its cause and inputs (the hint, `isOtherAudioPlaying`, the category and
options, the route), the hints received and what was decided, Plain's own audio changes, the
first buffer's delay, each re-anchor, what stopped the haptic music, and (with the argument) each haptic touch's scheduled host time against its
sound's output host time. Pull it with:

```
xcrun devicectl device copy from --device <device> --domain-type appDataContainer \
  --domain-identifier dev.abrahamgonzalez.plainbrowser.dev \
  --source tmp/PlainSoundtrackTrace.log --destination ./PlainSoundtrackTrace.log
```
- **Not checked in the simulator** (it has no Silent switch): that the music is heard with the
  ringer off. Device pass.

### Fixed values (`FixedChoices`)

| Name | Value | Reason |
|---|---|---|
| `soundtrackEnabled` | true | The owner's ask |
| `soundtrackFadeIn` | 1.2 s | Never starts at full level; time to reach the volume buttons |
| `soundtrackSceneFade` | 0.6 s | Ends as a step's parts settle (0.72 s) |
| `soundtrackEndFade` | 0.7 s | The step's lift (0.22 s) plus the dissolve (0.5 s): silent when the intro is gone |
| `soundtrackDuckFade` / `soundtrackReturnFade` | 0.4 s / 0.6 s | Out faster than in |
| `soundtrackStingerGapBeats` | 2 | One figure per tap at most when tapping fast |
| `soundtrackCutFade` | 0.06 s | "At once" for sound without a click; also the least time before an ending chord |

Musical values (tempo, loop length, gains) live in `score.json`, written with the clips, so the
code and the audio cannot disagree.

### Signposts

| Name | Kind | What |
|---|---|---|
| `soundtrack.start` | Interval | `begin` to the nodes started |
| `soundtrack.scene` | Event | The cue, and the stinger's delay in ms (or "none") |
| `soundtrack.end` | Interval | `end` to the engine released |

## 7. Wiring

| Surface | Calls | Built |
|---|---|---|
| First-run intro | `prepare` when the first frame has committed; `begin(.splash)` in `playSplash`; `move(to:)` in `stepChanged`; `end` when the model finishes | This lane |
| Update intro (any feature, 1 to N slides) | `begin(.update(slide: 0, of: n), pageAudioPlaying:)` when its window shows; `move(to: .update(slide: i, of: n))` on each slide; for Messages `move` to `.passportHandle`, `.passportPrint`; `accent(.stamp)`; `end(.resolve)` on Done, `.fade` on Not Now and escape, `.cut` on `dismissForCommand` | Phase 1 of Messages |
| Passport sign-up from the chip | The same cues, only while signed out, ending when the sheet closes; at most once per launch, so a second visit is quiet. Not on Passport when signed in | Phase 1 of Messages |

**The finish.** `IntroModel.finish(completed:)` today drops `completed` before the view
controller hears of it. The model's `onFinish` gains the outcome, and the view controller's
`finished()` calls `run.end(completed ? .resolve : .fade)` at that moment, the tap. The stems
fade over 0.7 s from the tap, which is the step's lift (0.22 s) plus the dissolve (0.5 s). The
ending clip opens with one beat of pickup (bass D and three vibraphone notes from the safe set)
and its chord lands a beat in, when the stems are nearly gone, so the D6/9 never sits on top of
another chord. A link arriving and scene disconnection call `end(.cut)`. The window's ordinary teardown after
the dissolve calls nothing: the ending rings out under `Soundtrack`'s ownership (§6).

Journeys: a new user (the whole intro); a new user who skips (fade); an updater (the Messages
scene alone, once); someone with music playing (silence throughout); the Silent switch (heard since 2026-12-05);
VoiceOver on, and turned on or off mid-intro; the Duo folded and unfolded mid-step, during a
ramp and while a sign-in sheet is up; iPad; a call during the intro; leaving for Settings from
the Browse for Me step and coming back (fade-in from bar 1); a link arriving while the update
slice is up (cut); reading one step for minutes (the loop holds); a second Passport visit (quiet).

## 8. Checks

| What | How |
|---|---|
| Audio files | `scripts/check-soundtrack.sh`: §4 on the shipped files. Peaks for the worst case that can sound: the full mix, plus two stingers 1.25 s apart, plus the stamp, at every eighth-note slot; and the ending plus the stamp over the fading mix |
| Masters are periodic | In the render script: pass 2 against pass 3 of each stem, sample by sample, before the cut. If a stem is not periodic the script crossfades the loop's last 30 ms into the samples before its start and says so |
| Scheduler math | Unit tests: next eighth with the lead, loop position, the stinger gap, timeline round trips, ramp values and retargeting |
| State machine | Unit tests: every condition in §6 alone and combined, in each phase; stale generations; `end` in every phase including during preparation |
| Manifest and score | Unit test: every cue has a scene, every file exists with the manifest's length, the note data covers every stem |
| The real graph, offline | Unit test (`enableManualRenderingMode`, the shipped AAC files): five passes, so the refill path runs three times; all stems in sync on every pass; each seam as played has no click (the same detector as the script) and matches a continuous decode of the file; a one-shot lands on the asked sample; two overlapping stingers both ring; `end` clears a pending stinger; a ramp adds no zipper noise; stopping mid-pass queues nothing more |
| If a seam clicks | Two different faults, told apart by the checks. **The asset** (the decoded file's own loop region clicks, in the script's check): the render script repairs the master (the 30 ms crossfade above) and re-encodes at a higher bitrate; if AAC still clicks, that stem ships as ALAC and the size budget is checked again. **The scheduling** (the file is clean but the engine's output differs from it at the seam): that stem is decoded to a PCM buffer and looped with `.loops` (7.7 MB each), and memory is measured again |
| The intro, sound on and off | UI tests: the full path and the skip with `-PlainSoundtrack silent` (state reaches playing, then off) and with sound off; fast taps through every step |
| Launch and intro timings | Simulator A/B against `messages`, 3 interleaved Release rounds: `launchMs` and `searchFieldMs` (no intro: the cost of linking the module must be nothing), `intro.splash`, `intro.step` with the engine running |
| Memory and CPU | Simulator: footprint and CPU of the app on a full scene against the same step with sound off, and footprint after `end` (released). Reported as measured; the 2 MB and 1% above are estimates until then |
| Looks the same | `scripts/matrix.sh --quick` for the intro's rows (iPhone 17, Duo outer and inner, iPad mini), contact sheets read by this lane and again by the lead; plus captures of each step against `messages` |
| The lead, on the Duo | Listening, every eighth-note entry of a stinger and the ending from each chord; Silent switch; music playing; a call; fold mid-step; Bluetooth; memory, CPU and energy in Instruments; the device perf gate |

## 9. Licenses

Only rendered audio ships. No sample, impulse response or tool is in the app or the repository.
The libraries were downloaded to a test Mac, used for the render and deleted (owner, 2026-12-05).

| What | Source | License | Note |
|---|---|---|---|
| Nylon guitar | FreePats, Spanish Classical Guitar (roberto@zenvoid.org), 2019-06-18 | CC0 1.0 | **A substitution.** The owner named quartertone's ClassicalGuitar-multisampled (Freesound pack 11573, CC BY 4.0): Freesound serves pack downloads only to a signed-in account, and the lane does not sign in. FreePats is a real recorded nylon guitar, nearly every semitone, one velocity; license read on its page |
| Guitar hand noises | Karoryfer Shinyguitar (release and mute samples only) | CC0 1.0 | FreePats has no noises |
| Upright bass | Karoryfer Sneakybass 1.000 | CC0 1.0 | |
| Brushes | Karoryfer Swirly Drums 1.104, the snare's close microphones | CC0 1.0 | |
| Shaker, vibraphone | Versilian VCSL (Shaker, Small; Vibraphone, Soft Mallets) | CC0 1.0 | |
| Rhodes | jRhodes3d (Jeff Learman) | Samples CC BY; "license for musicians using this to make music: CC0" (its LICENSE) | Not plain CC0 as first thought; the music use is |
| Room | Voxengo IM Reverbs, "Small Drum Room" | Free for any use, commercial included; the file itself may not be sold or changed | Not redistributed |
| Timing data | GuitarSet (Xi, Bittner, Pauwels, Ye, Bello; ISMIR 2018), annotations only | CC BY 4.0 | Numbers measured from it are in the script; credited |
| Sampler | sfizz | BSD 2-Clause | A render tool: not linked, not shipped |

**Credits** (owner, 2026-12-05: "remember to update credits"). Settings > About > Intro Music
is a list of rows in the Source Code row's style: the part, then the source and its license, and
the source's page one tap away. Every source in the recording is there, the CC0 ones as a
courtesy, and nothing that is not in it (sfizz is a tool, the first render's soundfont is gone):

| Row | Source · license | Opens |
|---|---|---|
| Guitar | Spanish Classical Guitar, FreePats · CC0 1.0 | freepats.zenvoid.org/Guitar/acoustic-guitar.html |
| Guitar Hand Noises | Shinyguitar, Karoryfer Samples · CC0 1.0 | github.com/sfzinstruments/karoryfer.shinyguitar |
| Bass | Sneakybass, Karoryfer Samples · CC0 1.0 | github.com/sfzinstruments/karoryfer.sneakybass |
| Brushes | Swirly Drums, Karoryfer Samples · CC0 1.0 | github.com/sfzinstruments/karoryfer.swirly-drums |
| Shaker and Vibraphone | VCSL, Versilian Studios · CC0 1.0 | github.com/sgossner/VCSL |
| Rhodes | jRhodes3d by Jeff Learman · CC BY 4.0 | github.com/sfzinstruments/jlearman.jRhodes3d (the credit its license asks for) |
| Room | IM Reverbs, Voxengo · free to use | voxengo.com/impulses |
| Timing | GuitarSet by Xi, Bittner, Pauwels, Ye and Bello · CC BY 4.0 | zenodo.org/records/3371780 |

The list is `AboutInfo.introMusicCredits`. The same credits ship as text beside the clips
(`Soundtrack/Resources/Soundtrack/NOTICE.txt`); a unit test holds the two together. Recorded in `docs/decisions.md`.

## 10. As built (2026-12-04)

What changed from the plan while building, and why.

- **One-shots are placed on the players' own sample clock**, read from the stem players
  (`playerTime(forNodeTime:)`), not from the host clock: a figure lands on its sample however
  long a slide is held. The host clock is used only with no audio and for the events' host times.
- **A stinger that has not started is unscheduled, not turned down.** Found by the offline test:
  a player that starts to sound after its volume changed plays its first few milliseconds at the
  old volume. An ending therefore stops the voice of a waiting stinger and fades a ringing one.
- **The ending never starts sooner than 60 ms** (`soundtrackCutFade`) after Let's Go, so cleared
  stingers are gone before it. That made the worst-case peak a proven bound (below).
- **Levels are stepped every 5 ms for the middle of each step.** The mixer smooths them: a
  0.4 s ramp on a 1 kHz tone is within -40 dB (RMS) of the ideal ramp in the offline test.
- **AAC seams hold.** Five passes of all five stems through the real graph equal a continuous
  decode of the files within -60 dB of the mix's peak, seams included. No fallback was needed.
- **The render is not exactly periodic** (Apple's reverb moves a little between passes), so the
  script bends each loop's last 30 ms onto the samples before its start, as planned in §8.
- **The tune avoids G** (and F, G#, A#, C, D#): each is a semitone from a stinger's note on the
  same instrument (plan review 3, pipeline review 1).
- **The check measures its own tools first**: known signals with known answers for true peak
  (BS.1770 Annex 2's sine, a peak on the first sample, a ring before it), loudness (a -20 LUFS
  tone) and seams (clean, broken, a -46 dBFS step, a slope's step, silence).
- **Worst-case peak, exhaustive at four times the rate:** every distinct scene, every eighth
  note, every pair of stingers 4 to 7 eighths apart, plus the stamp's true peak added whole; and
  for the ending, the scene at any point of its fade plus the ending clip plus the stamp.
- **`Soundtrack.muted` and `silentSwitchOn` were removed** (above). The owner later asked for a
  music glyph (2026-12-05): `SoundtrackMusic`, an explicit choice (On or Off), not a reading of
  the switch.
- **Settings > About shows "Intro Music"**: the soundfont's notice. About had no notices before.

Measured (`scripts/check-soundtrack.sh`, on the shipped files):

| | |
|---|---|
| Shipped | 1.70 MB: five stems (0.26 to 0.34 MB each), five one-shots, score.json (44 kB), the notice |
| Scenes | -21.0 LUFS (one guitar) to -19.0 LUFS (the full band) |
| Seams | 0.00 to 0.10 of the click threshold |
| Worst true peak while playing | -1.8 dBTP |
| Worst true peak at the ending | -1.6 dBTP |

Simulator (iPhone 17, test Mac 1, 2026-12-04; medians of 5 iterations per run; the host's load average
was 4 to 33 while it ran):

| | `messages` | with the soundtrack |
|---|---|---|
| Release, no intro: `launchMs` (rounds 1 to 3) | 782, 756, 599 | 742, 601, 620 |
| Release, no intro: `searchFieldMs` | 322, 310, 277 | 283, 270, 291 |
| Debug, the intro, music running: first frame (rounds 1 to 5) | 380, 231, 200, 180, 249 | 2815, 216, 235, 182, 348 |
| Debug: `intro.splash` | 1135, 1137, 1131, 1124, 1126 | 1150, 1122, 1122, 1123, 1127 |
| Debug: `intro.step` (three step changes) | 838, 814, 801, 814, 795 | 1462, 808, 802, 801, 836 |

A launch with no intro is unchanged (the module only links). With the music running the splash
and the step changes keep their timings. Round 1 with the soundtrack ran at a load average over
20 and is an outlier in first frame and step; round 5 ran at 33. The intro shows by argument in
Debug builds only, so the intro rows are Debug. The lead's device gate is the real measure.

Footprint on the blocking step, 8 s in (Debug, three launches each): 33, 29, 29 MB without the
soundtrack; 43, 38, 39 MB with it. So about **10 MB while it plays** (the engine, nine players
and five AAC decoders), more than the plan's "few MB" guess, and about 1% of one core. All of it
is released when the music ends (the engine is stopped, the files closed, the one-shots freed).

## 11. Redone as a played quartet (2026-12-05)

The owner, after hearing the first render on the Duo: "the music sounds too MIDI; I want
something more like live music; it needs to be redone." What made it sound sequenced, and what
replaced each thing:

| Was | Now |
|---|---|
| A General MIDI soundfont: a few looped samples an instrument, one take a note | Multisampled recordings: a different take or fret for a repeated note, velocity layers (Rhodes, brushes), four takes a note on the bass and the snare, the bass player's and the guitarist's hand noises |
| Random jitter of a few ms on every note | **A player's timing.** By eighth of the bar, the guitar's fingers and thumb sit where 36 bossa comping takes by six guitarists sit at the median (GuitarSet; `scripts/soundtrack-guitarset.py`): the fingers push the last eighth 5 ms early, the thumb is 6 to 9 ms late off the beat. The bass follows the thumb's table. The shaker and brushes play the second half of each half bar 6 and 9 ms early (samba percussion; Naveda 2009, Haugen 2014, halved for eighths). Then a fixed lag per player (shaker -8 ms, bass +5, Rhodes +12, vibraphone +10 to +18), a slow 1/f drift (about 4 ms, half shared by the band, back on the grid at the seam, never over 9 ms), and only 1.2 ms of chance |
| Chords rolled low to high by a fixed 7.5 ms a string | A pinch: the fingers within 1.5 to 10 ms (4.5 at the median) in no fixed order, as measured (low to high in only 29% of GuitarSet's chords). One voice a string: a new note ends the last on that string. Fingers lift 40 to 90% of the way to the next chord (measured median 62%). The ending is a real strum, 25 ms a string |
| The same two bars four times | 16 bars, A A'. Every chord change is pushed an eighth early (guitar and Rhodes). The accent is on 3 (thumb 52 and 62, bass 64 and 74). No two-bar cell of the batida repeats exactly; the bass alternates half notes with a dotted quarter and an eighth, and turns that around in A'; ghosted thumb and brush notes; fills only in bars 8 and 16; the tune turns around in A' |
| Flat velocities with a little chance | A swell over each two bars, the tune louder as it climbs, the Rhodes from 35 to 70 so the tines bark only on the leaned-on stabs; then 3 steps of chance |
| Rhodes pads, four beats long | Short stabs |
| Vibraphone notes cut at their written length | The pedal: a note rings to the bar line after its written end |
| A brush "swirl" sample on 2 and 4 | Long recordings of a brush stirring the head, always sounding, swelling into 2 and 4 from a different place each time; taps and ghost taps over it |
| Apple's plate reverb on each stem | One real small room for everyone (convolution), each player's own first reflections, a 1960s combo's panning, gentle glue and a little saturation |

Kept exactly: the piece, key, tempo, chords, scenes and their loudness targets, the three figures,
the ending, the stamp, their lengths, the eighth-note grid the engine places them on, the stem
file layout (0.5 s of the loop's end, the loop, 0.5 s of its start), `score.json`'s schema
(`version` 1, `sideStick`, `accentBeats`) and every line of the engine. What changed for the app
is data: `loopBeats` 64, `loopFrames` 1 920 000, 16 chords, more notes. The haptics read the same
file, so they follow the new bass line and brush taps; their golden files were rewritten.

Not done, and why:

- **Slide squeaks.** None of the free packs has one for nylon strings. The guitarist's hand is
  heard instead: strings damped as the fingers lift, a release under some thumb notes, the hand
  landing before two chord changes in each half.
- **Velocity layers on the guitar and the vibraphone.** FreePats has one take a note; VCSL's
  softer vibraphone layer is 20 dB quieter than its recording noise allows. Both are played
  from one clean layer, darker when softer (a low-pass that opens with velocity).
- **The stems are not sample-exact periodic.** sfizz places a note within a sample of where it
  is asked, differently from pass to pass, so pass 2 and pass 3 differ (by -19 to -25 dB on
  pitched stems, by as much as the signal on the shaker's noise). The script bends each loop's
  last 30 ms onto the samples before its start, as §8 planned, and the check finds no click.

Measured (`scripts/check-soundtrack.sh`, on the shipped files):

| | First render | Now |
|---|---|---|
| Shipped | 1.70 MB | 3.09 MB (budget 3.5): five stems of 0.50 to 0.67 MB, five one-shots, score.json, the credits |
| Loop | 20 s | 40 s |
| Scenes | -21.0 to -19.0 LUFS | -21.0 (one guitar) to -19.0 LUFS (the full band) |
| Seams | 0.00 to 0.10 of the click threshold | 0.01 to 0.56 |
| Worst true peak while playing | -1.8 dBTP | -2.2 dBTP |
| Worst true peak at the ending | -1.6 dBTP | -1.8 dBTP |
| Glue, at each stem's loudest 50 ms | none | guitar 0.9, bass 3.4, brushes 1.0, Rhodes 0.2, vibraphone 0.3 dB |

Timing of the render against the score (attack found in the dry stem, 48 kHz): Rhodes 2.0 ms
late on average (2.6 ms spread, the detector's own), guitar 2.5, vibraphone 3.9; the shaker's
loudest point lands on its note within 1.8 ms.

### The notes the haptics follow, as heard (lead, 2026-12-05)

The owner felt the first preview on the Duo: the haptics did not land with the music. `score.json`
already held played times (not the grid), but a note's time was its note-on, and two things sat
between that and what the ear hears:

- **The bass was late and uneven in the audio itself.** Its samples were lined up by where their
  level first passes a tenth of the peak, which on this bass is the finger touching the string,
  0 to 60 ms before the pluck. The pluck now lands on the note: the sampler lines the bass up by
  each sample's own attack peak.
- **A note is heard at its attack's peak**, a few ms after its note-on.

So for the notes the haptics play (every bass note, every `sideStick` tap) the render now
measures the audio and exports what it finds, in the same fields (no schema change):
`onsetBeats` and `onsetSamples` are the attack's peak, `velocity` is the strength heard there.
Each of the 16 bars is measured on its own. How: those notes are rendered alone (the very same
samples as in the stem); "sharpness" is the energy of the signal's first difference over 3 ms,
held over 20 ms (a low string's wave is sharp once a period; the hold keeps that from looking
like attacks); a note's attack peak is where the sharpness first comes within 90% of its largest
value between 10 ms before the note-on and 30 ms after.

Held by the render, or it fails: every felt note has sound at its attack; and every attack found
**without the score** (a fourfold climb in 40 ms, at least a quarter as strong as a middling
note) is a felt note's, so no attack is left for the haptics to miss. Held by
`check-soundtrack.sh` on the shipped bass stem: the middle note within 2 ms of an attack's peak,
at least two thirds within 5 ms, and no attack without a note.

| | Bass (55 notes) | Brush taps (38) |
|---|---|---|
| Attack's peak after the note-on | 3.8 ms at the median, 0.0 to 28.3 | 3.8 ms at the median, 2.8 to 21.2 |
| Attacks found without the score | 51, every one a note | 37, every one a note |
| Those attacks against the exported times | median 0.00 ms, largest 21.9 ms (3 of 51 over 5 ms) | median 0.00 ms, largest 0.60 ms |
| Exported times against the shipped stem | median 0.73 ms; 42 of 55 within 5 ms | not separable from the shaker in its stem |

Not within 5 ms everywhere, and why: on three bass notes the two ways of finding the attack
pick different points of a slow pluck (up to 22 ms apart), and in the finished stem 13 soft
notes sit in the ring of the note before, the room and the player's noises, where one peak
cannot be told from another. The figures' and the ending's notes are unchanged (a vibraphone
speaks within 3 ms). Output latency is the playback side's (the haptics lane).

The engine's memory was not measured again: it streams, so a longer file costs disk, not memory.
