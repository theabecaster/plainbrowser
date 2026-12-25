# Update intros

**Built** (2026-12-05: `docs/decisions.md`, "Update intros, and Messages in the intro";
`FeatureUI/Intro/UpdateIntroAttempt.swift`), with Messages as its first instance.

Original status: plan, revision 4, 2026-12-04, branch `messages` (lane `msg-update-intro-2`). Planning
only; built in phase 1 of Messages (`messages.md` §12) with its first instance. Generalizes
revision 4 of `messages-update-intro.md`, which is now the first instance and keeps only what is
Messages' own.

## Purpose

Owner, 2026-12-04: the Messages update intro becomes a reusable "what's new" screen. Today it
shows Messages. Later the owner orders new ones, for selected features only: never one for every
feature, never on the lead's own initiative. Once a person has seen one, it never shows again on
later versions. A new one shows only when the owner orders a new one. The onboarding intro and
the update intro both play the bossa nova soundtrack.

This doc is the mechanism: what an update intro is, who sees it, when, how it is presented and
dismissed, what it costs at launch, and how the lead adds the next one. Each instance has its own
doc for its slides, eligibility and strings. Instances:

| Id | Feature | Doc |
|---|---|---|
| `messages-2026-12` | Messages | `messages-update-intro.md` |
| `packages-2026-12` | Packages | `packages-update-intro.md` |
| `setup-2026-12` | The intro's setup pages | "Setup", below |
| `frameless-2026-12` | Hiding the controls while reading | "Frameless", below |

### Frameless (`frameless-2026-12`, sequence 4)

One informational slide, closed by Done: the headline, a small page that does it, one line. For everyone who
finished the intro before it; it waits while VoiceOver or Switch Control runs, where nothing hides the
controls. Words approved by the owner, 2026-12-24.

| Where | English | Spanish |
|---|---|---|
| Headline | Just the *page* | Solo la *página* |
| Line | Push the address bar off the screen, or tap Hide Controls in More: the clock and every control go away. Tap the bottom edge to bring them back. | Empuja la barra de direcciones fuera de la pantalla, o toca Ocultar controles en Más: se van la hora y todos los controles. Toca el borde inferior para que vuelvan. |

The picture (`FramelessDemo`) is the page with its clock and bar: a finger pushes the bar off its edge, the frame
opens and only the page is left, a tap on the bottom edge brings the rest back, it rests and begins again
(owner, 2026-12-24). The app's own frame, glyphs and paper; lines for text. It runs only while on screen and
Plain is in front. Reduce Motion: the page alone, still.

Tests: `UpdateIntrosHistoryTests` (`FeatureUITests`), `UpdateIntroTests/testFramelessDoneEndsInTheSearch`.

### Setup (`setup-2026-12`, sequence 3)

The intro's two setup pages (docs/decisions.md, "The intro ends in setup"), once, for people whose
intro ended before it had them. After any earlier intro they have not seen.

| Person | Sees |
|---|---|
| Plain not the default (or not known), no account | The default page, then the account page |
| Not the default, a session or account key here | The default page |
| The default, no account | The account page |
| Both done | Nothing; marked seen |
| No account and offline, or the Keychain can't be read | Nothing yet; the next calm start tries again |

The pages are chosen right before the intro shows (`UpdateIntroEligibility.dueSlides`), so an account
made during the splash drops its page. It is not news: the pages look as they do in the intro
("Setup", rings with two pages, no "New in Plain", no Skip; Not Now goes on). It is spent once it
shows, as every update intro is.

## Depends on

| Doc | What this plan assumes |
|---|---|
| `intro.md`, `FeatureUI/Intro` | The onboarding intro: `IntroViewController`, `IntroModel.Step`, `IntroLayout`, `IntroMotion`, the dissolve, `IntroGate` (`PlainIntroSeen`) |
| `intro-sound.md` (lane `msg-intro-sound`) | The soundtrack: onboarding plays its own fixed score; update intros play the update ladder `Cue.update(slide:of:)` for any slide count, with no new render per intro (its §2 "Update intros", §7). `begin` / `move` / `accent` / `end(.resolve | .fade | .cut)` |
| `intro-haptics.md` (lane `msg-intro-haptics`) | The haptic companion: it already maps the update rungs `update-1` to `update-5` (its §2.2), so any slide count needs nothing new. Its glyph sits trailing in the update intro's top row (its §6). With two or more slides, Skip is there too, and the glyph leads Skip, as in onboarding (a change this plan asks of that lane: its §6 assumes no Skip) |
| `docs/state-rules.md` "Launch and return", "Launch splash" | `LaunchRules` decides the opening screen; the splash plays on a startup only, ends early on a touch, typing, a link or a resize, and is missed when its pictures are late |

## Bottom line

- **What an update intro is:** an id, 1 to N slides (each a reusable intro step type), its own
  eligibility rules, and a ship flag in `FixedChoices`. One slide is the norm; more only when the
  owner's order asks. Declared in one file,
  `UpdateIntros.swift`. **At most one is current.**
- **Who:** an install whose onboarding finished or was skipped, that has not seen the current
  intro's id, and that the intro's own eligibility allows. **Once per id per device, counted the
  moment it is visible.** A new user's onboarding marks the current id as seen.
