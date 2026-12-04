# Messages: the update intro

Status: plan, revision 4, 2026-12-04, branch `messages` (lane `msg-update-intro`). Planning only;
built in phase 1 (`messages.md` §12). Companion to `messages-placement.md` §7 (the intro's
Messages step), `messages-auth.md` (sign-in) and `messages.md` §3 (owner decision 9).

## Purpose

Owner, 2026-12-04: "implement a way for updating users ... some sort of update intro so they sign
up properly to our new messaging thing ... don't add it to the current onboarding, that's just for
new users ... when people update to this new version they run through the part of the onboarding
that only has this new feature, they're able to sign up, and maybe it explains a little bit what
the feature is — just Messages, plain, simple ... it needs to make sense to those users, without
affecting the onboarding."

This doc says exactly who sees that slice, when, what it is, how it moves, what it says, and what
happens on every failure, so phase 1 can build it with no new design decisions.

## Depends on

| Doc | What this plan assumes |
|---|---|
| `messages-placement.md` §7 | **Prerequisite.** The new-user intro's Messages step (`IntroModel.Step.messages`), built in phase 1 before this slice: the dawn window, headline *Messages*, "For friends who use Plain. End-to-end encrypted.", a still picture of a short conversation, then "Continue with Apple", "Use a Passkey", "Not Now"; then the shared sign-in flow, the handle and the print. This plan reuses that step and adds no second design. It adds three requirements to it, which the full intro gets too: its state lives in the model (§5.3), its handle state fits with the keyboard up (§5.2), and its picture's text is §7's |
| `messages-auth.md` (merged on `messages`) | The app's sign-in flow: §5.1 (the "No passkey was used." dialog), §6.3 (the invite field), §7.2 (unbound and bound sessions), §9.1 (`created`, `pending_handle`), §10 (every failure's wording). The slice runs that flow unchanged |
| `messages-protocol.md` (msg-protocol lane) | The account key is a synchronizable Keychain item in Plain's access group, so its presence can be read on a device that is not signed in (§3.3). If the protocol renames or moves it, the read follows |
| `messages.md` §4, §8 | Signed out, Messages makes no network request. Signed in, it does no work at launch |
| `docs/state-rules.md` "Launch and return", "Launch splash" | `LaunchRules` decides the opening screen; the splash plays on a startup only, ends early on a touch, typing, a link or a resize, and is missed when its pictures are late |

## Bottom line

- **Who:** an install that finished or skipped the intro on a build without Messages, is not
  signed in to Messages, and has no Messages account key on its iCloud Keychain. **Shown once per
  device, counted the moment it is visible.** Never a new user: their intro has the Messages step.
- **When:** a **calm startup**: a cold launch from the Home Screen or the app switcher that opens
  to a search (`.search` or `.searchOverLastTab`), whose launch splash ran to its natural end with
  no touch or typing, with no link waiting. It comes in as the splash ends, so the first frame
  does not change. Anything else defers it to the next calm startup.
- **What:** the intro's Messages step alone, with "New in Plain" where the step rings are, no
  Skip (Not Now is the way out), and "Done" at the end. Sign-in, the handle and the print are the
  step's own. No notification prompt.
- **After:** the browser's search is where it was, keyboard rising. The Messages chip opens the
  Passport screen as it does for anyone signed out. No tip, badge, reminder or second showing.
- **Alpha:** off while sign-up needs an invite (`FixedChoices.messagesUpdateIntroEnabled`); the
  invite link is the alpha's door. On in the build that lifts the gate.
