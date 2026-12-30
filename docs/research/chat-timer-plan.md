# Messages: countdowns

The rules of a countdown: a message with a deadline, the answers to it, the reminder at zero and the
card on the Lock Screen. The bytes on the wire are in `docs/messages-api.md` ("Countdowns (tier B)")
and `docs/messages-protocol.md` §9; the choices and their reasons are in `docs/decisions.md` (the
"Countdown" entries).

- **Section numbers are fixed.** Code, tests and other documents cite them, so some numbers are
  missing.
- **`ExplorerTests` reads the tables of §13.3 and §13.4** in this file and compares their rows with
  the model's. Keep the headings and the row numbers.
- **The model is the source.** Where this text and `CountdownModelTests/Model` disagree, the model
  says what Plain does.
- **Tier A** is the countdown between phones, end-to-end encrypted. **Tier B** is the card the server
  starts on friends' phones.

## 4. The experience

### 4.1 One concept: a countdown attached to a message

There is no new object to learn: the message is the label and the countdown is its deadline.

- **Two ways in:** hold Send for the presets (`FixedChoices.messagesCountdownPresets`), which sends at
  once, or + › Countdown, which puts a chip in the tray. No custom time. Sent with no words, the text
  is "On in 20 min".
- **Not offered** in a request, a read-only chat, while editing, or on photos and files.
- **The bubble** shows a ring and the time left, with the answers under it. A friend who has not
  answered sees **In**, **Late** and **Can't**. While it runs, a double tap offers those three
  instead of the emoji reactions, so a stray emoji never wipes an answer.
- **At zero** the ring closes, the digits become "Now" and the bubble pulses once. After 15 minutes
  (`messagesCountdownSettle`) it settles to a quiet record.
- **The sender's menu:** +5 Min (3 at most) and Cancel Countdown while it runs. From zero until it
  settles, **Nudge** puts the mentions of everyone who said Late or nothing into the composer. Plain
  never sends a nudge by itself.

### 4.2 What each phone does

| Moment | What happens |
|---|---|
| Sent | The message's ordinary notification, with In, Late and Can't, which answer without opening Plain. The sender's phone starts its own card. The server starts a card on each eligible friend's phone; the card's start is then the one alert and the message's own push is passive |
| In or Late | This phone sets its reminder for zero, and starts a card if none is there and Plain is in front |
| Can't | This phone's reminder and card go at once |
| +5 Min, Cancel, Undo Send | A small line in the chat. The card moves or ends. A sleeping phone drops its reminder at Cancel (§13.3) |
| Zero | One Time Sensitive reminder, only for people who said In or Late and for the sender. It shows also while Plain is open. Everyone else hears nothing |
| 15 minutes later | The card ends and the bubble settles |

Plain refuses automatic repeated reminders: Apple's guidelines name them, and only the sender's own
Nudge may insist.

### 4.5 Limits

`FixedChoices+Countdown.swift`, `CountdownChoices` and `server/internal/countdowns/countdowns.go` hold
the numbers. A countdown lasts 1 minute to 4 hours, so with three extensions and the settle it ends
inside a Live Activity's 8 hours. One countdown runs in a chat at a time: the sender may replace their
own, and someone else's running one dims the choice. There is no hourly or daily cap.

## 5. Protocol and server

### 5.1 Tier A: optional members, no new kind

- **Identity.** `countdownKey` = base64url(SHA-256(`label("plain.countdown.v1")` ‖ conversation id ‖
  sender account ‖ client id)[0:16]). Reminders and cards are named by it.
- **`countdown`** `{"duration_s": n}` on a `text` or `card` body, with `60 ≤ n ≤ 14,400`. Out of range
  or malformed: the message is plain text. The end is the server time `at` of the message plus `n`, so
  a sender's wrong clock changes nothing. `line` is the UTF-16 length of the "⏱ 10 min" suffix that
  older builds read (T25).
- **`countdown_change`** `{"target", "add_s": 300}` or `{"target", "cancel": true}` on a `text` that
  replies to the countdown. It is a message and not an edit, because an edit wakes no phone.