- **In turn, not replacing** (lead, 2026-12-18, with Packages' intro): every declared intro stays
  declared (`UpdateIntros.declared`, in sequence order), and the current one is the oldest this
  device has not seen. Someone who never saw the older one sees it first, and the newer one on a
  later launch; at most one shows per launch. An intro whose check answers "not needed" hands the
  same launch to the next one (§3.3, "Falling through"). Onboarding marks every declared intro
  seen. The
  older text below that says a new intro retires the old one is superseded by this.
- **When:** the **first cold launch** after the update (owner, 2026-12-07): a cold launch from
  the Home Screen or the app switcher, with no link waiting, whatever it opens to (a search, a
  fresh search over the last tab, or the last tab itself). It comes in as the splash ends; the
  first frame does not change. A launch where it cannot show (a link, offline, the app left
  during the splash) defers it to the next cold launch.
- **How:** the intro's own window and motion, with "New in Plain" in the rings' place, the
  slides' own buttons, and "Done" at the end. Plays the update ladder of the soundtrack.
- **After:** the browser's search, keyboard rising. No tip, badge, reminder or second showing.
- **Only the owner orders one.** The lead never adds one on its own initiative (§13 checklist).

## 1. The model

### 1.1 An update intro

```swift
// FeatureUI/Intro/UpdateIntros.swift
struct UpdateIntro {
    let id: String              // "<feature>-<yyyy-mm>", never reused: "messages-2026-12"
    let sequence: Int           // strictly increasing across all intros ever declared: 1, 2, ...
    let slides: [IntroModel.Step]          // 1...N, never empty
    let ships: Bool             // a FixedChoices flag, e.g. updateIntroMessagesShips
    let eligibility: any UpdateIntroEligibility
}

enum UpdateIntros {
    static let current: UpdateIntro? = .messages   // nil when no intro is current
}
```

- **Id.** A string, unique forever. A retired id is never reused, so a stored "seen" can never
  match a different intro.
- **Sequence.** Each new intro takes the last one's sequence plus one. It makes "seen" safe
  across a downgrade (§2.2).
- **Slides** are intro step types, the same `IntroModel.Step` and the same views that onboarding
  uses. An update intro never designs a second version of a step. Whether a step type is also in
  onboarding's step list is onboarding's own decision (§13 item 4). Messages' slide is `.messages`.
- **A slide type must:**
  1. work with no earlier step before it (no state from earlier steps);
  2. keep its state in its model (§5.3) and pass the overflow rule (§5.2);
  3. show a visible exit that works on one tap in **every** state: its own Not Now, or Done, or the
     top row's Skip (§4.1). An informational step with no buttons of its own gets the flavor's
     "Done" (last slide) or "Next" (any other);
  4. keep any setup it offers voluntary: the unsolicited path is one read and one tap out;
  5. run its async work with the slide generation of §3.4, so a late callback never draws on a
     slide that was left;
  6. list the system sheets and dialogs it can raise, so a command can close them (§4.3).
- **Ships** is a `FixedChoices` flag with its reason. Off: the intro is declared and current, never
  shown, and onboarding still marks it seen (§2.3). On: shown to those eligible.
- `current` is `nil` when the build has no intro, or when its feature is not in the build.

### 1.2 Eligibility

Each intro has its own rules, in three parts, matching the three moments of §3:

| Part | When | Where | Returns |
|---|---|---|---|
| `mightShow()` | Before the first frame | Main thread, from values already in memory: `FixedChoices`, build flags, the loaded defaults. No Keychain, file, network or view | Bool |
| `check()` | During the splash | A utility task, off the main thread | `.show`, `.notNow(reason)` (try at the next cold launch) or `.notNeeded(reason)` (mark seen, never show) |
| `stillDue()` | At validation, the splash's end | Main actor, one turn, in-memory mirrors only | Bool |

An intro with no rules of its own returns `true`, `.show`, `true`. Messages' rules are in
`messages-update-intro.md` §1.

## 2. Who sees it

### 2.1 The rule

The current intro is **due** when all of these hold:

1. `UpdateIntros.current` exists and its `ships` flag is true.
2. `PlainIntroSeen` is true: onboarding was finished or skipped.
3. The intro is not seen (§2.2).
4. Its `mightShow()` is true.
5. The test-run rules of §2.5 allow it.

Then its `check()` runs (§3.3), and at the splash's end, `stillDue()` (§3.4).

### 2.2 Seen, per id

One key, `PlainUpdateIntrosSeen` (a dictionary from id to sequence, `TestIsolation.defaults`,
beside `IntroGate`). Per device, in backups, never synced.

- **Mark seen:** add `current.id: current.sequence`.
- **Newest:** a second key, `PlainUpdateIntroNewest` (Int), the highest sequence any build on this
  device has declared as current. Raised to `current.sequence` once per launch after the first
  frame (whether the intro ships, shows or is deferred), and at every mark.
- **Seen:** the id is in the dictionary, **or** `current.sequence` is lower than `Newest`. The
  second half retires an intro on a downgrade: someone who ran intro 2's build, seen or not, and
  installs an older build whose current intro is 1 never sees intro 1.
- Retired ids stay in the dictionary. It grows by one entry per intro the owner orders; nothing
  prunes it.
- **One owner.** `UpdateIntroGate` (main actor) is the only reader and writer of both keys. Every
  write is a monotonic merge (add an id, raise `Newest`), never a remove or a lower value, so
  writers in any order give the same result. A writer passes an explicit intro, never "the
  current one" implicitly; `check()` results hop to the main actor before they write.

### 2.3 Who writes it

| Writer | When |
|---|---|
| Onboarding | In `finished()`, beside `IntroGate.markSeen()`, for finish and skip alike, whenever `UpdateIntros.current` exists, whatever its `ships` flag says. The new user met the feature in onboarding, or skipped onboarding (Apple HIG: don't present it again) |
| The update intro | On the frame its window becomes visible (§3.4 step 7), before any button can be pressed |
| `check()` | Returning `.notNeeded` |
| The feature itself | Where an instance says so: an action that makes the intro pointless (Messages: each sign-in the app makes). The call names the instance's declaration (`UpdateIntro.messages`), so deleting a retired declaration (§13 item 3) fails to compile until its writers are deleted too |

### 2.4 Every kind of install

| Install | Sees | Why |
|---|---|---|
| New install | Onboarding. Never the current update intro | Onboarding marks the current id seen |
| Updater who finished onboarding before the current intro | The current intro once, at the first cold launch after the update, if eligible | The owner's order |
| Updater who never finished onboarding | Onboarding, at the next launch without a link (today's rule), which marks the current id | Still a new user |
| Someone who saw an earlier intro | The current one, once | Seen is per id |
| Someone who never saw an earlier, now retired intro | Only the current one | The retired one is gone from the code |
| Updating across two intros at once | Only the current one | The same |
| Someone who saw the current one (any answer, or none) | Nothing more | Once, counted when visible |
| Onboarded while the intro existed with `ships` off, then a build turns it on | Nothing | Onboarding marked it seen |
| Reinstall | Onboarding, as a new user | Deleting the app deletes its defaults |
| Restore of a backup made before the update | The current intro, once | The backup has `PlainIntroSeen` and not the id |
| Restore of a backup made after the update | What the restored dictionary says | Defaults travel with the backup: "once per device" is "once per restored defaults" |
| A second device of the same person | Once per device, unless the instance's eligibility finds the feature in use | Per device (below) |
| Plain Dev beside the TestFlight app | Each on its own | Separate bundle ids and defaults |
| Ran a newer build (seen or not), then downgraded to a build with an older intro | Nothing | `Newest`, §2.2 |
| Downgrade, then the update again | The current intro if not yet seen | Keyed to ids, not versions |

**Per device, not per iCloud account.** Onboarding is per device; an update intro is a slice of
it. Plain's iCloud sync carries tabs, favorites, reading list and history, never settings or
intro state; a synced "seen" would add a store read to the decision for one screen. An instance
that must not repeat across devices says how in its eligibility (Messages reads the synced
account key).

### 2.5 Test runs and arguments

| Run | Update intro | How |
|---|---|---|
| A real launch | §2.1 | — |
| Isolated (`TestIsolation.mode != .off`: UI, perf, smoke) | Never | Isolation turns it off, as it does onboarding |
| `-PlainSkipUpdateIntro` (any build, any run) | Never | Every harness launch that passes `-PlainIntroSeen YES` passes it too, unless it tests the update intro: a second guard if a harness ever runs unisolated |
| `-PlainShowUpdateIntro` (Debug, isolated only) | Due whatever the keys say; `check()` is replaced by a double answering `.show`; validation steps 2 and 3 pass by force | UI tests and captures of the slides |
| `-PlainRespectUpdateIntroSeen` (Debug, isolated only) | Due by the isolated run's own defaults and the **real** `check()` against its isolated stores, as for a real user | The "never twice" tests and end-to-end eligibility |
| `-PlainUpdateIntroDue scripted` or `real` (isolated runs only, **Debug and Release**) | Due whatever the keys say; validation step 3 passes by force. `scripted`: `check()` answers `.show` at once from a double. `real`: the real `check()` against the run's isolated stores (which hold none of the feature's state). If `real`'s check answers anything but `.show` (say, the device is offline), the run fails as a setup error with the `decide` reason, never as a perf result | The perf A/B's due arms (§12), which the device gate runs in Release. Ignored outside an isolated run, so it never reaches a user |

Precedence, first match wins: `-PlainSkipUpdateIntro`, `-PlainUpdateIntroDue`,
`-PlainShowUpdateIntro`, `-PlainRespectUpdateIntroSeen`, the isolation off-switch, then the
defaults. What each overrides is exactly its row: the forced arguments override the keys and
validation steps 2 (`scripted` and Show only) and 3; steps 1, 4, 5 and 6 (the launch itself)
always run, so a forced run reaches step 7 only on a launch that would show it to a user. Eligibility outcomes
(`.notNeeded`, `.notNow`) are tested with `-PlainRespectUpdateIntroSeen` and with unit doubles. `-PlainShowUpdateIntro` and `-PlainRespectUpdateIntroSeen` do
nothing in Release.

## 3. When it shows

### 3.1 The first cold launch

Owner, 2026-12-07: the first cold launch after an update with an unseen current intro shows it,
even when Plain reopens the last tab. Until then a "calm startup" rule deferred it whenever the
launch opened `.lastTab` (away under 4 hours), and on any touch, typing or a late splash; an
updater who reopened Plain within hours (TestFlight build 2612062316) never saw it.

| Situation | Update intro | Why |
|---|---|---|
| Cold launch from the Home Screen or the app switcher, opening `.search`, `.searchOverLastTab` or `.lastTab`, splash ended `.metal`, `.iris` or `.crossfade` (Reduce Motion) | **Shows** as the splash ends | The first launch of the new build: the owner's rule |
| The same, opening `.lastTab` | **Shows** as the splash ends; the restored page waits behind it. Closing it returns to the page exactly as it was: the bar resting, no keyboard (the search keyboard is never restored there) | The page is the person's: the intro only lies over it |
| Splash ended `.skipped` by a touch, typing, a resize or a fold | **Shows** as the splash goes, unless that started something (below) | The touch that ends the splash is kept by the splash and acts on nothing |
| Splash ended `.missed` (its pictures were late: no splash this launch) | **Shows** once its check answers, within `FixedChoices.updateIntroCheckWait` (1 s) | A late picture is Plain's hiccup, not the person's choice |
| Splash ended `.left` (the app left the foreground during it) | Next cold launch | The person went elsewhere; a return is never a startup |
| Cold launch by a link from another app, a widget, a shortcut, Spotlight, Handoff, an import, a new window | Next cold launch, whatever it opens to | No splash, and a link always wins |
| Its check answers `.notNow` (offline, the Keychain locked) or later than the wait | Next cold launch, whatever it opens to | It could only fail now |
| A return from the background, any length | Never | Not a startup: no splash to hide the hand-over, and any deadline would race the first touch |
| Private browsing | Never | A cold launch is always regular, and it only shows at a cold launch |
| VoiceOver, Switch Control, a hardware keyboard | As above | — |

**A touch or typing during the splash.** The splash keeps the touch that ends it: that touch acts
on nothing (state rules, "Launch splash"), so it never stops the intro. Touches after it reach the
app during the splash's 0.12 s fade (a double tap's second, say). Such a touch is judged by what it
started, once every finger is up and `FixedChoices.updateIntroTouchSettle` (0.3 s) has passed, so
a tapped link's load has begun. The intro waits for the next cold launch when the person started
something:

- **typing**, which ends the splash and lands in the launch search (a typed search), or any other
  hardware key, such as a key command (`BrowserWindow.hasBeenPressed`, the `keys` reason);
- **a tapped link or form** in the page (`WebViewPool.tappedNavigations`, the `busy` reason);
- **a changed launch screen:** the search closed or typed into, the bar opened over the last tab,
  another tab, a sheet, the gallery or a menu (`BrowserViewController.isOnUntouchedLaunchScreen`,
  `busy`).

A tap on nothing, or a scroll, starts nothing: the intro still comes in. A resize or a fold
changes nothing the person started: the intro lays out for the new size.

At most one update intro per launch, and never onboarding and an update intro in one launch
(onboarding marks the id).

**Accepted limit:** no deadline. Someone whose every cold launch comes from a link never sees it.
The feature's own place in Plain is always there.

**A cut-short launch tries again on the return** (owner bug, builds 2612191241 and 2612191358).
An attempt abandoned for a reason that is not final (`UpdateIntroRules.retries`: anything but
`notNeeded:*`, `seen`, `stillDue` and `onboarded`), or a launch that had none (a link), tries
again the next time the scene comes back from the background (`UpdateIntroAttempt.resume`), by
the same rules (`mightShow`, the check, validation with the ending `resume`). On a return the
browser may show anything the person left; it shows unless something is over it (a sheet, the
gallery, a menu) or words are being typed (`isCalmForUpdateIntro`, else `busy`), and the tip slot
never holds it back. The keyboard goes down under it and comes back as it closes. Before this an
abandoned intro waited for the next cold launch, which on a phone that keeps Plain suspended can
be days away. Still once: marked seen as it shows. Never for a new user: onboarding marked every
declared intro, and the launch onboarding showed in is never due.

### 3.2 Launch speed

Launch to first frame is the top metric (`launchMs`, `searchFieldMs`, `lastTabMs`). An update
intro adds nothing before it:

- **Before the first frame:** one pure predicate, `UpdateIntroRules.mightShow(current: ships:
  introSeen: seen: instance: opening: launchedForCommand: hasSplash:)`, from values already in
  memory: `FixedChoices`, the defaults file already loaded for `PlainIntroSeen`, the launch
  plan's opening and the splash decision, and the instance's `mightShow()`. When true, the
  browser takes a second keyboard hold (§3.5) and, in the same turn, the attempt saves the
  launch search's `LaunchSearchToken` (§3.4 step 5). Every later exit compares against this saved
  token.
- **During the splash:** the instance's `check()` on a utility task. Nothing is built: the dive
  starts shortly after the first frame (`FixedChoices.splashHandoff`, `SplashTimeline`), and
  main-thread work there risks its first frames.
- **At the splash's end** (any ending but `.left`), or at the check's answer when the splash
  ended first: validated, built and shown (§3.4).

### 3.3 The check

After the first frame, off the main thread, one task per process: the instance's `check()`.

- `.show`: wait for the splash's end.
- `.notNeeded(reason)`: mark seen, then **fall through** (below); with no intro left, the attempt
  is abandoned.
- `.notNow(reason)`: abandoned, nothing written (next cold launch). Later intros stay queued
  behind it: it keeps its turn. Any unreadable store (a Keychain error, a locked data-protection
  class) is `.notNow`, never `.notNeeded`.

**Falling through** (owner bug, build 2612191241: someone signed in to Messages never got
Packages' intro on the update's first launch). "Not needed" is final for that intro, never for
the launch. The attempt begins with the current intro and its followers
(`UpdateIntroRules.followers`): the declared intros after it that are unseen, ship (or run under
`-PlainRespectUpdateIntroSeen`) and whose `mightShow()` is true. On `.notNeeded` the next one
still unseen becomes the attempt's intro and its check runs at once, under the same splash and
the same check wait: a splash end already waiting keeps its deadline. Validation (§3.4) then runs
on that intro. Still at most one intro per launch (the attempt shows once), and never on a launch
where onboarding showed (the attempt never begins without `PlainIntroSeen`, and the host's
blocker answers `onboarded` if onboarding showed in this process). A forced argument
(`-PlainShowUpdateIntro`, `-PlainUpdateIntroDue`) has no followers. `-PlainUpdateIntroSignedIn`
(Debug, isolated runs only) makes Messages' check find a session, for the UI test of this path.

### 3.4 The attempt and its presentation

**One registry per process.** `UpdateIntroAttempt` (main actor, process-wide) holds the one
attempt, the intro, its owner scene (the scene with the launch splash, one per process) and a
generation number. Every callback carries the generation and returns at once if it is stale or
its phase does not allow it.

**Phases:** `pending → abandoned`, or `pending → shown → closing(reason) → closed`. No phase moves
back. `abandoned` and `closed` are final.

**Any scene's command ends it.** Every scene's command, import and new-window path calls
`UpdateIntroAttempt.commandArrived()` before it acts: in `pending` it abandons; in `shown` or
`closing` it closes with `.command` (§4.3); after `closed`, only the music route below. Disconnection
of the owner scene closes with `.disconnected`.

**The music outlives the window.** After Done the ending chord rings on over the search field
(`intro-sound.md` §7). The attempt keeps the soundtrack's `Run` and the haptic companion until
both report they have ended, independent of the window's teardown. Until then, a command from any
scene or the owner scene's disconnection calls `run.end(.cut)` and `companion.end(.cut)`, so a
page from a link never opens under the chord or the pluck.

**Paired endings.** The soundtrack publishes no event when an ending begins, so every exit calls
`run.end(mode)` and `companion.end(mode)` on the same line (`intro-haptics.md` §2.4): Done
`.resolve`; Not Now on the last slide, Skip, escape and an instance's own close (Messages:
`.banned`) `.fade`; a command and a disconnection `.cut`, before or after the window is gone.

