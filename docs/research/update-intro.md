# Update intros

Status: plan, revision 1, 2026-12-04, branch `messages` (lane `msg-update-intro-2`). Planning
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

## Depends on

| Doc | What this plan assumes |
|---|---|
| `intro.md`, `FeatureUI/Intro` | The onboarding intro: `IntroViewController`, `IntroModel.Step`, `IntroLayout`, `IntroMotion`, the dissolve, `IntroGate` (`PlainIntroSeen`) |
| `intro-sound.md` (lane `msg-intro-sound`) | The soundtrack: onboarding plays its own fixed score; update intros play the update ladder `Cue.update(slide:of:)` for any slide count, with no new render per intro (its §2 "Update intros", §7). `begin` / `move` / `accent` / `end(.resolve | .fade | .cut)` |
| `intro-haptics.md` (lane `msg-intro-haptics`) | The haptic companion and its glyph, trailing in the update intro's top row (its §5). This plan keeps that slot free |
| `docs/state-rules.md` "Launch and return", "Launch splash" | `LaunchRules` decides the opening screen; the splash plays on a startup only, ends early on a touch, typing, a link or a resize, and is missed when its pictures are late |

## Bottom line

- **What an update intro is:** an id, 1 to 3 slides (each an onboarding step, reused), its own
  eligibility rules, and a ship flag in `FixedChoices`. Declared in one file,
  `UpdateIntros.swift`. **At most one is current.**
- **Who:** an install whose onboarding finished or was skipped, that has not seen the current
  intro's id, and that the intro's own eligibility allows. **Once per id per device, counted the
  moment it is visible.** A new user's onboarding marks the current id as seen.
- **Replacing:** a new intro retires the old one from the code. Someone who saw the old one sees
  the new one once. Someone who never saw the old one never will. Someone who updates across two
  sees only the current one.
- **When:** a **calm startup**: a cold launch from the Home Screen or the app switcher that opens
  to a search, whose launch splash ran to its natural end with no touch or typing, with no link
  waiting. It comes in as the splash ends; the first frame does not change. Anything else defers
  it to the next calm startup.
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
    let slides: [IntroModel.Step]          // 1...FixedChoices.updateIntroMaxSlides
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
- **Slides** are onboarding steps, the same `IntroModel.Step` and the same views. An update intro
  never designs a second version of a step. A slide type must work with no earlier step before it
  (no state from earlier steps), keep its state in its model (§5.3) and pass the overflow rule
  (§5.2). Messages' slide is `.messages`.
- **Ships** is a `FixedChoices` flag with its reason. Off: the intro is declared and current, never
  shown, and onboarding still marks it seen (§2.3). On: shown to those eligible.
- `current` is `nil` when the build has no intro, or when its feature is not in the build.

### 1.2 Eligibility

Each intro has its own rules, in three parts, matching the three moments of §3:

| Part | When | Where | Returns |
|---|---|---|---|
| `mightShow()` | Before the first frame | Main thread, from values already in memory: `FixedChoices`, build flags, the loaded defaults. No Keychain, file, network or view | Bool |
| `check()` | During the splash | A utility task, off the main thread | `.show`, `.notNow(reason)` (try at the next calm startup) or `.notNeeded(reason)` (mark seen, never show) |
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
- **Seen:** the id is in the dictionary, **or** any stored sequence is equal to or greater than
  the current sequence. The second half covers a downgrade: someone who saw intro 2 and installs
  an older build whose current intro is 1 does not see intro 1.
- Retired ids stay in the dictionary. It grows by one entry per intro the owner orders; nothing
  prunes it.

### 2.3 Who writes it

