# Messages: the update intro

**Retired 2026-12-18.** Packages' intro (`packages-2026-12`, `packages-update-intro.md`) replaced
it on the owner's order (update-intro.md §13 item 3): its declaration, eligibility, Keychain reads,
sign-in writers and `FixedChoices.updateIntroMessagesShips` are deleted; `messages-2026-12` stays
in `UpdateIntros.history`. The Messages slide is still onboarding's step and a Debug fixture
(`-PlainUpdateIntroFixture messages`). What follows is the record of what it was.

**Built** (2026-12-05: `docs/decisions.md`, "Update intros, and Messages in the intro";
`FeatureUI/Intro/UpdateIntroAttempt.swift`, `Messages/MessagesService+UpdateIntro.swift`). On in
every build since 2026-12-06 ("Messages' intro steps ship in TestFlight").

Original status: plan, revision 5, 2026-12-04, branch `messages` (lane `msg-update-intro-2`). Planning only;
built in phase 1 (`messages.md` §12). **The first instance of `update-intro.md`**, which now holds
the mechanism (who, when, presentation, keyboard, layout, motion, music, launch cost, signposts,
the checklist for the next one). This doc holds what is Messages' own: its id, slide, eligibility,
screens, strings and tests. Companion to `messages-placement.md` §7 (the intro's Messages step),
`messages-auth.md` (sign-in) and `messages.md` §3 (owner decision 9).

## Purpose

Owner, 2026-12-04: "implement a way for updating users ... some sort of update intro so they sign
up properly to our new messaging thing ... don't add it to the current onboarding, that's just for
new users ... when people update to this new version they run through the part of the onboarding
that only has this new feature, they're able to sign up, and maybe it explains a little bit what
the feature is — just Messages, plain, simple ... it needs to make sense to those users, without
affecting the onboarding."

Later the same day the owner made the update intro reusable: a "what's new" screen for the few
features the owner orders one for, each seen once (`update-intro.md`). Messages is the first.

## Depends on

| Doc | What this plan assumes |
|---|---|
| `update-intro.md` | **The mechanism.** Seen per id, the first cold launch, the attempt, holds, the flavor, layout, motion, music, signposts, the mechanism's tests. This doc adds nothing to it |
| `messages-placement.md` §7 | **Prerequisite.** The onboarding intro's Messages step (`IntroModel.Step.messages`), built in phase 1 in the same build as this intro: the dawn window, headline *Messages*, "For friends who use Plain. End-to-end encrypted.", a still picture of a short conversation, then "Continue with Apple", "Use a Passkey", "Not Now"; then the shared sign-in flow, the handle and the print. This intro reuses that step and adds no second design. The requirements `update-intro.md` puts on every slide type (model-owned state §5.3, overflow §5.2) apply to it in onboarding too |
| `messages-auth.md` (merged on `messages`) | The app's sign-in flow: §5.1 (the "No passkey was used." dialog), §6.3 (the invite field), §7.2 (unbound and bound sessions), §9.1 (`created`, `pending_handle`), §10 (every failure's wording). The slide runs that flow unchanged |
| `messages-protocol.md` | The account key is a synchronizable Keychain item in Plain's access group, so its presence can be read on a device that is not signed in (§3.3). If the protocol renames or moves it, the read follows |
| `messages.md` §4, §8 | Signed out, Messages makes no network request. Signed in, it does no work at launch |
| `intro-sound.md` §7 | One slide plays the ladder's rung 4; the slide's own cues `.passportHandle`, `.passportPrint`, `accent(.stamp)` |

## Bottom line

- **Id `messages-2026-12`, sequence 1.** One slide: `.messages`, the onboarding step.
- **Who:** the mechanism's rule (`update-intro.md` §2), plus: not signed in to Messages here, and
  no Messages account key on the iCloud Keychain. Never a new user: their onboarding has the
  Messages step and marks the id.
- **When, how, after:** the mechanism's. The first cold launch after the update; "New in Plain" in the rings' place; no
  Skip (Not Now is the way out); "Done" at the end. The browser's search after it; the Messages
  chip opens the Passport screen as it does for anyone signed out.
- **Ships:** `FixedChoices.updateIntroMessagesShips`, off while sign-up needs an invite; the
  invite link is the alpha's door. On in the build that lifts the gate.