**Validation.** On the splash's `onEnd`, which passes its `Ending`, on the main actor, in one
turn. When the check has not answered yet (always so after a `.missed` splash, which ends before
the first frame; the check starts after it), validation waits for the answer instead, at most
`FixedChoices.updateIntroCheckWait` (1 s), and runs in the turn the answer arrives
(`UpdateIntroRules.waitsForCheck`). Past the wait the keyboard is given back (`updateIntro.late`)
and the attempt waits on: a late `.show` still validates, so it shows while the browser is as the
launch left it, and step 5's `busy` otherwise (owner bug, build 2612191358: the first launch after
an update is the slow one). The check starts as the attempt begins, before the first frame, on a
utility task, so it is rarely late. The scene hands the ending
on only once it is foreground active (a `.missed` splash ends before it is). The owner scene
resigning active or going to the background while the attempt is pending, before or after its
splash ended, abandons it (`sceneLeft`, reason `left`).

1. The phase is `pending` and the ending is any but `.left` (`UpdateIntroRules.showingEndings`:
   `.metal`, `.iris`, `.crossfade`, `.skipped`, `.missed`; owner, 2026-12-07).
2. `check()` has answered `.show`. (It normally takes a few milliseconds against a dive of
   0.66 s.)
3. Read again now: the intro is still not seen, and its `stillDue()` is true. This catches an
   action in another window during the splash (Messages: a sign-in).