- **Answers are reactions** with `answer`: `in` 👍, `late` ⏳, `out` 👎. The pair must match, or it is a
  plain reaction. A person's answer is their current reaction while the countdown runs.
- **An unsend reaches no notification extension,** so a phone where Plain does not run may still ring.

### 5.2 The phone

- **The app** sets the reminder (identifier `countdown.<accountTag>.<countdownKey>`), starts, redraws
  and ends cards, and draws the bubble. A notification button starts it in the background; it reads
  the queue to its head, at most `replyWait`, before it validates the tap. It never sets a reminder at
  a guessed time.
- **The reminder's row** carries the chat's `thread-id`, does not count in the badge, and is the one
  notification Plain shows while it is open, unless its own chat is on screen.
- **The notification extension** shows the buttons only while the countdown may still run, and shows a
  change message passive and silent. It may **remove** a pending reminder (§14 S14). It never adds or
  moves one, so no order of pushes can bring a reminder back.
- **The widget extension** draws the card. Its buttons are `LiveActivityIntent`s, which iOS performs in
  the app's process. Words and names reach the card only through the App Group record.
- `accountTag` is keyed per install, so Apple cannot link an account's devices by it
  (`docs/decisions.md`, "Messages: countdowns").

### 5.3 Tier B: remote-started Live Activity

- **Tokens.** `PUT /v1/devices/me/push` carries `activity_token` (the push-to-start token) and
  `activity_tag`. Absent keeps the stored value, `null` clears it.
- **The start rides on the message's bundle,** so the server takes the end from the same row as the
  phones. A bundle never fails because of a countdown; what the server does not take is skipped.
- **One broadcast channel per countdown** carries every later update, with storage policy 1, so a phone
  that was offline gets the last one. A per-card update token is not used: it does not exist while
  iOS's own Allow question is open, and needs Plain to be woken. The cost: one phone's card cannot be
  ended by the server alone.
- **The label never travels in a push.** After a push start iOS wakes Plain, which opens the message
  and writes the App Group record. Until then the card says "Countdown" and the time.
- **What the server learns:** which message is a countdown, its duration, its end and its changes, and
  which devices got a card. Apple's push service sees the end, the key and which devices share a
  channel. Neither learns the label, a name or an answer. `docs/privacy.md` says so.
- **Retention:** a row lives 8 hours after the start; activity tokens go with the device's push token.

### 5.5 Pushes and money

Each countdown costs one start per device, one channel push per change and one end. APNs has no price.

## 13. State machines

Every phone computes the shared state with one pure function, `CountdownTimeline` (MessagesCore): a
fold in `seq` order over the countdown message and its events, each with its server time `at`. The same
events give the same result in any arrival order. "Ended" is not stored; it is server now ≥ end. What
this phone did (armed, consumed, cards seen) is a separate local record.

### 13.0 The four rules behind it

- **One truth, one direction.** The encrypted messages decide. The sender's own bundles carry the same
  facts to the server, which applies them with the fold's own checks. No count makes a countdown void.
- **One writer per field.** A pushed card's end and zero are written only by the server, a local card's
  only by Plain. Words, answer, buttons and clock offset are only in the App Group record, written by
  Plain.
- **The fold can only end a card,** never re-time a pushed one.
- **Gone is gone until a reboot.** A card that leaves without Plain ending it gets no new card for that
  countdown in this boot session.

### 13.1 The countdown (shared; one per message)

States: **void**, **running** (now < end), **ended**, **cancelled**, **replaced**, **unsent**. `end` =
the message's `at` + `duration_s` + 300 s for each accepted extension. **Settle** is `end` + 15 min.

| From | Event | Accepted when | To |
|---|---|---|---|
| — | a message with a valid `countdown` member | the chat was accepted when the message was stored, it is no `resend` or snapshot copy, and no other sender's countdown runs in the chat | running or ended; else **void**, shown as text |
| running | `add_s` 300 | from the sender's account; its `at` < the end held at that point; fewer than 3 so far; a `message` reply that names the target; no `mentions` | running, end + 300 s |
| running | `cancel` | the same checks, without a count | cancelled |
| running | a newer countdown of the same sender | its `at` < this one's end | replaced |
| any but void | a valid unsend of the message | the existing 24 h rule | unsent |
| any | an edit of the message's text | the existing rules | same state, new label |