| Writer | When |
|---|---|
| Onboarding | In `finished()`, beside `IntroGate.markSeen()`, for finish and skip alike, whenever `UpdateIntros.current` exists, whatever its `ships` flag says. The new user met the feature in onboarding, or skipped onboarding (Apple HIG: don't present it again) |
| The update intro | On the frame its window becomes visible (§3.4 step 7), before any button can be pressed |
| `check()` | Returning `.notNeeded` |
| The feature itself | Where an instance says so: an action that makes the intro pointless (Messages: each sign-in the app makes) |

### 2.4 Every kind of install

| Install | Sees | Why |
|---|---|---|
| New install | Onboarding. Never the current update intro | Onboarding marks the current id seen |
| Updater who finished onboarding before the current intro | The current intro once, at the first calm startup, if eligible | The owner's order |
| Updater who never finished onboarding | Onboarding, at the next launch without a link (today's rule), which marks the current id | Still a new user |
| Someone who saw an earlier intro | The current one, once | Seen is per id |
| Someone who never saw an earlier, now retired intro | Only the current one | The retired one is gone from the code |
| Updating across two intros at once | Only the current one | The same |
| Someone who saw the current one (any answer, or none) | Nothing more | Once, counted when visible |
| Onboarded while the intro existed with `ships` off, then a build turns it on | Nothing | Onboarding marked it seen |
| Reinstall | Onboarding, as a new user | Deleting the app deletes its defaults |
| Restore of a backup made before the update | The current intro, once | The backup has `PlainIntroSeen` and not the id |
| Restore of a backup made after the update | What the restored dictionary says | Defaults travel with the backup: "once per device" is "once per restored defaults" |
| A second device of the same person | Once per device, unless the instance's eligibility finds the feature in use | Per device (§2.4.1) |
| Plain Dev beside the TestFlight app | Each on its own | Separate bundle ids and defaults |
| Downgrade, then the update again | Nothing new | Sequence rule, §2.2 |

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
| `-PlainShowUpdateIntro` (Debug, isolated only) | Due whatever the dictionary says; `check()` runs against the run's isolated stores, its network part skipped | UI tests and captures |
| `-PlainRespectUpdateIntroSeen` (Debug, isolated only) | Due by the isolated run's own defaults, as for a real user | The "never twice" tests |
| `-PlainUpdateIntroDue scripted` or `real` (isolated runs only, **Debug and Release**) | Due by force. `scripted`: `check()` answers `.show` at once from a double. `real`: the real `check()` against the run's isolated stores | The perf A/B's due arms (§12), which the device gate runs in Release. Ignored outside an isolated run, so it never reaches a user |

Precedence, first match wins: `-PlainSkipUpdateIntro`, `-PlainUpdateIntroDue`,
`-PlainShowUpdateIntro`, `-PlainRespectUpdateIntroSeen`, the isolation off-switch, then the
defaults. The precedence holds through the whole path: under `-PlainUpdateIntroDue` and
`-PlainShowUpdateIntro`, validation (§3.4 step 3) reads the forced answer, so a forced run always
reaches step 7 on a calm startup. `-PlainShowUpdateIntro` and `-PlainRespectUpdateIntroSeen` do
nothing in Release.

## 3. When it shows

### 3.1 The calm startup

| Situation | Update intro | Why |
|---|---|---|
| Cold launch from the Home Screen or the app switcher, opening `.search` or `.searchOverLastTab`, splash ended `.metal`, `.iris` or `.crossfade` (Reduce Motion) | **Shows** as the splash ends | A startup about to search: between tasks |
| Cold launch opening `.lastTab` (away under 4 hours) | Next calm startup | Going back to the page: mid-task |
| Splash ended `.skipped` (a touch, typing, a link, a resize or fold) | Next calm startup | The user acted first, or the screen changed |
| Splash ended `.left` (the app left the foreground) or `.missed` (its pictures were late) | Next calm startup | No splash to hand over from |
| Cold launch by a link from another app, a widget, a shortcut, Spotlight, Handoff, an import, a new window | Next calm startup | No splash, and a link always wins |
| A return from the background, any length | Never | Not a startup: no splash to hide the hand-over, and any deadline would race the first touch |
| Private browsing | Never | A cold launch is always regular, and it only shows at a cold launch |
| VoiceOver, Switch Control, a hardware keyboard | As above | — |

At most one update intro per launch, and never onboarding and an update intro in one launch
(onboarding marks the id).

**Accepted limit:** no deadline. Someone whose every cold launch comes from a link, or opens to
the last tab, never sees it. A night away makes the next launch open to a fresh search
(`freshSearchAfter`, 4 hours), so most people meet it within a day. The feature's own place in
Plain is always there.

### 3.2 Launch speed

Launch to first frame is the top metric (`launchMs`, `searchFieldMs`, `lastTabMs`). An update
intro adds nothing before it:

- **Before the first frame:** one pure predicate, `UpdateIntroRules.mightShow(current: ships:
  introSeen: seen: instance: opening: launchedForCommand: hasSplash:)`, from values already in
  memory: `FixedChoices`, the defaults file already loaded for `PlainIntroSeen`, the launch
  plan's opening and the splash decision, and the instance's `mightShow()`. When true, the
  browser takes a second keyboard hold (§3.5).
- **During the splash:** the instance's `check()` on a utility task. Nothing is built: the dive
  starts shortly after the first frame (`FixedChoices.splashHandoff`, `SplashTimeline`), and
  main-thread work there risks its first frames.
- **At the splash's natural end:** validated, built and shown (§3.4).

### 3.3 The check

After the first frame, off the main thread, one task per process: the instance's `check()`.

- `.show`: wait for the splash's end.
- `.notNeeded(reason)`: mark seen; the attempt is abandoned.
- `.notNow(reason)`: abandoned, nothing written (next calm startup). Any unreadable store (a
  Keychain error, a locked data-protection class) is `.notNow`, never `.notNeeded`.

### 3.4 The attempt and its presentation

**One registry per process.** `UpdateIntroAttempt` (main actor, process-wide) holds the one
attempt, the intro, its owner scene (the scene with the launch splash, one per process) and a
generation number. Every callback carries the generation and returns at once if it is stale or
its phase does not allow it.

**Phases:** `pending → abandoned`, or `pending → shown → closing(reason) → closed`. No phase moves
back. `abandoned` and `closed` are final.

**Any scene's command ends it.** Every scene's command, import and new-window path calls
`UpdateIntroAttempt.commandArrived()` before it acts: in `pending` it abandons; in `shown` or
`closing` it closes with `.command` (§4.4); afterwards it does nothing. Disconnection of the owner
scene closes with `.disconnected`.

**Validation.** On the splash's `onEnd`, which this plan changes to pass its `Ending` (today it
carries none), on the main actor, in one turn:

1. The phase is `pending` and the ending is `.metal`, `.iris` or `.crossfade`.
2. `check()` has answered `.show`. (It normally takes a few milliseconds against a dive of
   0.66 s.)
3. Read again now: the intro is still not seen, and its `stillDue()` is true. This catches an
   action in another window during the splash (Messages: a sign-in).
4. The owner scene is foreground active.
5. Its browser is still in its launch search: the field focused and empty, no sheet, gallery or
   menu up, the window regular, no pending command, import or new-window request. The browser
   returns a `LaunchSearchToken` for that search: a counter the browser bumps only when the user
   or a command ends or replaces the search (a keystroke, closing the field, a navigation, a
   command). Restoring the saved session behind the search (`launchSessionRestored`, which can
   swap the fallback tab for the restored one while the search stays open) does not bump it.
6. `BrowserViewController.claimLaunchTipSlot()` (public; it calls ShellUI's internal
   `FeatureTips.claimLaunchSlot()`) returns true.
7. Build the window, make it key and visible, mark the id seen, phase `shown`.

Any failed step: `abandon(reason)`.

**Abandoning.** `abandon(reason)` is the one exit from `pending`, idempotent, called by every
pending exit: a `check()` that does not answer `.show` (at once, before `onEnd`), a non-natural
splash end, a failed validation step, `commandArrived()` and owner-scene disconnection. It
releases `.updateIntro` (§3.5) with `reload: true` when the launch search is unchanged (the token
matches) and the reason is not a command or a disconnection, else `reload: false`. While the
splash still holds `.splash`, the release changes nothing on screen.

**Closing.** `close(reason)` is idempotent: the first call moves `shown → closing(reason)`; a later
call can only upgrade a closing to `.command` or `.disconnected`, which cut the dissolve short
(the window is removed at once). Teardown runs exactly once, at `closed`:

| Reason | Teardown | Focus |
|---|---|---|
| `.done`, `.notNow`, `.skip`, `.escape`, and an instance's own (Messages: `.banned`) | Focus first, at the dissolve's start; the window is removed at its end | If the current `LaunchSearchToken` equals the saved one: at the dissolve's start the browser's window becomes key and `.updateIntro` is released with `reload: true`, so the keyboard rises under the dissolve. Else `reload: false` |
| `.command` | At once | Never restored: the command's screen decides |
| `.disconnected` | At once | None |

The intro's delayed callbacks (`finished()`'s 0.22 s wait, the dissolve's completion) carry the
generation and phase, so a link during either runs no stale cleanup, key change or focus
restore. Work a slide started that is still in flight at a close is detached; the instance says
what that means (Messages: a sign-in request, `messages-update-intro.md` §2.4).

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
| Top row | Rings, Skip | "New in Plain" in the rings' place. One slide: nothing else (the slide's own Not Now is the way out; two exits would repeat each other, state-rules principle 1). Two or three slides: the rings after the words, and Skip. The haptics glyph trailing, or leading Skip (`intro-haptics.md` §5) |
| Last button | Per the step list | "Done", replacing the last slide's forward button |
| End | `IntroGate.markSeen()` and the update intro's mark (§2.3), then `onFinish`; the browser is built under it | No `IntroGate.markSeen()` (the id was marked when the window showed). `onFinish(outcome)`; the browser already exists under it |