4. The owner scene is foreground active.
5. No hardware key reached the app (else `keys`) and no finger is down (else `touching`; a touch
   during the splash's fade delays this turn until it lifts, §3.1). Its browser is still on its
   launch screen as the launch left it (`isOnUntouchedLaunchScreen`), with no sheet, gallery or
   menu up, no page load a tapped link or form started, and no pending command, import or
   new-window request: else `busy`. The launch screen is the search open and empty (a
   search opening, or the empty search a gone last tab fell back to), or, on `.lastTab`, the
   last tab (or its stand-in until the saved session is back) with the bar resting. Restoring the
   saved session behind it does not count as a change. (Read as state, not a token: decisions,
   "Update intros".)
6. `BrowserViewController.claimLaunchTipSlot()` (public; it calls ShellUI's internal
   `FeatureTips.claimLaunchSlot()`) returns true.
7. Build the window, make it key and visible, mark the id seen, phase `shown`.

Any failed step: `abandon(reason)`.

**Abandoning.** `abandon(reason)` is the one exit from `pending`, idempotent, called by every
pending exit: a `check()` that does not answer `.show` (at once, before or after `onEnd`), a
`.left` splash end, a check later than the wait, a failed validation step, `commandArrived()`
and owner-scene disconnection. It
releases `.updateIntro` (§3.5) with `reload: true` when the launch search is unchanged (the token
matches) and the reason is not a command or a disconnection, else `reload: false`. While the
splash still holds `.splash`, the release changes nothing on screen.

**Closing.** `close(reason)` is idempotent: the first call moves `shown → closing(reason)`; a later
call can only upgrade a closing to `.command` or `.disconnected`, which cut the dissolve short
(the window is removed at once). Teardown runs exactly once, at `closed`:

| Reason | Teardown | Focus |
|---|---|---|
| `.done`, `.notNow`, `.skip`, `.escape`, and an instance's own (Messages: `.banned`) | Focus first, at the dissolve's start; the window is removed at its end | At the dissolve's start the browser's window becomes key and `.updateIntro` is released with `reload: true`. Over an untouched launch search the field takes focus again, so the keyboard rises under the dissolve. Over the last tab nothing takes focus: the page comes back with the bar resting and no keyboard |
| `.command` | At once | Never restored: the command's screen decides |
| `.disconnected` | At once | None |

The intro's delayed callbacks (`finished()`'s 0.22 s wait, the dissolve's completion) carry the
generation and phase, so a link during either runs no stale cleanup, key change or focus
restore. Work a slide started that is still in flight at a close is detached; the instance says
what that means (Messages: a sign-in request, `messages-update-intro.md` §2.4).

**Slide generation.** Inside `shown`, the model holds a slide generation, bumped when a slide is
left (Next, Not Now on a middle slide, Skip) and at the close. Every async callback a slide starts
carries the presentation generation and the slide generation; a callback whose slide generation
is stale draws nothing and cannot advance, while the engine work behind it is kept (Messages: a
session from a late sign-in is stored, and the chip resumes it). Leaving a slide first cancels its
system sheet and closes its dialog, as §4.3 does.

### 3.5 The keyboard and focus

- **Holds.** `launchUI.keyboardHolds: Set<KeyboardHold>` (`.splash`, `.updateIntro`).
  `holdLaunchKeyboard(_:)` does today's work (the empty input view; on iPad, saving and clearing
  the shortcuts bar's groups) only when the set goes from empty to non-empty; a second hold only
  joins the set. `releaseLaunchKeyboard(_:reload:)` removes one hold; when the set becomes empty
  it puts the input view and the saved groups back, and calls `reloadInputViews()` only if
  `reload` is true. Releasing a hold that is not held does nothing. The splash's `onOpening`
  releases `.splash` with `reload: true`, as today.
- **Every exit releases `.updateIntro` exactly once**: `abandon` for a pending attempt, the close
  for a shown one (at the dissolve's start for ordinary exits, at once for a command or a
  disconnection). Restore means `reload: true`, then the field takes focus again if it lost it;
  no restore means `reload: false`, so a still-focused field never raises a keyboard while a
  command's page opens. A command during the dissolve, after focus was restored, is an ordinary
  command on a focused search, and the window is removed at once.
- **While it is up** the browser's field keeps focus in its own window with the empty input
  view, so the launch search stays open and the first-frame focus that `searchFieldMs` measures
  is untouched. The update intro's window is key: any text field on a slide and hardware typing
  go to it, never into the hidden search. If iOS takes the browser field's focus anyway, the
  browser marks that resign as the update intro's, so it does not close the search, and the token
  still matches for the restore.

### 3.6 Plain's other offers while it is up

- `BrowserViewController.isCoveredByOverlay` (set by the `SceneDelegate` while the window is up)
  joins the predicates that already wait for a sheet: toasts, the Page Appearance suggestion, the
  tabs tip. Anything that waited is checked again against its own rules when the cover lifts,
  never replayed blindly.
- `UpdateIntroAttempt.shownThisLaunch` is true once an update intro has shown in this process,
  and `DefaultBrowserPrompts.showsEmptyTabCard` returns false while it is true, as after
  onboarding. The update intro posts `DefaultBrowserPrompts.changed` when it shows.

## 4. What it is

### 4.1 A flavor of the intro, not a fork

`IntroViewController(flavor: .update(UpdateIntro))`. The paper, `DawnView`, the steps' views,
models and states, `IntroLayout`'s modes, `IntroMotion` and the dissolve are the intro's own. The
flavor is a switch read in five places, each listed so onboarding's paths are untouched:

| | `.firstRun` (today) | `.update(intro)` |
|---|---|---|
| Steps | As today | `intro.slides`, fixed |
| Start | Splash mark assembles, the AI check, icon previews, the default-browser refresh | None of these. The dawn is at the first slide's scene from the first frame. A slide that needs a check of its own (as Browse for Me needs the AI check) runs it in the instance's `check()`, before the slide is shown |
| Top row | Rings, Skip | "New in Plain" in the rings' place. One slide: nothing else (the slide's own exit is the way out; two exits would repeat each other, state-rules principle 1). Two or more slides: the rings after the words, and Skip on every slide but the last, where the slide's own exit is the way out. The music's one glyph (`MusicToggle`: the music and the haptic music together) trailing, or leading Skip, on the intro's aligned row (`intro-haptics.md` §6, `intro-sound.md` "The music glyph"); they change the one saved choice, as Settings > Music does |
| Last button | Per the step list | "Done", replacing the last slide's forward button (or added, for a step with none) |
| End | `IntroGate.markSeen()` and the update intro's mark (§2.3), then `onFinish`; the browser is built under it | No `IntroGate.markSeen()` (the id was marked when the window showed). `onFinish(outcome)`; the browser already exists under it |