A change that is not accepted shows as an ordinary reply. An edit or unsend of a change message has no
effect.

### 13.2 One person's answer (shared; per countdown, per account)

The fold reads that account's reactions after the countdown's `seq` and before its end. 👍, ⏳ and 👎 with
the matching `answer` set In, Late and Can't; any other reaction, or a removal, sets none. The sender
has no answer. At the end, a cancel, a replace or an unsend the answers are **frozen**.

**One local order.** Every tap, cut (G11) and local stop (§13.7) on this phone takes a rising local
number `lc` at intake, in one append to the **intake journal**, an App Group file with its own lock,
before any other work. The action log keeps each action's outcome: **pending**, **landed**, **refused**,
**dropped late** or **ignored**. The outbox sends one action at a time in `lc` order and drops one at or
after the end. A retry of an action the server already took gets the stored copy back.

**The effective answer.** Let L be the account's latest answer action on this phone:

- L pending: L's value, at once, over everything the fold holds.
- L dropped late: L's value if L was made before the end by a trusted clock, unless another device
  answered later. Else it counts as not made.
- Otherwise the fold decides, by `seq`.

A tap on a countdown this phone has not read yet shows at once and takes effect only when the message is
read. If it is never read, the entry goes after 1 day, 4 h 30 min.

### 13.3 This phone's reminder (local; identifier `countdown.<accountTag>.<countdownKey>`)

The local record says `armed`, with `redacted` for a hidden message, or `consumed`. Plain adds, replaces
and removes; the extension only removes.

- **One serial queue** runs every effect to its end and drains the journal in `lc` order. Only the
  stop's fast path and a tap's selection run outside it (§13.7). Every system call for a countdown holds
  its **effect lock** and every record write its **record lock**. Lock order: effect, record, journal.
- **Crash-safe.** `arming` and `removing` are written before the call and resolved against the system's
  lists at the start of each pass. A delivered request, or one whose fire moment is past, is consumed.
  An armed one that is missing is consumed. A request pending while its record says consumed is removed
  at once.
- **The verification record** (account, chat, sender, `seq`, key, fire moment, end) goes into the App
  Group before the first add. The extension checks a cancel or a replacement against it, writes its
  mark, removes, then removes again under the lock. Every add checks the marks before and after its
  call.

**A pass** runs after a queue read has finished, at launch, foreground, each processed change,
`significantTimeChange`, zero and settle. It computes its next work again after each call:

1. **Consume** every armed request that is gone and that Plain did not remove. Every removal is read
   back: one that turns out delivered, or past its fire moment, is consumed.
2. **Remove** every request whose `Wants` ended, every one with words while its message is hidden and it
   cannot be replaced, and any still pending at settle.
3. **Budget:** the soonest ends hold the places (`CountdownChoices`). An unarmed one with a place is
   armed for `end` − server now, computed right before the call.
4. **Replace** an armed request that is not due when its fire moment moved by more than 2 s or its words
   changed. A stored +5 removes the old request at once. A request late by a clock correction rings
   within 60 s after the end, else it is removed and consumed.

**Sign-out** records an intent, removes every request and row of the account, ends its cards, deletes its
App Group records, and is finished first at the next launch if it was cut short.

