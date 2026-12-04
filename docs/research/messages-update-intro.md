# Messages: the update intro

Status: plan, revision 1, 2026-12-04, branch `messages` (lane `msg-update-intro`). Planning only;
built in phase 1 (`messages.md` §12). Companion to `messages-placement.md` §7 (the intro's
Messages step) and `messages.md` §3 (owner decision 9).

## Purpose

Owner, 2026-12-04: "implement a way for updating users ... some sort of update intro so they sign
up properly to our new messaging thing ... don't add it to the current onboarding, that's just for
new users ... when people update to this new version they run through the part of the onboarding
that only has this new feature, they're able to sign up, and maybe it explains a little bit what
the feature is — just Messages, plain, simple ... it needs to make sense to those users, without
affecting the onboarding."

This doc says exactly who sees that slice, when, what it is, how it moves, what it says, and what
happens on every failure. It is precise enough to build with no new design decisions.

## Depends on

| Doc | What this plan assumes |
|---|---|
| `messages-placement.md` §7 | The intro's Messages step (the "Passport step") exists in the new-user intro: the dawn window, headline *Messages*, "For friends who use Plain. End-to-end encrypted.", a still picture of a short conversation, then "Continue with Apple", "Use a Passkey", "Not Now"; after auth the handle step (new accounts only), then the print. This plan reuses that step as is and adds no second design. |
| `messages-auth.md` (msg-auth lane) | Sign-in and sign-up on one path; an existing account signs straight in; a new account goes to the handle step; an account left without a handle resumes the handle step at its next sign-in; `invite_required` shows the invite field while the gate is on. |
| `messages-protocol.md` (msg-protocol lane) | The account key is a synchronizable iCloud Keychain item in Plain's access group, so its presence can be read on a device that is not signed in (§2.3 of this doc). If the protocol renames or moves it, the read follows it. |
| `messages.md` §4, §8 | Signed out, Messages makes no network request. Signed in, it does no work at launch. |
| `docs/state-rules.md` "Launch and return", "Launch splash" | `LaunchRules` decides the opening screen; the splash plays on a startup only. |

## Bottom line

- **Who:** an install that finished (or skipped) the intro on a build without Messages, is not
  signed in to Messages, and has no Messages account on its iCloud Keychain. Once per device.
  Never a new user: their intro already has the Messages step.
- **When:** the first calm opening after the update: Plain opening to a search on its own (a cold
  start from the Home Screen, or a return after 4 hours), in a regular window, with no link
  waiting and nothing typed. It comes in after the launch splash ends, so the first frame and
  launch numbers do not move. A launch to the last tab within 4 hours, a link, private browsing
  and anything in progress defer it to the next calm opening.
- **What:** one screen: the intro's Messages step itself, with "New in Plain" in the place of the
  step rings and no Skip (Not Now is the way out). Then, only if the user signs up, the same
  step's handle and print. It ends in the search field with the keyboard rising, as the intro
  does. No notification prompt.
- **After:** Not Now ends it for good. The Messages chip opens the Passport screen as it does for
  any signed-out user. No tip, badge, reminder or second showing.
- **Alpha:** off while sign-up needs an invite (`FixedChoices.messagesUpdateIntroEnabled`). In
  the alpha the invite link is the updater's door. It turns on in the build that lifts the gate.
- **New-user intro:** unchanged. Its only new line of code writes one flag when it ends.

## 1. Who sees it

### 1.1 The rule

The slice is **due** on this device when all of these hold:

1. `FixedChoices.messagesUpdateIntroEnabled` is true, and Messages is in the build.
2. `PlainIntroSeen` is true: the full intro was finished or skipped.
3. `PlainMessagesOffered` is false: Messages was never offered on this device (§2).
4. `PlainMessagesIntroShows` is below `FixedChoices.messagesUpdateIntroMaxShows` (2).
5. Not an isolated test run (`TestIsolation.mode != .off` turns it off), unless the Debug argument
   `-PlainShowMessagesIntro` is given.

Before it shows, two checks run off the main thread (§3.3). It does not show when:

6. This device is signed in to Messages (a session in the Keychain).
7. The iCloud Keychain holds a Messages account key: the person made an account on another
   device. They know Messages, and the chip signs this device in.

Checks 6 and 7 set `PlainMessagesOffered`, so they run once.

### 1.2 Every kind of install