A slide's own "Not Now" moves to the next slide, as in onboarding; on the last slide it ends the
update intro. The window is the intro's: its own, `windowLevel = .normal + 1`.

### 4.2 How it ends

| Exit | What happens | Haptic | Music (`intro-sound.md` §7) |
|---|---|---|---|
| Done | The last slide lifts away and the window dissolves; the keyboard rises under it (§3.5) | `success`, the intro's one completion haptic | `end(.resolve)` |
| Not Now on the last slide, Skip | The same dissolve | None | `end(.fade)` |
| VoiceOver escape, Esc on a hardware keyboard | The open dialog's Cancel when one is up; else Skip where it shows; else the slide's own exit | None | `.fade` when it closes |
| A link, widget, shortcut or Handoff arrives | §4.3 | None | `end(.cut)` |
| The app is killed or evicted | Nothing that launch; the id is spent | — | — |

The dissolve is the intro's (`IntroViewController.dissolve`, 0.5 s, the dawn growing to 1.06).
After it: the browser's launch search, as the user would have had it without the update intro.
No toast, tip or dot.

### 4.3 A link while it is up

A link always wins, and never waits on anything.

1. `performPendingCommands` (and the import and new-window paths) first call
   `UpdateIntroAttempt.commandArrived()`, synchronously, on the main actor, from any scene.
2. It closes with `.command`: it tells the current slide to cancel any system sheet and close any
   dialog (each slide type lists its own), removes the window at once (no dissolve), makes the
   browser's window key and releases the hold with `reload: false` (§3.5).
3. The command runs in the same turn.
4. Work in flight is detached; its callbacks see the attempt is no longer on screen and draw
   nothing.

## 5. Layout

### 5.1 Every screen

The flavor adds no layout beyond the top row. Every slide lays out in the intro's three modes
(`IntroLayout.Mode`, from the window, never the device).

| Matrix row | Mode | Top row |
|---|---|---|
| `17`, `se`, `max`, `duo-outer`, iPad compact windows, Display Zoom | phone | On the sky: "New in Plain" (and rings, and Skip but on the last slide, with two or more slides) |
| `duo-inner`, iPad landscape | wide | The top of the words column, on paper, in ink. RTL mirrors |
| `duo-inner-portrait`, `ipad-mini` | regular | As phone |

"New in Plain": phone and regular, white `.footnote` semibold where the rings are; wide, in ink.
It caps at `.xxxLarge` (the row is 44 pt, as Skip's); at the accessibility sizes it moves to the
line above the slide's headline and scrolls with it. With two or more slides at the
accessibility sizes, the rings stay in the row and the words move.

**Rings that do not fit.** The row's controls keep their 44 pt targets first (the music glyph,
Skip). The rings take what is left. When the rings at the intro's size do not fit beside "New in
Plain", the words move to the line above the headline (as at the accessibility sizes). When they
still do not fit, the rings become one thin progress line in the rings' ink, filled to the
current slide's share, with the same VoiceOver value as the rings ("2 of 6"). No new string on
screen.