| # | From | Event | To |
|---|---|---|---|
| 1 | none | `Armable` and a budget place (steps 3) | **armed** |
| 2 | armed | step 4 | armed (the same identifier, replaced) |
| 3 | armed | step 2 | **none** (Plain's removal) |
| 4 | armed | step 3, below the budget | none |
| 5 | armed | step 1 | **consumed** |
| 6 | consumed | anything | consumed |
| 7 | none | `Armable` again (Can't then In, an extension that makes it run again, a budget place) | armed |

Delivered rows go at chat open, at settle, at Hide, at an edit, when a late extension makes the
countdown run again, and when `Wants` ends.

### 13.4 This phone's Live Activity (local; at most one per countdown)

**A card** carries `c` (the key), `a` (the account's tag) and `o` (`p` for a pushed one, `l.<id>` for a
local one) in its attributes, and `e` (the end, Unix seconds in server time), `z` (1 at zero), `w` (the
stamp), `k` (the countdown it shows after a replace) and `d` (the record's revision) in its content. The
view reads words, answer and buttons from the App Group record; without one it shows "Countdown" and the
time.

**Stamps.** ActivityKit ignores a write with an older timestamp and applies one with an equal timestamp.
Every write carries the `w` of its own content.

- **Pushed card:** the server takes a new, higher stamp for each new content and never reuses one.
  Plain redraws by sending the card's own content at its own stamp, so a server write it has not seen
  always wins.
- **Local card:** one stamp for life, the wall clock + 60 s at the start. A read-back that shows it
  makes the card **verified**; an unverified one is ended.
- **Plain's end** uses `w` + 10 years, so it is never older.

**The redraw rule.** Observe `contentUpdates` before the first read. Write the record first, then read
the card, update it at its `w` and read again; repeat while `w` changed. The first pass after a launch
redraws every live card. A clock offset that moved 2 s or less redraws nothing.

**The card steps of a pass, in order:** forget cards of an earlier boot; resolve open ends and record
gone cards; end what must go (8a, 8left, 3, 14, 7, 8, unverified); make room; write records; start
local cards; re-time and redraw.

A replace changes the card in place, and a new countdown after zero takes the old one's card
(`docs/decisions.md`, "Countdowns: a replace changes the Live Activity in place" and "Countdowns: a new
countdown after zero takes the old card").

| # | From | Event | Who acts | To |
|---|---|---|---|---|
| 1 | none | push-to-start (tier B) | Apple's push service | **live (push)**, "Countdown" and the time until Plain writes the record |
| 2 | none | `CardStartable` (§13.6) | Plain, in the foreground | **live (local)** |
| 3 | live (local) | a push-to-start for the same countdown | Plain | Plain ends its local card; the pushed one stays (the server can end it while Plain sleeps) |
| 4 | live | the record changes (words, sender, answer, buttons, offset by more than 2 s), a new `w` on the card, or Plain's first pass after a launch | Plain | live, redrawn (the redraw rule) |
| 5 | live (local) | its server time arrives, an extension, zero | Plain | live, re-timed |
| 6 | live (push) | the server's +5 or zero | the server | live, re-timed |
| 7 | live | `CardKept` stops holding (§13.6) | Plain (background allowed) | **none** again (Plain's own end, immediate dismissal, never gone): a local card may start later while `CardStartable` (Can't then In, unmute then In, room again) |
| 8a | live (any) | its `a` is missing or is not the signed-in account's `accountTag`, no account is signed in, or its `(a, c)` has a stop mark (§13.7; a stop on a countdown not read yet included) | Plain | ended at once, before any matching, online or not (Plain's own end, none; P11) |
| 8left | live (any) | its `a` is the signed-in account's and that account has left the conversation (held or not, pushed or local, stray or not) | Plain | ended at the first pass, before row 8's keep-until-read and row 7, with no wait for a read or check (Plain's own end, none; lead ruling 2026-12-13) |
| 8 | live (push) | its `a` is the signed-in account's and its key matches no countdown this phone holds for that account | Plain | kept, until a queue read that **started after Plain first saw the card** has finished by reaching the queue's head (a read that fails, times out or stops early does not count, so an offline phone keeps the card); then ended by Plain if still unmatched (none, L9). Such a card owes that read: Plain starts one for it even when it already holds every event and no tap waits (model round 11) |
| 9 | live | more than 2 cards are live on this phone | Plain | Plain ends **its own local** cards, latest end first (ties: the greater key first), until 2 are live or none of its own is left (each back to none); a pushed card is never ended for room (L2) |
| 10 | live (push) | the server's end (cancel, replace, unsend, settle, the sender's ban or deletion) | the server | gone (row 11) |
| 11 | live | a card Plain saw live in this boot session is no longer live and Plain did not end it: the server's end, a swipe, Live Activities off, Don't Allow, the system | — | **gone**: no card for this countdown and account in this boot session; a newer card for it (a late push-to-start) is ended by Plain (§13.6) |
| 12 | gone | a reboot | — | a card seen in an earlier boot session is forgotten, not gone: a local card may start again while `CardStartable` (S8) |
| 13 | live | zero, with no one to redraw it | — | 0:00, a closed ring and the buttons as last drawn (§9.1 P2c), until a write: a write with `z` = 1 draws no buttons; a tap before it answers nothing (§13.7: not running; a Can't still ends the card, the local stop) and the pass that follows redraws |
| 14 | live (push) | a second pushed card for the same countdown (should not happen, since an unknown start is never retried, §13.5 step 3; kept for safety) | Plain | Plain keeps the one it saw first (ties: the smaller activity id) and ends the others (its own end, none, never gone) |

A card Plain never saw live is not recorded, so a local one may start later.

### 13.5 The server's countdown (tier B; one row per started countdown)

The code is `server/internal/devices/countdowns.go` and `server/internal/countdowns`. The checks, quotas
and fan-out are in `docs/messages-api.md`, "Countdowns (tier B)". Every check is the fold's own (§13.1), so
for an honest sender the row equals the fold. The publisher takes one stamp per new content,
`w` = max(now, last + 1), stores it before the send, and reuses it on every retry. `aps.timestamp` is
always `w`. It sends the start, each +5, zero (`z` = 1) and the end 15 minutes after zero, or at once
after a cancel, a replace or an unsend. No update or end carries an alert.

### 13.6 The predicates

One account, one countdown, on this phone. A local stop fails every one that keeps an effect.

- **`Asked`**: the effective answer is In or Late, or this account sent it.
- **`Eligible`**: signed in as this account; a member; the sender not blocked by this account; not void,
  cancelled, replaced or unsent; above any Delete Conversation; not suppressed (G11).
- **`Answerable`**: `Eligible`, but a suppressed one counts, so a tap can lift the cut.
- **`Wants`** (keeps a reminder): `Eligible` and `Asked`.
- **`Armable`** (a new reminder): `Wants`; notifications allowed; running; not consumed; at least 5 s
  left; a budget place.
- **`CardKept`**: `Eligible`; the answer is not Can't; `Asked`, or the card is pushed and the chat is not
  muted; before settle; no earlier card of it went gone in this boot session.
- **`CardStartable`**: `CardKept`; running with at least 30 s left; Live Activities on; Plain in front;
  no card of it live; fewer than 2 cards on this phone; no refused start since the last foreground.

### 13.7 Buttons (notification, card, bubble)

- **Can't stops this phone first.** It removes the reminder with no lock, no journal and no clock. Then
  one journal append holds the stop, its mark and its intents, and the cards end. It waits for the
  effect lock only for a moment, then acts without it. The stop holds until a newer In or Late is
  validated here.
- **Can't during a card start** waits until that start has landed, with every tap after it, in order, so
  no card appears after a Can't.
- **Every tap shows at once,** before any queue read. The selection is always computed by one function:
  the newest unsettled tap, else the effective answer.
- **Validation** judges a tap by its own moment, after a queue read that began after it, bounded by
  `replyWait`. Offline, it is judged by what this phone holds. A tap that answers nothing is settled
  **ignored** and is never sent.

### 13.8 The executable model

`Packages/PlainKit/Tests/CountdownModelTests` holds the rules as a pure state machine (`Model/Reducer`),
its invariants (`Model/Properties`), the table rows (`Model/Rules`) and a search over every order of
events (`Model/Explorer`). `DifferentialTests` runs the product's `CountdownEffects` against it. Change a
rule in the model first. The search depths and `PLAIN_COUNTDOWN_MODEL` are in `docs/testing.md`, "The
countdown model".

It assumes that iOS applies one app's calls in the order made and within a moment, that
`Activity.request` returns with the card there, and that an update at the card's own stamp redraws it.
All were seen on the test iPhone.

### 13.9 When no Plain process runs at the moment that matters

iOS fires a pending local reminder at its moment. It has no condition and no hook. So Plain makes every
removal first and records it after. What is left, and accepted:

- **R1:** a reminder rings once at the old end when a removal reached iOS too late, or when the process
  that owed it died first. **R1b:** a Can't killed right after its first removal is lost as an answer.
- **R2:** before the first unlock after a restart the extension can read no record and removes nothing.
  The App Group files use class C protection.
- **R3:** a card nobody redraws after zero shows 0:00 and keeps its buttons. A tap answers nothing and
  redraws it.
- **R4:** a card may show a hidden message's words until its redraw takes effect.
- **R5:** a push-to-start that lands after a Can't shows for about a second, until Plain ends it.

With the notification filtering entitlement the server could send the reminder and the extension could
drop it, which closes R1. It costs the ring without network (`docs/messages-followups.md`).

## 14. Edge cases

### 14.0 General rules

- **G1** One truth, one direction, one writer per field (§13.0).
- **G2 Server time on a monotonic clock.** A phone keeps one sample: the server's `Date` header and the
  continuous clock at the middle of a round trip of 2 s or less. The sample with the later request start
  wins. The server now Plain uses never goes back. Without a sample in this boot session Plain arms,
  starts and re-times nothing, and answers wait in the outbox; removals act at once. Only the app writes
  the clock record.
- **G3** Act only while running. One exception is the 60 s late grace.
- **G4** Only the sender changes a countdown, only while it runs.
- **G5** Mute never removes what a person asked for. It ends only a pushed card nobody asked for.
- **G6** Answers are reactions with a fixed emoji and `answer`.
- **G7** A limit refuses one change or skips a presentation. None makes a countdown void.
- **G8** Once only: a consumed reminder is never armed again.
- **G9 One redaction rule.** A hidden message's card and reminder say only "Countdown". What a card shows
  under each Show Previews setting is in `docs/decisions.md`, "Countdown card: who sent it".
- **G10** `CountdownText.display` strips the ⏱ line of a countdown wherever its words show. A void one
  shows its text whole.
- **G11 Suppression by cut.** Leaving a chat or blocking a sender records a cut. A countdown from before
  the cut is suppressed until an In or Late tapped here with a higher `lc`.
- **G12** Local records are kept per account and countdown until a day after the end. Another account on
  the phone never inherits them.
- **G13** Every outside effect is an intent, a call and a result. A final fact wins over an unfinished
  intent.
- **G14** Effects are computed from durable facts at every pass, never captured at a moment.

### 14.1 Time and order

| # | Case | Behaviour |
|---|---|---|
| T1, T2 | A wrong clock on either phone | No effect: the end is server time |
| T3 | Clock set by hand | No jump; the reminder is set again |
| T4 | Time zone, DST | No effect |
| T5, T7 | Past its end when stored | Ended, no effects |
| T6 | Malformed member | Void: plain text |
| T8 | Seconds left | A reminder needs 5 s, a card 30 s |
| T9 | +5 sent before zero, received after | It runs again; a consumed reminder stays consumed |
| T10 | +5 after zero | Refused, shown as a reply |
| T11 | Cancel received after the ring | The record says Cancelled |
| T12, T13 | Answer or change before the countdown | Stored, folded when it lands |
| T14 | Duplicate | Counts once |
| T15 | Only a `resend` or snapshot copy | Void |
| T16 | Edit | New label only |
| T17 | Unsend | Reminder and card go where Plain runs; a sleeping phone may ring |
| T18 | Delete Conversation | Effects of older countdowns go |
| T19 | Hide | Redacted at once (G9) |
| T21, T22 | Quote, Copy, Share | The words only (G10) |
| T23 | Edit or unsend of a change | No effect |
| T24 | Answer tapped offline | Counts here at once; never sent after the end |
| T25 | The ⏱ line | Stripped only when the last `line` units start with "\n⏱" |

### 14.2 People

| # | Case | Behaviour |
|---|---|---|
| P1 | Sender with several devices | Each sets its own reminder; the sending one starts a provisional card |
| P2, P3 | Recipient with several devices | Each follows the account's answer when Plain runs there |
| P4 | Joins later | Never sees it |
| P5 | Leaves, rejoins | Effects go; they answer again |
| P6 | Blocks the sender | Effects go; unblocking restores nothing |
| P7 | Sender blocks a member | The face goes; the member keeps what they asked for |
| P8 | Muted chat | No notification; what was asked for stays (G5) |
| P10 | Sender deleted or banned | Reminders stay; the server ends the cards |
| P11 | Signed out | Reminders, cards and records of the account go |
| P12 | New device | History log records fold normally |
| P13, P14 | DM, group | One face; up to four, then "+N" |
| P15 | In a request | Void for good, also after Accept |
| P16 | Sender leaves | It runs on for the others |

### 14.3 Limits and abuse

| # | Case | Behaviour |
|---|---|---|
| L1 | A second one by the same sender | Replaces the first. By another member while one runs: plain text |
| L2 | Several chats | Plain starts a card only while fewer than 2 are live and never ends a pushed one for room |
| L3 | Create and cancel loops | Bounded by 6 starts an hour for each receiving device |
| L4 | Extend spam | 3 at most |
| L5 | Nudge | Only after an end by time, only to members who said Late or nothing |
| L6 | Changing answers | The latest by `seq` |
| L7, L8 | A modified sender | Can make only its own countdown's card differ from the bubble |
| L9 | A pushed card nothing matches | Kept until a queue read that began after it reached the head |
| L10 | An old build's 👍 | A plain reaction |
| L11 | A forged `line` | Hides at most the sender's own last line |

### 14.4 System

| # | Case | Behaviour |
|---|---|---|
| S1 | Notifications denied | No reminder and no nag |
| S2 | Live Activities off | Plain never asks; it sends `activity_token: null` |
| S3, S4, S5 | Time Sensitive off, Focus, silent mode | As iOS decides; never a ringer override |
| S7 | Force-quit | The reminder fires; the card may stay "Countdown" |
| S8 | Restart | Reminders survive; cards are forgotten, not gone |
| S9 | Zero with Plain not running | 0:00, until the server's zero update shows "Now" |
| S13, S22 | Buttons on a locked phone | They answer without unlocking, as Reply does |
| S14 | The extension removes a reminder only after every check | The body is valid, the reply names the target, account, sender and chat match the verification record, its `seq` is higher and its `at` is before the stored end |
| S15 | A push-to-start never arrives | The person has the passive row; a local card starts if they answer |
| S16, S17 | Tokens | Sent at every change; a 410 clears only the token that failed; the environment follows the device |
| S19 | An old build in the chat | Reads the text and the ⏱ line |
| S20 | An old server | Ignores the members |
| S21 | Many reminders | The budget of §13.3 |
| S23 | Before the first unlock | "Countdown" and the time |
| S24, S25, S26 | Redraws | §13.4, with no limit on their number |
| S30, S32 | Plain killed at any point | The records of §13.3 and §13.2 are resolved at the next pass |

### 14.5 Accessibility and motion

- **A1** VoiceOver says "Countdown, 18 minutes left", then "Now", "Ended", "Cancelled" or "Replaced". It
  announces only the end, and only with that chat on screen.
- **A2** In, Late, Can't, Add 5 Minutes, Cancel Countdown and Nudge are VoiceOver actions.
- **A3** With Reduce Motion the ring steps by the minute and nothing pulses.
- **A4** The answers row wraps before it truncates.
- **A5** The layout mirrors; digits stay left to right.
- **A7** No haptic ticks.

### 14.6 Privacy

No label, key, token or account id is in any log line, in the app or on the server. §5.3 says what the
server and Apple learn.