A slide's own "Not Now" moves to the next slide, as in onboarding; on the last slide it ends the
update intro. The window is the intro's: its own, `windowLevel = .normal + 1`.

### 4.2 How it ends

| Exit | What happens | Haptic | Music (`intro-sound.md` §7) |
|---|---|---|---|
| Done | The last slide lifts away and the window dissolves; the keyboard rises under it (§3.5) | `success`, the intro's one completion haptic | `end(.resolve)` |
| Not Now on the last slide, Skip | The same dissolve | None | `end(.fade)` |
| VoiceOver escape, Esc on a hardware keyboard | Not Now (or Skip with two or more slides), or the open dialog's Cancel when one is up | None | `.fade` when it closes |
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
| `17`, `se`, `max`, `duo-outer`, iPad compact windows, Display Zoom | phone | On the sky: "New in Plain" (and rings, Skip with two or more slides) |
| `duo-inner`, iPad landscape | wide | The top of the words column, on paper, in ink. RTL mirrors |
| `duo-inner-portrait`, `ipad-mini` | regular | As phone |

"New in Plain": phone and regular, white `.footnote` semibold where the rings are; wide, in ink.
It caps at `.xxxLarge` (the row is 44 pt, as Skip's); at the accessibility sizes it moves to the
line above the slide's headline and scrolls with it. With two or three slides at the
accessibility sizes, the rings stay in the row and the words move.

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
| Next slide (two or more) | One step to the next | The intro's step change (`IntroMotion.exit`, `.enter`); the rings fill | Crossfade | The intro's |
| States within a slide | The slide's own | The slide type's own | Its own | Its own |
| Done, Not Now, Skip | Back to the browser | Lift (`introLift`), then the dissolve (0.5 s, dawn to 1.06), the keyboard rising under it | 0.2 s crossfade | Done: `success`; others: none |
| A link arrives | The page wins | Removed at once | The same | None |
| Fold, unfold, rotate | Same content, new room | Rebuilt at once, no arrival (§5.3) | The same | None |

## 7. Music and haptics

- **Onboarding** plays its own fixed score; **every update intro** plays the update ladder, for
  any slide count: `begin(.update(slide: 0, of: n), pageAudioPlaying:)` when the window shows,
  `move(to: .update(slide: i, of: n))` on each slide change, `end` per §4.2. The rung for each
  slide comes from the sound plan's pure function (`intro-sound.md` §2, "Update intros").
- A slide type keeps its own cues for its own states (Messages: `.passportHandle`,
  `.passportPrint`, `accent(.stamp)`), the same in onboarding and in an update intro. They come
  with the slide type.
- So a new update intro needs no music work: no render, no new cue, no new gain. A brand-new
  slide type plays its rung with no cues of its own until the sound lane gives it some.
- The haptic companion follows the soundtrack's clock, and its glyph sits trailing in the top row
  (`intro-haptics.md`). Nothing here designs either.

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
| A downgrade to a build with an older intro | Not shown if any later id is seen (§2.2) |
| Low Power Mode | No difference (the haptic companion has its own rule) |

## 10. Fixed choices

New in `FixedChoices.swift`, with its reason as the comment:

| Name | Value | Reason |
|---|---|---|
| `updateIntroMaxSlides` | 3 | An update intro interrupts someone who did not ask for it. One slide says one new thing; three is the most that still reads as "a moment", not a second onboarding. A fourth is refused by a unit test over `UpdateIntros.current` |
| One `ships` flag per intro (`updateIntroMessagesShips` today) | Per instance | Each instance's doc gives its value and reason |

Reused, not added: `freshSearchAfter`, `splashHandoff`, `splashDive`, every `IntroMotion` value,
`Motion.crossfadeDuration`, `introButtonMaxWidth`, `introWideMaxWidth`.

## 11. Wording for the rule docs (added at implementation)

**`docs/state-rules.md`**, under §6 after "Launch splash":

> ### Update intros
>
> A short intro to one new feature, ordered by the owner, shown once per device to people who
> finished the intro before it (docs/research/update-intro.md). One to three of the intro's own
> steps, with "New in Plain" in the rings' place, and Done.
>
> | Situation | Shows | Why |
> |---|---|---|
> | A cold launch to a search whose splash ran to its end | Yes, as the splash ends; the keyboard waits under it | Between tasks |
> | A launch to the last tab within 4 hours | No, next time | Mid-task |
> | A touch or typing during the splash, a fold, the splash missed | No, next time | The user acted first |
> | A link, a widget, a shortcut, Spotlight, Handoff, a new window | No, next time | A link always wins |
> | A return from the background | Never | Not a startup |
> | The intro's own "not now" conditions (e.g. offline) | No, next time | It could only fail |
> | The intro's own "not needed" conditions (e.g. already signed in) | Never | They know the feature |
> | Shown once (any answer, or none), or met in onboarding | Never again | Once |
> | An earlier intro seen | The new one, once | Each is its own |
>
> While it is up, no tip, card, suggestion or toast starts. A link from another app ends it at once.

And in "Launch splash", one row:

> | A startup where an update intro is due | Plays; the dive opens onto the browser with its keyboard held; the update intro comes in as the splash ends | Nothing is built during the dive |

In "Teaching gestures to people who never saw the intro", "never a what's-new screen" becomes
"never a what's-new screen except an owner-ordered update intro".

**`docs/ui-reference.md`**, "First run", after the intro's paragraph: "People who finished the
intro before a feature the owner chose see an update intro for it once: that feature's intro
step, alone, at a calm startup. Only owner-ordered update intros; never one for every feature,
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
| `updateIntro.decide` | Event | Once per eligible attempt: `show`, or the abandon reason: `splash:<ending>`, `notNow:<reason>`, `notNeeded:<reason>`, `late`, `seen`, `stillDue`, `busy`, `inactive`, `tipSlot`, `command`, `disconnected` |
| `updateIntro.build` | Interval | From the splash's `onEnd` to the first committed frame |
| `updateIntro.show` | Animation interval | From the window becoming visible to the last part settled |
| `updateIntro.end` | Event | The close reason |
| `intro.finish` | Existing interval | The dissolve, reused |

### 12.2 Tests of the mechanism

**Unit (`swift test`):**

- `UpdateIntroRules.mightShow` and §3.4's validation as pure functions: one test per row of §2.4
  and §3.1, and per step of §3.4.
- `UpdateIntroGate` with an isolated defaults suite: mark and read per id; the sequence rule
  (seen 2, current 1: seen); a retired id never matches; every writer of §2.3; every row of §2.5
  and its precedence.
- `UpdateIntros.current`: 1 to `updateIntroMaxSlides` slides; ids unique and sequences strictly
  increasing against a committed list of every id ever declared (`UpdateIntrosHistoryTests`), so
  a reused id or sequence fails.
- Onboarding: finish and skip from each step mark `PlainIntroSeen` and the current id, with
  `ships` on and off, and with no current intro mark nothing.
- The attempt's state machine with scripted callback orders: `check()` before and after the
  splash ends, each of its three answers, every `Ending`, a command before, during and after
  validation, a duplicate and a late `onEnd`.
- Keyboard holds: every order of adding and removing `.splash` and `.updateIntro`, repeated and
  late releases; the input view and the iPad shortcuts groups set once and restored as they were;
  `reload: false` never reloads input views.
- Presentation lifecycle: a command during `shown`, during `closing` (inside `finished()`'s delay
  and inside the dissolve), in another scene, after `closed`; owner scene disconnection. Teardown
  runs once; focus restored only on a matching token, never after `.command`.
- The token: session restoration finishing before, during and after keeps it; a keystroke,
  closing the field, a navigation or a command bumps it.
- Flavor: `.update` starts no splash mark, AI check, previews or refresh; `.firstRun` still does
  all four. Two- and three-slide fixtures (from existing onboarding steps) show the rings and Skip;
  one slide shows neither. Not Now on a middle slide advances.
- `showsEmptyTabCard` is false in a process that showed an update intro.

**UI tests** (`-PlainShowUpdateIntro`, `-PlainSplash` where the splash matters; instance tests in
each instance's doc):

1. Close it: the search field is focused with the keyboard up; relaunch with
   `-PlainRespectUpdateIntroSeen`: nothing.
2. Only calm startups: `.lastTab`, a splash ended by a tap, and a link launch show nothing; the
   next calm startup shows it.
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
`updateIntro.hold`, `updateIntro.decide` = `show` and the window. `testLaunchToLastTab` runs with
the argument as a regression: no hold, no `eligible`. A/B, 3 interleaved rounds, due against not
due, both with the splash:

| Measure | Pass |
|---|---|
| `launchMs`, `searchFieldMs` (search openings), `lastTabMs` (ineligible) | Due median within the metric's `slack` (8.3 ms) of the not-due median, both arms; the normal budgets still apply |
| The dive's frames | `real` arm against not due, compared only between runs whose splash took the same path. Due median of dropped frames during the dive no higher than not due. `updateIntro.checks` starts and ends inside the splash interval |
| `updateIntro.build` | 50 ms or less on the device |
| `updateIntro.show` | Ends within 50 ms after `IntroMotion.stepSettle` from its start |

The lead runs the device gate at merge with the due arm.

**Matrix:** `scripts/matrix.sh --quick --rows 17,se,max,duo-outer,duo-inner,ipad-mini` for each
slide of the instance and for the two-slide fixture's top row, light and dark; full tier
`duo-inner-portrait,17-xxxl,se-ax3,17-motion,17-contrast,ipad-pro-third`, plus Display Zoom by
hand. 30 fps frame strips of the arrival after the splash, Done, a link arriving and a fold.

## 13. Adding the next one (the lead's checklist)

Only on an owner's order naming the feature. Never on the lead's own initiative, never for every
feature, never two current at once.

1. **The order.** Record it in `docs/decisions.md` with the date and the owner's words: the
   feature, and that it gets an update intro.
2. **Id and sequence.** `<feature>-<yyyy-mm>` of the build it ships in; sequence = last + 1. Add
   both to `UpdateIntrosHistoryTests`' list. Never reuse either.
3. **Replace, don't add.** Change `UpdateIntros.current` to the new intro and delete the old one's
   declaration and its eligibility code. Leave the old id in the history list. Delete its ships
   flag from `FixedChoices`.
4. **Slides.** 1 to 3 onboarding steps, the feature's own step first. If the feature has no
   onboarding step, the order must say whether one is designed; it is then added to onboarding
   too, in the same build, so new users get it.
5. **Same build as the onboarding step.** The intro ships in the build that adds its step to
   onboarding, never later: someone who onboarded in between would see a slide they already saw.
6. **Strings.** "New in Plain" and "Done" are fixed. The slides' strings are their onboarding
   step's. Anything new goes through `docs/ui-reference.md`'s wording rules and the clarity rule
   (every string earns its place).
7. **Eligibility.** Write `mightShow`, `check` and `stillDue` for the feature: who already uses
   it (`.notNeeded`), when it could only fail (`.notNow`). Unit tests per rule.
8. **Ships flag.** `updateIntro<Feature>Ships` in `FixedChoices` with its reason; on in the build
   the owner says.
9. **Music.** Nothing: the update ladder covers any slide count (§7).
10. **Instance doc.** A short `docs/research/<feature>-update-intro.md`: id, slides, eligibility,
    strings, instance tests; add it to this doc's instance table.
11. **Gates.** Perf gate with the due arm, `matrix.sh --quick` on every slide, the lead reads the
    contact sheets, Codex design review.

## 14. Things it does not do

- Never adds a step, or anything updater-specific, to onboarding.
- Never at launch's first frame, never on a return, never over a page from a link, never in
  private, never mid-task.
- Never a permission prompt of its own.
- Never a tip, badge, dot, reminder or second showing of the same id.
- Never more than one per launch, never more than three slides.
- Never a changelog, a version number, or a list of every change in a release.
- Never added without the owner's order.

## Open questions for the owner

None.

## Review history

- 2026-12-04, revision 1: split from `messages-update-intro.md` revision 4 on the owner's new
  direction (a reusable "what's new" screen, owner-ordered, once per id). Everything revision 4
  decided about timing, launch cost, presentation, keyboard, layout, motion and edge cases is
  kept and made generic. New: ids, sequences and the seen dictionary (§2.2), the writers (§2.3),
  three-part eligibility (§1.2), 1 to 3 slides with rings and Skip from two (§4.1), the music
  contract (§7), the checklist (§13).
