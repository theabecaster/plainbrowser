# Lobby music: Plain's own screens, heard and felt

Status: design, revision 1 (2026-12-05, branch `lobby-music`, based on `messages`). No code yet.

Owner, 2026-12-05: "add music and haptics for when users go in our menus too, like lobby music in
Settings, and anywhere else when users are within our app, never in a website."

## Depends on

1. **The sound glyph** (lane `intro-sound-glyph`, in progress): one remembered sound choice with
   three states, **Automatic** (follows the Silent switch: `.ambient`), **On** (plays on Silent:
   `.playback` with `.mixWithOthers`) and **Off**. This spec assumes that lane also owns the
   session category per run, and that its "someone else owns the session" guard compares against
   the category Plain itself last set, not against `.ambient` alone (§5.4).
2. **The stronger companion** (same lane, commit `9fe85069` and work in progress): crisp
   transients, downbeats at full strength, guitar strums felt where the brushes rest, and a pattern
   refreshed every 30 s so the feel lasts as long as the music. The lobby reuses it with its own
   caps (§4).
3. **The live re-recording** (in progress): whatever replaces the rendered stems must still ship
   as synced stems plus `score.json` notes. §3.4 lists what the lobby needs from it.
4. **Messages and Passport screens** (`messages-placement.md`): not built. Their rows here are
   rules for when they are.
5. The `Soundtrack` module's graphless transport (`hasAudio: false`), generations, conditions
   and `HapticCompanion` as built (`intro-sound.md` §6, §10; `intro-haptics.md`, "As built").

## Bottom line

- **Where:** Plain's own *places*: Settings and its pages, History, Favorites, Reading List,
  Archived Tabs, Downloads, Import, Passport (outside sign-up), the Messages list. Never while any
  part of any web page can be seen and used, never over anyone's audio, never in a call, under
  Siri, dictation or VoiceOver speech. Never on the browser's moving parts (start screen, search
  field, tab switcher, page menu), which are seconds long and part of browsing itself.
- **Quick trips stay quiet:** the music starts only after 3 s on a place, and fades in over 3 s.
  Flipping one toggle in Settings plays nothing.
- **Calmer:** a lobby arrangement of the same piece: guitar and bass, the Rhodes and a distant
  tune taking turns, 6 to 7 dB under the intro (about -26 LUFS), rotating every 40 s so an hour
  never sounds like one loop. No stingers.
- **One clock:** moving between places keeps the music going; leaving for a page fades it out in
  0.25 s, from the tap. Back within 15 s, it rejoins the clock that kept running.
- **Felt:** the same companion as the intro, a step lighter (loop cap 0.75), the whole time the
  music plays, and still while a finger is on the screen or a list moves.
- **Controls:** the intro's choices, one memory. In a place, the glyph shows in the header only
  while the music runs; its menu holds Sound (Automatic, On, Off) and Haptic Music. Settings has
  a "Music" row: the global off, findable when nothing plays.
- **Cost:** nothing at launch, nothing at a sheet's open. About 10 MB and 1% of a core while it
  plays, released 15 s after. Estimate: 1 to 2% of the battery per hour of menu time, on top of the
  screen (§7). Off in Low Power Mode and when the phone is hot.
- **Owner decisions (§10):** a page dimmed under Settings is "in the app" (recommended: yes);
  Messages conversations stay quiet (recommended: yes); the default is on, Automatic
  (recommended: yes).

---

## 1. Where it plays

### 1.1 The one test

Lobby music plays only when all of these hold, across **every** foreground scene (window) of
Plain:

1. **A place is in front:** the topmost thing in at least one active window is a lobby place
   (§1.2), fully presented (its open transition finished).
2. **No page is usable:** no window shows any part of a web page that is not under a modal
   dimming view. A page beside a sheet, in the other pane of a split, beside the side pane, in a
   second window, or in picture in picture counts. A page drawn under an opaque pane (the side pane
   at Full Width) or dimmed under a modal place sheet does not (owner decision 1).
3. **No page media:** no tab in any window has media playing or paused in a frame, is audible, or
   is in picture in picture (`Tab.isPlayingAudibly`, `Tab.isInPictureInPicture`, the pool's
   `frameMedia`). A paused video keeps the lobby quiet: the user may press play at any moment.
4. **No other audio and no call:** the soundtrack's existing conditions (other audio, the
   session inactive, a route lost, media services reset), plus a call in progress at begin
   (`CXCallObserver().calls` not empty), plus dictation (§1.4).
