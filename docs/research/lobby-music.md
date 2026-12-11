# Lobby music: Plain's own screens, heard and felt

Status: **withdrawn** (2026-12-05). Owner, 2026-12-05, reversing it the same day: "the music and the haptics that go along with it can
be kept to intros, not in any other screen, that can get annoying".
The code is removed (lane `msg-ux-rest`): `FeatureUI/Lobby/`, `LobbyRules`, the lobby cue, its
arrangement and scenes, `HapticProfile.lobby`, `PageMediaPresence`, the touch and scroll watch,
and the place hooks. Music and haptics play only in the onboarding intro and the update intros,
and in Passport's sign-up only when an intro leads there. This document is kept as a record.

Before: built (2026-12-05, branch `lobby-music-build`); the design below is revision 3 (branch
`lobby-music`), after Codex rounds 1 and 2 (§16).

Owner, 2026-12-05: "add music and haptics for when users go in our menus too, like lobby music in
Settings, and anywhere else when users are within our app, never in a website."

## Depends on

1. **The sound glyph** (lane `intro-sound-glyph`, in progress): one remembered sound choice with
   three states, **Automatic** (follows Silent Mode: `.ambient`), **On** (plays in Silent Mode:
   `.playback` with `.mixWithOthers`) and **Off**. This spec assumes that lane owns the session
   category per run, and that its "someone else owns the session" guard compares against the
   category Plain set for this run, not against `.ambient` alone (§5.5).
2. **The stronger companion** (same lane, commit `9fe85069` and work in progress): crisp
   transients, downbeats strongest, guitar strums felt where the brushes rest, a pattern
   refreshed every 30 s so the feel lasts as long as the music. The lobby reuses it with its own
   caps (§4).
3. **The live re-recording** (in progress): whatever replaces the rendered stems must still ship
   as synced stems plus `score.json` notes. §3.4 lists what the lobby needs from it.
4. **Messages and Passport screens** (`messages-placement.md`): not built. Their rows here are
   rules for when they are.
5. **Additions to `Soundtrack` and `WebEngine`** listed in §5.4 (none exist today: per-run
   stinger policy, hold and rejoin, arrangement steps, owner tokens, cancellable preparation, one
   page-media aggregate).

## Bottom line

- **Where:** Plain's own *places*: Settings and its pages, History, Favorites, Reading List,
  Archived Tabs, Downloads, Import, Passport (outside sign-up), the Messages list. Never while a
  web page can be seen or used except dimmed behind a full place sheet (owner decision 1), never
  with page media of any kind or system UI up, never in a call, under Siri, with the keyboard up
  (dictation), or under VoiceOver speech. Other apps' audio stops it within about 1 s (§8.3). Never on the browser's moving
  parts: start screen, search field, tab switcher, page menu.
- **Quick trips stay quiet:** the music starts 3 s after a place is in front and fades in over
  3 s. Flipping one toggle in Settings plays nothing.
- **Calmer:** a lobby arrangement of the same piece: guitar and bass, with the Rhodes and a
  distant tune taking turns, about 6 dB under the intro (-26 LUFS), stepping every 40 s. No
  stingers.
- **One clock:** moving between places keeps the music going. Leaving for a page cuts it in
  60 ms, at the tap or the swipe's start. Back within 15 s, it rejoins the clock that kept
  running.
- **Felt:** the intro's companion, a step lighter (loop cap 0.75), for as long as the music plays,
  except while a finger is on the glass or a list is still moving. UI haptics always win.
- **Controls:** one memory with the intro. In a place, a glyph shows in the header while music
  plays (sound or feel); its menu holds Sound and Haptic Music. Settings gets a **Music** section:
  a master switch (the global off), then Sound and Haptic Music.
- **Cost:** nothing at launch or at a sheet's open. About 10 MB and 1% of a core while it plays
  (measured for the intro), released 15 s after. Energy unmeasured: estimated 1 to 2% of the
  battery per hour of menu time, beside the screen (§7). Off in Low Power Mode and when hot.
- **Owner decisions (§10):** a page dimmed under Settings counts as in the app; conversations stay
  quiet; the default is on, accepting about 1 s of overlap with another app's mixable sound.

---

## 1. Where it plays

### 1.1 The one test

Lobby music sounds (or is felt) only while all of these hold, across **every** foreground scene of
Plain. `LobbyRules` evaluates them as one snapshot before **every** begin, unmute, rejoin and
pattern rebuild; a missing or stale input counts as false.

1. **A place is in front:** the topmost presented thing in at least one foreground-active window
   is a lobby place (§1.2), its open transition finished, and no dismissal of it has started.
2. **No page shows:** no foreground window (active or inactive) shows web content except dimmed
   under the system's modal dimming view of a full place sheet (owner decision 1, §1.3). A page
   beside a sheet, in either pane of a split, beside the side pane, in a second window, or in
   picture in picture counts as shown.
3. **No page media or capture:** the pool's aggregate (§5.4) says no tab in any window or pool
   has a frame with media playing or paused, is audible, is in picture in picture or fullscreen
   video, or captures camera or microphone (`Tab.isCapturingMedia`). Unknown (no report since the
   tab's last navigation commit) counts as media.
4. **No other audio Plain can see, and no call:** the soundtrack's conditions (other audio at
   begin, the silence hint mid-run, the session inactive, a route lost, media services reset);
   `isOtherAudioPlaying` read again every beat (0.625 s) while any lobby transport runs, heard or
   felt only; a call in progress (a `CXCallObserver` made at the first dwell of the launch, its
   delegate set and its `calls` read before the rule can be true, then kept; unknown blocks).