| Install | Sees | Why |
|---|---|---|
| New install of the Messages build | The full intro, with its Messages step. Never the slice | The intro sets `PlainMessagesOffered` when it ends (finished or skipped) with the Messages step in its steps |
| Updater who finished the intro before Messages | The slice, once, at the first calm opening | The owner's ask |
| Updater who never finished the intro (killed it, or every launch came from a link) | The full intro, with its Messages step, at the next launch without a link (today's rule) | `PlainIntroSeen` is false, so they are still new users |
| Updater signed in already (another path got there first, such as an invite link) | Nothing | §1.1 check 6, and every sign-in sets the flag (§2) |
| Updater with a Messages account made on another device | Nothing | §1.1 check 7 |
| New user who skipped the intro before its Messages step | Nothing | Skipping the intro means "no onboarding" (Apple HIG: don't present it again). The skip sets the flag because the step was in the intro's list |
| New user whose intro had no Messages step (a build where Messages was off) | The slice, after a later build turns Messages on | Messages was never offered on this device. Showing it once is what the slice is for |
| Updater who tapped Not Now | Nothing more. The chip still opens Passport | Not Now is final |
| Reinstall (app deleted, then installed) | The full intro, as a new user | Deleting the app deletes its user defaults. A Keychain session that survives the delete is the Messages module's concern; the intro's step leaves out sign-in for someone already signed in |
| Restore from a backup made before the update, then the update | The slice, once | The backup holds `PlainIntroSeen` and no `PlainMessagesOffered` |
| Restore from a backup made after the update | Whatever the backed-up flags say | The flags are in the backup. Someone who used Messages there has the flag set; on the new phone the Messages list says "Sign in again to get messages." (placement §5) |
| A second device of the same person (iPhone and iPad) | Once per device, unless check 7 finds their account key | The full intro is per device, and so is sign-in (device keys are this-device-only, `messages.md` §8). See §2.3 |
| Plain Dev beside the TestFlight app | Each app on its own | Separate bundle ids, separate defaults |
| Downgrade to an older build, then the update again | As if the downgrade never happened | Older builds ignore the new keys |

## 2. Detection

### 2.1 What exists today

One flag: `PlainIntroSeen` (user defaults, `IntroGate.seenKey`), set when the intro is finished or
skipped. It is per device and in device backups. There is no "last version run" key, and none is
added: the slice is keyed to state ("was Messages offered here?"), not to version numbers. So an
update that comes before the user answers changes nothing, and so does a downgrade.

### 2.2 The new keys

Both live with `IntroGate` (FeatureUI) in `TestIsolation.defaults`.

| Key | Type | Set by | Meaning |
|---|---|---|---|
| `PlainMessagesOffered` | Bool | (a) the full intro ending, finished or skipped, with the Messages step in its steps; (b) the slice's Not Now, Let's Go, or a successful sign-in in it; (c) any successful Messages sign-in or sign-up anywhere (chip, invite link, Send in Plain, the Share extension when it can sign in); (d) §1.1 checks 6 and 7 finding an account | Messages was offered or used on this device. The slice never shows again |
| `PlainMessagesIntroShows` | Int | +1 when the slice's first part starts to arrive (§4.1) | How many times it showed. Caps the unanswered case (§9) |

- Both are also launch arguments through the argument domain, like `PlainIntroSeen`. The perf,
  smoke and UI test launches that pass `-PlainIntroSeen YES` also pass `-PlainMessagesOffered YES`,
  in Release too. Isolation already turns the slice off; the argument is a second guard for
  harnesses that run unisolated (the device perf gate).
- `-PlainShowMessagesIntro` (Debug, isolated runs only): the slice is due and the moment is the
  next calm opening, whatever the flags say. `-PlainRespectMessagesOffered` (Debug): an isolated
  run reads its own flags, for the "never twice" test.

### 2.3 iCloud: once per device

The flags are per device. They do not sync. Reasons:

- The full intro is per device. The slice is a slice of it.
- Signing in is per device: device keys are this-device-only (`messages.md` §8). On a second
  device the person must sign in again anyway.
- Plain's iCloud sync carries tabs, favorites, reading list and history, never settings or intro
  state. Syncing one flag would add a store read to the decision for one screen.

The one case where per-device would repeat a choice the person already made is "I have an
account". Check 7 covers it without sync: the account key is already a synced iCloud Keychain
item. A person who said Not Now on one device and has no account sees the slice once on their
other device. That is one screen per device, never more, and accepted.

## 3. When it shows

### 3.1 The calm opening

The slice waits for a **calm opening**: a moment where Plain opens a search by itself, nothing
has been typed or tapped, and the user is between tasks. This is the moment the new-user intro
already owns: the intro also ends in the search field.

| Situation (`LaunchRules`, state-rules "Launch and return") | Slice | Why |
|---|---|---|
| Cold launch from the Home Screen or the app switcher, opening `.search` or `.searchOverLastTab` | **Shows**, after the launch splash ends | A startup, about to search: between tasks |
| Cold launch opening `.lastTab` (away under 4 hours) | Waits | The user is going back to the page they were reading: mid-task |
| Cold launch by a link from another app, a widget, a shortcut, Spotlight, Handoff, a browser-data import | Waits | A link always wins: the page comes first |
| Return from the background after 4 hours or more (`LaunchRules.onReturn` gives a fresh search) | **Shows**, in place of the fresh search's keyboard | Between tasks, as above |
| Return under 4 hours, or `onReturn` nil (gallery, a sheet, the field open, media, fullscreen, a download) | Waits | Mid-task |
| Return to locked private tabs, or a private window on screen | Waits | Never in private browsing |
| A second window (Open in New Window) or a scene made later | Waits | Once per process, in one regular window |
| The launch splash ended by a touch or typing | Waits | The user acted first |
| The app was launched in the background and never came forward | Waits | Not a startup |
| VoiceOver, Switch Control, a hardware keyboard | Shows, as above | The moment is the same for everyone |

There is no deadline. Someone who never meets a calm opening never sees the slice, and the chip
is always there. In practice a night away from Plain makes the next morning's opening calm.

### 3.2 Launch speed

Launch to first frame is the top metric (`launchMs`, `searchFieldMs`, `lastTabMs`,
`perf/budgets.json`). The slice adds nothing to it:

- **Before the first frame:** one pure predicate, `MessagesIntroRules.mightShow`, from values
  already in memory: the user-defaults keys of §1.1 (the defaults file is already loaded for
  `PlainIntroSeen`), the opening screen and whether a link or command waits. No Keychain, no
  file, no network, no view. When it is true, the browser holds its keyboard past the splash
  (`holdLaunchKeyboard` is already called on every splash launch; only its release moves).
- **After the first frame:** the Keychain and network checks (§3.3) on a utility task.
- **At the splash's end:** the slice's window and views are built, then shown (§4.1). The splash's
  dive (0.66 s, `FixedChoices.splashDive`) runs on the GPU renderer or Core Animation and has only
  a 0.10 s still phase before it, too short to build views in without risking its first frames.
  So nothing is built while the splash plays.
- **On a return:** built when the return is decided, as the fresh search's field would be.

The proof is a perf A/B (§13): launch with the slice due against launch with it not due, 3
interleaved rounds. Any regression blocks it.

### 3.3 The checks before it shows

After the first frame, off the main thread, in this order:

1. **Signed in here?** The Messages session file (`Session`, the one allowlisted Keychain file)
   reports whether a session token exists. Yes: set `PlainMessagesOffered`, release the keyboard,
   stop.
2. **Account on another device?** The same file reports whether the synced account key exists.
   Yes: the same as 1.
3. **A network path?** One `NWPathMonitor` reads the current path and is cancelled after its first
   answer. Unsatisfied (offline, or cellular data off for Plain with no Wi-Fi): not this time; the
   counter is not touched; release the keyboard. An offer that can only fail is a dead end.

No request goes to Plain's server: signed out, Messages makes none (`messages.md` §4). Whether
the server is up is learned only when the user taps a sign-in button (§9).

If the checks have not answered by the end of the splash (they normally take a few
milliseconds), the slice does not show this time and the keyboard rises as usual.

### 3.4 Order with Plain's other offers

- The slice claims the launch's one tip slot (`FeatureTips.claimLaunchSlot`). No TipKit tip shows
  in that process.
- The default-browser card on the start screen does not show in the launch that showed the slice,
  as after the intro (`DefaultBrowserPrompts.showsEmptyTabCard` gains `messagesIntroShownThisLaunch`).
- The Page Appearance suggestion and every toast wait while the slice's window is up, as under a
  sheet.
- Process-wide, once: the first scene that reaches a calm opening claims the slice
  (`MessagesIntroGate.claim()`); other windows never show it.

## 4. What it is

### 4.1 One flavor of the intro, not a fork

`IntroViewController(flavor: .messagesOnly)` with `IntroModel.steps == [.messages]`. Everything
else is the intro's own: the paper, `DawnView`, the Messages step's view, its states, its buttons,
`IntroLayout` modes, `IntroMotion`, the dissolve. The flavor changes exactly four things:

| | Full intro | `.messagesOnly` |
|---|---|---|
| Splash mark | Assembles, then the dawn opens out of it | None: the launch splash already played. The dawn is at the Messages scene from the slice's first frame |
| Top row | Step rings, Skip | "New in Plain" where the rings are; no Skip (Not Now is the way out, and a second exit would repeat it, state-rules principle 1) |
| Last button | "Next" on the Messages step (the default-browser step follows) | "Let's Go" (`isLastStep`, the intro's own rule) |
| End | Sets `PlainIntroSeen`, hands off to a browser built under it | Sets `PlainMessagesOffered`; the browser already exists under it; hands its keyboard back |

Its own window above the browser's (`windowLevel = .normal + 1`), as the intro. The browser under
it is whole and restored; its search field keeps focus with the keyboard held.

### 4.2 The screens

**A. The offer.** Shown first.

```
iPhone 17                               Duo inner screen (wide)
┌──────────────────────────────┐        ┌───────────────────────┬───────────────────────┐
│ ╭──────── dawn window ─────╮ │        │                       │ ╭── dawn window ────╮ │
│ │ New in Plain             │ │        │  New in Plain         │ │                   │ │
│ │                          │ │        │                       │ │   ┌───────────┐   │ │
│ ╰──────────────────────────╯ │        │  Messages             │ │   │ (picture: │   │ │
│                              │        │  ‾‾‾‾‾‾‾‾             │ │   │  a short  │   │ │
│   Messages                   │        │  For friends who use  │ │   │  convers- │   │ │
│   ‾‾‾‾‾‾‾‾ (coral stroke)    │        │  Plain. End-to-end    │ ╰───│  ation)   │───╯ │
│   For friends who use Plain. │        │  encrypted.           │     └───────────┘     │
│   End-to-end encrypted.      │        │                       │                       │
│   ┌──────────────────────┐   │        │  [ Continue with Apple]                       │
│   │ (picture: a short     │  │        │  [ Use a Passkey      ]                       │
│   │  conversation)        │  │        │  [ Not Now            ]                       │
│   └──────────────────────┘   │        └───────────────────────┴───────────────────────┘
│  [   Continue with Apple   ] │        (on the Duo the columns meet on the crease,
│  [   Use a Passkey         ] │         IntroRules.columns)
│  [   Not Now               ] │
└──────────────────────────────┘
```

- The words, picture and buttons are the intro's Messages step (placement §7). "New in Plain"
  is the slice's one added string (§7).
- Continue with Apple and Use a Passkey start the shared sign-in path (`messages-auth.md`). One
  path signs in and signs up.
- Not Now ends the slice (§4.3).

**B. The system sheet.** Apple's or the passkey sheet, over A. Cancel returns to A with nothing
changed and no line. While the gate is on (only if the owner turned the slice on early), the
auth flow's invite field appears as it does from the chip.

**C. The handle** (new accounts only). The intro step's own handle state: the field, the
suggestion, the live check, Continue. Its way out is Not Now: the account stays without a handle,
and the chip's Passport resumes the handle step (`messages-auth.md`). `PlainMessagesOffered` is
already set (sign-in succeeded), so the slice never comes back.

**D. The print** (new accounts). The intro step's print: slide, type, stamp, a tap ends it, Let's
Go live at once.

**D′. An existing account** (signed in, handle already set). No print: the print is once, at
creation (`messages.md` §7). The Passport card shows at rest with the handle, so the person sees
which account they are in, and Let's Go.

No notification prompt anywhere: the placement plan asks for notifications only after a send
with that conversation on screen (placement §8), and the slice keeps that.

### 4.3 How it ends

| Exit | What happens | Flag | Haptic |
|---|---|---|---|
| Not Now (A or C) | The step lifts away, the slice dissolves, the keyboard rises under it | Offered | None (the intro's rule: Not Now ends silently) |
| Let's Go (D, D′) | The same | Offered (already) | `success` (the intro's one completion haptic) |
| VoiceOver escape (two-finger scrub) or Esc on a hardware keyboard | Not Now | Offered | None |
| A link arrives from another app | §9 | Not set; counts as a show | None |
| The app is killed or evicted with the slice up | Nothing that launch; §9 | Not set; counts as a show | — |

The hand-off is the intro's: the slice's window dissolves (`IntroViewController.dissolve`, 0.5 s,
the dawn growing to 1.06) while the browser's window becomes key again, its field keeps focus and
the keyboard rises (`releaseLaunchKeyboard`). On a `.searchOverLastTab` opening the frost and the
tab's picture are behind the field, as without the slice.

After it ends: the Messages chip in the page sheet (signed out: the Passport screen; signed in:
the list). Nothing else changes. No toast, tip, dot or second showing.

## 5. Layout on every screen

The flavor adds no layout. The Messages step lays out as it does in the intro, in the intro's
three modes (`IntroLayout.Mode`, from the window, never the device). The only difference on screen
is the top row's content.

| Matrix row | Mode | Layout |
|---|---|---|
| `17` (402x874) | phone | Dawn window at the top with "New in Plain" in the top row on the sky; the step under it; the three buttons at the foot, full width, same height |
| `se` (375x667) | phone | The same. The picture shrinks first, then the step scrolls above pinned buttons (the intro's rule past the largest standard text size). "New in Plain" sits in the top row inside the window, so it costs the step no height |
| `max` (440x956) | phone | The same, `IntroStyle.contentWidth` caps the column |
| `duo-outer` (466x678) | phone | As `17`. The outer screen is not regular both ways |
| `duo-inner` (950x668) | wide | Two columns meeting on the crease (`IntroRules.columns`): words leading ("New in Plain", headline, line, buttons at the column's foot, 320 pt at most), the dawn window and the picture trailing. RTL mirrors it |
| `duo-inner-portrait` (668x950) | regular | One column: the window, then the step and its buttons centered together |
| `ipad-mini` (744x1133) | regular | As `duo-inner-portrait` (744 < 750, one column), capped at `IntroLayout.regularMaxHeight` |
| iPad landscape, `ipad-pro-land` | wide | As `duo-inner`, the pair within `introWideMaxWidth` |
| iPad compact windows | phone | As `17` |

Where "New in Plain" sits per mode: phone and regular, the top row on the sky, where the rings
are (white, `.footnote` semibold); wide, the top of the words column on paper, in ink, where the
wide layout puts the rings. The text caps at `.xxxLarge` in the top row (it is 44 pt high, as
Skip's). At the accessibility sizes it moves to the line above the headline and scrolls with the
step.

Folding or unfolding mid-slice: the intro's rule (`modeChangedOnStep`): the dawn moves at once,
the parts are rebuilt in the new arrangement and show without arriving again, a sign-in sheet in
progress stays up, a typed handle is kept.

## 6. Motion inventory

Every value is already in `IntroMotion` or `Motion`. Nothing new.

| Moment | What it says | Motion | Reduce Motion | Haptic |
|---|---|---|---|---|
| Arrival after the splash | "The intro's world, back for one thing" | The slice's window fades in over the browser on `IntroMotion.exit` (`.smooth(0.3)`) while the dawn settles from 1.06 to 1: the intro's own finish played backwards | 0.2 s crossfade | None |
| Arrival on a return | The same | The same | The same | None |
| The step's parts | Order of reading | `IntroMotion.enter` (`.spring(0.42, bounce 0)`), first part 0.12 s after the fade starts (`enterDelay`), 0.065 s apart (`stagger`), rising 16 pt: "New in Plain", headline, line, picture, buttons | All at once in the crossfade | None |
| Offer to handle, handle to print | One state replacing another | The intro step's own (lift away, parts arrive) | Crossfade | The print's stamp: `tap` |
| An error line | A fact appeared | Fades in under the buttons, `IntroMotion.crossfade` | The same | None (haptics rule 6) |
| "Handle unavailable" | Fix it | Placement §9: red ring, `nothingThere` | The same | `nothingThere` |
| Not Now, Let's Go | Back to the browser | Step lift (`introLift`), then the dissolve (0.5 s, dawn to 1.06), keyboard rising under it | 0.2 s crossfade | Let's Go: `success`; Not Now: none |
| A link arrives | The page wins | The slice's window crossfades out (`Motion.crossfadeDuration`) as the page opens | The same | None |
| Fold, unfold, rotate | Same content, new room | Rebuilt at once, no arrival | The same | None |

Every animation is interruptible and takes no input away: buttons are live from the moment they
start to arrive. The slice never animates while still.

## 7. String inventory

Every string, final. Only one is new; the rest are the intro step's and the auth flow's.

| Text | Where | Need it answers | Symbol or motion instead? | Final |
|---|---|---|---|---|
| New in Plain | Top row | "Why am I seeing this now?" An updater opening Plain did not ask for an intro | No: nothing else says "this is new and it is Plain's" | **New in Plain**. Not "New": above "Messages" it reads as "new messages", an unread count |
| Messages | Headline, the whole word under the coral stroke | Name the place | — | Placement §7 |
| For friends who use Plain. End-to-end encrypted. | Under the headline | Who it reaches; privacy | — | Placement §7 |
| Continue with Apple / Use a Passkey | Buttons | The way in, sign-in and sign-up on one path | Apple's button style | Placement §7 |
| Not Now | Button | Optional; the way out | — | Placement §7 |
| Let's Go | Last button after the print or at D′ | Back to browsing | — | The intro's |
| Couldn't sign in. | Under the buttons | Sign-in failed; the buttons stay, so the next tap is Try Again | — | Placement §5 |
| You're offline. / Messages can't be reached right now. | Under the buttons | Why it failed | — | Placement §5 |
| Handle step and invite strings | C, B | — | — | As written in placement and `messages-auth.md` |
| VoiceOver: "New in Plain" then "Messages, heading" | Top row, headline | Context first | — | — |
| VoiceOver: the picture | Picture | Decorative; the line says what Messages is | — | Hidden from VoiceOver |
| **Cut** | — | No need | — | "What's New", "Introducing Messages", "Welcome to Messages", "Sign Up", "Create an Account", "Maybe Later", "Remind Me Later", "Skip", "Chat with friends", "Send posts to friends", any copy about cards, posts or how it feels, any line telling where the chip is |

## 8. Accessibility

- **VoiceOver:** on arrival a screen change; reading order "New in Plain", "Messages" (heading),
  the line, the buttons. Escape is Not Now. After the dissolve, focus goes to the search field.
- **Dynamic Type:** the step's own rules (the picture shrinks, then the step scrolls above the
  pinned buttons). "New in Plain" as §5.
- **Reduce Motion:** every motion in §6 is a 0.2 s crossfade; the print is a crossfade
  (`messages.md` §7).
- **Hardware keyboard (iPad):** Tab moves through the buttons; Esc is Not Now; Return in the
  handle field submits it.
- **Increase Contrast, dark:** the intro's tokens; "New in Plain" on the sky uses the top row's
  white, as Skip does today.
- **RTL:** the intro's mirroring.

## 9. Failure handling and edge cases

| Case | Behavior |
|---|---|
| Server down or unreachable (learned only on a tap) | "Messages can't be reached right now." under the buttons; they stay. Not Now still ends it. Nothing retries by itself |
| Offline at the calm opening | Not shown this time (§3.3), counter untouched |
| Offline at the tap | "You're offline." |
| Sign-in sheet cancelled | Back to A; no line, nothing set |
| Sign-in failed (no credential, Apple error, server refusal) | "Couldn't sign in." The buttons stay |
| `invite_required` (the slice turned on while the gate is still on) | The auth flow's invite field. Its Cancel returns to A |
| Sign-up refused by the server's away switch or account cap | The auth flow's line for it; A stays; Not Now ends it |
| Banned or otherwise refused account | The auth flow's line; A stays |
| Signed in, then the app killed before the handle | `PlainMessagesOffered` was set at sign-in: no slice again. The chip's Passport resumes the handle |
| App killed or evicted on A (no answer) | Shows again at the next calm opening, at most `messagesUpdateIntroMaxShows` (2) times in all. Then never; the chip remains |
| A crash while it is up | The same counter: a crash loop sees it at most twice |
| A link from another app while it is up | A system sheet or a request in flight: the link waits until it ends. Then the slice leaves (crossfade) and the page opens. Not marked offered; it counts as a show. An account made in it is kept |
| The user leaves the app with it up and comes back | It is still there, as left (the process lived) |
| An update arrives before the user answered | Nothing changes: the flags are not version-keyed |
| Messages switched off in a later build | The slice and the chip are gone with Messages; the flags stay for a build that brings them back |
| The slice turned off by the owner (`messagesUpdateIntroEnabled = false`) | No slice; flags untouched; it shows once when turned on again, if still due |
| Several windows (iPad) | One claim per process; the other windows never show it |
| Fold or unfold during the sign-in sheet | The sheet stays; the slice relays out under it (§5) |
| Low Power Mode | No difference: nothing in it is background work |

## 10. Limits and fixed choices

New entries in `FixedChoices.swift`, each with its reason as the comment:

| Name | Value | Reason |
|---|---|---|
| `messagesUpdateIntroEnabled` | `false` until the invite gate is lifted | Off while Messages' sign-up needs an invite (the alpha, `messages.md` §10): an updater with no code would meet a door they cannot open, which is worse than the chip they can find any time. During the alpha the invite link is the updater's door: it opens Plain's invite page and leads to sign-in. The owner turns this on in the build that lifts the gate |
| `messagesUpdateIntroMaxShows` | `2` | A showing nobody answered (the app killed, evicted or crashed, or a link took over) gets one more chance; a third would be a nag. The chip is always the way in |

Values reused, not added: `freshSearchAfter` (4 h, what makes a return calm), every `IntroMotion`
value, `Motion.crossfadeDuration`, `introButtonMaxWidth`, `introWideMaxWidth`.

## 11. Additions to `docs/state-rules.md` (wording to add at implementation)

Under §6, after "Launch splash", a new subsection:

> ### Messages intro for updaters
>
> Once per device, for someone who finished the intro before Messages existed and has no
> Messages account here or on their iCloud Keychain (docs/research/messages-update-intro.md). It
> is the intro's Messages step alone, with "New in Plain" in the rings' place and no Skip.
>
> | Situation | Shows | Why |
> |---|---|---|
> | Plain opens a search by itself: a startup from the Home Screen, or a return after 4 hours | Yes, after the splash, in place of the keyboard | Between tasks |
> | A launch to the last tab within 4 hours | No, next time | Mid-task |
> | A link, a widget, a shortcut, Spotlight, Handoff | No, next time | A link always wins |
> | Private browsing, locked private tabs | No | Never in private |
> | The gallery, a sheet, the field, media, a download | No | Mid-task |
> | The splash ended by a touch or typing | No, next time | The user acted first |
> | Offline | No, next time | It could only fail |
> | Signed in, or an account on another device | Never | They know Messages |
> | Not Now, Let's Go, or any sign-in anywhere | Never again | Once |
> | Shown twice with no answer | Never again | No nag |
>
> While it is up, no tip, card, suggestion or toast starts. A link from another app ends it.

In "Launch splash", one row:

> | A startup where the Messages intro is due | Plays; the dive opens onto the browser with its keyboard held; the intro comes in as the dive ends | Nothing is built during the dive |

In `docs/ui-reference.md` "First run", one sentence after the intro's: "People who finished the
intro before Messages see its Messages step once, alone, at a calm opening; never a new step in
their intro, never a what's-new screen for anything else."

In `docs/decisions.md`, an entry at implementation: "Messages intro for updaters (owner,
2026-12-04)". It records that this is the one exception to "never a what's-new screen" (decisions
"tips for updaters", 2026-12-02), and why it is one: Messages needs an account the user must
create, which no tip can do. Every other feature still reaches updaters by its own place and, at
most, a one-time tip.

## 12. Signposts

In `PerfSignposts`, beside the intro's:

| Name | Kind | Message |
|---|---|---|
| `messagesIntro.decide` | Event | Why it did or did not show: `show`, `notDue`, `notCalm:<opening>`, `signedIn`, `accountElsewhere`, `offline`, `late`, `acted` |
| `messagesIntro.show` | Animation interval | From the window's first frame to the last part settled (`IntroMotion.stepSettle`) |
| `messagesIntro.end` | Event | `notNow`, `letsGo`, `created`, `signedIn`, `link`, `escape` |
| `intro.finish` | Existing animation interval | The dissolve, reused |

Sign-in, the handle and the print emit the Messages step's own signposts (`messages.md` §8, the
control table).

## 13. Tests

**Unit (`swift test`, BrowserCore and FeatureUI):**

- `MessagesIntroRules.mightShow` and `isCalm`: one test per row of §3.1's table and §1.2's table
  (pure values: flags, opening, pending link, private, occupied, splash ended by input).
- `MessagesIntroGate` with an isolated defaults suite: due on a fresh "updater" suite; not due
  after each writer of §2.2 (a) to (d); the counter stops it at 2; isolation turns it off;
  `-PlainShowMessagesIntro` and `-PlainRespectMessagesOffered`; `-PlainMessagesOffered YES` from
  the argument domain; `claim()` returns true once per process.
- The full intro's `finished()` sets `PlainMessagesOffered` when `.messages` was in its steps and
  not when it was not.
- `showsEmptyTabCard` is false in a launch that showed the slice.

**UI tests** (`-PlainTestMessages`, the scripted server and isolated Keychain group of
`messages.md` §8; `-PlainShowMessagesIntro`; `-PlainSplash` where the splash matters):

1. Not Now: the slice leaves, the search field has focus with the keyboard up; relaunch with
   `-PlainRespectMessagesOffered`: no slice; the page sheet's Messages chip opens the Passport
   screen.
2. Sign up: Continue with Apple (scripted), the handle, the print, Let's Go: search field focused;
   relaunch: no slice; the chip opens the list.
3. Existing account: the card at rest, Let's Go.
4. Scripted server unreachable: "Messages can't be reached right now."; Not Now ends it.
5. A link delivered while it is up: the slice leaves and the page shows.
6. Calm opening only: a `.lastTab` launch shows no slice; the next `.search` launch does.
7. The new-user intro: a full run with `-PlainShowIntro` through its Messages step's Not Now;
   relaunch with both respect flags: no intro, no slice.
8. VoiceOver order and escape (accessibility audit in the UI test).

**Perf:** a simulator A/B of `testLaunch`, `testLaunchToSearchFieldReady` and
`testLaunchToLastTab` with the slice due against not due (a Debug argument that makes it due
without isolation's off-switch), 3 interleaved rounds; plus the splash dive's frame timing on a
due launch. No change allowed. The lead runs the device gate at merge.

**Matrix:** `scripts/matrix.sh --quick --rows 17,se,max,duo-outer,duo-inner,ipad-mini` for A, C,
D and D′, light and dark; full tier `duo-inner-portrait,17-xxxl,se-ax3,17-motion,17-contrast`.
30 fps frame strips of the arrival (after the splash and on a return), Not Now, Let's Go, and a
fold mid-slice on the Duo. Captures read by the lead and a Codex design review.

## 14. Device proofs (for `messages.md` §14)

| Proof | Pass |
|---|---|
| Update over a real install | On the Duo: install the last build without Messages, finish its intro, browse, then install the Messages build over it. The first calm opening shows the slice after the dive with no keyboard flash; launch numbers match the build without the slice; a link launch first shows no slice and the next calm opening does |
| Not twice | After Not Now, ten launches of every kind show nothing; after a sign-up, the same |
| Backup from before the update | A phone restored from a backup made before the update shows the slice once |
| Duo fold mid-slice | Folding and unfolding on A, during the Apple sheet and on the handle keep the state, with the intro's rebuild motion |

## 15. Things it does not do

- Never a step added to the new-user intro, and never a change to its steps, words or motion.
- Never at launch's first frame, never over a page from a link, never in private, never mid-task.
- Never a notification, camera or any other permission prompt.
- Never a tip, badge, dot or reminder afterwards, and never a third showing.
- Never a network request before the user taps a sign-in button.
- Never a general what's-new mechanism: this is for Messages alone.

## 16. Owner picks

Visible choices made in keeping with Plain; each with its alternative in one line.

1. **Alpha: off until the invite gate lifts.** Alternative: on in the alpha too, with the invite
   field in the flow, if every TestFlight tester gets a code with the build.
2. **One screen, not two.** The intro's Messages step already says what Messages is, that it is
   private, and (with Not Now) that it is optional. Alternative: a separate short explainer
   screen before the step (one more tap for everyone).
3. **"New in Plain" in the rings' place.** Alternative: no added text, the step exactly as in the
   intro.
4. **It ends in the search field,** as the intro does. Alternative: after a sign-up it ends in the
   Messages list, on its empty state with Add a Friend.
5. **Per device, not per iCloud account,** except that an account on the iCloud Keychain stops it.
   Alternative: sync "Not Now" across devices (a new synced value for one screen).

## Open questions for the owner

None. The picks above are reversible in phase 1.

## Review history

- 2026-12-04, revision 1: written from the intro as built (`FeatureUI/Intro`, `IntroGate`,
  `SceneDelegate`), the launch and splash rules, `messages.md`, `messages-placement.md` and the
  auth and protocol drafts.