- **`PlainMessagesOffered` is dropped.** Revision 4's flag was never in any build (no code on
  `main`, `dev` or `messages` reads or writes it), so nothing migrates. The id in
  `PlainUpdateIntrosSeen` replaces it.

## 1. The instance

### 1.1 Declaration

```swift
extension UpdateIntro {
    static let messages = UpdateIntro(
        id: "messages-2026-12",
        sequence: 1,
        slides: [.messages],
        ships: FixedChoices.updateIntroMessagesShips,
        eligibility: MessagesUpdateEligibility())
}
```

`UpdateIntros.current` is `.messages` while Messages is in the build, else `nil`.

### 1.2 Eligibility

| Part | Rule |
|---|---|
| `mightShow()` | True. (Everything known before the first frame is already in the mechanism's rule; the sign-in writer below keeps signed-in people out of it) |
| `check()` | Off the main thread, in order. Each Keychain read returns `present`, `absent` or `unavailable` |
| | 1. **Session evidence** (the Messages `Session` file, the one allowlisted Keychain file): a session token, unbound or bound, or an enrolled device record. `present`: `.notNeeded(session)` |
| | 2. **Account key** (same file). `present`: `.notNeeded(accountKey)`. Best effort: the key arrives by iCloud Keychain sync, which can lag, and is absent when iCloud Keychain is off |
| | 3. **Network path:** one `NWPathMonitor`, cancelled after its first answer. Unsatisfied (offline, or cellular data off for Plain without Wi-Fi): `.notNow(offline)` |
| | Any `unavailable`: `.notNow(keychain)`. Else `.show`. No request goes to Plain's server; whether it is up is learned only when the user taps a sign-in button |
| `stillDue()` | The Messages engine's main-actor `hasSession` mirror (set the moment any sign-in in this process gets a token) is false. Catches a sign-in in another window during the splash |

**Feature writer** (`update-intro.md` §2.3): each successful sign-in or sign-up the app process
makes, from any entry (the chip, an invite link, this slide), marks `messages-2026-12` seen. The
Share extension never writes the app's defaults; a sign-in it makes leaves a session in the shared
Keychain group, which `check()` step 1 finds.

### 1.3 Messages rows of the install table

The mechanism's table (`update-intro.md` §2.4) holds; these rows are Messages' own:

| Install | Sees | Why |
|---|---|---|
| Updater already signed in by another path (invite link, chip, Share extension) | Nothing | The sign-in writer, or `check()` step 1 |
| Updater whose account was made on another device | Nothing, once the key has synced | `check()` step 2. Before it syncs, the slide may show once; its sign-in then finds the account |
| New user who skipped onboarding before its Messages step | Nothing | Onboarding marks the id on skip too |
| New user whose onboarding had no Messages step (a build without Messages) | The update intro, after a build with Messages | Their onboarding had no current intro to mark |
| Reinstall with a Keychain session that survived the delete | Onboarding; its Messages step shows the signed-in state | The Messages module's rule |
| A second device | Once per device, unless `check()` step 2 finds the account key | Per device |

### 1.4 Test arguments

The mechanism's (`update-intro.md` §2.5). Under `-PlainShowUpdateIntro` and
`-PlainUpdateIntroDue scripted`, `check()` is a double answering `.show`. Under
`-PlainRespectUpdateIntroSeen` and `-PlainUpdateIntroDue real`, the real Keychain reads run against
the run's isolated access group and a real `NWPathMonitor`; a UI test seeds that group with a
session or an account key to prove `.notNeeded`. `-PlainTestMessages` (the scripted server and isolated Keychain group of
`messages.md` §8) drives the slide's sign-in.

## 2. The slide

### 2.1 The screens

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
over the update intro, with its window as the presentation anchor:

| Surface (auth spec) | In the slide |
|---|---|
| Apple's sheet; Cancel | Back to A, no line |
| Passkey assertion; `.canceled` | The "No passkey was used." dialog (§5.1): Create Passkey, Use Another Device, Cancel. Cancel: back to A |
| `invite_required` (only if the gate is on, §10) | The invite field. Cancel: back to A |
| `account_banned` | Moderation's notice screen; its close ends the update intro (reason `.banned`, as Not Now) |
| Any §10 failure | Its own line under the buttons ("Couldn't sign in.", "That invite code doesn't work.", "Try again later." ...), with the retries §10 allows; A's buttons stay |
| `SignedIn` | The id is already seen (marked when A showed). Next by account state, below |

**C. Handle.** When `account.state` is `pending_handle`, whether the account is new (`created:
true`) or an older one left without a handle (`created: false`). The step's handle state: the
field, the suggestion, the live check, Continue, and Not Now. Not Now ends the update intro; the
account stays `pending_handle`, and the chip's Passport resumes the handle (`handle_required`).

**D. Enrollment.** After the handle (or at once for an account with one), the protocol's device
enrollment runs, as on every sign-in. It has no screen of its own: Continue (or, for an existing
account, the sign-in) shows its busy state until it ends. A failure shows "Couldn't sign in." with
Try Again (auth §10, `device_required`); Not Now ends the update intro, and the chip resumes
enrollment.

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
| Any | `account_banned` | Moderation's notice; its close ends the update intro | As moderation writes it |

Back to A means a fresh sign-in: Apple's codes and challenges are single use (auth §10).

**E. The print** (`created: true`): slide, type, stamp, a tap ends it, Done live at once.

**E′. An existing account** (`created: false`, handle set, enrolled): no print (the print is once,
at creation, `messages.md` §7). The Passport card at rest shows which account this is, with Done.

No notification prompt anywhere: notifications are asked only after a send with that
conversation on screen (placement §8).

### 2.2 How it ends

The mechanism's exits (`update-intro.md` §4.2), with one slide: Not Now on A, C or D, and Done on
E or E′. Escape is Not Now, or the open dialog's Cancel. After the dissolve the chip in the page
sheet is the way back to Messages.

### 2.3 Music

One slide: rung 4 of the update ladder (warm, the tune low). C moves to `.passportHandle`, E to
`.passportPrint`, the stamp plays `accent(.stamp)`, as in onboarding (`intro-sound.md` §2, §7).
Back to A from B, C or D moves back to rung 4 (`update-intro.md` §7). A sign-in callback that
arrives after the slide was left draws nothing (the slide generation, `update-intro.md` §3.4).

### 2.4 A link while it is up

The mechanism's (`update-intro.md` §4.3). The slide's part: `ASAuthorizationController.cancel()`
for any system sheet, and any dialog closed. A sign-in request in flight is detached, not
cancelled on the server: if it creates an account, the Messages engine keeps the session as for
any sign-in, and the chip resumes the handle or enrollment. Its callbacks draw nothing.

## 3. Layout specifics

The mechanism's modes and top row (`update-intro.md` §5). The slide's own:

| Matrix row | Layout |
|---|---|
| `17`, `max`, `duo-outer` | Dawn window on top with "New in Plain"; the step; the three buttons at the foot, full width, equal height. `IntroStyle.contentWidth` caps the column on `max` |
| `se` | The same. The picture shrinks first; the buttons stay pinned only while everything fits, else the step and buttons become one scroll view (`update-intro.md` §5.2) |
| `duo-inner`, iPad landscape | Two columns on the crease: "New in Plain", headline, line and buttons (320 pt at most) leading; dawn window and picture trailing |
| `duo-inner-portrait`, `ipad-mini` | One column: the window, then the step and buttons centered together, capped at `IntroLayout.regularMaxHeight` |

The overflow rule (`update-intro.md` §5.2) is checked on C with the handle focused, the keyboard
up and "Handle unavailable" showing, Continue and Not Now reachable: `se`, `se-land`, `17-land`,
`max-land`, `duo-outer`, `17-xxxl`, `se-ax3`, `ipad-stage-small`, and a Duo fold with the field
focused. The system sheet's anchor is the update intro's window; it stays up across a fold.

## 4. String inventory

Final wording. "New in Plain" and "Done" are the mechanism's; the picture's two lines are new here
and onboarding's step uses them too. The rest are the step's and the auth spec's.

| Text | Where | Need it answers | Symbol or motion instead? | Final |
|---|---|---|---|---|
| New in Plain | Top row | "Why am I seeing this?" An updater did not ask for an intro | No: nothing else says it is new and Plain's | **New in Plain**. Not "New": above "Messages" it reads as unread messages. Not "What's New": promises a list |
| Messages | Headline, under the coral stroke | Name the place | — | Placement §7 |
| For friends who use Plain. End-to-end encrypted. | Under it | Who it reaches; privacy | — | Placement §7 |
| Dinner tonight? / 8 works. | The picture's two bubbles, one each side, no names | Shows a conversation without promising anything | The picture is the message | **Dinner tonight?** · **8 works.** Hidden from VoiceOver (decorative) |
| Continue with Apple / Use a Passkey | Buttons | The way in, one path for both | Apple's button style | Placement §7 |
| Not Now | Button | Optional; the way out | — | Placement §7 |
| Done | Last button (E, E′) | Close it; the browser is under it | — | **Done**. Not "Let's Go" (reads as entering Messages), not "Continue Browsing" (longer) |
| No passkey was used. · Create Passkey · Use Another Device · Cancel | Dialog | Auth §5.1 | — | As written there |
| Couldn't sign in. · That invite code doesn't work. · Try again later. | Under the buttons and the field | Auth §10 | — | As written there. (`passkey_limit` cannot occur here: registration from this screen is always for a new account) |
| You're offline. · Cellular data is off for Plain. · Messages can't be reached right now. | Under the buttons, on a tap | Why it failed, named when known | — | Placement §5 |
| Handle unavailable | Handle field | Fix it | Red ring | Placement §9 |
| VoiceOver: "New in Plain", then "Messages, heading" | Top row, headline | Context first | — | — |
| **Cut** | — | No need | — | "What's New", "Introducing Messages", "Welcome to Messages", "Sign Up", "Create an Account", "Maybe Later", "Remind Me Later", "Skip", "Let's Go", "Chat with friends", "Send posts to friends", any copy about cards, posts or how it feels, any line saying where the chip is |

## 5. Failure handling specific to Messages

The mechanism's table (`update-intro.md` §9) holds. Messages' own:

| Case | Behavior |
|---|---|
| Server down or unreachable, learned on a tap | "Messages can't be reached right now."; buttons stay; nothing retries by itself |
| Offline at the startup | `.notNow(offline)`: not shown, next cold launch |
| Offline or cellular off at the tap | "You're offline." or "Cellular data is off for Plain." |
| Any auth failure | §2.1 B, the auth spec's line and retries |
| Signed in, killed before the handle | The id is seen; the chip's Passport resumes the handle (`handle_required`) |
| Keychain unavailable at the check | `.notNow(keychain)` |
| Messages off in a later build | `current` is `nil`; the chip goes with it; the id stays |
| The gate turned back on after the intro ships | The invite field (§2.1 B); its Cancel returns to A |

## 6. Fixed choices

New in `FixedChoices.swift`, with its reason as the comment:

| Name | Value | Reason |
|---|---|---|
| `updateIntroMessagesShips` | `true` in every build since the Messages release (owner, 2026-12-06; the invite gate is off). Before that, Plain Dev only (the `.dev` bundle id), where the owner reviewed it (lead, 2026-12-05; the onboarding Messages step follows the same flag) | While sign-up needs an invite (the alpha, `messages.md` §10), an updater without a code would meet a door they cannot open. In the alpha the invite link is the door. The owner turns this on in the build that lifts the gate. Onboarding marks the id even while it is off, so alpha users who onboard with the Messages step never see it later |

## 7. Tests specific to Messages

The mechanism's tests (`update-intro.md` §12) run with this instance as `current`. Added:

**Unit:** `MessagesUpdateEligibility` with doubles: every `check()` outcome (session, account key,
offline, each `unavailable`, all clear), and `.notNeeded` marking the id while `.notNow` writes
nothing; `stillDue` after a sign-in in another scene between the
check and `onEnd`; every sign-in entry marks the id; the Share extension writes no defaults.

**UI tests** (`-PlainTestMessages`, `-PlainShowUpdateIntro`):

1. Not Now: the search field focused, keyboard up; relaunch with `-PlainRespectUpdateIntroSeen`:
   nothing; the chip opens the Passport screen.
2. Sign up (scripted Apple): handle, print, Done: search focused; relaunch: nothing; the chip
   opens the list.
3. Existing account: the card at rest, Done. An account in `pending_handle`: the handle state.
4. Scripted server unreachable; scripted `invite_required`; scripted `account_banned`; on C,
   `handle_taken`, a network failure and `session_invalid`; on D, a 5xx (Try Again) and
   `session_bound`.
5. A link delivered on A, during a scripted sign-in request, and on the handle: the page shows at
   once; a scripted account creation that completes later is kept, and nothing redraws.
6. Hardware typing on C reaches the handle field, never the search field.
7. `-PlainRespectUpdateIntroSeen` with a seeded session, then with a seeded account key: no
   update intro, and the id is marked.

**Matrix:** A, B's dialog, C with the keyboard up and with "Handle unavailable", E and E′, light
and dark, on the mechanism's rows; the overflow rows of §3.

## 8. Device proofs (for `messages.md` §14)

| Proof | Pass |
|---|---|
| Update over a real install | On the Duo: install the last build without Messages, finish its intro, browse, then install the Messages build over it. The first cold launch shows the update intro as the dive ends (over the last tab too), with no keyboard flash; launch numbers match the not-due arm within slack; a link launch first shows nothing and the next cold launch shows it |
| Once | After it showed, ten launches of every kind show nothing, whatever the answer was (including killing the app on A) |
| Backup from before the update | A phone restored from a backup made before the update shows it once |
| Duo fold mid-intro | Fold and unfold on A, during Apple's sheet and on the handle with the keyboard up: state, sheet and focus kept |
| Responder | Typing on a hardware keyboard on iPad mini while it is up goes to the slide |

## 9. Proposed defaults (not owner decisions)

The owner decided that updaters get the Messages slide (decision 9) and that update intros are
owner-ordered and once per id. These are this plan's proposals, each reversible in phase 1:

1. **Off in the alpha** until the invite gate lifts. Alternative: on in the alpha, with the invite
   field, if every TestFlight tester gets a code with the build.
2. **One slide, not two.** The step already says what Messages is, that it is private, and (with
   Not Now) that it is optional. Alternative: a short explainer slide first.
3. **"New in Plain"** in the rings' place. Alternative: the step exactly as in onboarding.
4. **Ends in the search field, button "Done".** Alternative: after a sign-up, end in the Messages
   list's empty state with Add a Friend.
5. **Per device,** with the account-key check. Alternative: sync "seen" across devices.
6. **Cold startups only.** Alternative: also returns after 4 hours.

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
  perf arm; hold transitions that set and restore the input view and iPad groups once, and
  teardown that always releases the hold while focus is a separate, token-checked decision; a full
  presentation lifecycle with idempotent, generation-checked closing, a process registry that any
  scene's command reaches, and a re-read of the flag and session at validation; failures after
  sign-in routed by state; one scroll view when the step and its buttons do not fit; arrival with
  no idle frame; numeric pass conditions for the dive's frames, the build and the arrival.
- 2026-12-04, Codex round 3: adversarial 5 blocking, 3 polish; UX 0 blocking, 2 polish. All taken
  in revision 4: forced arguments hold through validation; `.lastTab` kept as an ineligible
  regression; one idempotent `abandon`; a launch-search token that session restoration does not
  change; a `real` checks arm; focus restored at the dissolve's start; the overflow rows in the
  matrix list; `eligible` and `decide` signposts separated.
- 2026-12-04, revision 5 (lane `msg-update-intro-2`): the owner made update intros reusable and
  owner-ordered. The mechanism moved to `update-intro.md` (revision 4's §2.4, §3, §4.1, §4.3,
  §4.4, §5.1 top row, §5.3, §6, §8, §10 to §13 generic parts, §15); this doc keeps the instance.
  `PlainMessagesOffered` dropped (never shipped) for the id `messages-2026-12` in
  `PlainUpdateIntrosSeen`; the checks became `MessagesUpdateEligibility`; the switch renamed
  `updateIntroMessagesShips`; the music is the update ladder's rung 4. Reviewed with
  `update-intro.md` in its Codex rounds 1 to 3 (its review history); the instance's changes from
  them: test arguments split into forced and real checks, a return to rung 4, late sign-in
  callbacks drawing nothing, the `se` overflow wording, the 3-slide proposal dropped.