5. **No intro run:** onboarding, an update intro and Passport's sign-up have their own score.
   While an intro run is live, the lobby is off; the intro never waits for it.
6. **Allowed:** the sound choice is not Off, or Haptic Music is on and can play; not Low Power
   Mode; thermal state below `.serious`; not Guided Access; not a hearing-device route (§8);
   not a UI test without `-PlainSoundtrack silent`.

If any part fails, the lobby is quiet (fading per §2.3). Each time one clears, all are read again.

### 1.2 Per surface

**Place** = plays after the dwell. **Never** = quiet, with the reason. **Hold** = keeps its place
in the music, silent, and comes back by itself.

| Surface | Kind | Why |
|---|---|---|
| Settings, every pushed page (Search Engine, App Icon, Privacy Report, Import, About) | Place | The owner's example |
| History (sheet) | Place | The user's stuff, not a page |
| Favorites editor, Reading List, Archived Tabs, Downloads | Place | Same |
| Passport, signed in (profile, friends, blocked) or a second visit signed out | Place | An app place; sign-up has the intro's score |
| Messages list (full-screen paper on a phone) | Place | A place, like History |
| Messages conversation | Never (owner decision 2) | Talking, typing and post cards that play sound; an hour-long chat is not a lobby |
| Messages in the side pane beside a page (wide screens) | Never | A page is usable beside it (§1.1 rule 2) |
| Messages or History in the side pane at Full Width | Place | The page is under the opaque pane |
| First-run intro, update intros, Passport sign-up | Their own run | `intro-sound.md` |
| Start screen (new tab, empty tab) | Never | Seen at most launches and every New Tab; it is where browsing starts, and the field opens with the keyboard |
| Search field, search sheet, Browse for Me | Never | Typing toward a page |
| Tab switcher (gallery), the strip, the sidebar | Never | Seconds long and full of pages (cards are pictures of websites); the switcher is browsing, not a place |
| Search Tabs (over the switcher) | Never | Part of the switcher, keyboard up |
| Page sheet (More), Site Settings, page Privacy Report, Find, Zoom | Never | About the page on screen; the page is beside it |
| Site Comments | Never | About the page; at the medium detent the page shows |
| Summary sheet | Never | A website's words, read for meaning |
| Reader | Never | A website |
| Composer "Send to" from the page sheet | Never | About the page |
| Post frame (a post opened from Messages) | Never | A website |
| Toasts, context menus, the tabs menu | No change | They float over whatever decides |
| System sheets over a place (share sheet, document picker, Quick Look, Apple's sign-in, a permission alert) | Hold | Not Plain's screen. Quick Look can play a video: its own audio takes over by rule 3 or 4 when it does |
| A Plain sheet or alert over a place (a confirmation, Rename) | No change | Still the place |
| The lock screen of Private Browsing | Never | It guards pages |

### 1.3 What a "visible page" is (the rule the shell computes)

The shell (`BrowserViewController`, one per window) owns its answer; nothing else guesses.

| Window state | Page usable? |
|---|---|
| A page tab on screen, nothing presented | Yes |
| A split (Duo inner, iPad): either pane has a page | Yes |
| The side pane beside a page | Yes |
| The side pane at Full Width over the page | No |
| A popover or medium-detent sheet over a page (the page sheet, Site Comments) | Yes |
| A form or page sheet at its large detent with the system dimming view under it | No (owner decision 1) |
| The gallery up | No page, but the gallery is Never by §1.2 |
| The start screen | No page, but Never by §1.2 |
| Reader open | Yes (a website) |
| Fullscreen video, picture in picture | Yes, and rule 3 |
| The window is in the background or disconnected | Not counted |

A second Plain window that shows a page keeps the lobby quiet in every window (iPad, the Duo's
two scenes): the page is still in front of the user.

### 1.4 Speech and the microphone

| Condition | Lobby | How it is known |
|---|---|---|
| VoiceOver running | No sound; haptics play (the intro's rule: a felt rhythm does not compete with speech) | `UIAccessibility.isVoiceOverRunning` (existing condition) |
| Siri, an alarm, a call starting | Stops; back from bar 1 when the session says resume, if still in a place | `didBecomeInactiveNotification`, `resumptionRecommendationNotification` (existing) |
| A call already going (speaker, FaceTime in picture in picture, a Continuity call) | Quiet for the visit | `CXCallObserver` at begin and on its change callback |
| Dictation in a place's field (History search) | Hold: silent from the mic's start until 1 s after it stops; haptics too (iOS mutes them while recording anyway) | `FieldDictation` and the system keyboard's dictation (`UITextInputMode` "dictation", plus the session category leaving Plain's) |
| Spoken Content (Speak Screen) | No API reads it; it mixes. Accepted limit | — |

---

## 2. How it behaves

### 2.1 The dwell (quick trips stay quiet)

- The dwell starts when a place is fully in front (rule 1 true, every other rule true).
- After **3 s** (`lobbyDwell`) the music begins with a **3 s** fade-in (`lobbyFadeIn`).
- Moving between places (Settings to About, History to a second sheet) does not restart the
  dwell. A page showing resets it; so does any rule turning false for more than 1 s.
- The files open off the main thread when the dwell starts (`Soundtrack.prepare`), so they are
  ready when it ends. Nothing happens when the sheet opens; its open interval is untouched.

Why 3 s: one toggle or one row picked takes 1 to 2.5 s (open, tap, Done). Three seconds is
over a bar at 96 BPM (2.5 s); the music then enters on a downbeat (§2.2), so it starts 3.0 to
5.5 s in.

### 2.2 Entering and leaving

| Moment | Sound | Felt |
|---|---|---|
| The dwell ends | The lobby scene fades in over 3 s, starting on the next downbeat | The companion starts on the first downbeat after the fade passes half, so the hand never runs ahead of the ear |
| Place to place (a push, another sheet with no page between) | Nothing, or a 1.2 s scene ramp if the scene differs (§3.2). No stinger | Continues |
| The keyboard up in a place (History search, Rename) | Ramps to `lobby-thin` | Hold (the keyboard plays its own haptics) |
| A page starts to show (Done, a swipe down, a row that opens a page, a link from another app) | Fades to silence in **0.25 s** (`lobbyLeaveFade`), from the start of the dismissal | Muted at once |
| Swipe-down cancelled (the sheet springs back) | Back over 0.6 s, at the clock's place | Back on the next note |
| A link, a widget, Handoff (`IntroMusic.commandArrived`) | Cut, 60 ms | Cut |
| A place over a place via a page (Settings, Done, More, History within 15 s) | The engine kept its clock running silent (§2.4); after the dwell the music rejoins it | Rejoins |
| Background | Engine torn down at once (existing rule) | Engine released |

"The instant a page shows": the fade starts when the dismissal starts (`presentationControllerWillDismiss`
for a swipe, the tap for Done or a row), not when it ends, so the page is never heard over. With
the sheet's 0.35 s spring, the music is gone before the page is fully in view.

### 2.3 One clock, crossfades, resume

- **One run.** A lobby visit is one `SoundtrackRun` with a lobby cue, owned by `LobbyMusic`
  (§5), not by any screen. Places only report themselves; they never start or end music.
- **Moves are ramps.** Scene changes between places use the existing `move(to:)` path with
  stingers off (`SoundtrackCue.lobby…` sets no stinger). The stingers are the intro's voice for
  "a step forward"; in menus every push would trigger one.
- **Grace.** When the lobby goes quiet because a page showed, the run is not ended: its mix ramps
  to zero and the engine keeps the clock for **15 s** (`lobbyGrace`). Back in a place inside that
  time, after the dwell, the music fades in **where the clock is** ("the band kept playing").
  After 15 s the run ends (`.fade`, already silent) and the engine is released. The next visit
  starts from bar 1 on the next arrangement step (§3.2), so the opening differs.
- **Resume vs restart.** Within grace: resume at the running clock. After grace, after
  background, after an interruption: bar 1, next arrangement step.

### 2.4 Rests

- **Idle rest.** No touch in any Plain window for **5 minutes** (`lobbyIdleRest`): the music fades
  out over 3 s and the haptic engine stops. The next touch brings it back after the dwell. A phone
  set to never auto-lock does not play to an empty room.
- **No fatigue rest otherwise.** The owner wants the feel for as long as the music plays; variety
  comes from the arrangement (§3.2), not from silence.

### 2.5 Under Plain's own sounds

Plain plays no UI sounds today (Messages plays none in the foreground, `messages-placement.md`).
The rule for any added later: the lobby ducks 10 dB over 0.1 s under it and returns over 0.6 s
after it ends (`lobbyDuck`). System sounds (keyboard clicks, other apps' notifications) mix, as
`.ambient` is meant to; Plain cannot see them.

---

## 3. How it sounds

### 3.1 The lobby arrangement

The same piece (bossa in D, 96 BPM, 8-bar loop of 20 s), played by fewer of its players and lower.
No new composition is needed while the stems keep their parts.

| Scene | guitar | bass | brushes | rhodes | vibes (the tune) | Reads as |
|---|---|---|---|---|---|---|
| `lobby-a` | in | in | | low | | The band warming up |
| `lobby-b` | in | in | | in | | Warmer |
| `lobby-c` | in | in | low | in | | A little motion |
| `lobby-d` | in | in | | low | low | The tune from another room |
| `lobby-thin` | in | low | | | | Behind typing |

- **Level:** integrated -27 to -25 LUFS per scene (the intro is -21 to -19): 6 to 7 dB under the
  intro, far under music apps (-14). Gains come from the render or mix script, as for the intro.
- **No stingers, no ending chord.** A place has no steps and no finish line.

### 3.2 An hour without a loop

- The arrangement steps every **2 loop passes (40 s)** through a cycle of six:
  a, b, a, d, b, c. The cycle is 4 minutes; each step is a 1.2 s ramp on a bar line.
- Each visit after a grace expiry starts on the step after the last one played (kept in memory
  for the launch, not stored).
- One-hour test: the arrangement repeats 15 times, never the same 40 s twice in a row.

### 3.3 Continuity with the intro

The lobby and the intro never sound together (rule 5). An intro run that begins while the lobby
is in grace cuts the lobby run first (the existing "new `begin` cuts the old" rule).

### 3.4 What the live re-recording must give the lobby

1. Synced stems with the same roles (guitar, bass, kit, keys, tune) and a seamless loop, so the
   scenes above stay mixes. A separate, calmer **lobby take** of the same piece (same key and
   tempo; for example a softer guitar comping and a brushed kit without the ride) is welcome as
   extra stems; it costs about 0.3 MB a stem in the 2 MB budget's spare room, or a new budget.
2. `score.json` notes for every stem the lobby plays (the companion reads bass and guitar, and
   the kit's cross-stick by name).
3. The scenes above in `score.json`, with gains measured into the lobby's loudness window.
4. The checks of `intro-sound.md` §8 on every lobby scene (seams, true peak, loudness).

If the re-recording changes tempo or loop length, nothing here changes but the numbers derived
from them (the dwell's downbeat, the 40 s step): they are read from the score, never constants.

---

## 4. Haptics in places

### 4.1 What is felt

The companion as the `intro-sound-glyph` lane leaves it: crisp bass transients with a short tail,
downbeats strongest, guitar strums felt as the rhythm where the brushes rest, kept going by a
pattern refreshed every 30 s. In the lobby, a step lighter, because it runs longer and the music
is calmer:

| | Intro (lane `intro-sound-glyph`) | Lobby |
|---|---|---|
| Loop notes, cap | 0.95 | **0.75** |
| Downbeat | 1.0 | **0.85** |
| Sharpness | as the intro | as the intro (crisp, not mushy) |
| Stingers, ending pluck | yes | none (no stingers, no ending) |
| Duty limit | 20 % of any 20 s | the same |
| Minimum gap | 60 ms | the same |

The lobby values are `FixedChoices` (§9) and are tuned on the Duo by the lead, as the intro's were.

### 4.2 UI haptics and touches come first

In a place the user scrolls and taps. A strong tap under the finger while a list scrolls reads as
a detent or a wrong tap. So:

1. **Hold while touching.** From any touch down in a Plain window until **0.4 s**
   (`lobbyTouchQuiet`) after the last touch up **and** every place's scroll view is idle, the
   companion is muted (`isMuted`, the only level, as built). It comes back on its next onset, never
   mid-tail. The sound does not change.
2. **Duck under UI haptics:** unchanged (`Haptic.observe`, 180 ms).
3. **Keyboard up:** hold (as `passportHandle`).
4. **VoiceOver:** the haptics play (rule as the intro), held during touches like everyone's.

How touches are known: one passive gesture recognizer per window (`cancelsTouchesInView = false`,
`delaysTouchesBegan = false`, recognizes simultaneously with all), reporting down and up only;
scroll phases from SwiftUI's `onScrollPhaseChange` in each place's list (UIKit places:
`scrollViewDidEndDecelerating` and `scrollViewDidEndDragging(willDecelerate: false)`). Both are
main-thread bools sent to the companion's actor; no per-frame work.

Net effect: the music is felt while the user reads or rests a thumb off the glass, and stays out
of the way while they work.

### 4.3 Where haptics never play

Everything in §1.2 marked Never; Low Power Mode; thermal `.serious` or worse; no Taptic Engine;
another app's or a page's audio; Guided Access; the glyph's Haptic Music off.

---

## 5. Architecture

### 5.1 Pieces

| Piece | Module | What |
|---|---|---|
| `LobbyRules` | `Soundtrack` (pure, no UIKit) | State machine. Inputs: per-window reports (place / page usable / never / hold), page media, intro run live, gates, dwell and grace timers, touches, scroll, keyboard, dictation, idle. Outputs: begin, move, fade to zero, rejoin, end, companion hold. Unit tested |
| `LobbyMusic` | `FeatureUI` (`@MainActor`) | Facade. Owns the one lobby run (`IntroMusic`'s plumbing with lobby cues and the lobby caps). Timers on the main run loop (two, never per frame) |
| `LobbyPresence` | `ShellUI`, per window (`BrowserViewController+Lobby.swift`) | Computes §1.3 from what the shell presented, the panes and the side pane; tells `LobbyMusic` on every change (present, dismiss start, dismiss cancel, pane change, fold) |
| `LobbyPlace` | `FeatureUI` | A view modifier on each place's root (`.lobbyPlace(.settings)`), reporting appear and scroll phase. The place's identity comes from it; the shell's list of sheet identifiers is the cross-check |
| `MusicGlyph` | `FeatureUI` | The header glyph and its menu (§6) |

Layers stay one way: ShellUI → FeatureUI → Soundtrack → BrowserCore. `Soundtrack` still imports
AVFAudio and CoreHaptics only.

### 5.2 Engine lifetime

| Phase | Audio engine | Haptic engine |
|---|---|---|
| Launch, browsing, sheets before the dwell ends | None | None |
| Dwell running | Files opening (off main) | None |
| Playing | One `AVAudioEngine`, nine players (as the intro) | One `CHHapticEngine`, one player |
| Grace (page showing, ≤ 15 s) | Running at mixer zero, clock kept | Players stopped, engine idle |
| Ended (grace over, background, idle rest, Off) | Stopped, released, files closed | Stopped, released |

### 5.3 Messages and threads

All decisions on the main actor are bool or enum changes; audio and haptic work stays on the two
players' own serial queues (as built). Nothing touches disk on the main thread.

### 5.4 The session category with the sound glyph

| Sound choice | Category for the run | Silent switch |
|---|---|---|
| Automatic | `.ambient` | Mutes it (the system) |
| On | `.playback`, `.mixWithOthers` | Plays |
| Off | none: the graphless transport for the haptics, or no run at all with Haptic Music off | — |

- `.mixWithOthers` keeps Plain from interrupting anyone and keeps it out of Now Playing (no lock
  screen controls).
- Plain declares the `audio` background mode (for web media and picture in picture). The lobby
  never uses it: the engine is torn down on background (existing rule), so "On" never plays
  outside Plain.
- Plain never deactivates the session and never puts a category back (existing rule). The
  handover guard must compare against the category Plain set for this run.

---

## 6. Controls

### 6.1 One memory

The lobby uses the intro's choices, stored once: the sound choice (lane `intro-sound-glyph`) and
Haptic Music (`FixedChoices.introHapticsOffKey`). A choice made on the intro holds in places and
the reverse. There is no lobby-only switch.

### 6.2 The glyph in a place

| | Rule | Why |
|---|---|---|
| Where | The place's pinned header, trailing, immediately before Done (before Back's mirror on pushed pages: the trailing side) | On the thing it acts on (`ui-reference.md`) |
| When | Only while the lobby music runs for this place (playing, held by a touch or the keyboard, or in its fade-in). It fades in with the music (0.3 s) and out with it | A control earns its place: with nothing playing it would act on nothing. It also teaches where the control is, the moment there is music |
| Symbol | The sound glyph's own symbol for the current sound choice (lane `intro-sound-glyph`); with sound Off and Haptic Music on, `apple.haptics.and.music.note` | One meaning, the intro's |
| Tap | A menu (no haptic of its own): **Sound**: Automatic, On, Off (checked); **Haptic Music** (a toggle item; only with a Taptic Engine). Footer line in the menu: "Music plays only in Plain's own screens." | Three states plus a toggle need words; a menu on the glyph keeps it one control |
| VoiceOver | "Music", value "Automatic", "On" or "Off"; the menu items speak their names | — |
| Narrow headers | Title truncates first; the glyph keeps its 44 pt target | It must be reachable when it plays |

Turning Sound to Off and Haptic Music off from the menu ends the run: the glyph leaves with it.
The way back is Settings.

### 6.3 The Settings row (the global off)

- **Music**, in the section with Appearance, a menu picker: Automatic, On, Off; value shown. Below
  it, **Haptic Music** (a `Toggle`, only with a Taptic Engine).
- Footer: "Plays in Plain's own screens and the intro, never over a website or your audio.
  Automatic follows the Silent switch."
- Always shown and enabled: it acts on the intro too.
- This is a new Settings row. It is justified here because the owner asked for a global off, the
  glyph hides when nothing plays, and Off must stay findable.

### 6.4 Strings

| String | Where |
|---|---|
| "Music" | Settings row, the glyph's VoiceOver label and menu title |
| "Automatic", "On", "Off" | The Sound choice |
| "Haptic Music" | The toggle (not "Music Haptics", Apple's feature) |
| "Music plays only in Plain's own screens." | The glyph menu's footer |
| "Plays in Plain's own screens and the intro, never over a website or your audio. Automatic follows the Silent switch." | Settings footer |

---

## 7. Performance and energy

| Item | Plan | Check |
|---|---|---|
| Launch path | Nothing: no module work, no defaults read, no engine, until a place's dwell starts | `launchMs`, `searchFieldMs` A/B (device gate) |
| Sheet open | Nothing at open but one timer; files open when the dwell starts, off main | `sheet.open` intervals for Settings and History in the A/B |
| Main thread | Bools and enums; two timers; the touch recognizer's down and up | Time Profiler on the Duo: no AVFAudio or CoreHaptics frames on main |
| Memory while playing | About 10 MB (measured for the intro: engine, nine players, five decoders) plus the haptic engine (estimate 1 to 2 MB) | Footprint at 60 s in Settings, and 20 s after leaving (released) |
| CPU | About 1% of one core (measured for the intro) | Instruments, 10 min in a place |
| Grace | Engine idle at mixer zero for 15 s at most | The released footprint at grace + 1 s |
| Energy, estimate | Audio: decode and mix 10 to 20 mW, speaker amp at this level 20 to 50 mW. Haptics: at most 20 % duty at the lobby caps, 50 to 150 mW average. Total about 0.1 to 0.2 W: **0.1 to 0.2 Wh per hour of menu time, about 1 to 2 % of a 13 to 15 Wh battery**, beside the screen's 1 to 1.5 W | Power Profiler on the Duo: 10 min in Settings, lobby on (sound and haptics), sound only, haptics only, off. The first run sets `lobbyEnergy` in `perf/budgets.json` |
| Thermal | Negligible at these levels; off at `.serious` | Thermal state logged through the 10 min |
| Realistic use | Menu time is minutes a day; an hour is the worst case asked for | — |
| Perf budgets | None changes. New budget: `lobbyLeaveMs` (dismissal start to mixer at zero) ≤ 300 ms | Signpost `lobby.leave` |

---

## 8. Accessibility and risk

| Case | Behavior |
|---|---|
| VoiceOver | No sound (speech first); haptics play and hold on touch; the glyph is a labelled menu button |
| Reduce Motion | Irrelevant to sound and haptics (rule 9 of haptics); the glyph's fade is a crossfade |
| Reduce Loud Sounds (headphone level limit) | The system applies it; the lobby is already at -26 LUFS |
| Hearing devices (MFi hearing aids, Bluetooth LE route) | **Quiet** (sound) for the visit; haptics may play. Music piped into hearing aids competes with what they are for. Route type checked at begin and on route change; the check is verified on a device before shipping |
| Background Sounds (accessibility) | It is other audio: quiet |
| Mono Audio, balance | The system's; nothing to do |
| Guided Access | Quiet: a locked kiosk or a child's session should not gain music the user cannot reach the control for |
| Switch Control, Voice Control | Voice Control listens with the microphone: no public API says so; the session category change, if any, is the guard. Accepted limit, logged on the device once |
| Large text | The glyph keeps 44 pt; the Settings row grows like every row |

### 8.1 App Review

- Audio never plays in the background; the `audio` mode stays justified by web media and picture
  in picture (2.5.4).
- Automatic respects the Silent switch, as the HIG asks; On is the user's explicit choice.
- No private API; Core Haptics with the system's restricted glyph used for exactly music haptics
  (`intro-haptics.md`, As built, 1).
- Review notes: "Plain plays soft music in its settings and lists after a few seconds. It never
  plays over websites or other audio. Settings > Music turns it off."

### 8.2 Honest downsides

| Risk | How the defaults answer it |
|---|---|
| Music in Settings surprises people; some will find it odd in a browser | 3 s dwell (quick trips silent), 3 s fade-in, -26 LUFS, Silent switch respected by default, a glyph appearing with it, a Settings off |
| Music while someone is in a meeting or a library with the ringer on | Automatic follows Silent; the dwell and fade-in give a second to react; the glyph is in view |
| Haptics read as notifications or faults in a quiet room | Held during every touch; lighter than the intro; off in Low Power |
| Battery worry | Estimated 1 to 2 % an hour of menu time, measured before shipping, off in Low Power |
| Reviewers and press: "a browser with music" | It is opt-out, quiet and short-lived by design; the brand's character (the intro already has it) |

---

## 9. FixedChoices (proposed)

| Name | Value | Reason |
|---|---|---|
| `lobbyMusicEnabled` | true | The owner's ask |
| `lobbyDwell` | 3.0 s | Quick trips stay quiet: one toggle takes 1 to 2.5 s |
| `lobbyFadeIn` | 3.0 s | Arrives softly; time to reach the volume buttons or the glyph |
| `lobbyLeaveFade` | 0.25 s | Gone before the dismissing sheet uncovers the page |
| `lobbyReturnFade` | 0.6 s | A cancelled dismissal: back softly |
| `lobbySceneFade` | 1.2 s | Arrangement steps and place changes, on a bar line |
| `lobbyArrangementPasses` | 2 | A step every 40 s: no loop heard twice in a row |
| `lobbyArrangement` | a, b, a, d, b, c | Calm first, the tune rarely |
| `lobbyGrace` | 15 s | Settings, a page, History: the band kept playing; then released |
| `lobbyIdleRest` | 300 s | No one is there |
| `lobbyDuck` | -10 dB, in 0.1 s, out 0.6 s | Under any future Plain sound |
| `lobbyTouchQuiet` | 0.4 s | Felt only while hands are off; back on the next note |
| `lobbyHapticsLoopCap` | 0.75 | A step under the intro's 0.95: longer, calmer |
| `lobbyHapticsDownbeat` | 0.85 | The bar still felt clearly |
| `lobbyOverDimmedPage` | true | Owner decision 1 |
| `lobbyInConversations` | false | Owner decision 2 |
| `lobbyQuietOnHearingDevices` | true | §8 |
| `lobbyQuietUnderGuidedAccess` | true | §8 |
| `lobbyOffInLowPower` | true | Decorative sound and feel go first |
| `lobbyOffAtThermal` | `.serious` | Same |

Musical values (scenes, gains, loudness) live in `score.json`.

## 10. Owner decisions (3)

1. **Is a page dimmed under Settings "in a website"?** Settings, History and the rest open as
   sheets over the page; on the phone a dimmed sliver of it shows, on the Duo's inner screen it
   shows dimmed around the card. **Recommendation: no, it is in the app; the lobby plays.**
   Strictly "never with a page behind" would make Settings musical only when opened from the
   start screen, which is rare. Pages usable beside a sheet (the page menu, Site Comments at half
   height, the side pane) still keep it quiet.
2. **Messages conversations: music or not?** **Recommendation: quiet in conversations, music on
   the Messages list.** Reading a friend, typing, and post cards that play sound are not a lobby,
   and a long chat would be an hour of music. Alternative: `lobby-thin` in conversations, held
   while typing.
3. **Default.** **Recommendation: on, Automatic (follows Silent), Haptic Music on**, as the intro.
   Alternative: off until turned on in Settings; few would find it.

## 11. State rules entries (to add to `docs/state-rules.md` §6)

### Plain's places: lobby music and its glyph

| State | Music | Glyph (header) | Why |
|---|---|---|---|
| A place in front, every gate open, before 3 s | Quiet | Hidden | Quick trips stay quiet |
| Playing | Plays | Shown, trailing before Done | On the thing it acts on |
| Touch down or a list moving | Sound plays; feel held | Shown | UI first |
| Keyboard up in a place | `lobby-thin`; feel held | Shown | Typing |
| A page usable anywhere, page media, a call, dictation, an intro run | Quiet | Hidden | §1.1 |
| Sound Off and Haptic Music off | No run | Hidden; Settings > Music is the way back | Nothing to act on |
| Low Power, hot, Guided Access, a hearing device | Quiet (haptics too, except hearing devices) | Hidden | §8 |
| Start screen, search, switcher, page sheet, Reader, Site Comments, a conversation | Never | — | §1.2 |

### Settings → Music, Haptic Music

| Row | Rule |
|---|---|
| Music | Always shown and enabled; a menu picker; acts on the intro and the lobby |
| Haptic Music | Shown only with a Taptic Engine; enabled while Low Power is off (footer says why when on: "Haptic Music is off in Low Power Mode.") |

`ui-reference.md` gains Music in the Settings list, and haptics rule 13 gains "and in Plain's
places (docs/research/lobby-music.md)".

## 12. Signposts

| Name | Kind | What |
|---|---|---|
| `lobby.dwell` | Interval | Place in front to the music's first sample (or cancelled) |
| `lobby.leave` | Interval | Dismissal start to mixer at zero (budget `lobbyLeaveMs` ≤ 300 ms) |
| `lobby.hold` | Event | Reason: touch, scroll, keyboard, dictation, system sheet |
| `lobby.gate` | Event | Which rule of §1.1 closed it |
| `lobby.toggle` | Event | Glyph menu or Settings change |
| `lobby.rejoin` | Event | Returned within grace |

## 13. Tests

| What | How |
|---|---|
| Rules | `LobbyRules` unit tests: every row of §1.2 and §1.3, each gate of §1.1 alone and combined, the dwell (2.9 s quiet, 3.0 s begins), its reset by a page, place to place keeping it, grace (rejoin at 14.9 s, bar 1 at 15.1 s), idle rest, cancelled dismissals, an intro run cutting the lobby, generations |
| Presence | `LobbyPresence` unit tests on the shell's state: split with a page, side pane beside and at Full Width, medium vs large detent, two windows, picture in picture, Reader |
| Arrangement | Cycle order, the step every 2 passes on a bar line, the next visit's step |
| Companion | Lobby caps applied (every event ≤ 0.75, downbeats ≤ 0.85), no stingers, held by touch until 0.4 s after the last up and scroll idle, back on an onset |
| UI | `-PlainSoundtrack silent -PlainIntroHaptics fake -PlainLobbyDwell 0.3`: Settings reaches playing and shows the glyph; Done reaches silent within 300 ms; a 0.2 s visit never begins; History row opening a page leaves; the start screen and the switcher never begin; the Settings row changes the stored choice; Off hides the glyph |
| Layout | `scripts/matrix.sh --quick` for the Settings header with the glyph and the Music row (phones, SE, Duo outer and inner, iPad) |
| Perf | Device gate; A/B of `launchMs`, `searchFieldMs` and sheet opens against `messages` |

## 14. Device checks (lead, unattended where possible: `scripts/proofs-duo.sh`)

| # | Check | Pass |
|---|---|---|
| L1 | Settings 60 s, History, back and forth through a page within grace | Logged begin after 3 s, rejoin, release ≤ 15 s after the last leave |
| L2 | Leave by Done, swipe down, a History row, a link from another app | `lobby.leave` ≤ 300 ms; no audio frames after it |
| L3 | A video paused in a page, picture in picture, then Settings | Never begins |
| L4 | Dictation in History search | Hold from mic start; back after |
| L5 | Scroll History for 10 s with Haptic Music on | No companion onset while touching or decelerating (log) |
| L6 | Energy and thermal (§7) | Recorded; sets `lobbyEnergy` |
| L7 | Hearing-device route and a call in progress | Quiet (lead, once, needs the devices) |

No owner check list: the lead listens once on the Duo and tunes `lobby…` values.

## 15. Review history

| Round | Date | Blocking | Polish | What changed |
|---|---|---|---|---|