### 5.2 When it does not fit

A requirement on every slide type (onboarding gets the same). The buttons are pinned at the foot
only while the whole slide fits: its content at its smallest (picture gone, dawn as a band), any
error line and the buttons at the current text size, above the keyboard when it is up. When that
no longer fits, the slide and its buttons become **one scroll view**: nothing pinned, nothing
clipped. Before that point, in this order: the picture leaves (a crossfade), the dawn window
shrinks to the band (`IntroLayout.isBand`), the space above the content closes. The layout rides
`UIKeyboardLayoutGuide`. A focused field and its error line scroll into view whenever the
keyboard rises, an error appears or the size changes. The way out is always reachable.

### 5.3 Folding mid-intro

The intro's rebuild (`modeChangedOnStep`) suppresses arrivals; it does not keep state. So:

- A slide's state lives in its model, never in views: phases, open dialogs, typed text, progress,
  focus.
- A system sheet's anchor is the update intro's window, which survives every fold.
- A slide change in flight when the mode changes finishes at once (cut to its end state), then
  the layout changes.
- After the rebuild a field takes focus again if it had it, and VoiceOver gets a layout change.

## 6. Motion

Every value is already in `IntroMotion` or `Motion`. Nothing new.

| Moment | What it says | Motion | Reduce Motion | Haptic |
|---|---|---|---|---|
| Arrival | "This comes from the intro you know" | Paper and settled dawn fade in on `IntroMotion.exit` (`.smooth(0.3)`) on the frame after the splash's window is removed: no idle browser frame, no pause. No zoom: the dive already carried the movement | 0.2 s crossfade | None |
| The slide's parts | Reading order | `IntroMotion.enter` (`.spring(0.42, bounce 0)`), the first 0.12 s after the fade starts, 0.065 s apart, rising 16 pt: "New in Plain", then the slide's parts. Buttons take taps from their first frame | All in the crossfade | None |
| Next, or Not Now on a middle slide (two or more) | One step to the next; the music moves to the next rung | The intro's step change (`IntroMotion.exit`, `.enter`); the rings fill | Crossfade | The intro's |
| States within a slide | The slide's own | The slide type's own | Its own | Its own |
| Done, Skip, Not Now on the last slide | Back to the browser | Lift (`introLift`), then the dissolve (0.5 s, dawn to 1.06), the keyboard rising under it | 0.2 s crossfade | Done: `success`; others: none |
| A link arrives | The page wins | Removed at once | The same | None |
| Fold, unfold, rotate | Same content, new room | Rebuilt at once, no arrival (§5.3) | The same | None |

## 7. Music and haptics

- **Onboarding** plays its own fixed score; **every update intro** plays the update ladder, for
  any slide count: `begin(.update(slide: 0, of: n), pageAudioPlaying:)` when the window shows,
  `move(to: .update(slide: i, of: n))` on each slide change, `end` per §4.2. A slide whose own
  state cue ends without leaving the slide (Messages: back to the offer from the handle) moves
  back to its rung, `move(to: .update(slide: i, of: n))`. The rung for each
  slide comes from the sound plan's pure function (`intro-sound.md` §2, "Update intros").
- A slide type keeps its own cues for its own states (Messages: `.passportHandle`,
  `.passportPrint`, `accent(.stamp)`), the same in onboarding and in an update intro. They come
  with the slide type.
- So a new update intro needs no music work: no render, no new cue, no new gain. A brand-new
  slide type plays its rung with no cues of its own until the sound lane gives it some.
- The haptic companion follows the soundtrack's clock and already maps every rung
  (`intro-haptics.md` §2.2). One glyph in the top row turns the music and the haptic music off
  and on together, On at every launch and never saved (owner, 2026-12-05; `intro-sound.md`,
  "The music glyph"). Nothing here designs either.

## 8. Accessibility

- **VoiceOver:** a screen change on arrival; reading order "New in Plain", then the slide
  (headline as a heading first). Escape per §4.2. After the dissolve, focus goes to the search
  field.
- **Dynamic Type:** §5.1 and §5.2.
- **Reduce Motion:** §6, every motion a 0.2 s crossfade. Music still plays (sound is not motion).
- **Hardware keyboard:** Tab moves through the buttons; Esc as §4.2; Return submits a field.
- **Increase Contrast, dark, RTL:** the intro's tokens and mirroring; "New in Plain" on the sky
  uses the top row's white, as Skip does.

## 9. Failure handling and edge cases

| Case | Behavior |
|---|---|
| `check()` unavailable (a store unreadable) | `.notNow`: not shown, nothing written |
| A late `check()` answer after the splash ended | Ignored: the attempt is already `abandoned` |
| Killed or evicted while it is up | Spent: marked seen when it showed |
| A crash loop | At most one showing per id |
| A link while it is up | §4.3 |
| An update before the user ever met it | Nothing changes: keyed to ids, not versions |
| The intro's `ships` flag turned off again | Not shown; the dictionary untouched |
| Its feature removed from a later build | `current` is `nil`; the dictionary keeps the id |
| A new intro replaces the current one before a person met it | They see only the new one |
| A downgrade to a build with an older intro | Not shown if any later build ran here, seen or not (`Newest`, §2.2) |
| Low Power Mode | No difference (the haptic companion has its own rule) |

## 10. Fixed choices

New in `FixedChoices.swift`, with its reason as the comment:

| Name | Value | Reason |
|---|---|---|
| One `ships` flag per intro (`updateIntroMessagesShips` today) | Per instance | Each instance's doc gives its value and reason |

Reused, not added: `freshSearchAfter`, `splashHandoff`, `splashDive`, every `IntroMotion` value,
`Motion.crossfadeDuration`, `introButtonMaxWidth`, `introWideMaxWidth`.

## 11. Wording for the rule docs (added at implementation)

**`docs/state-rules.md`**, under §6 after "Launch splash":

> ### Update intros
>
> A short intro to one new feature, ordered by the owner, shown once per device to people who
> finished the intro before it (docs/research/update-intro.md). The intro's own step for that
> feature (rarely a few), with "New in Plain" in the rings' place, and Done.
>
> | Situation | Shows | Why |
> |---|---|---|
> | The first cold launch after the update, to a search | Yes, as the splash ends; the keyboard waits under it | Owner, 2026-12-07: the first launch of the new build |
> | The first cold launch after the update, to the last tab | Yes, over the page; closing it leaves the page as it was, the bar resting, no keyboard | The same: the page only waits behind it |
> | A touch during the splash | Yes: the splash keeps the touch that ends it, so it starts nothing | The touch did nothing |
> | A second touch during the splash's fade that starts nothing (a tap on nothing, a scroll) | Yes, once the finger is up | Nothing started |
> | Typing or a key command during the splash, a tapped link, a closed or opened search, another tab, a sheet | No, next time | The person started something |
> | A fold or rotation during the splash, the splash missed (its pictures late) | Yes | Nothing the person started |
> | The app left during the splash | No, next time | They went elsewhere |
> | A link, a widget, a shortcut, Spotlight, Handoff, a new window | No, next time, whatever that launch opens to | A link always wins |
> | A return from the background | Never | Not a startup |
> | The intro's own "not now" conditions (e.g. offline) | No, next time | It could only fail |
> | The intro's own "not needed" conditions (e.g. already signed in) | Never | They know the feature |
> | Shown once (any answer, or none), or met in onboarding | Never again | Once |
> | An earlier intro seen | The new one, once | Each is its own |
>
> While it is up, no tip, card, suggestion or toast starts. A link from another app ends it at once.