- **New-user intro:** no added step and nothing updater-specific. Its steps, rings, Skip,
  progression and motion stay. It writes one flag when it ends. Three requirements this plan puts
  on the shared Messages step (§4.2's surfaces, §5.2's overflow, §5.3's model-owned state) apply
  to both.

## 1. Who sees it

### 1.1 The rule

The slice is **due** when all of these hold:

1. `FixedChoices.messagesUpdateIntroEnabled` is true and Messages is in the build.
2. `PlainIntroSeen` is true: the full intro was finished or skipped.
3. `PlainMessagesOffered` is false: Messages was never offered or used on this device (§2).
4. The test-run rules of §2.4 allow it.

Before it shows, the checks of §3.3 run. It does not show, and `PlainMessagesOffered` is set, when:

5. This device holds Messages session evidence: any session token (unbound or bound), or an
   enrolled device record.
6. The Keychain holds a Messages account key. Best effort: the key arrives by iCloud Keychain
   sync, which can lag, and is absent when iCloud Keychain is off.

### 1.2 Every kind of install

| Install | Sees | Why |
|---|---|---|
| New install of the Messages build | The full intro with its Messages step. Never the slice | The intro sets `PlainMessagesOffered` when it ends, finished or skipped, if the Messages step was in its steps |
| Updater who finished the intro before Messages | The slice, once, at the first calm startup | The owner's ask |
| Updater who never finished the intro | The full intro with its Messages step, at the next launch without a link (today's rule) | `PlainIntroSeen` is false: still a new user |
| Updater already signed in by another path (invite link, chip, Share extension) | Nothing | §1.1 check 5. The app also sets the flag at each sign-in it makes |
| Updater whose account was made on another device | Nothing, once the key has synced | §1.1 check 6. Before it syncs, the slice may show once; its sign-in then finds the account |
| New user who skipped the intro before its Messages step | Nothing | Skipping is "no onboarding" (Apple HIG: don't present it again). The skip sets the flag |
| New user whose intro had no Messages step (Messages off in that build) | The slice, after a later build turns Messages on | Messages was never offered on this device |
| Anyone who saw the slice (any answer, or none) | Nothing more. The chip opens Passport | Once, counted when visible |
| Reinstall | The full intro, as a new user | Deleting the app deletes its defaults. A Keychain session that survives the delete makes the intro's step show the signed-in state, the Messages module's rule |
| Restore of a backup made before the update, then the update | The slice, once | The backup has `PlainIntroSeen` and no `PlainMessagesOffered` |
| Restore of a backup made after the update | What the restored flags say | Defaults travel with the backup, so "once per device" is really "once per restored defaults". Someone who saw or used Messages has the flag |
| A second device of the same person | Once per device, unless check 6 finds the account key | §2.3 |
| Plain Dev beside the TestFlight app | Each on its own | Separate bundle ids and defaults |
| Downgrade, then the update again | As if the downgrade never happened | Older builds ignore the new key |

## 2. Detection

### 2.1 What exists today

One flag, `PlainIntroSeen` (`IntroGate.seenKey`), set when the intro is finished or skipped; per
device, in backups. There is no "last version run" key and none is added: the slice is keyed to
state ("was Messages offered here?"), not versions. An update that lands before the user ever met
the slice changes nothing; neither does a downgrade.

### 2.2 The new key

`PlainMessagesOffered` (Bool, `TestIsolation.defaults`, beside `IntroGate`). Set by, and only by:

| Writer | When |
|---|---|
| The full intro | In `finished()`, beside `IntroGate.markSeen()`, when `.messages` was in its steps, for finish and skip alike |
| The slice | On the frame its window becomes visible (§3.4 step 6), before any button can be pressed |
| The app's sign-in | Each successful sign-in or sign-up the app process makes, from any entry |
| The checks | §1.1 checks 5 and 6 finding evidence |

The Share extension never writes the app's defaults. A sign-in it makes leaves a session in the
shared Keychain group, which check 5 finds.

### 2.3 Per device, not per iCloud account

- The full intro is per device; the slice is a slice of it.
- Sign-in is per device: device keys are this-device-only (`messages.md` §8). A second device must
  sign in anyway.
- Plain's iCloud sync carries tabs, favorites, reading list and history, never settings or intro
  state. A synced flag would add a store read to the decision for one screen.

The one repeat this could cause, "I already have an account", is covered by check 6 through the
key iCloud Keychain already syncs. A person with no account sees the slice once on each device.

### 2.4 Test runs and arguments

| Run | Slice | How |
|---|---|---|
| A real launch | §1.1 | — |
| Isolated (`TestIsolation.mode != .off`: UI, perf, smoke) | Never | Isolation turns it off, as it does the intro |
| Every harness launch that passes `-PlainIntroSeen YES` and none of the slice's own arguments below (perf gate, smoke, captures; isolated today) | Never | It also passes `-PlainMessagesOffered YES` (argument domain, Release too): a second guard if a harness ever runs unisolated. Launches that test the slice never pass it |
| `-PlainShowMessagesIntro` (Debug, isolated only) | Due whatever the flags say; checks 5 and 6 read the run's isolated Keychain group; the network check is skipped | The slice's UI tests and captures |
| `-PlainRespectMessagesOffered` (Debug, isolated only) | Due by the isolated run's own defaults, as for a real user | The "never twice" tests |
| `-PlainMessagesIntroDue scripted` or `-PlainMessagesIntroDue real` (isolated runs only, **Debug and Release**) | Due by force. `scripted`: the checks answer "absent" and "satisfied" at once from a double. `real`: the real Keychain reads (against the run's isolated access group, which holds no Messages item) and a real `NWPathMonitor` | The perf A/B's "due" arms (§13), which the device gate runs in Release. The "not due" arm is the same launch without it. Ignored outside an isolated run, so it can never reach a user |

Precedence, first match wins: `-PlainMessagesIntroDue`, `-PlainShowMessagesIntro`,
`-PlainRespectMessagesOffered`, the isolation off-switch, then the defaults. The precedence holds
through the whole path: under `-PlainMessagesIntroDue` and `-PlainShowMessagesIntro`, §3.4's
validation step 3 reads the forced answer ("not offered, no session"), not the defaults, so a
forced run always reaches step 7 on a calm startup. `-PlainShowMessagesIntro` and
`-PlainRespectMessagesOffered` do nothing in Release. A due launch emits `messagesIntro.eligible`
before the first frame, `messagesIntro.hold` when the second hold is taken and
`messagesIntro.decide` with `show` when the slice is on screen; tests assert all three and the
slice's window (accessibility identifier `messagesIntro`).

## 3. When it shows

### 3.1 The calm startup

| Situation | Slice | Why |
|---|---|---|
| Cold launch from the Home Screen or the app switcher, opening `.search` or `.searchOverLastTab`, splash ended `.metal`, `.iris` or `.crossfade` (Reduce Motion) | **Shows** as the splash ends | A startup about to search: between tasks |
| Cold launch opening `.lastTab` (away under 4 hours) | Next calm startup | Going back to the page: mid-task |
| Splash ended `.skipped` (a touch, typing, a link, a resize or fold) | Next calm startup | The user acted first, or the screen changed |
| Splash ended `.left` (the app left the foreground) or `.missed` (its pictures were late) | Next calm startup | Not a startup to build on; the missed case has no splash to hand over from |
| Cold launch by a link from another app, a widget, a shortcut, Spotlight, Handoff, an import, a new window | Next calm startup | No splash, and a link always wins |
| A return from the background, any length | Never | Not a startup. (Revision 1 also used returns after 4 hours; dropped: no splash to hide the hand-over, and a check deadline would race the user's first touch) |
| Private browsing | Never | A cold launch is always regular (state-rules), and the slice only shows at a cold launch |
| VoiceOver, Switch Control, a hardware keyboard | As above | — |

**Accepted limit:** there is no deadline. Someone whose every cold launch comes from a link, or
opens to the last tab, never sees the slice. The chip is always there. A night away makes the
next launch open to a fresh search (`freshSearchAfter`, 4 hours), so most people meet it within a
day.

### 3.2 Launch speed

Launch to first frame is the top metric (`launchMs`, `searchFieldMs`, `lastTabMs`). The slice adds
nothing before it:

- **Before the first frame:** one pure predicate, `MessagesIntroRules.mightShow(enabled:
  introSeen: offered: opening: launchedForCommand: hasSplash:)`, from values already in memory:
  `FixedChoices`, the defaults file already loaded for `PlainIntroSeen`, the launch plan's opening
  and the splash decision. No Keychain, file, network or view. When true, the browser takes a
  second keyboard hold (§3.5).
- **During the splash:** the checks of §3.3 on a utility task. Nothing is built: the dive starts
  shortly after the first frame (`FixedChoices.splashHandoff`, `SplashTimeline`), and main-thread
  work there risks its first frames.
- **At the splash's natural end:** the slice is validated, built and shown (§3.4).

### 3.3 The checks

After the first frame, off the main thread, one task per process. Each read returns `present`,
`absent` or `unavailable` (any Keychain error, including a locked data-protection class).

1. **Session evidence** (the Messages `Session` file, the one allowlisted Keychain file): a
   session token, unbound or bound, or an enrolled device record. `present`: set the flag; the
   attempt is abandoned.
2. **Account key** (same file): `present`: the same.
3. **Network path:** one `NWPathMonitor`, cancelled after its first answer. Unsatisfied
   (offline, or cellular data off for Plain without Wi-Fi): abandoned, flag untouched.

Any `unavailable`: abandoned, flag untouched (next calm startup). No request goes to Plain's
server; whether it is up is learned only when the user taps a sign-in button (§9).

### 3.4 The attempt and its presentation

**One registry per process.** `MessagesIntroAttempt` (main actor, process-wide) holds the one
attempt, its owner scene (the scene with the launch splash, which is one per process) and a
generation number. Every callback carries the generation and returns at once if it is stale or
its phase does not allow it.

**Phases:** `pending → abandoned`, or `pending → shown → closing(reason) → closed`. No phase moves
back. `abandoned` and `closed` are final.

**Any scene's command ends it.** Every scene's command, import and new-window path calls
`MessagesIntroAttempt.commandArrived()` before it acts: in `pending` it abandons; in `shown` or
`closing` it closes with reason `.command` (§4.4); afterwards it does nothing. Disconnection of
the owner scene closes with `.disconnected`.

**Validation.** On the splash's `onEnd`, which this plan changes to pass its `Ending` (today it
carries none), on the main actor, in one turn:

1. The phase is `pending` and the ending is `.metal`, `.iris` or `.crossfade`.
2. The checks have answered, all `absent` and the path satisfied. (They normally take a few
   milliseconds against a dive of 0.66 s.)
3. Read again now: `PlainMessagesOffered` is still false, and the Messages engine's main-actor
   `hasSession` mirror (set the moment any sign-in in this process gets a token) is false. This
   catches a sign-in in another window during the splash.
4. The owner scene is foreground active.
5. Its browser is still in its launch search: the field focused and empty, no sheet, gallery or
   menu up, the window regular, no pending command, import or new-window request. The browser
   returns a `LaunchSearchToken` for that search: a counter the browser bumps only when the user
   or a command ends or replaces the search (a keystroke, closing the field, a navigation, a
   command). Restoring the saved session behind the search (`launchSessionRestored`, which can swap
   the fallback tab for the restored one while the search stays open) does not bump it, so the
   token survives restoration finishing while the slice is up.
6. `BrowserViewController.claimLaunchTipSlot()` (public; it calls ShellUI's internal
   `FeatureTips.claimLaunchSlot()`) returns true.
7. Build the slice's window, make it key and visible, set `PlainMessagesOffered`, phase `shown`.

Any failed step: `abandon(reason)`.

**Abandoning.** `abandon(reason)` is the one exit from `pending`, idempotent, called by every
pending exit: a check that fails or errs (at once, before `onEnd`), a non-natural splash end, a
failed validation step, `commandArrived()` and owner-scene disconnection. It releases
`.messagesIntro` (§3.5) with `reload: true` when the browser's launch search is unchanged
(the token matches) and the reason is not a command or a disconnection, else `reload: false`.
While the splash still holds `.splash`, the release changes nothing on screen; the keyboard rises
when the last hold goes, as on any launch.

**Closing.** `close(reason)` is idempotent: the first call moves `shown → closing(reason)`; a
later call can only upgrade a closing to `.command` or `.disconnected`, which cut the dissolve
short (the window is removed at once). Teardown runs exactly once, at `closed`:

| Reason | Teardown | Focus |
|---|---|---|
| `.notNow`, `.done`, `.escape`, `.banned` | Focus first, at the dissolve's start; the window is removed at its end | If the browser's current `LaunchSearchToken` equals the saved one: at the dissolve's start the browser's window becomes key and `.messagesIntro` is released with `reload: true`, so the keyboard rises under the dissolve, as the intro's hand-off does. Else released with `reload: false` |
| `.command` | At once | Never restored: the command's screen decides |
| `.disconnected` | At once | None |

The intro's delayed callbacks (`finished()`'s 0.22 s wait, the dissolve's completion) carry the
generation and phase, so a link during either runs no stale cleanup, key change or focus
restore. A sign-in request still in flight at any close is detached (§4.4).

### 3.5 The keyboard and focus

- **Holds.** `launchUI.keyboardHolds: Set<KeyboardHold>` (`.splash`, `.messagesIntro`).
  `holdLaunchKeyboard(_:)` does today's work (the empty input view; on iPad, saving and clearing
  the shortcuts bar's groups) only when the set goes from empty to non-empty; a second hold only
  joins the set. `releaseLaunchKeyboard(_:reload:)` removes one hold; when the set becomes empty
  it puts the input view and the saved groups back, and calls `reloadInputViews()` only if
  `reload` is true. Releasing a hold that is not held does nothing. The splash's `onOpening`
  releases `.splash` with `reload: true`, as today.
- **Every exit releases `.messagesIntro` exactly once**: `abandon` for a pending attempt, the
  close for a shown one (at the dissolve's start for ordinary exits, at once for a command or a
  disconnection). Focus is a separate decision (§3.4): restore means `reload: true`, then the
  field takes focus again if it lost it; no restore means `reload: false`, so a still-focused field
  never raises a keyboard while a command's page opens. A command that arrives during the dissolve,
  after focus was restored, is an ordinary command on a focused search: it closes the search as it
  always does, and the slice's window is removed at once.
- **While the slice is up** the browser's field keeps focus in its own window with the empty
  input view, so the launch search stays open and the first-frame focus that `searchFieldMs`
  measures is untouched. The slice's window is key: the handle field and hardware typing go to the
  slice, never into the hidden search (UI test 9). If iOS takes the browser field's focus anyway,
  the browser marks that resign as the slice's, so it does not close the search, and the token
  still matches for the restore.

### 3.6 Plain's other offers while it is up

- `BrowserViewController.isCoveredByOverlay` (set by the `SceneDelegate` while the slice's window
  is up) joins the predicates that already wait for a sheet: toasts, the Page Appearance
  suggestion, the tabs tip. Anything that waited is checked again against its own rules (private,
  same page, still relevant) when the cover lifts, never replayed blindly.
- The default-browser card: `MessagesIntroAttempt.shownThisLaunch` is true once the slice has
  shown in this process, and `DefaultBrowserPrompts.showsEmptyTabCard` returns false while it is
  true, as after the intro. The slice posts `DefaultBrowserPrompts.changed` when it shows, so a
  start screen already up hides the card.

## 4. What it is

### 4.1 A flavor of the intro, not a fork

`IntroViewController(flavor: .messagesOnly)`. The paper, `DawnView`, the Messages step's view,
model and states, `IntroLayout`'s modes, `IntroMotion` and the dissolve are the intro's own. The
flavor is a switch read in five places, each listed here so the full intro's paths are untouched:

| | `.firstRun` (today) | `.messagesOnly` |
|---|---|---|
| Steps | As today, plus `.messages` (placement §7) | `[.messages]`, fixed |
| Start | Splash mark assembles, the AI check, icon previews, the default-browser refresh | None of these: no mark, no AI task, no previews, no refresh. The dawn is at the Messages scene from the first frame |
| Top row | Rings, Skip | "New in Plain" in the rings' place; no Skip (Not Now is the way out; two exits would repeat each other, state-rules principle 1) |
| Last button | Per the step list | "Done" (§7) |
| End | `IntroGate.markSeen()`, then `onFinish`; the browser is built under it | No `markSeen`. `onFinish(outcome)`; the browser already exists under it |

The window is the intro's: its own, `windowLevel = .normal + 1`, above the browser's.

### 4.2 The screens

**A. The offer.** First and usually only.

```
iPhone 17                               Duo inner screen (wide)
┌──────────────────────────────┐        ┌───────────────────────┬───────────────────────┐
│ ╭──────── dawn window ─────╮ │        │  New in Plain         │ ╭── dawn window ────╮ │
│ │ New in Plain             │ │        │                       │ │   ┌───────────┐   │ │
│ ╰──────────────────────────╯ │        │  Messages             │ │   │ Dinner    │   │ │
│   Messages                   │        │  ‾‾‾‾‾‾‾‾             │ │   │ tonight?  │   │ │
│   ‾‾‾‾‾‾‾‾ (coral stroke)    │        │  For friends who use  │ ╰───│    8 works│───╯ │
│   For friends who use Plain. │        │  Plain. End-to-end    │     └───────────┘     │
│   End-to-end encrypted.      │        │  encrypted.           │                       │
│   ┌──────────────────────┐   │        │  [ Continue with Apple]                       │
│   │ Dinner tonight?      │   │        │  [ Use a Passkey      ]                       │
│   │         8 works. ●   │   │        │  [ Not Now            ]                       │
│   └──────────────────────┘   │        └───────────────────────┴───────────────────────┘
│  [   Continue with Apple   ] │        (the columns meet on the crease, IntroRules.columns)
│  [   Use a Passkey         ] │
│  [   Not Now               ] │
└──────────────────────────────┘
```

**B. Sign-in.** Continue with Apple or Use a Passkey runs `messages-auth.md`'s flow unchanged,
over the slice, with the slice's window as the presentation anchor:

| Surface (auth spec) | In the slice |
|---|---|
| Apple's sheet; Cancel | Back to A, no line |
| Passkey assertion; `.canceled` | The "No passkey was used." dialog (§5.1): Create Passkey, Use Another Device, Cancel. Cancel: back to A |
| `invite_required` (only if the gate is on, §10) | The invite field. Cancel: back to A |
| `account_banned` | Moderation's notice screen; its close ends the slice (as Not Now) |
| Any §10 failure | Its own line under the buttons ("Couldn't sign in.", "That invite code doesn't work.", "Try again later." ...), with the retries §10 allows; A's buttons stay |
| `SignedIn` | The flag is already set (it was set when A showed). Next by account state, below |

**C. Handle.** When `account.state` is `pending_handle`, whether the account is new (`created:
true`) or an older one left without a handle (`created: false`). The step's handle state: the
field, the suggestion, the live check, Continue, and Not Now. Not Now ends the slice; the account
stays `pending_handle`, and the chip's Passport resumes the handle (`handle_required`).

**D. Enrollment.** After the handle (or at once for an account with one), the protocol's device
enrollment runs, as on every sign-in. It has no screen of its own: Continue (or, for an existing
account, the sign-in) shows its busy state until it ends. A failure shows "Couldn't sign in." with
Try Again (auth §10, `device_required`); Not Now ends the slice, and the chip resumes enrollment.

**Failures after sign-in,** by state. Typed input is kept unless the row says otherwise:

| State | Failure (auth §10) | Where it lands | Shown |
|---|---|---|---|
| C | `handle_invalid`, `handle_reserved`, `handle_taken` | C, field kept | Red ring, "Handle unavailable", `nothingThere` |
| C | Network failure, 5xx | C, field kept | "You're offline." or "Messages can't be reached right now." under the field; Continue retries |
| C | `rate_limited` | C, field kept | "Try again later." |
| C or D | `session_invalid` | The token is cleared (auth §7); back to A | "Couldn't sign in." |
| D | Network failure, 5xx | D; Try Again retries enrollment only, with the same session | "Couldn't sign in." |
| D | `session_bound`, `session_limit` | Signed out on this device (token cleared; auth §10 says "sign out and in"); back to A | "Couldn't sign in." |
| D | `handle_required` | C | — |
| Any | `account_banned` | Moderation's notice; its close ends the slice | As moderation writes it |

Back to A means a fresh sign-in: Apple's codes and challenges are single use (auth §10).

**E. The print** (`created: true`): slide, type, stamp, a tap ends it, Done live at once.

**E′. An existing account** (`created: false`, handle set, enrolled): no print (the print is once,
at creation, `messages.md` §7). The Passport card at rest shows which account this is, with Done.

No notification prompt anywhere: notifications are asked only after a send with that
conversation on screen (placement §8).

### 4.3 How it ends

| Exit | What happens | Haptic |
|---|---|---|
| Not Now (A, C, D) | The step lifts away and the slice dissolves; the browser's keyboard rises under it (§3.5) | None (the intro's rule) |
| Done (E, E′) | The same | `success`, the intro's one completion haptic |
| VoiceOver escape, Esc on a hardware keyboard | Not Now, or the open dialog's Cancel when one is up | None |
| A link, widget, shortcut or Handoff arrives | §4.4 | None |
| The app is killed or evicted | Nothing that launch; the slice is spent (§1.2) | — |

The dissolve is the intro's (`IntroViewController.dissolve`, 0.5 s, the dawn growing to 1.06).
After it: the browser's launch search, as the user would have had it without the slice. The chip
in the page sheet is the way back to Messages. No toast, tip or dot.

### 4.4 A link while it is up

A link always wins, and never waits on the network.

1. `performPendingCommands` (and the import and new-window paths) first call
   `messagesIntro.dismissForCommand()`, synchronously, on the main actor.
2. `MessagesIntroAttempt.commandArrived()` (§3.4), from any scene's command path, closes with
   `.command`: it cancels any system sheet (`ASAuthorizationController.cancel()`), closes any
   dialog, removes the slice's window at once (no dissolve), makes the browser's window key and
   releases the hold with `reload: false` (§3.5).
3. The command runs in the same turn.
4. A request in flight is detached, not cancelled on the server: if it creates an account, the
   Messages engine keeps the session as for any sign-in, and the chip resumes the handle or
   enrollment. Its callbacks see the attempt is no longer on screen and draw nothing.

## 5. Layout

### 5.1 Every screen

The flavor adds no layout. The Messages step lays out in the intro's three modes
(`IntroLayout.Mode`, from the window, never the device).

| Matrix row | Mode | Layout |
|---|---|---|
| `17` (402x874) | phone | Dawn window on top, "New in Plain" in the top row on the sky; the step; the three buttons at the foot, full width, equal height |
| `se` (375x667) | phone | The same. The picture shrinks first, then the step scrolls above the pinned buttons (the intro's rule). "New in Plain" is in the window's top row, so it costs the step no height |
| `max` (440x956) | phone | The same; `IntroStyle.contentWidth` caps the column |
| `duo-outer` (466x678) | phone | As `17` |
| `duo-inner` (950x668) | wide | Two columns on the crease (`IntroRules.columns`): "New in Plain", headline, line and buttons (320 pt at most) leading; dawn window and picture trailing. RTL mirrors |
| `duo-inner-portrait` (668x950) | regular | One column: the window, then the step and buttons centered together |
| `ipad-mini` (744x1133) | regular | As `duo-inner-portrait` (744 < 750), capped at `IntroLayout.regularMaxHeight` |
| iPad landscape | wide | As `duo-inner`, within `introWideMaxWidth` |
| iPad compact windows, Display Zoom | phone | As `17` and `se` |

"New in Plain": phone and regular, the top row on the sky, white `.footnote` semibold, where the
rings are; wide, the top of the words column, on paper, in ink. It caps at `.xxxLarge` (the row is
44 pt, as Skip's); at the accessibility sizes it moves to the line above the headline and scrolls
with the step.

### 5.2 When it does not fit: errors, large text, the keyboard

A requirement on the shared step (the full intro gets the same). The buttons are pinned at the
foot only while the whole step fits: its content at its smallest (picture gone, dawn as a band),
the error line and the buttons at the current text size, above the keyboard when it is up. When
that no longer fits, the step and its buttons become **one scroll view**: field, error line,
Continue and Not Now scroll together, nothing is pinned and nothing is clipped.

Before that point, in this order: the picture leaves (a crossfade), the dawn window shrinks to the
busy steps' band (`IntroLayout.isBand`), the space above the field closes. The layout rides
`UIKeyboardLayoutGuide`. The focused field and its error line are scrolled into view whenever the
keyboard rises, an error appears or the size changes. Not Now is always reachable by scrolling.

Checked with the keyboard up and an error showing (§13): `se`, `se-land`, `17-land`, `max-land`,
`duo-outer`, `17-xxxl`, `se-ax3`, `ipad-stage-small`, and a Duo fold with the field focused.

### 5.3 Folding mid-slice

The intro's rebuild (`modeChangedOnStep`) suppresses arrivals; it does not keep state. So:

- The step's state lives in its model, never in views: the auth phase, the open dialog, the typed
  handle and its check, the print's progress, the field's focus.
- The system sheet's anchor is the slice's window, which survives every fold; the sheet stays up.
- A step change in flight when the mode changes finishes at once (cut to its end state), then the
  layout changes, as placement §5 ("Mid-transition fold") asks.
- After the rebuild the handle field takes focus again if it had it, and VoiceOver gets a layout
  change.

## 6. Motion inventory

Every value is already in `IntroMotion` or `Motion`. Nothing new.

| Moment | What it says | Motion | Reduce Motion | Haptic |
|---|---|---|---|---|
| Arrival | "This comes from the intro you know" | The slice's paper and settled dawn start to fade in on `IntroMotion.exit` (`.smooth(0.3)`) on the frame after the splash's window is removed: no idle browser frame, no pause. No zoom: the dive already carried the movement | 0.2 s crossfade | None |
| The step's parts | Reading order | `IntroMotion.enter` (`.spring(0.42, bounce 0)`), the first 0.12 s after the fade starts, 0.065 s apart, rising 16 pt: "New in Plain", headline, line, picture, buttons. Buttons take taps from their first frame | All in the crossfade | None |
| Offer to handle, handle to print | One state replacing another | The step's own (lift away, parts arrive) | Crossfade | Print stamp: `tap` |
| Handle keyboard rises | Room for typing | §5.2, riding the keyboard | The same, no picture fade | None |
| An error line | A fact appeared | Fades in under the buttons, `IntroMotion.crossfade` | The same | None (haptics rule 6) |
| "Handle unavailable" | Fix it | Red ring (placement §9) | The same | `nothingThere` |
| Not Now, Done | Back to the browser | Step lift (`introLift`), then the dissolve (0.5 s, dawn to 1.06), the keyboard rising under it | 0.2 s crossfade | Done: `success`; Not Now: none |
| A link arrives | The page wins | Removed at once; the page's own motion is the change | The same | None |
| Fold, unfold, rotate | Same content, new room | Rebuilt at once, no arrival (§5.3) | The same | None |

## 7. String inventory

Final wording. New in this plan: "New in Plain", "Done" here, and the picture's two lines (which
the full intro's step uses too). The rest are the step's and the auth spec's.

| Text | Where | Need it answers | Symbol or motion instead? | Final |
|---|---|---|---|---|
| New in Plain | Top row | "Why am I seeing this?" An updater did not ask for an intro | No: nothing else says it is new and Plain's | **New in Plain**. Not "New": above "Messages" it reads as unread messages |
| Messages | Headline, under the coral stroke | Name the place | — | Placement §7 |
| For friends who use Plain. End-to-end encrypted. | Under it | Who it reaches; privacy | — | Placement §7 |
| Dinner tonight? / 8 works. | The picture's two bubbles, one each side, no names | Shows a conversation without promising anything | The picture is the message | **Dinner tonight?** · **8 works.** Hidden from VoiceOver (decorative; the line already says what Messages is) |
| Continue with Apple / Use a Passkey | Buttons | The way in, one path for both | Apple's button style | Placement §7 |
| Not Now | Button | Optional; the way out | — | Placement §7 |
| Done | Last button (E, E′) | Close it; the browser is under it | — | **Done**. The system's word for closing. Not "Let's Go" (reads as entering Messages) and not "Continue Browsing" (longer, and the user may not have been browsing yet) |
| No passkey was used. · Create Passkey · Use Another Device · Cancel | Dialog | Auth §5.1 | — | As written there |
| Couldn't sign in. · That invite code doesn't work. · Try again later. | Under the buttons and the field | Auth §10 | — | As written there. (`passkey_limit` cannot occur here: registration from this screen is always for a new account, which has no passkeys yet) |
| You're offline. · Cellular data is off for Plain. · Messages can't be reached right now. | Under the buttons, on a tap | Why it failed, named when known | — | Placement §5 |
| Handle unavailable | Handle field | Fix it | Red ring | Placement §9 |
| VoiceOver: "New in Plain", then "Messages, heading" | Top row, headline | Context first | — | — |
| **Cut** | — | No need | — | "What's New", "Introducing Messages", "Welcome to Messages", "Sign Up", "Create an Account", "Maybe Later", "Remind Me Later", "Skip", "Let's Go", "Chat with friends", "Send posts to friends", any copy about cards, posts or how it feels, any line saying where the chip is |

## 8. Accessibility

- **VoiceOver:** a screen change on arrival; reading order "New in Plain", "Messages" (heading),
  the line, the buttons; the picture hidden. Escape is Not Now (or the dialog's Cancel). After
  the dissolve, focus goes to the search field. UI test 8 checks order and escape directly.
- **Dynamic Type:** §5.1 and §5.2.
- **Reduce Motion:** §6, every motion a 0.2 s crossfade; the print a crossfade (`messages.md` §7).
- **Hardware keyboard:** Tab moves through the buttons; Esc as above; Return submits the handle.
- **Increase Contrast, dark, RTL:** the intro's tokens and mirroring; "New in Plain" on the sky
  uses the top row's white, as Skip does today.

## 9. Failure handling and edge cases

| Case | Behavior |
|---|---|
| Server down or unreachable, learned on a tap | "Messages can't be reached right now."; buttons stay; nothing retries by itself |
| Offline at the startup | Not shown, flag untouched (§3.3) |
| Offline or cellular off at the tap | "You're offline." or "Cellular data is off for Plain." |
| Any auth failure | §4.2 B, the auth spec's line and retries |
| Signed in, killed before the handle | The flag is set; the chip's Passport resumes the handle (`handle_required`) |
| Killed or evicted on A | The slice is spent: the flag was set when it showed. The chip remains |
| A crash loop | At most one showing |
| A link while it is up | §4.4 |
| Keychain unavailable at the check | Not shown, flag untouched |
| A late check answer after the splash ended | Ignored: the attempt is already `abandoned` |
| An update before the user ever met it | Nothing changes: state-keyed |
| Messages off in a later build | Slice and chip go with it; the flag stays |
| `messagesUpdateIntroEnabled` turned off again | No slice; flags untouched |
| The gate turned back on after the slice is on | The invite field (§4.2 B); its Cancel returns to A |
| Fold during a system sheet or the handle | §5.3 |
| Low Power Mode | No difference |

## 10. Fixed choices

New in `FixedChoices.swift`, with its reason as the comment:

| Name | Value | Reason |
|---|---|---|
| `messagesUpdateIntroEnabled` | `false` until the invite gate is lifted | While sign-up needs an invite (the alpha, `messages.md` §10), an updater without a code would meet a door they cannot open. In the alpha the invite link is the door: it opens Plain's invite page and leads to sign-in. The owner turns this on in the build that lifts the gate |

Reused, not added: `freshSearchAfter`, `splashHandoff`, `splashDive`, every `IntroMotion` value,
`Motion.crossfadeDuration`, `introButtonMaxWidth`, `introWideMaxWidth`. Revision 1's
`messagesUpdateIntroMaxShows` is gone: once means once, counted when visible.

## 11. Additions to `docs/state-rules.md` (wording to add at implementation)

Under §6, after "Launch splash":

> ### Messages intro for updaters
>
> Once per device, for someone who finished the intro before Messages existed and has no Messages
> account here or on their iCloud Keychain (docs/research/messages-update-intro.md). It is the
> intro's Messages step alone, with "New in Plain" in the rings' place, no Skip, and Done.
>
> | Situation | Shows | Why |
> |---|---|---|
> | A cold launch to a search whose splash ran to its end | Yes, as the splash ends; the keyboard waits under it | Between tasks |
> | A launch to the last tab within 4 hours | No, next time | Mid-task |
> | A touch or typing during the splash, a fold, the splash missed | No, next time | The user acted first |
> | A link, a widget, a shortcut, Spotlight, Handoff, a new window | No, next time | A link always wins |
> | A return from the background | Never | Not a startup |
> | Offline, or the Keychain unreadable | No, next time | It could only fail |
> | Signed in, or an account key on the Keychain | Never | They know Messages |
> | Shown once (any answer, or none) | Never again | Once |
>
> While it is up, no tip, card, suggestion or toast starts. A link from another app ends it at once.

In "Launch splash", one row:

> | A startup where the Messages intro is due | Plays; the dive opens onto the browser with its keyboard held; the intro comes in as the splash ends | Nothing is built during the dive |

In `docs/ui-reference.md` "First run", after the intro's paragraph: "People who finished the
intro before Messages see its Messages step once, alone, at a calm startup. Never a new step in
their intro, and never a what's-new screen for anything else."

In `docs/decisions.md`, at implementation: "Messages intro for updaters (owner, 2026-12-04)",
recording that it is the one exception to "never a what's-new screen" (decisions, "tips for
updaters", 2026-12-02), and why: Messages needs an account the user must create, which no tip can
do. Every other feature still reaches updaters through its own place and at most one tip.

## 12. Signposts

In `PerfSignposts`, beside the intro's:

| Name | Kind | Message |
|---|---|---|
| `messagesIntro.eligible` | Event | Before the first frame: `mightShow` was true (no event when it is false) |
| `messagesIntro.decide` | Event | Once per eligible attempt, its outcome: `show`, or the abandon reason: `splash:<ending>`, `session`, `accountKey`, `offline`, `keychain`, `late`, `offered`, `busy`, `inactive`, `tipSlot`, `command`, `disconnected` |
| `messagesIntro.checks` | Interval | The checks' task, from start to its last answer |
| `messagesIntro.hold` | Event | The second keyboard hold was taken (before the first frame) |
| `messagesIntro.build` | Interval | From the splash's `onEnd` to the slice's first committed frame |
| `messagesIntro.show` | Animation interval | From the window becoming visible to the last part settled (`IntroMotion.stepSettle`) |
| `messagesIntro.end` | Event | The close reason: `notNow`, `done`, `escape`, `banned`, `command`, `disconnected` |
| `intro.finish` | Existing interval | The dissolve, reused |

Sign-in, the handle, enrollment and the print emit the Messages step's own signposts
(`messages.md` §8).

## 13. Tests

**Unit (`swift test`):**

- `MessagesIntroRules.mightShow` and the §3.4 validation as pure functions: one test per row of
  §1.2 and §3.1, and per step of §3.4.
- The attempt's state machine with scripted callback orders: checks before and after the splash
  ends, every `Ending`, a command arriving before, during and after validation, a duplicate and a
  late `onEnd`; only `pending → shown` or `pending → abandoned` ever happen, each once.
- Keyboard holds: every order of adding and removing `.splash` and `.messagesIntro`, repeated and
  late releases; the input view and the iPad shortcuts groups are set once and come back as they
  were (compare the saved groups, not only the set); `reload: false` never reloads input views.
- Presentation lifecycle with scripted callbacks: a command during `shown`, during `closing`
  (inside `finished()`'s delay and inside the dissolve), in another scene, and after `closed`;
  owner scene disconnection; Not Now with a request in flight. Teardown runs once; focus is
  restored only on a matching token, never after `.command`.
- Validation step 3: a sign-in in another scene between the checks and `onEnd` abandons.
- `abandon` from every pending exit releases the hold once, with `reload` as §3.4 says; a failed
  check before `onEnd` leaves the splash's hold in place.
- The token: session restoration finishing before, during and after the slice keeps it; a
  keystroke, closing the field, a navigation or a command bumps it.
- Forced runs: `-PlainMessagesIntroDue` and `-PlainShowMessagesIntro` reach `show` with
  `PlainMessagesOffered` true in the defaults.
- `MessagesIntroGate` with an isolated defaults suite: every writer of §2.2; every row of §2.4
  and its precedence.
- **The full intro, unchanged:** step lists for every combination of AI availability, icon
  support, default-browser prompts and Messages; Skip from each step sets `PlainIntroSeen`, and
  `PlainMessagesOffered` only when `.messages` was listed; finish does the same; `.firstRun`
  still starts the splash mark, AI check, previews and refresh, and `.messagesOnly` none of them.
- `showsEmptyTabCard` is false in a process that showed the slice.

**UI tests** (`-PlainTestMessages`: the scripted server and isolated Keychain group of
`messages.md` §8; `-PlainShowMessagesIntro`; `-PlainSplash` where the splash matters):

1. Not Now: the slice leaves, the search field is focused with the keyboard up; relaunch with
   `-PlainRespectMessagesOffered`: no slice; the chip opens the Passport screen.
2. Sign up (scripted Apple): handle, print, Done: search focused; relaunch: no slice; the chip
   opens the list.
3. Existing account: the card at rest, Done. An account in `pending_handle`: the handle state.
4. Scripted server unreachable; scripted `invite_required`; scripted `account_banned`; on C,
   `handle_taken`, a network failure and `session_invalid`; on D, a 5xx (Try Again) and
   `session_bound`.
5. A link delivered on A, during a scripted sign-in request, and on the handle: the page shows at
   once; a scripted account creation that completes later is kept, and nothing redraws.
6. Only calm startups: `.lastTab`, a splash ended by a tap, and a link launch show no slice; the
   next calm startup does.
7. The full new-user intro through its Messages step (Not Now, then a second run with Skip):
   relaunch with both respect flags: no intro, no slice.
8. VoiceOver: element order read from the accessibility tree; escape performs Not Now; focus on
   the search field after.
9. Hardware keyboard typing while the slice is up reaches the slice, never the search field.
10. Kill the app on A (terminate and relaunch): no slice.

**Perf:** `PerfTests`' launch factories gain due variants that add `-PlainMessagesIntroDue
scripted` or `real` (isolated, Release-capable, §2.4) and `-PlainSplash`. On the search openings
(`testLaunch` and `testLaunchToSearchFieldReady` open `.search`; a new
`testLaunchToFreshSearch` opens `.searchOverLastTab` from a launch hint 5 hours old) they assert
`messagesIntro.eligible`, `messagesIntro.hold`, `messagesIntro.decide` = `show` and the slice's
window. `testLaunchToLastTab` runs with the argument as a regression of the rule: it asserts no
hold and `messagesIntro.eligible` absent (a `.lastTab` opening is never eligible). A/B, 3
interleaved rounds, due against not due, both with the splash. The `real` arm is the one that
proves the checks' cost during the dive; its `messagesIntro.checks` interval must start and end
inside the splash interval:

| Measure | Pass |
|---|---|
| `launchMs`, `searchFieldMs` (search openings), `lastTabMs` (ineligible) | Due median within the metric's `slack` (8.3 ms) of the not-due median, for both the `scripted` and `real` arms; the normal budgets still apply |
| The dive's frames | `real` arm against not due, compared only between runs whose splash took the same path (`metal`, `iris`, `crossfade`, from the splash's report). The due median of dropped frames during the dive is no higher than the not-due median. On the device too, at the lead's gate |
| `messagesIntro.build` (`onEnd` to the slice's first committed frame) | 50 ms or less on the device (three 60 Hz frames; it happens once per install) |
| `messagesIntro.show` | Ends within 50 ms after `IntroMotion.stepSettle` from its start (the parts' own timing, nothing waiting on the main thread) |

The lead runs the device gate at merge, with the due arm.

**Matrix:** `scripts/matrix.sh --quick --rows 17,se,max,duo-outer,duo-inner,ipad-mini` for A, B's
dialog, C with the keyboard up and with "Handle unavailable", E and E′, light and dark; full tier
`duo-inner-portrait,17-xxxl,se-ax3,17-motion,17-contrast,ipad-pro-third`, plus Display Zoom by
hand. The overflow rows of §5.2, each on C with the handle focused, the keyboard up and "Handle
unavailable" showing, checking that Continue and Not Now are reachable: `se`, `se-land`,
`17-land`, `max-land`, `duo-outer`, `17-xxxl`, `se-ax3`, `ipad-stage-small`. 30 fps frame strips of the arrival after the splash, Not Now, Done, a link arriving, and a
fold on A and on C with the field focused. The lead reads the captures; a Codex design review
judges them and the motion against the intro's.

## 14. Device proofs (for `messages.md` §14)

| Proof | Pass |
|---|---|
| Update over a real install | On the Duo: install the last build without Messages, finish its intro, browse, then install the Messages build over it. The first calm startup shows the slice as the dive ends, with no keyboard flash; launch numbers match the not-due arm within slack; a link launch first shows nothing and the next calm startup shows the slice |
| Once | After the slice showed, ten launches of every kind show nothing, whatever the answer was (including killing the app on A) |
| Backup from before the update | A phone restored from a backup made before the update shows the slice once |
| Duo fold mid-slice | Fold and unfold on A, during Apple's sheet and on the handle with the keyboard up: state, sheet and focus kept, the intro's rebuild |
| Responder | Typing on a hardware keyboard on iPad mini while the slice is up goes to the slice |

## 15. Things it does not do

- Never adds a step, or anything updater-specific, to the new-user intro.
- Never at launch's first frame, never on a return, never over a page from a link, never in
  private, never mid-task.
- Never a notification, camera or other permission prompt.
- Never a tip, badge, dot, reminder or second showing.
- Never a request before the user taps a sign-in button.
- Never a general what's-new mechanism: Messages alone.

## 16. Proposed defaults (not owner decisions)

The owner decided that updaters get the Messages slice (decision 9). These are this plan's
proposals, chosen to fit Plain, each reversible in phase 1:

1. **Off in the alpha** until the invite gate lifts. Alternative: on in the alpha, with the invite
   field, if every TestFlight tester gets a code with the build.
2. **One screen, not two.** The step already says what Messages is, that it is private, and (with
   Not Now) that it is optional. Alternative: a short explainer screen first.
3. **"New in Plain"** in the rings' place. Alternative: the step exactly as in the intro.
4. **Ends in the search field, button "Done".** Alternative: after a sign-up, end in the Messages
   list's empty state with Add a Friend.
5. **Per device,** with the account-key check. Alternative: sync "seen" across devices.
6. **Cold startups only.** Alternative: also returns after 4 hours (more reach, a racier hand-over).

## Open questions for the owner

None.

## Review history

- 2026-12-04, revision 1: written from the intro as built (`FeatureUI/Intro`, `IntroGate`,
  `SceneDelegate`), the launch and splash code and rules, `messages.md`, `messages-placement.md`,
  and the auth and protocol drafts.
- 2026-12-04, Codex round 1: adversarial 14 blocking, 4 polish; UX 5 blocking, 3 polish. All
  taken in revision 2:
  - Timing: returns dropped (no splash to hide the hand-over, a racy deadline); cold startups
    only, on the splash's natural end, which now passes its `Ending`; one attempt per process with
    a `pending → shown | abandoned` machine and a single main-actor validation (§3.4).
  - Keyboard: named holds instead of one flag; focus stays in the browser's window; responder
    rules and a fallback (§3.5).
  - Once means once: counted when visible; the two-show counter removed.
  - Links: dismissed synchronously, the system sheet cancelled, requests detached, never waited on
    (§4.4).
  - Detection: tri-state Keychain reads, unbound sessions and enrolled devices count, cross-device
    detection called best effort, the extension's sign-in found through the shared Keychain.
  - Auth: the auth spec's flow adopted with every surface listed; `pending_handle` and enrollment
    states added (§4.2).
  - Overlap: `isCoveredByOverlay` for toasts, suggestions and tips, rechecked not replayed; the
    tip-slot claim can abandon; the default-browser card hides.
  - Fold: state in the model, a stable anchor, in-flight transitions finished (§5.3); the handle's
    keyboard fit specified (§5.2).
  - New-user intro: its Messages step named a prerequisite; the flavor's five switch points
    listed; regression tests for every step combination.
  - Tests: one precedence table for arguments, a perf due arm with a numeric pass, callback-order
    tests, direct VoiceOver checks, compact iPad and Display Zoom.
  - Polish: the reverse zoom on arrival removed; "Done" replaces "Let's Go"; the picture's text and
    the cellular line added; the splash timing cited by constant; "owner picks" relabelled as
    proposals.
- 2026-12-04, Codex round 2: adversarial 6 blocking, 3 polish; UX 1 blocking, 3 polish. All taken
  in revision 3: a Release-capable, isolated due argument with asserted signposts for the device
  perf arm (§2.4, §13); hold transitions that set and restore the input view and iPad groups once,
  and teardown that always releases the hold while focus is a separate, token-checked decision
  (§3.5); a full presentation lifecycle with idempotent, generation-checked closing, a process
  registry that any scene's command reaches, and a re-read of the flag and session at validation
  (§3.4); failures after sign-in routed by state (§4.2); one scroll view when the step and its
  buttons do not fit, with landscape and compact rows tested (§5.2); arrival with no idle frame;
  the default-browser flag's wording; a public tip-slot claim; numeric pass conditions for the
  dive's frames, the build and the arrival; the shared-step wording of "unchanged". The
  passkey-limit line is dropped here (it cannot occur on this screen); its wording in the auth
  spec is the auth lane's.
- 2026-12-04, Codex round 3 (the last): adversarial 5 blocking, 3 polish; UX 0 blocking, 2
  polish. All taken in revision 4: forced arguments hold through validation and tests assert the
  slice on screen (§2.4); `.lastTab` kept as an ineligible regression and presentation measured on
  both search openings (§13); one idempotent `abandon` that releases the hold from every pending
  exit (§3.4); a launch-search token that session restoration does not change (§3.4); a `real`
  checks arm for the dive's cost (§2.4, §13); focus restored at the dissolve's start so the
  keyboard rises under it (§3.4, §3.5); the overflow rows in the matrix list; `eligible` and
  `decide` signposts separated. No fourth round was run (the brief's limit), so revision 4's
  changes have not been reviewed; the lead's design and code reviews in phase 1 cover them.