5. **No keyboard:** the keyboard is not up in any foreground window. This covers dictation
   (system and Plain's), whose state iOS does not publish reliably.
6. **No intro run:** the music arbiter (§5.3) has not granted the intro.
7. **Allowed:** Music is on (§6); for sound, the sound choice is not Off and VoiceOver is off and
   the route is not a hearing device; for feel, Haptic Music is on, a Taptic Engine exists;
   neither in Low Power Mode, at thermal `.serious` or worse, under Guided Access, or in a UI test
   without `-PlainSoundtrack silent` / `-PlainIntroHaptics fake`.
8. **No system UI over Plain** in any foreground window: the share sheet, a document picker,
   Quick Look, Apple's sign-in, a permission alert, a print panel. The shell reports each
   presentation it makes of a system controller; Plain's own overlays (toasts, menus, Plain
   alerts) do not count.

What a failing rule does, and what its return needs, is one table: §2.3. Each time a rule
clears, the whole snapshot is read again.

### 1.2 Per surface

**Place** = plays after the dwell. **Never** = quiet, with the reason. **Hold** = silent and
still, keeping the clock, and back by itself.

| Surface | Kind | Why |
|---|---|---|
| Settings, every pushed page (Search Engine, App Icon, Privacy Report, Import, About) | Place | The owner's example |
| History (sheet) | Place | The user's stuff, not a page |
| Favorites editor, Reading List, Archived Tabs, Downloads | Place | Same |
| Passport, signed in (profile, friends, blocked), or a later visit signed out | Place | An app place; sign-up has the intro's score |
| Messages list (full-screen paper on a phone) | Place | A place, like History |
| Messages conversation | Never (owner decision 2) | Talking, typing and post cards that play sound; an hour-long chat is not a lobby |
| Messages or History in the side pane beside a page (wide screens) | Never | A page shows beside it |
| Messages or History in the side pane at Full Width | Place | The page is under the opaque pane |
| First-run intro, update intros, Passport sign-up | Their own run | `intro-sound.md` |
| Start screen (new tab, empty tab) | Never | Seen at most launches and every New Tab; browsing starts there, often with the keyboard |
| Search field, search sheet, Browse for Me | Never | Typing toward a page |
| Tab switcher, the strip, the sidebar, Search Tabs | Never | Seconds long and full of pictures of pages; browsing, not a place |
| Page sheet (More), Site Settings, the page's Privacy Report, Find, Zoom | Never | About the page on screen, which shows beside them |
| Site Comments | Never | About the page; the page shows at the medium detent |
| Summary sheet, Reader, a post frame | Never | A website's content |
| Composer "Send to" from the page sheet | Never | About the page |
| Private Browsing's lock screen | Never | It guards pages |
| Toasts, context menus, the tabs menu | No change | They float over whatever decides |
| A Plain alert or sheet over a place (a confirmation, Rename) | No change, unless it raises the keyboard (rule 5) | Still the place |
| System UI over a place (share sheet, document picker, Quick Look, Apple's sign-in, a permission alert) | Hold | Not Plain's screen; Quick Look may play a file's audio |

### 1.3 What "a page shows" means (the shell computes it)

Each window's `BrowserViewController` owns its answer; nothing else guesses.

| Window state | Page shows? |
|---|---|
| A page tab on screen, nothing presented | Yes |
| A split: either pane has a page | Yes |
| The side pane beside a page | Yes |
| The side pane at Full Width over the page | No |
| A popover or a medium-detent sheet over a page | Yes |
| A place presented as a form or page sheet at its full size, the system's dimming view over the page | No (owner decision 1) |
| Reader, fullscreen video, picture in picture | Yes |
| The gallery or the start screen | No page, but both are Never (§1.2) |
| Background or disconnected window | Not counted |

**Deviation from the lane brief, stated plainly.** The brief lists "a page under a sheet" as
never. Every place opens as a sheet over the page, so the strict rule leaves Settings musical
only when opened from the start screen, against the owner's own example. This spec plays over a
page **dimmed behind a full place sheet** and nowhere else, and asks the owner (decision 1). With
the strict answer, `lobbyOverDimmedPage` is false and nothing else changes.

---

## 2. How it behaves

### 2.1 The dwell

- Starts when the §1.1 snapshot first holds for a visit.
- At **3 s** (`lobbyDwell`) the run begins at bar 1 and fades in over **3 s** (`lobbyFadeIn`);
  engine start adds 0.1 to 0.2 s. A new run's clock starts at its begin, so there is no wait for
  a downbeat.
- Place to place keeps the dwell running. A snapshot failure resets it.
- Preparation (opening files, off main) starts with the dwell and is owned by the visit: a dwell
  that ends without a run releases it (§5.4), so repeated short visits hold nothing.

Why 3 s: one toggle or one picked row takes 1 to 2.5 s (open, tap, Done).

### 2.2 Entering and leaving

| Moment | Sound | Felt |
|---|---|---|
| The dwell ends | Lobby scene, fade in 3 s | Starts when the fade passes half (1.5 s), on the next note |
| Place to place | Unchanged; a 1.2 s ramp if the scene differs. No stinger | Continues |
| Keyboard up, down | Hold, rejoin (§2.3) | Held, back on the next note |
| Done, a row that opens a page, a link from another app, a swipe-down's start (`presentationControllerWillDismiss`) | **Cut, 60 ms** (`soundtrackCutFade`), then held for grace (§2.3) | Muted at once |
| Swipe-down cancelled (the sheet springs back) | Rejoin over 0.6 s | Back on the next note |
| Background | Engine torn down (existing rule) | Engine released |

The cut starts before the sheet moves a frame, and the page under the sheet is dimmed until the
dismissal ends (0.35 s), so the page is never fully in view while music is heard. Residual:
Bluetooth output latency (100 to 200 ms) is already-rendered sound Plain cannot recall; with
AirPods the last 60 ms fade may be heard while the dim lifts. Accepted and logged (L2).

### 2.3 One clock: holds, grace, resume

- **One run per visit**, owned by `LobbyMusic`, never by a screen. Places only report themselves.
- **Moves are ramps.** Lobby cues carry a per-run stinger policy of none (§5.4).
- **A hold** keeps the run: mixer at zero, clock running, haptic players stopped. **An end**
  releases both engines; the next sound needs a new dwell and starts at bar 1 on the next
  arrangement step (§3.2).

Every way the lobby goes quiet, in one table. "Return" is when the reason clears and the whole
snapshot holds again.

| Reason | Going quiet | Kind | Return | Ends the run if not back within |
|---|---|---|---|---|
| A page shows (Done, a row, a link, a swipe-down's start) | Cut, 60 ms | Hold | A new dwell (3 s), then rejoin the running clock with a 3 s fade. Grace is extended while that dwell runs | 15 s (`lobbyGrace`), or the dwell failing after it |
| Swipe-down cancelled within that hold | — | (same hold) | No dwell: rejoin over 0.6 s | — |
| Keyboard up (rule 5) | Fade 0.25 s | Hold | No dwell: rejoin over 0.6 s | 60 s (`lobbyHoldLimit`) |
| System UI (rule 8) | Fade 0.4 s | Hold | No dwell: rejoin over 0.6 s | 60 s |
| Touch or a moving list | Feel only (§4.2) | Feel hold | The next onset 1.0 s after | Never (sound keeps the run) |
| Page media, capture (rule 3) | Cut, 60 ms | End | New dwell, bar 1 | — |
| Other audio, call, session inactive, route lost (rule 4) | Fade 0.4 s (cut for a call) | End | New dwell, bar 1 | — |
| Intro granted (rule 6) | Cut, 60 ms | End | New dwell after the intro has stopped | — |
| VoiceOver turns on, hearing-device route | Sound fades 0.4 s; feel continues | Sound ends, feel stays | Sound back only with a new run | — |
| Music off, Low Power, hot, Guided Access (rule 7) | Fade 0.4 s | End | New dwell, bar 1 | — |
| Background | Torn down | End | New dwell, bar 1 | — |
| Idle 5 min (§2.4) | Fade 3 s | End | Next touch: new dwell, bar 1 | — |

- **Interruptions and resumption.** The soundtrack's own resumption (a call ended, Siri gone)
  restarts nothing by itself for a lobby run: the run has ended, and only `LobbyRules` begins a
  new one.
- **Generations.** Every timer and callback (dwell, grace, hold limits, rejoin, dismissal start
  and cancel, touches, keyboard, scroll) carries the visit's generation and its window's scene
  id; stale ones do nothing.

### 2.4 Idle rest

No touch in any Plain window for **5 minutes** (`lobbyIdleRest`): the music fades out over 3 s
and the run ends. The next touch starts a new dwell. A phone set never to auto-lock does not play
to an empty room.

### 2.5 Under Plain's own sounds

Plain plays no UI sounds today (Messages plays none in the foreground). For any added later: the
lobby ducks 10 dB in 0.1 s and returns in 0.6 s (`lobbyDuck`). System sounds (keyboard clicks,
other apps' alerts) mix, as `.ambient` is meant to.

---

## 3. How it sounds

### 3.1 The lobby arrangement

The same piece (bossa in D, 96 BPM, 8-bar loop of 20 s), fewer players, lower.

| Scene | guitar | bass | brushes | rhodes | vibes (the tune) | Reads as |
|---|---|---|---|---|---|---|
| `lobby-a` | in | in | | low | | The band warming up |
| `lobby-b` | in | in | | in | | Warmer |
| `lobby-c` | in | in | low | in | | A little motion |
| `lobby-d` | in | in | | low | low | The tune from another room |

- **Level:** integrated -27 to -25 LUFS per scene (the intro: -21 to -19). Gains come from the
  mix script, measured like the intro's.
- **No stingers, no ending chord.** A place has no steps and no finish line.

### 3.2 Variety over time

- The arrangement steps every **2 loop passes (40 s)** through a, b, a, d, b, c (4 minutes), each
  step a 1.2 s ramp on a bar line.
- A visit after grace expiry starts on the step after the last played (kept for the launch).
- Honest limit: it is still one 20 s composition. The steps change its colour, not its tune; over
  an hour the loop will be recognized. The live take (§3.4) is the place to add a second
  section.

### 3.3 The intro and the lobby

They never sound together. The arbiter (§5.3) grants the intro first and invalidates any pending
lobby work (dwell, preparation, rejoin) before the intro's `begin`.

### 3.4 What the live re-recording must give the lobby

1. Synced stems with the same roles (guitar, bass, kit, keys, tune) and a seamless loop, so these
   scenes stay mixes. A separate, calmer **lobby take** of the same piece (softer comping, a
   second 8-bar section) is welcome as extra stems inside the size budget or a new one the lead
   sets.
2. `score.json` notes for every stem the companion reads (bass, guitar, the kit's cross-stick by
   name).
3. The lobby scenes in `score.json`, with gains measured into the lobby's window.
4. The checks of `intro-sound.md` §8 on every lobby scene.

Tempo and loop length are read from the score; nothing here assumes 96 BPM except the examples.

---

## 4. Haptics in places

### 4.1 What is felt

The companion as the `intro-sound-glyph` lane leaves it, a step lighter, because it runs longer
and the music is calmer:

| | Intro (lane `intro-sound-glyph`) | Lobby |
|---|---|---|
| Loop notes, cap | 0.95 | **0.75** |
| Downbeat | 1.0 | **0.85** |
| Sharpness | as the intro | as the intro (crisp) |
| Stingers, ending pluck | yes | none |
| Duty limit, minimum gap | 20 % of any 20 s, 60 ms | the same |

Values are `FixedChoices` (§9), tuned on the Duo by the lead.

### 4.2 UI first

A strong tap under a finger while a list scrolls reads as a detent or a fault. So the companion
is felt only while the user reads:

1. **Held while touching.** Each window has one passive recognizer (`cancelsTouchesInView = false`,
   `delaysTouchesBegan = false`, simultaneous with all) that keeps the **set** of active touches,
   including cancelled ones and a window's disconnection. While any window has a touch, the
   companion is muted (`isMuted`, the only level, as built).
2. **Held while a list moves.** Each place's list reports its phase (SwiftUI
   `onScrollPhaseChange` on that list; UIKit places: `scrollViewWillBeginDragging`, end of
   dragging, end of decelerating, end of a scroll animation). `LobbyRules` keeps one state per
   scroll view id; any non-idle holds.
   Every place must report its scroll views' phases (`LobbyPlace` registers each one); a place
   or scroll view whose phase is unknown keeps the feel held. A test opens every place and fails
   on any that never reports.
3. **Back** **1.0 s** (`lobbyTouchQuiet`) after the last touch up and every list idle, on the
   next onset, never mid-tail.
4. **Duck under UI haptics:** unchanged (`Haptic.observe`, 180 ms). In a place, almost every UI
   haptic follows a touch, and the touch has already held the feel, so those are felt alone by
   construction. The rest (an outcome after a wait: Clear History's `success`, an import's
   `success` or `failed`, a download finishing) rely on the duck, which crosses an actor hop and
   is best effort, as built: an onset already scheduled within that hop may land with the UI
   haptic. Its latency is logged (L5); if p95 is over 5 ms, those outcome haptics hold the feel
   from the moment their work starts (the model knows it is waiting) instead.
5. **Keyboard up:** held (rule 5 of §1.1).
6. **VoiceOver:** the feel plays (no sound), held during touches like everyone's.

The sound does not change during touches.

`ui-reference.md` haptics rule 13 says the companion is "always softer than the lightest UI
haptic". The owner's 2026-12-05 ask (strong and crisp) changes that; the `intro-sound-glyph` lane
rewrites the rule. This spec states priority by time instead: never during a touch or a moving
list (guaranteed), and quiet for 180 ms after any other UI haptic (best effort, rule 4). The lead checks on the Duo that a UI haptic
is felt clearly over a lobby that has just come back (L5).

---

## 5. Architecture

### 5.1 Pieces

| Piece | Module | What |
|---|---|---|
| `LobbyRules` | `Soundtrack` (pure) | State machine: the §1.1 snapshot, dwell, grace, holds, rest, generations. Inputs are values; outputs are commands. Unit tested |
| `LobbyMusic` | `FeatureUI`, `@MainActor` | Facade: owns the visit's run and preparation through the arbiter. Two main-run-loop timers, never per frame |
| `MusicArbiter` | `FeatureUI` (extends `IntroMusic`) | One owner of the soundtrack and the companion at a time (§5.3) |
| `LobbyPresence` | `ShellUI`, per window (`BrowserViewController+Lobby.swift`) | Computes §1.3 and the topmost place from what the shell presented, the panes and the side pane; reports on present, dismissal start, cancel and end, pane and fold changes |
| `LobbyPlace` | `FeatureUI` | `.lobbyPlace(.settings)` on each place's root: identity and its list's scroll phase. The shell's sheet identifiers cross-check it |
| `PageMediaPresence` | `WebEngine` | The aggregate of §1.1 rule 3 across every pool (§5.4) |
| `MusicGlyph` | `FeatureUI` | The header glyph and its menu (§6) |

Layers: ShellUI → FeatureUI → Soundtrack → BrowserCore; WebEngine publishes a value the shell
passes on. `Soundtrack` imports AVFAudio and CoreHaptics only.

### 5.2 Engine lifetime

| Phase | Audio engine | Haptic engine |
|---|---|---|
| Launch, browsing, a sheet before its dwell ends | None (files opening during a dwell, off main) | None |
| Playing | One `AVAudioEngine`, nine players (as the intro) | One `CHHapticEngine`, one player |
| Held (keyboard, system UI, grace ≤ 15 s) | Running at mixer zero, clock kept | Players stopped, engine idle |
| Ended (grace over, background, idle rest, Music off) | Stopped, released, files closed | Stopped, released |

### 5.3 The arbiter

- Two owners: `intro` and `lobby`. One holds the soundtrack and the companion at a time; each
  grant carries a token. Intro beats lobby.
- `grant(.intro)` first invalidates the lobby's token (its dwell, preparation, grace, rejoin and
  pattern work then do nothing), cuts a lobby run in 60 ms, then lets the intro begin.
- The lobby may be granted only while no intro run is live **or ringing out** (the intro's
  ending belongs to the intro until the soundtrack reports it stopped).
- `IntroMusic.commandArrived()` cuts whichever run is live. `introSceneDisconnected()` cuts only
  if the intro holds the grant; a lobby window's disconnection only removes that window's report.

### 5.4 Additions this needs (none exist today)

| Where | Addition | Why |
|---|---|---|
| `Soundtrack` | Per-run stinger policy (`SoundtrackPlayer.scene` today picks from the global `score.stingers`) | No stingers in places |
| `Soundtrack` | `hold()` / `rejoin(fade:)`: mixer to zero and back, the clock kept, with generations | Grace, keyboard, system UI |
| `Soundtrack` | Arrangement steps on bar lines from a list of scenes | §3.2 |
| `Soundtrack` | Bar-rate `isOtherAudioPlaying` check while a lobby run sounds | §1.1 rule 4 |
| `Soundtrack` | Preparation with an owner token and `releasePrepared(token)` | Short visits hold nothing |
| `HapticCompanion` | Caps per run (lobby caps) and a hold set that includes touches and scroll | §4 |
| `WebEngine` | `PageMediaPresence`: per tab, playing, paused, audible, PiP, fullscreen, capturing, or unknown since the last commit; one main-actor value over every pool (the hidden pages' pool reports none: media off there) with a generation | §1.1 rule 3 |

### 5.5 The session category with the sound choice

| Sound | Category for the run | Silent Mode |
|---|---|---|
| Automatic | `.ambient` | Mutes it (the system) |
| On | `.playback`, `.mixWithOthers` | Plays |
| Off | none: the graphless transport for the feel, or no run with Haptic Music off | — |

- `.mixWithOthers` keeps Plain from interrupting other audio. It does not stop others from
  mixing with Plain: that is rule 4's job, within its limits (§8.3).
- Plain declares the `audio` background mode for web media and picture in picture. The lobby
  never uses it: the engine is torn down on background, so On never plays outside Plain.
- Plain never deactivates the session or puts a category back (existing rule); the handover
  guard compares against the category Plain set for this run.

---

## 6. Controls

### 6.1 One memory

The lobby uses the intro's stored choices: the sound choice (lane `intro-sound-glyph`) and Haptic
Music (`FixedChoices.introHapticsOffKey`), saved and shared by every glyph and Settings > Music
(owner, 2026-12-05: one global choice; the brief "local to the screen" rule was dropped the same
day), plus one new bool, **Music** (on by default), the master
switch for both, in the intro too. A choice made on the intro's glyphs holds in places and the
reverse.

### 6.2 The glyph in a place

| | Rule | Why |
|---|---|---|
| Where | The place's pinned header, trailing, immediately before Done. Its 44 pt slot is reserved in every place header, empty while hidden, so Done and the title never move | On the thing it acts on; nothing shifts under a finger |
| When | While the lobby plays for this place, heard or felt, including its fade-in and holds. It fades in with the music (0.3 s, a crossfade with Reduce Motion), never while a touch is down (it waits for the touch up), and leaves when the run ends | A control earns its place: with nothing playing it would act on nothing. It appears exactly when there is music |
| Symbol | The sound glyph's own symbol for the current sound choice (lane `intro-sound-glyph`); with Sound Off and the feel playing, `apple.haptics.and.music.note` | One meaning, the intro's |
| Tap | A menu, no haptic of its own: **Sound**: Automatic ("Follows Silent Mode"), On ("Plays in Silent Mode"), Off, the current one checked; **Haptic Music** (a toggle item, only with a Taptic Engine); **Turn Off Music** (the master). Checks update at once; the menu's layout does not move while the music changes under it. Turn Off Music closes the menu, then the glyph leaves | Three states and a toggle need words |
| VoiceOver | Label "Music"; value "Sound Automatic, Haptic Music On" (each part as it is) | — |
| Narrow headers | The title truncates first | — |

### 6.3 Settings → Music (the global off)

| Row | Rule |
|---|---|
| **Music** (a `Toggle`) | Always shown and enabled. Off: nothing plays anywhere, the intro included, and the place glyph never shows |
| **Sound** (menu picker: Automatic, On, Off) | Shown while Music is on |
| **Haptic Music** (a `Toggle`) | Shown while Music is on and the phone has a Taptic Engine. Always enabled |
| Turning Music on with Sound Off and Haptic Music off | Sound goes back to Automatic, so Music on always plays something |
| Footer | "Music plays in the intro and in places like Settings and History, never over a website." In Low Power Mode it adds "Music pauses in Low Power Mode." (all devices) |

It sits in its own section after Appearance and Page Appearance. A new Settings section is
justified: the owner asked for a global off, the glyph hides when nothing plays, and Off must stay
findable.

### 6.4 Strings

| String | Where |
|---|---|
| "Music" | Settings switch, the glyph's VoiceOver label, the menu title |
| "Sound"; "Automatic", "On", "Off"; "Follows Silent Mode", "Plays in Silent Mode" | Settings and the menu |
| "Haptic Music" | Toggle (not "Music Haptics", Apple's feature) |
| "Turn Off Music" | The glyph's menu |
| "Music plays in the intro and in places like Settings and History, never over a website." | Settings footer |
| "Music pauses in Low Power Mode." | Footer addition in Low Power Mode |

---

## 7. Performance and energy

The perf budgets do not change. Nothing new goes into `perf/budgets.json`; the numbers below
are diagnostics recorded in `docs/perf-log.md`. Before `dev`: the simulator A/B,
`scripts/perf-ab.sh origin/dev` (exit 1 or 4 blocks), as AGENTS.md says while the Duo is away;
the device gate and the L checks run in the device pass at the end.

| Item | Plan | Check |
|---|---|---|
| Launch path | Nothing: no defaults read, no engine, no observer, until a place's dwell starts | `launchMs`, `searchFieldMs` in the gate |
| Sheet open | One timer at open; files open when the dwell starts, off main | The sheet open signposts for Settings and History, before and after |
| Main thread | Bools and enums; two timers; touch down and up | Time Profiler on the Duo: no AVFAudio or CoreHaptics frames on main |
| Memory while playing | About 10 MB (measured for the intro) plus the haptic engine (unmeasured) | Footprint at 60 s in Settings; after grace + 1 s, back to the base |
| CPU | About 1% of one core (measured for the intro, simulator); a held engine renders silence at about the same cost, for at most 15 s (page) or 60 s (keyboard, system UI) | Instruments, 10 min in Settings |
| Energy (estimate, **unverified**) | Audio decode, mix and a quiet speaker: tens of mW. Haptics at ≤ 20 % duty at the lobby caps: the larger and less certain part. Order of 0.1 to 0.2 W in total, so 1 to 2 % of a 13 to 15 Wh battery per hour of menu time, beside the screen's 1 to 1.5 W | Power Profiler on the Duo, 10 min each: sound and feel, sound only, feel only, off. Recorded in the perf log |
| Thermal | Expected nil; off at `.serious` | Thermal state logged through the 10 min |
| Leave | Dismissal start to mixer at zero ≤ 100 ms (a 60 ms cut plus scheduling) | Signpost `lobby.leave`, recorded |

---

## 8. Accessibility and risk

| Case | Behavior |
|---|---|
| VoiceOver | No sound; the feel plays and holds on touch; the glyph is a labelled menu button |
| Reduce Motion | Sound and feel unchanged (haptics rule 9); the glyph crossfades |
| Reduce Loud Sounds | The system's limit applies; the lobby is already at -26 LUFS |
| Hearing devices | No sound while the route's output is a hearing device (`AVAudioSession.Port.bluetoothLE`, which iOS uses for MFi hearing devices; any route Plain cannot classify plays as normal). Checked at begin and on route change. The feel may play and the glyph shows for it. The port's use is verified on a device before shipping (L7) |
| Background Sounds (accessibility) | Other audio: quiet |
| Guided Access | Quiet: a locked session should not gain music whose control may be out of reach |
| Voice Control | It listens with the microphone; no API says so. Accepted limit, observed once on the device |
| Large text | The glyph keeps 44 pt; the Settings rows grow like every row |

### 8.1 App Review

- No audio in the background; the `audio` mode stays justified by web media and picture in
  picture (2.5.4).
- Automatic follows Silent Mode, as the HIG asks; On is the user's explicit choice.
- No private API; the restricted haptics glyph is used for music-based haptics only.
- Review notes: "Plain plays soft music in its settings and lists after a few seconds. It never
  plays over websites, and stops when other audio starts. Settings > Music turns it off."

### 8.2 Honest downsides

| Risk | What the defaults do | What remains |
|---|---|---|
| Music in Settings surprises people in a browser | 3 s dwell, 3 s fade, -26 LUFS, Silent Mode respected, a glyph that appears with it, a master off | Some will find it odd however quiet; one reviewer recommends Off by default (decision 3) |
| Ringer on in a quiet room | The dwell and fade give a moment; the glyph is in view | It will sometimes be heard where it should not be |
| Felt rhythm mistaken for a notification or a fault | Held during every touch and moving list; lighter than the intro; off in Low Power | Vibration while reading can still tire or confuse |
| One composition repeated | Arrangement steps every 40 s | The tune is recognizable over long visits |
| Battery worry | Estimated 1 to 2 % an hour of menu time; off in Low Power | Unmeasured until L6 |

### 8.3 Limits of "never over your audio"

- Non-mixable audio (music, podcasts) starting mid-visit sends the silence hint: the lobby fades
  in 0.4 s.
- Mixable audio from another app starting mid-visit is not reported. The beat-rate check finds
  it within 0.625 s and the fade takes 0.4 s, so the two can mix for about 1 s; a sound shorter
  than a beat (a game's effect, a navigation prompt) can pass unseen. Rare while Plain is in front
  (music and podcast apps do not mix), but real: owner decision 3 accepts it or turns the lobby
  off by default. Measured once (L3).
- The footer and the review notes therefore promise "never over a website", not "never over your
  audio".
- Audio already playing at begin, a call, a page's media: never overlap.

---

## 9. FixedChoices (proposed)

| Name | Value | Reason |
|---|---|---|
| `lobbyMusicEnabled` | true | The owner's ask |
| `musicDefaultOn` | true | Owner decision 3 |
| `lobbyDwell` | 3.0 s | Quick trips stay quiet: one toggle takes 1 to 2.5 s |
| `lobbyFadeIn` | 3.0 s | Arrives softly; time to reach the volume buttons or the glyph |
| `lobbyLeaveCut` | = `soundtrackCutFade` (0.06 s) | Gone before the dismissing sheet moves |
| `lobbyKeyboardFade` | 0.25 s | Out of the way of typing and dictation |
| `lobbyReturnFade` | 0.6 s | Back softly after a hold |
| `lobbySceneFade` | 1.2 s | Steps and place changes, on a bar line |
| `lobbyArrangementPasses` | 2 | A step every 40 s |
| `lobbyArrangement` | a, b, a, d, b, c | Calm first, the tune rarely |
| `lobbyGrace` | 15 s | The band kept playing; then released |
| `lobbyIdleRest` | 300 s | No one is there |
| `lobbyOtherAudioCheck` | every beat (0.625 s) | Finds mixable audio within about 1 s with the fade; cheap (one property read) |
| `lobbyHoldLimit` | 60 s | A keyboard or system sheet left up does not keep an engine running silent |
| `lobbyDuck` | -10 dB, in 0.1 s, out 0.6 s | Under any future Plain sound |
| `lobbyTouchQuiet` | 1.0 s | Felt only while hands are off and lists still |
| `lobbyHapticsLoopCap` | 0.75 | A step under the intro's 0.95: longer, calmer |
| `lobbyHapticsDownbeat` | 0.85 | The bar still felt |
| `lobbyOverDimmedPage` | true | Owner decision 1 |
| `lobbyInConversations` | false | Owner decision 2 |
| `lobbyQuietOnHearingDevices` | true | §8 |
| `lobbyQuietUnderGuidedAccess` | true | §8 |
| `lobbyOffInLowPower` | true | Decorative sound and feel go first |
| `lobbyOffAtThermal` | `.serious` | Same |

## 10. Owner decisions (3)

1. **Is a page dimmed under Settings "in a website"?** Places open as sheets over the page; on
   the phone a dimmed sliver shows, on the Duo's inner screen it shows dimmed around the card.
   **Recommendation: no, it is in the app; the lobby plays.** The strict answer makes Settings
   musical only when opened from the start screen. Pages beside a sheet (the page menu, Site
   Comments, the side pane) keep it quiet either way.
2. **Messages conversations?** **Recommendation: quiet in conversations; music on the list.**
   Reading a friend, typing and post cards that play sound are not a lobby, and a long chat would
   be an hour of music. Alternative: the lobby in conversations too, held while typing.
3. **Default, and its one audio limit.** **Recommendation: on (Sound Automatic, Haptic Music
   on)**, as the intro, because the owner asked for the experience, not an option, accepting that
   another app's mixable sound starting mid-visit can overlap the lobby for about 1 s (§8.3). The
   UX reviewer recommends **off** until turned on in Settings: recurring music in a browser's
   lists is more intrusive than a one-time intro, and few would find the switch. Off by default
   also removes the overlap question for everyone who never turns it on.

## 11. State rules entries (for `docs/state-rules.md` §6)

### Plain's places: lobby music and its glyph

| State | Music | Glyph | Why |
|---|---|---|---|
| A place in front, all rules hold, before 3 s | Quiet | Hidden (slot kept) | Quick trips stay quiet |
| Playing | Sound and feel | Shown, before Done | On the thing it acts on |
| Touch down or a list moving | Sound; feel held | Shown (an appearance waits for touch up) | UI first |
| Keyboard or system UI up | Held (§2.3) | Shown | Typing, dictation, not Plain's screen |
| A page shows, page media, a call, other audio, an intro run | Quiet | Hidden | §1.1 |
| VoiceOver, a hearing device | Feel only | Shown while the feel plays | Speech and hearing first |
| Music off in Settings, or Sound Off and Haptic Music off | No run | Hidden; Settings > Music is the way back | Nothing to act on |
| Low Power, hot, Guided Access | Quiet | Hidden | §8 |
| Start screen, search, switcher, page sheet, Reader, Site Comments, a conversation | Never | — | §1.2 |

### Settings → Music

Rows and rules in §6.3. `ui-reference.md`: Music joins the Settings list, and the fixed-choices
sentence on haptics names Plain's places beside the intro.

## 12. Signposts

| Name | Kind | What |
|---|---|---|
| `lobby.dwell` | Interval | Place in front to the first sample, or cancelled |
| `lobby.leave` | Interval | Dismissal start to mixer at zero |
| `lobby.hold` | Event | Reason: touch, scroll, keyboard, system UI, page |
| `lobby.gate` | Event | Which rule of §1.1 closed it |
| `lobby.rejoin` | Event | Back within grace |
| `lobby.toggle` | Event | A choice changed, from the glyph or Settings |

## 13. Tests

| What | How |
|---|---|
| Rules | `LobbyRules`: each §1.2 row; each §1.1 rule alone and combined, in every phase; every row of the §2.3 table (going quiet, return, deadline); system UI in one window with a place in another; the snapshot read before begin, unmute, rejoin and rebuild; unknown inputs blocking; the dwell (2.9 s quiet; begin at 3.0 s); its reset; grace (rejoin at 14.9 s, extended through a dwell started at 14.9 s; bar 1 after expiry); idle rest; cancelled dismissals; stale generations and scene ids |
| Arbiter | Intro granted during a lobby dwell, preparation, play, grace and rejoin: lobby work then does nothing; the lobby refused while the intro rings out; `commandArrived` cuts either; a lobby window's disconnection leaves the intro alone |
| Preparation | 20 visits of 1 s each: nothing held after the last; a visit overlapping the intro's preparation |
| Presence | `LobbyPresence` on the shell's state: split with a page, side pane beside and at Full Width, medium vs full detent, two windows (one with a page), PiP, Reader |
| Media | `PageMediaPresence`: paused media, PiP, capture, a report arriving late, a navigation clearing reports (unknown until the next), a background tab, the hidden pool |
| Arrangement | Order, a step every 2 passes on a bar line, the next visit's step |
| Companion | Caps (every event ≤ 0.75, downbeats ≤ 0.85), no stingers; held by overlapping touches across two windows, a cancelled touch, per-list scroll states, an unknown phase; back 1.0 s after on an onset; every place reports its scroll phases (UI test opens each) |
| UI | `-PlainSoundtrack silent -PlainIntroHaptics fake -PlainLobbyDwell 0.3`: Settings plays and shows the glyph; Done silences within 100 ms; a 0.2 s visit never begins; a History row that opens a page leaves; the start screen and the switcher never begin; the keyboard in History holds; Settings > Music off hides the glyph and stops everything; Sound and Haptic Music rows hide with Music off |
| Layout | `scripts/matrix.sh --quick` for a place header with the glyph and the Music section (phones, SE, Duo outer and inner, iPad) |
| Perf | `scripts/perf-ab.sh origin/dev` before `dev`; the device gate in the device pass; sheet open signposts before and after |

## 14. Device checks (lead, in the device pass; `scripts/proofs-duo.sh` where unattended)

| # | Check | Pass |
|---|---|---|
| L1 | Settings 60 s; Settings → page → History inside grace | Begin at 3 s; rejoin; release ≤ 15 s after the last leave |
| L2 | Leave by Done, swipe down (and cancel), a History row, a link from another app; speaker and AirPods | `lobby.leave` ≤ 100 ms; no output after it on the speaker; AirPods tail recorded |
| L3 | A paused page video, picture in picture, a mixable app's audio started mid-visit | Never begins; the mixable case silent within about 1 s |
| L4 | Keyboard and dictation in History search | Held from keyboard up |
| L5 | Scroll History 10 s with Haptic Music on; a UI haptic right after the lobby comes back | No companion onset while touching or moving (log); duck latency logged |
| L6 | Energy and thermal (§7) | Recorded in the perf log |
| L7 | A hearing-device route; a call in progress | Quiet sound (route port logged); quiet |

No owner check list: the lead listens once on the Duo and tunes the `lobby…` values.

## 15. Open items

1. The hearing-device port (L7).
2. The live re-recording's stems and whether it brings a lobby take (§3.4).
3. Round 2's fixes were not reviewed again (round limit); the code review checks them.

## 16. Review history

| Round | Date | Blocking | Polish | What changed |
|---|---|---|---|---|
| 1 (adversarial + UX) | 2026-12-05 | 11 + 3 | 3 + 4 | One snapshot of all rules before every begin, unmute, rejoin and rebuild, with generations and scene ids; the leave is a 60 ms cut at the dismissal's start (Bluetooth tail an accepted limit); "never over your audio" made honest (bar-rate check, limit stated); keyboard up holds everything (dictation is not observable); a page-media aggregate in WebEngine including paused, PiP, capture and unknown; a music arbiter with tokens, intro first, ring-out included; grace extended through a dwell, resumption gated by the rules; preparation owned and released; the Soundtrack additions listed as new, not existing; touch sets and per-list scroll states, 1.0 s tail; no budget changes, energy marked unverified; the Settings Music master switch is the global off, Sound and Haptic Music under it; glyph shown whenever sound or feel plays, slot reserved, appearance waits for touch up; wording "Follows Silent Mode" / "Plays in Silent Mode"; downsides list what remains. Not changed: dimmed page under a place sheet (owner decision 1, deviation stated); default on (owner decision 3, the reviewer's dissent stated) |
| 2 (adversarial + UX) | 2026-12-05 | 6 + 2 | 1 + 3 | One table for every way the lobby goes quiet (hold or end, fade, return with or without dwell, deadline); hold limit 60 s; system UI over any window as a rule of its own; other-audio check every beat and for feel-only runs too, the ~1 s overlap stated and put in owner decision 3, "your audio" dropped from the promises; UI-haptic priority guaranteed for touches and best effort for outcome haptics, with a fallback; scroll phase required from every place, unknown holds; call observer made at the first dwell, not at launch; the simulator A/B as the gate before `dev`; Music on restores Sound Automatic when both outputs were off; menu checks update at once; Low Power footer for both outputs. The round limit (2) was reached: these fixes were not reviewed again |

**Owner decisions (2026-12-05):** (1) yes, music plays over a page dimmed behind a full Settings-type sheet; (2) the Messages list plays, conversations stay quiet; (3) on by default (Sound Automatic, Haptic Music on), the UX dissent noted.

## As built (2026-12-05, branch `lobby-music-build`)

The owner's three decisions stand. Where this design and the later rules of the intro's music
disagree (`intro-sound.md` "Conditions", "The music glyph", "Fades"; `docs/decisions.md`, "Intro
music: always recoverable, one saved choice, fades, timing"), the later rules were built.

| Design (above) | Built | Why |
|---|---|---|
| Fade-in 3 s; return 0.6 s | Every way in is the soundtrack's 1.6 s equal-power fade-in | Fades, never cuts; one set of fades |
| Other audio, a lock, the background, an interruption end the run | The soundtrack silences the run and brings it back by itself (0.8 s, 0.5 s, from bar 1 on return) | Everything recovers |
| A Music master switch in Settings; "Turn Off Music" in the glyph's menu | Not built. Settings > Music keeps Sound and Haptic Music | One saved choice; the fewest settings |
| The glyph hides when nothing plays by choice | Shown whenever a run exists, `speaker.slash` for Off | A glyph never hides for a choice |
| The glyph is a menu | A tap cycles the sound as the intro's glyph does; a long press opens the menu (Sound, Haptic Music) | One tap brings it back |
| A step every 2 passes of a 20 s loop | Every pass of the 40 s loop (the quartet's 16 bars) | The same 40 s |
| Each place reports its lists' scroll phases | One touch recognizer per window, and a look at the sheet's scroll views every 0.2 s after a touch until they are still | No hook per list; nothing can forget to report |
| `LobbyPresence` in the shell computes "a page shows" | The place's own sheet says whether it is a full sheet; any other foreground window of Plain's without a place counts as a page | Every place is a sheet today; the shell needs no new state |
| Page media: paused, and unknown since the last navigation | Playing (heard or muted), picture in picture, fullscreen, capture | The engine does not know a paused player |
| System UI over a place holds (rule 8); a hearing-device route is quiet; a duck under Plain's sounds | Not built | Listed in `docs/decisions.md` |

Pieces:

| Piece | Where |
|---|---|
| `LobbyRules` (pure): snapshot, dwell, holds, grace, idle rest, the feel's pause | `Soundtrack/LobbyRules.swift` |
| `SoundtrackCue.lobby`, `LobbyArrangement`, the run's `hold`/`rejoin`, owned preparation, the beat-rate look for other audio, the arrangement's steps | `Soundtrack/Soundtrack*.swift` |
| `HapticProfile.lobby`, the touch condition, the hold's envelope | `Soundtrack/HapticCompanion*.swift` |
| `PageMediaPresence` | `WebEngine/PageMediaPresence.swift` |
| `LobbyMusic` (the owner), `.lobbyPlace(_:)` and its probe, `LobbyGlyph` | `FeatureUI/Lobby/` |
| The arbiter | `FeatureUI/Intro/IntroMusic.swift` (`holdsMusic`) |
| The shell's hand-over of page media | `ShellUI/LobbySetup.swift` |
| The lobby scenes and their loudness check | `score.json`, `scripts/soundtrack.swift` (`lobby`, `check`) |

For Messages and Passport: `LobbyMusic.enter(.messagesList, in: window)` once the list is in
front and no page shows, `LobbyMusic.leave(.messagesList)` the instant it starts to go or a
conversation opens, and `LobbyGlyph()` in the header before Done (`.passport` the same).

Tests: `LobbyRulesTests`, `LobbySoundtrackTests`, the lobby cases of `HapticCompanionRulesTests`
(SoundtrackTests); `PageMediaPresenceTests` (WebEngineTests); `LobbyPlaceTests` (FeatureUITests);
`LobbyMusicTests` (UI: Settings plays after the dwell and shows the glyph, Off stays shown, a
pushed page is the same place, Done holds at once, a quick trip stays quiet, History plays and
its keyboard holds).

Code review (Codex, one round, 2026-12-05): five should-fix findings, all fixed. A hold past its
deadline whose timer had not fired (Plain suspended) could rejoin: now it ends and the return is a
new visit. A first place shown during an intro's ring-out was never woken: the owner follows the
soundtrack from its first place. A held lobby's feel could come back over a page after Control
Center or a Haptic Music change: the companion remembers the hold. Two windows overwrote each
other's touch and scroll state: touches are counted over every window and each window has its own
scroll look. A gate's cut left the feel's 0.3 s fade: the feel is muted first. Its note on the UI
test stands: "Done holds at once" is checked from the engine's log, not from the output's timing
(L2 measures that on the device).

Left for the device pass: L1 to L7 above, and tuning the `lobby…` values by ear and hand. Also
for the matrix: a place header now keeps 44 pt for the glyph beside Done, so a long title has
less room on the narrowest screens (it scales, then truncates, as before).