And in "Launch splash", one row:

> | A startup where an update intro is due | Plays; the dive opens onto the browser (the search with its keyboard held, or the last tab) and the update intro comes in as the splash ends | Nothing is built during the dive |

In "Teaching gestures to people who never saw the intro", "never a what's-new screen" becomes
"never a what's-new screen except an owner-ordered update intro".

**`docs/ui-reference.md`**, "First run", after the intro's paragraph: "People who finished the
intro before a feature the owner chose see an update intro for it once: that feature's intro
steps, at the first cold launch after the update. Only owner-ordered update intros; never one for every feature,
and never a new step in their intro."

**`docs/decisions.md`**: "Update intros (owner, 2026-12-04)": the 2026-12-02 rule "never a
what's-new screen" (decisions, "tips for updaters") now reads "only owner-ordered update
intros". Why: Messages needs an account the user must create, which no tip can do, and the owner
wants the same screen for the few later features he picks. Every other feature still reaches
updaters through its own place and at most one tip.

## 12. Signposts and tests

### 12.1 Signposts

In `PerfSignposts`, beside the intro's; every message starts with the id:

| Name | Kind | Message |
|---|---|---|
| `updateIntro.eligible` | Event | Before the first frame: `mightShow` was true |
| `updateIntro.hold` | Event | The second keyboard hold was taken |
| `updateIntro.checks` | Interval | `check()`, from start to its answer |
| `updateIntro.decide` | Event | Once per eligible attempt, for the intro it ends on after any fall-through (§3.3; a fallen-through intro's `notNeeded` is in its `updateIntro.checks` interval): `show`, or the abandon reason: `splash:<ending>`, `notNow:<reason>`, `notNeeded:<reason>`, `late`, `seen`, `stillDue`, `busy`, `inactive`, `tipSlot`, `command`, `disconnected` |
| `updateIntro.build` | Interval | From the splash's `onEnd` to the first committed frame |
| `updateIntro.show` | Animation interval | From the window becoming visible to the last part settled |
| `updateIntro.end` | Event | The close reason |
| `intro.finish` | Existing interval | The dissolve, reused |

### 12.2 Tests of the mechanism

**Unit (`swift test`):**

- `UpdateIntroRules.mightShow` and §3.4's validation as pure functions: one test per row of §2.4
  and §3.1, and per step of §3.4.
- `UpdateIntroGate` with an isolated defaults suite: mark and read per id; `Newest` raised at
  launch whether the intro ships, shows or is deferred, and a lower current then reads seen (a
  downgrade after a deferred, a ship-disabled and a backup-restored launch); a retired id never
  matches; every writer of §2.3, and interleaved writes from the main actor and a hopped `check()`
  in every order give the same keys; every row of §2.5 and its precedence.
- `UpdateIntros.current`: at least one slide; ids unique and sequences strictly increasing against a committed list of every id ever declared (`UpdateIntrosHistoryTests`), so
  a reused id or sequence fails.
- **Onboarding, unchanged:** step lists for every combination of AI availability, icon support,
  default-browser prompts and Messages; Skip from each step and finish set `PlainIntroSeen` and
  mark the current id, with `ships` on and off; with no current intro they mark nothing.
- The attempt's state machine with scripted callback orders: `check()` before and after the
  splash ends, each of its three answers, every `Ending`, a command before, during and after
  validation, a duplicate and a late `onEnd`.
- Keyboard holds: every order of adding and removing `.splash` and `.updateIntro`, repeated and
  late releases; the input view and the iPad shortcuts groups set once and restored as they were;
  `reload: false` never reloads input views.
- Presentation lifecycle: a command during `shown`, during `closing` (inside `finished()`'s delay
  and inside the dissolve), in another scene, after `closed`; owner scene disconnection. Teardown
  runs once; focus restored only on a matching token, never after `.command`.
- The token: saved with the hold; session restoration finishing before, during and after keeps
  it; a keystroke, closing the field, a navigation or a command bumps it. A `check()` failure
  after the splash released `.splash` and before validation restores focus only on a matching
  saved token.
- The music route: every close reason calls `run.end` and `companion.end` once each, with the
  same mode (fakes for both). Done, the window removed, then a command or a disconnection while the
  ending rings calls both with `.cut` once; after both report ended, nothing.
- Rings: a six-slide fixture on `se`, `se-ax3` and RTL: targets stay 44 pt, the words move, then
  the progress line.
- Flavor: `.update` starts no splash mark, AI check, previews or refresh; `.firstRun` still does
  all four. Two- and three-slide fixtures (from existing step types) show the rings, and Skip on
  every slide but the last; one slide shows neither. Not Now on a middle slide advances. Every
  slide type's every state exposes an exit (a test walks the states of each step type).
- Slide generation: a callback from a left slide draws nothing and does not advance; its engine
  work is kept.
- `showsEmptyTabCard` is false in a process that showed an update intro.

**UI tests** (`-PlainShowUpdateIntro`, `-PlainSplash` where the splash matters; instance tests in
each instance's doc):

1. Close it: the search field is focused with the keyboard up; relaunch with
   `-PlainRespectUpdateIntroSeen`: nothing.
2. The first cold launch (owner, 2026-12-07): a launch to the last tab shows it over the page,
   and closing it returns to the page with the bar resting; a touch during the splash still
   shows it; a link launch shows nothing, and the next cold launch shows it
   (`testShowsOverTheLastTabAndClosesToThePage`, `testATouchDuringTheSplashStillShowsIt`).
3. A link delivered while it is up: the page shows at once.
4. Onboarding through to the end (and a second run with Skip): relaunch respecting both flags:
   no onboarding, no update intro.
5. VoiceOver order and escape; hardware typing never reaches the search field.
6. Kill the app while it is up: no second showing.
7. A two-slide test fixture (Debug only, `-PlainUpdateIntroFixture two`): rings, Skip, Done on
   the last slide.

**Perf:** `PerfTests`' launch factories gain due variants with `-PlainUpdateIntroDue scripted` or
`real` and `-PlainSplash`. On the search openings (`testLaunch`, `testLaunchToSearchFieldReady`,
and `testLaunchToFreshSearch` from a launch hint 5 hours old) they assert `updateIntro.eligible`,
`updateIntro.hold`, `updateIntro.decide` = `show` and the window. Since 2026-12-07 the last tab
is eligible too: `testLaunchToLastTab`'s due variant asserts the same, the page behind it. A/B, 3 interleaved rounds, due against not
due, both with the splash:

| Measure | Pass |
|---|---|
| `launchMs`, `searchFieldMs` (search openings), `lastTabMs` | Due median within the metric's `slack` (8.3 ms) of the not-due median, both arms; the normal budgets still apply |
| The dive's frames | `real` arm against not due, compared only between runs whose splash took the same path. Due median of dropped frames during the dive no higher than not due. `updateIntro.checks` starts and ends inside the splash interval |
| `updateIntro.build` | 50 ms or less on the device |
| `updateIntro.show` | Ends within 50 ms after `IntroMotion.stepSettle` from its start |

The lead runs the device gate at merge with the due arm.

**Matrix:** `scripts/matrix.sh --quick --rows 17,se,max,duo-outer,duo-inner,ipad-mini` for each
slide of the instance and for the two-slide fixture's top row, light and dark; full tier
`duo-inner-portrait,17-xxxl,se-ax3,17-motion,17-contrast,ipad-pro-third`, plus Display Zoom by
hand. 30 fps frame strips of the arrival after the splash, Not Now, Done, a link arriving, and a
fold on each slide's first state and on any state with a focused field (Messages: A and C).
Top-row captures run with `-PlainIntroHaptics fake`, so the glyph is in them.

**With sound and haptics.** One device arm of the perf A/B and the device proofs run the due
launch with `-PlainSoundtrack silent` and `-PlainIntroHaptics live-log`, asserting that both
started (`soundtrack.start`, the companion's log) and that the launch numbers still pass.

## 13. Adding the next one (the lead's checklist)

Only on an owner's order naming the feature. Never on the lead's own initiative, never for every
feature, never two current at once.

1. **The order.** Record it in `docs/decisions.md` with the date and the owner's words: the
   feature, and that it gets an update intro.
2. **Id and sequence.** `<feature>-<yyyy-mm>` of the build it ships in; sequence = last + 1. Add
   both to `UpdateIntrosHistoryTests`' list. Never reuse either.
3. **Add after, don't replace** (2026-12-18). Append the new intro to `UpdateIntros.declared`;
   leave every earlier one and its eligibility as it is. Each shows once, in turn.
4. **Slides.** Usually one: the feature's own step type. More only when the order asks. Each meets
   §1.1's slide rules. If the feature has no step type, one is designed under the order; whether
   it also joins onboarding is a separate onboarding decision.
5. **Same build as the onboarding step.** When a slide is also an onboarding step, the intro is
   declared (`ships` on or off) in the build that adds that step to onboarding, never later:
   someone who onboarded in between would see a slide they already saw.
6. **Strings.** "New in Plain" and "Done" are fixed. The slides' strings are their onboarding
   step's. Anything new goes through `docs/ui-reference.md`'s wording rules and the clarity rule
   (every string earns its place).
7. **Eligibility.** Write `mightShow`, `check` and `stillDue` for the feature: who already uses
   it (`.notNeeded`), when it could only fail (`.notNow`). Unit tests per rule.
8. **No ships flag** for a new intro: the owner forbids feature flags and off switches
   (2026-12-11), so it passes `ships: true`. Earlier intros keep their flags as they are.
9. **Music and haptics.** Nothing: the update ladder and the companion cover any slide count
   (§7). A new step type plays its rung with no cues of its own until those lanes add some.
10. **Instance doc.** A short `docs/research/<feature>-update-intro.md`: id, slides, eligibility,
    strings, instance tests; add it to this doc's instance table.
11. **Gates.** Perf gate with the due arm, `matrix.sh --quick` on every slide, the lead reads the
    contact sheets, Codex design review.

## 14. Things it does not do

- Never adds anything updater-specific to onboarding.
- Never at launch's first frame, never on a return, never over a page from a link, never in
  private, never mid-task.
- Never a permission prompt of its own.
- Never a tip, badge, dot, reminder or second showing of the same id.
- Never more than one per launch. Never a mandatory setup: every state can be left on one tap.
- Never a changelog, a version number, or a list of every change in a release.
- Never added without the owner's order.

## Open questions for the owner

None.

## Review history

- 2026-12-04, revision 1: split from `messages-update-intro.md` revision 4 on the owner's new
  direction (a reusable "what's new" screen, owner-ordered, once per id). Everything revision 4
  decided about timing, launch cost, presentation, keyboard, layout, motion and edge cases is
  kept and made generic. New: ids, sequences and the seen dictionary (§2.2), the writers (§2.3),
  three-part eligibility (§1.2), 1 to N slides with rings and Skip from two (§4.1), the music
  contract (§7), the checklist (§13).
- 2026-12-04, Codex round 1: adversarial 7 blocking, 1 polish; UX 1 blocking, 2 polish. All
  taken in revision 2: any slide count (the 3-slide cap dropped; one slide is the norm, more only
  on the order); slide types separate from onboarding membership; `Newest` raised at every launch
  so a downgrade never revives a retired intro, seen or not (§2.2); `UpdateIntroGate` the one
  owner, monotonic merges, explicit intros, writers that fail to compile once their intro is
  retired (§2.2, §2.3); a slide generation so late callbacks never draw on a left slide (§3.4);
  forced arguments say exactly what they override, eligibility tested by the respect argument
  and doubles, a `real` arm that fails as a setup error when not `.show` (§2.5); the haptics
  lane's rung mapping cited and the glyph beside Skip; a return to a slide's rung; onboarding's
  step-list regression tests restored; every slide state must expose a one-tap exit, Skip hidden
  on the last slide, setup always voluntary (§1.1, §4.1); references fixed.
- 2026-12-04, Codex round 2: adversarial 2 blocking, 2 polish; UX 1 blocking, 1 polish. All taken
  in revision 3: the launch-search token saved with the hold, so every pending exit compares
  against it (§3.2, §3.4); the soundtrack's run kept past the window so a later command cuts the
  ending chord (§3.4); rings that do not fit become a progress line, controls keep 44 pt (§5.1);
  middle-slide Not Now advances in the motion table; the downgrade row cites `Newest`; the
  glyph-before-Skip placement named as a change asked of the haptics lane.
- 2026-12-04, Codex round 3 (the last): adversarial 1 blocking, 2 polish; UX 0 blocking, 1
  polish. All taken in revision 4: paired `run.end` and `companion.end` on every exit, the
  companion kept with the run past the window (§3.4); a device arm with sound and haptics on;
  Not Now and per-state fold strips restored; the glyph in top-row captures; the `se` row's
  overflow wording (Messages doc). No fourth round was run (the brief's limit), so revision 4's
  changes are unreviewed; the lead's phase 1 design and code reviews cover them.
