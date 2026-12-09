# Messages: countdowns ("on in 20 minutes")

Research and plan, lane `chat-timer-plan`, 2026-12-09. No code. Owner, 2026-12-09: "in a group
chat or in a one-to-one chat I can send some sort of timer that shows a notification on the user
or every user in the group, and it gives them sort of like a Live Activity … when I tell my
friends we're gonna get online on a video game and then they don't get on, I can set like a 20
minute one and I can just be like 'hey I'm online'." Later the same day: "It would be cool if I
can attach it to a message … if I send a message that says 'I'm on', I can add a timer to it for
10 minutes … playful, annoying, but within the guidelines … feel free to refute the ideas."

Facts are from Apple's documentation, read 2026-12-09, unless marked. **UNVERIFIED** means no
primary source was found; each such item is listed in §9 with the device proof that settles it.
Plain's floor is iOS 27.2, so every API below is available unless a line says otherwise.

**Bottom line.** Build the owner's version: a countdown is something you attach to any message
("I'm on" + 10 min), not a new kind of card. Everyone sees the bubble count down, answers with one
tap (In, Late, Out), and the answers show as faces on the bubble. Each friend's phone alerts at
the start (the message's ordinary notification, with In / Late / Out buttons) and again at zero
(a Time Sensitive alert the phone scheduled for itself). All of that is fully end-to-end
encrypted and needs **no server change** (tier A). A Live Activity on a friend's Lock Screen
*without them opening Plain* is possible only if the server sends it, which means the server (and
Apple's push service) learn that the chat has a countdown and when it ends; never what it is for
or who answered (tier B, behind a device prototype). AlarmKit (a real alarm that breaks through
Silent) is the recipient's own choice only, never something a friend can trigger (tier C).

## 1. The problem, not the timer

Friends agree to play "in 20", then drift. What gets people online is not the clock; it is
(a) a moment everyone sees coming, (b) a nudge at that moment that is hard to miss, and (c)
visible social proof: who already said yes and who is already on. The research in §3 agrees: every
product that works sends its main alert **at the start**, not before; answers are one tap with
three choices at most; the roster is visible to everyone; and people who said no hear nothing more.

So the feature is "a message with a deadline everyone answers", and the timer is just its shape.

## 2. What iOS allows (Apple sources, read 2026-12-09)

Source keys (all `developer.apple.com` unless noted):
[PUSH] `/documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications` ·
[LIVE] `/documentation/activitykit/displaying-live-data-with-live-activities` ·
[ACT] `/documentation/activitykit/activity` ·
[SCHED] `/documentation/activitykit/activity/request(attributes:content:pushtype:style:alertconfiguration:start:)` ·
[ERR] `/documentation/activitykit/activityauthorizationerror` ·
[AUTH] `/documentation/activitykit/activityauthorizationinfo` ·
[INTENT] `/documentation/appintents/liveactivityintent` ·
[CHAN] `/documentation/usernotifications/sending-channel-management-requests-to-apns` ·
[BCAST] `/documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns` ·
[APNS] `/documentation/usernotifications/sending-notification-requests-to-apns` ·
[NSE] `/documentation/usernotifications/modifying-content-in-newly-delivered-notifications` ·
[HIGLA] `/design/human-interface-guidelines/live-activities` (change log entry 2026-10-13) ·
[HIGN] `/design/human-interface-guidelines/managing-notifications` ·
[ARG] `/app-store/review/guidelines/` ·
[W26] `/videos/play/wwdc2026/223/` ·
[ALARM] `/documentation/alarmkit` and `/videos/play/wwdc2025/230/` ·
[TS] `/documentation/usernotifications/unnotificationinterruptionlevel/timesensitive` ·
[COMM] `/documentation/usernotifications/implementing-communication-notifications` ·
[ACTIONS] `/documentation/usernotifications/handling-notifications-and-notification-related-actions` ·
[SOUND] `/documentation/usernotifications/unnotificationsound` ·
[FILTER] `/documentation/bundleresources/entitlements/com.apple.developer.usernotifications.filtering` ·
[F803102] Apple Developer Forums thread 803102 (answer by an Apple engineer)

### 2.1 Live Activities

| Question | Answer | Min iOS | Status, source |
|---|---|---|---|
| Can the app start one itself? | Only **while in the foreground**: "you can only start a Live Activity while the app is in the foreground, unless you adopt App Intents and start the Live Activity using a `LiveActivityIntent`." In the background `request` throws `ActivityAuthorizationError.visibility` | 16.1 | VERIFIED [ACT], [ERR] |
| Scheduled start | `Activity.request(…, start: Date)`: called in the foreground, the system starts it at the date "even if the app is in the background"; state `.pending` until then; needs an `AlertConfiguration`; counts toward the activity limit | 26 | VERIFIED [SCHED] |
| `LiveActivityIntent` | "the system launches your app process without opening the app, performs the intent, and starts the Live Activity" (for a button or Shortcut the user taps). Whether a notification action or the NSE can run one: not documented; assume no | 17 | VERIFIED [INTENT]; the NSE/action part UNVERIFIED |
| Can a push start one? | Yes, **push-to-start**: the app reads `Activity<A>.pushToStartTokenUpdates` (no activity needs to have been started to get the token), sends it to its server; the server sends `apns-push-type: liveactivity`, topic `<bundle id>.push-type.liveactivity`, payload `event: "start"`, `attributes-type`, `attributes`, `content-state`, `timestamp`, and a required `alert`; optional `stale-date`, `relevance-score`, `input-push-token: 1` or `input-push-channel` (iOS 18) | 17.2 | VERIFIED [PUSH] |
| App not running | The system "starts a new Live Activity, wakes up your app, and grants it background runtime" to get the update token | 17.2 | VERIFIED [PUSH] |
| App force-quit / never opened | Not documented. Forum reports: the activity still starts after a force-quit, but the app is **not** woken, so no update token reaches the server. The app must have run once to read the push-to-start token at all | — | UNVERIFIED (forum threads 834923, 834934, 792955) |
| Permission | No prompt to start from the app; Live Activities are on by default and the user can turn them off per app (`areActivitiesEnabled`, `activityEnablementUpdates`). Users can remove any activity from the Lock Screen (state `.dismissed`) | 16.1 | VERIFIED [AUTH], [LIVE] |
| Lock Screen "Allow / Don't Allow" for push-started activities | Not in Apple's docs. Forums describe it, with a second "Always Allow" step, and a June 2026 report that an unanswered prompt left a card that could not be ended | — | UNVERIFIED (thread 836077) |
| Budget | Priority 10 counts toward an hourly budget, 5 does not; `NSSupportsLiveActivitiesFrequentUpdates` raises it; no documented limit on push-to-start per hour; no published number of concurrent activities (`targetMaximumExceeded`, `globalMaximumExceeded` exist) | 16.1+ | VERIFIED [PUSH], [ERR]; numbers not documented |
| Size | Attributes + content state ≤ 4 KB; a token push ≤ 4,096 bytes; a broadcast ≤ 5 KB | | VERIFIED [LIVE], [APNS], [BCAST] |
| Lifetime | 8 h active, then up to 4 h more on the Lock Screen (12 h total) | | VERIFIED [LIVE] |
| Counting without updates | `Text(timerInterval:countsDown:)` and `ProgressView(timerInterval:countsDown:)` tick on their own: **no push is needed while counting** | 16 | VERIFIED (SwiftUI docs) |
| The moment it ends | `staleDate` marks it `.stale` (`context.isStale`). Whether the system re-renders the view at the stale date without a push is not stated | | VERIFIED [LIVE]; re-render UNVERIFIED |
| Alert on start or update | "lights up the screen and by default plays the notification sound"; shows the expanded Dynamic Island, a banner without one; `AlertConfiguration` text shows only on Apple Watch | | VERIFIED [HIGLA], [LIVE] |
| Where it shows | Lock Screen, Dynamic Island (compact, minimal, expanded), StandBy, Apple Watch Smart Stack, CarPlay Dashboard, the paired Mac's menu bar, iPad Lock Screen. iOS 27: Dynamic Island in landscape (`isDynamicIslandLimitedInWidth`) | 16.1–26, 27 | VERIFIED [LIVE], [HIGLA], [W26] |
| Can app code change a `liveactivity` push before it shows? | **No documented hook.** The NSE runs only for alert pushes with `mutable-content` [NSE]; the system decodes `content-state` with default JSON and "wakes the widget extension to render the UI" [PUSH]. The activity's view "runs in its own sandbox … can't access the network" [LIVE] | | VERIFIED as "not documented"; treat as impossible |
| Can the view read the App Group? | Neither documented nor forbidden; no documented re-render when the store changes | | UNVERIFIED |
| Broadcast channels | Up to 10,000 channels per environment, created with `POST /1/apps/<bundle>/channels`; one push updates every subscriber. "You can't use broadcast push notifications to start a Live Activity": start per device with `input-push-channel`, then update or end on the channel. Apple aims channels at large audiences (flights, sports) | 18 | VERIFIED [PUSH], [CHAN], [BCAST] |
| Review rules | Guideline 4.5.3: "Do not use Apple Services to spam, phish, or send unsolicited messages to customers, including … Push Notifications, Live Activities". HIG: only for "tasks and events that have a defined beginning and end … don't exceed eight hours"; no ads or promotions; alert only for essential updates; let people turn them off in the app; end promptly (15 to 30 minutes' dismissal is typical) | | VERIFIED [ARG], [HIGLA] |

So **a friend's phone can show a countdown on its Lock Screen in exactly two ways**: Plain is
open on that phone (it starts the activity, or schedules it, itself), or a server push starts it,
whose fields Apple's push service and the server can read.

### 2.2 Notifications and AlarmKit

| Question | Answer | Min iOS | Status, source |
|---|---|---|---|
| Can the NSE schedule a local notification for later? | Yes: an Apple engineer: "The NSE will be launched for every notification, and you can create your local notifications in the extension", provided they have visible content. A time trigger from the NSE specifically: no first-party example | 10 | VERIFIED [F803102]; the time trigger is device proof P4 |
| Can the NSE remove a pending local notification (a cancel)? | `removePendingNotificationRequests(withIdentifiers:)` is a normal center call; from the NSE not documented | 10 | UNVERIFIED (P4) |
| Must every push show something? | Yes without the filtering entitlement; the fallback is a passive row | | VERIFIED [FILTER] |
| What the NSE may change | `interruptionLevel`, `sound`, `threadIdentifier`, `relevanceScore`, `categoryIdentifier` exist on `UNMutableNotificationContent`; Plain's NSE already lowers levels and sets categories | 15 | VERIFIED (properties); honoured by the system in practice (Plain ships it) |
| NSE limits | About 30 s; 24 MB (Apple engineer, forum 807554); runs only for visible alert pushes with `mutable-content`, not when alerts are off for the app | | VERIFIED [NSE] |
| Time Sensitive | Breaks through Focus and the Scheduled Summary, **not** the Ring/Silent switch; the person can turn it off for the app (iOS offers that on the first one and now and then). For events "happening now or will happen within an hour", never marketing. A local notification can be Time Sensitive (`interruptionLevel = .timeSensitive`). Needs the Time Sensitive Notifications capability, no application to Apple | 15 | VERIFIED [TS], [HIGN], WWDC21 10091; the entitlement key's exact name UNVERIFIED |
| Critical alerts | Apple-approved, for health, safety and public agencies: not for this | | VERIFIED [HIGN] |
| Communication notifications | Already used by Plain: avatar, Focus breakthrough for allowed people. Combined with Time Sensitive: nothing documented | 15 | VERIFIED [COMM]; combination UNVERIFIED |
| Buttons that act without opening Plain | An action without `.foreground` launches the app in the background and calls `didReceive`; usable while locked (files with `.complete` protection unreadable). On Apple Watch the action runs on the iPhone | 10 | VERIFIED [ACTIONS]; time limit undocumented |
| Custom sound | `aiff`, `wav` or `caf`, under 30 s, from the app bundle or `Library/Sounds` (the App Group's too) | 10 | VERIFIED [SOUND] |
| Reduce Interruptions Focus | Shows only what seems urgent, so it may hold back the normal "sent" notification; the Time Sensitive zero alert is the one that should get through | 18 | Apple support page; behaviour with Time Sensitive UNVERIFIED |
| AlarmKit | Alarms and countdown timers with system UI that break through Silent and every Focus; asks permission (`NSAlarmKitUsageDescription`); a countdown presentation **requires a Live Activity in a widget extension**. Apple: "a great fit for countdowns with a specific interval, like a cooking timer … not a replacement for … critical alerts or time-sensitive notifications". Scheduling from the background or the NSE: undocumented (an unanswered forum question, thread 858914). App Review Guidelines (2026-10-16) do not mention it | 26 | VERIFIED [ALARM]; background UNVERIFIED |
| App Review 4.5.4 | "Push Notifications must not be required for the app to function, and should not be used to send sensitive personal or confidential information. … should not be used for promotions or direct marketing … unless customers have explicitly opted in" | | VERIFIED [ARG] |

So **the zero alert needs no server**: the NSE that shows the countdown's message also schedules
the phone's own alert for the end time (tier A). And **nothing a friend sends can ring through
Silent mode**: Time Sensitive passes Focus, not the switch; AlarmKit does, but Apple scopes it to
alarms and timers a person sets for themselves.

## 3. How others get people to show up (sources dated)

| Product | Mechanics | Lesson |
|---|---|---|
| iMessage Check In (iOS 17) | A timer card in the chat; at its end the sender is asked "End or Add More Time" ([Apple](https://support.apple.com/guide/personal-safety/ips56b5bc469/web)) | A timer card in the thread, and "add more time" as the snooze |
| iOS 26 Messages polls | Show who voted for what ([9to5Mac, 2025-09-17](https://9to5mac.com/2025/09/17/heres-everything-new-in-the-messages-app-with-ios-26/)) | A visible roster |
| Discord scheduled events | "Interested", then one push when the host taps Start; no early reminders ([Discord](https://support.discord.com/hc/en-us/articles/4409494125719-Scheduled-Events)) | The push at the start is the one that matters; tie it to a person going live |
| WhatsApp group events | Going / Maybe / Not going; Going and Maybe get a push when it begins ([FAQ](https://faq.whatsapp.com/3313983622238973/)) | Three answers; "Out" hears nothing more |
| Telegram scheduled voice chats | Countdown banner in the chat; "Set Reminder" for a push at start (2021, [MakeUseOf](https://www.makeuseof.com/how-to-schedule-telegram-voice-chats/)) | The reminder is the recipient's choice |
| PS5 / PlayStation App | "Game Invitations", "When Friends Go Online", "Join on Console" ([PlayStation](https://www.playstation.com/en-us/support/account/manage-notifications-ps5/)) | Presence pushes exist where the platform owns presence; Plain does not |
| BeReal | One synchronized push, a 2-minute window; late is allowed but marked late ([BeReal](https://help.bereal.com/hc/articles/7350386715165)) | A shared moment plus gentle "late" pressure, never blocking |
| Uber's Live Activity | "Time until pickup" first; cut cancellations at pickup about 2 % ([Uber Engineering](https://www.uber.com/gb/en/blog/live-activity-on-ios/)) | Lead with time left; a glanceable countdown changes behaviour |
| Social Live Activities | No app found using a Live Activity for group countdowns or "friend is on" | Unclaimed ground, and no review precedent either way |

What this says for Plain: one message, one tap to answer, faces for who is in, one alert at zero
for people who did not say Out, and "+5 min" as the sender's snooze. Two alerts per countdown,
not more, unless a person sends a nudge by hand.

## 4. The experience (recommended)

### 4.1 One concept: a countdown attached to a message

The owner's idea, kept as he said it, and preferred over a separate card: there is no new object
to learn. **The message is the label** ("I'm on", "Rocket League at 9", "Get on"); the countdown is
its deadline. A standalone card would be a second concept with its own label field; with nothing
typed, the attached form already covers it ("On in 20 min" is filled in, below).

**Attaching it (one gesture, two ways in).**
- **Hold Send** (the fast way, while the field has text): a menu of presets, `5 min`, `10 min`,
  `20 min`, `30 min`, `1 hour` (`FixedChoices.messagesCountdownPresets`). A pick sends at once. No custom
  time, no date picker: game nights are minutes away, and a Live Activity cannot outlive 8 hours.
- **+ menu → Countdown** (the discoverable way; gestures are never the only way, ui-reference):
  the same presets; the pick sits in the tray as a chip (`timer` glyph, "20 min", ×), and Send shows
  even with an empty field. Sent empty, the text is "On in 20 min" (sender's language), so every
  phone, old builds included, reads a real sentence.
- Not offered in a request, a read-only chat, while editing, or on photos and files (a countdown is
  about a moment, and a caption is not where people look).

**The bubble.** The text as usual; under it, inside the bubble, a thin ring and the time left in
monospaced digits ("18:42"; "1:05:00" above an hour), ticking once a second while on screen.
Under the bubble, the **answers row**: faces of who answered, In first, then Late (a small clock on
the face), then Out (dimmed). For a friend who has not answered and while it runs, three small
capsules sit in that row instead: **In**, **Late**, **Out**. A tap answers; the capsules fold into
their face (`Motion.content`). A tap on the row opens "Answers" (names by answer; change your own
there). In a DM the row shows the one face.

**At zero.** The ring closes, the digits cross-fade to **"Now"**, and the bubble pulses once
(`Motion.pulseScale`; Reduce Motion: the cross-fade alone). After 15 minutes
(`FixedChoices.messagesCountdownSettle`) it settles to a quiet record under the text: "Ended 9:20 PM ·
Ana, Leo in". Nothing else moves; the history never jumps.

**The sender's menu on the bubble** (the message menu, while it runs): **+5 Min** (up to 3 times),
**Cancel Countdown**. After zero, for 15 minutes: **Nudge** (below). Undo Send is not offered on a
running countdown (§5.1 says why); Cancel does that job.

### 4.2 What each friend's phone does

| Moment | Tier A (no server change) | Adds in tier B |
|---|---|---|
| Sent | The message's normal notification (sender's photo, communication style): "Abe: I'm on" with "10 min" under it, and three buttons, **I'm In**, **Late**, **Can't**, which answer without opening Plain. The phone schedules its own alert for zero (§2.2) | A Live Activity starts on the Lock Screen and Dynamic Island, counting down, without opening Plain |
| Opening Plain while one runs (and not answered Out) | Plain starts the Live Activity itself (foreground), so the countdown stays on the Lock Screen after they leave | — |
| Answers | Faces update on the bubble when Plain is open; the sender gets at most one quiet, silent row ("Ana: 👍") as reactions do today | — |
| +5 Min / Cancel | A small line in the chat ("Abe added 5 min", "Abe cancelled the countdown"); each phone moves or removes its alert for zero; the notification is quiet (no sound, no banner) | The Live Activity moves or ends with one push |
| Zero | **One alert**: "Abe: I'm on", "Now", Time Sensitive, with a short distinct sound, to everyone who did not say Out | The Live Activity flips to "Now" and leaves 15 minutes later |
| After | The bubble settles; notification rows clear as the chat is read | The activity ends |

People who said **Out** hear nothing more about it. Nobody gets the same alert twice.

### 4.3 "Playful, a bit annoying": where the line is

| Owner's wish | Verdict | How |
|---|---|---|
| A countdown that sits on friends' Lock Screens | **Trade-off** | Tier A: only after they open Plain once while it runs. Tier B: from the start, but the server learns the end time |
| A nudge at zero that is hard to miss | **Possible** | Time Sensitive alert (breaks Focus and the Scheduled Summary, unless the person turned that off for Plain) plus a short custom sound. HIG: Time Sensitive is for events "happening now or within an hour": a countdown's end is exactly that |
| Escalating automatic reminders ("Abe is waiting, 3 min") | **Not possible as policy, so refused** | HIG: "Avoid sending multiple notifications for the same thing, even if someone hasn't responded"; repeated automatic pushes are the spam guideline 4.5.3 names. Plain sends two alerts per countdown, no more |
| A poke from the sender | **Possible, by hand, once** | **Nudge**, after zero, for 15 minutes, once per countdown: a message "👋" that mentions everyone who answered Late or nothing, so it pings only them (the existing mention rules and caps apply). A person, not a machine, chose to be annoying, and only once |
| Breaking through Silent mode like an alarm | **Not from a friend** | Only AlarmKit does that, and only for alarms the person sets themselves (tier C: "Alarm Me" on the recipient's own phone) |
| Haptics and motion on the card | **Possible, small** | One pulse at zero; no loop, no haptic for a countdown ticking (ui-motion: never decorative) |
| One tap for the recipient to make it stop | **Possible** | **Can't** (notification or bubble) stops everything for that person; swiping the Live Activity away ends it on that phone; Mute on the chat silences countdowns with everything else |

### 4.4 Rules for the edge cases

| Case | Rule |
|---|---|
| One at a time | One running countdown per chat. A new one (from anyone) ends the old, which settles as "Replaced" |
| Muted chat | No notification, so no alert at zero and no Live Activity (a DM muted, a group muted). The bubble still counts down. Muting after it arrived removes the pending zero alert when Plain next runs (the mute reaches other devices as a state row, which no push carries). A countdown is not a mention of everyone: the group-mentions lane left out `@everyone` for the same reason |
| Focus | The sent notification follows the existing communication-notification rules; only the zero alert is Time Sensitive |
| Blocked person, request | Nothing reaches the person (server rule); in a request the message waits and shows as text after Accept, already ended or not |
| Hidden message (Hide), Show Previews off | Notifications say "Hidden message" / "Countdown ended" with no label; the Live Activity shows the countdown without the label. A Hide after arrival replaces the pending zero alert with the label-less one and drops the label from the App Group record |
| Live Activities off for Plain | Everything else works; Plain never asks to turn them on |
| Arrives late (offline phone) | Shows the time left; arrives after zero: shows "Ended", no alert, no Live Activity |
| Clocks | The end time is absolute (`ends_at`, Unix ms), signed inside the encrypted message; the server already refuses a send whose clock is more than 10 minutes off. Each phone counts against its own clock |
| Several devices of one person | Each schedules its own zero alert. An answer from one device reaches the others when they next run (its `self` copy carries no push), so an iPad may still ring after the iPhone said Can't: accepted, rare |
| Apple Watch | Notifications and their buttons mirror to the Watch; a Live Activity appears in the Smart Stack (watchOS 11+), with no Watch app |
| VoiceOver | The bubble reads "Countdown, 18 minutes left" and updates by the minute, not the second; the answers row is one element with its names |
| Reduce Motion | The ring steps by the minute; no pulse; cross-fades only |
| Larger text | Digits scale; the answers row wraps to a second line before it truncates |

### 4.5 Limits against spam (`FixedChoices`, each with a reason)

| Limit | Value | Enforced by |
|---|---|---|
| Countdowns per sender per chat | 4 an hour | Sender's app; every recipient's phone ignores the countdown part of any beyond it (it still shows as text) |
| Zero alerts a phone schedules from one sender | 3 an hour across all chats | Recipient's phone |
| +5 Min | 3 per countdown | Both |
| Nudge | 1 per countdown, within 15 min after zero, to Late and unanswered only | Sender's app; recipients' mention caps (3 a minute, 10 an hour per sender per chat) |
| Live Activity starts (tier B) | 4 an hour per sender per chat, 12 a day per sender; 6 an hour per recipient device | Server |

No new switch. The person's controls are the ones that exist: Can't, Mute, Leave, Block, and
iOS's own Live Activities and Time Sensitive switches for Plain.

## 5. Protocol and server

### 5.1 Tier A: one optional member, no new kind

- **`text` and `card` bodies** gain optional `countdown`: `{"ends_at": ms}`. Valid when
  `0 < ends_at − sender_ts ≤ 8 h` (`FixedChoices.messagesCountdownMax`; presets end at 1 h). Otherwise the
  member is ignored and the message is plain text. The message's `client_id` is the countdown's
  id. Unknown members are ignored by older builds (protocol §9), so **an old build shows "I'm on"
  and gets the ordinary notification**: exactly the compatibility asked for.
- **Answers are reactions**, so they reuse one-reaction-per-person (storage D3: a new answer
  replaces the old) and the existing `quiet` push to the author. The `reaction` body gains optional
  `answer`: `in`, `late` or `out`, with a fixed emoji (`in` 👍, `late` ⏳, `out` 👎). A mismatched
  pair is a plain reaction. Old builds show the emoji.
- **+5 Min and Cancel are messages**, not edits: an edit is `control` with `notify none`, so it
  never wakes a phone, and a phone whose alert was scheduled could not hear the change. A `text`
  body with `text` "+5 min" or "Cancelled the countdown" (sender's language) and optional
  `countdown_change`: `{"target": client id, "ends_at": ms}` or `{"target", "cancel": true}`. Valid
  only from the target's sender account, in the same conversation, at most 3, `ends_at` later than
  the current one and within 8 h of the target's `sender_ts`. New builds draw it as a centered
  line and the NSE shows its notification passive and silent (it may lower, never raise). Old
  builds show the words.
- **Undo Send** is withheld on a running countdown: without the filtering entitlement an unsend
  never reaches a phone that is not running (wire §13), so its scheduled alert would still fire.
- **Nudge** is a `text` message ("👋") whose `mentions` list the Late and unanswered members: the
  existing `ping` rules decide who is alerted, the existing caps bound it.
- **The server sees nothing new.** A countdown is a message of the usual size bucket; an answer is
  a reaction. Its push, notify values, counts and caps are today's.

### 5.2 The phone

- **NSE** (on the countdown message's push): decrypts as today; sets category `countdown` (the
  buttons) and a subtitle "10 min"; adds one local notification, identifier `countdown.<client id>`, triggered at `ends_at`, Time Sensitive, with the countdown sound, unless the chat is hidden, the person already answered Out, or the cap in §4.5 is reached (a cancel or +5 Min message removes or replaces it by the same identifier, P4); writes `{id, label, sender name, ends_at}`
  to the App Group for the Live Activity view, deleted after `ends_at + 15 min`.
- **App** (on the queue, the same row): schedules or reschedules the zero alert (same identifier,
  so never twice); while in the foreground with a countdown running that this person has not answered Out, starts
  its Live Activity (`staleDate = ends_at`; the sender's own at send); ends it 15 minutes after
  zero, at Cancel, at Out, or when the chat is muted or deleted (the app may end and update
  activities from the background when it runs; only starting needs the foreground).
- **Buttons** (`I'm In`, `Late`, `Can't`): background actions, as Reply already is
  (`replyFromNotification`): queue the reaction in the outbox; Can't also removes the zero alert.
- **Widget extension** (`PlainWidgets`) gains the `ActivityConfiguration`: Lock Screen (label,
  sender, ring, time left), Dynamic Island compact (ring + "12:04"), minimal (ring), expanded
  (label, time, In / Late / Out buttons as `LiveActivityIntent`s, which the system runs in the
  app's process without opening it [INTENT], so they queue the answer in the outbox). It links only `PlainShared` and `DesignSystem`, as today.
- Signposts: `messages.countdown.attach`, `.send`, `.answer`, `.extend`, `.cancel`, `.nudge`,
  `.zero`, `.activityStart`, `.activityEnd`.

### 5.3 Tier B: remote-started Live Activity

What changes, exactly:

- **New token.** `PUT /v1/devices/me/push` gains optional `activity_token` (the push-to-start
  token, hex) sent whenever `pushToStartTokenUpdates` yields; null when Live Activities are off.
  Migration `0031_activity_tokens.sql` (after dev's 0029 and `report-alerts`' 0030; renumber at
  merge): `devices.activity_token`, `devices.activity_token_at`.
- **New route.** `POST /v1/conversations/{id}/countdowns` (idem) `{"countdown_id": random UUID,
  "ends_at": ms}`, and `…/countdowns/{countdown_id}` with `{"ends_at"}` (extend) or DELETE (cancel).
  The sender's app calls it right after the countdown message is accepted. The `countdown_id` is
  random, **not** the message's client id, so nothing stored ties it to a row (timing still can, below).
- **Fan-out.** For each member device that has an `activity_token`, is not the sender's, and whose
  account would get a push for a `normal` message now (not muted, not blocked, not a request):
  create one broadcast channel for the countdown (`message-storage-policy` 0) and send each device
  a push-to-start with `input-push-channel`; `+5 Min` and Cancel are one channel push each; an end
  push 15 minutes after zero; then delete the channel. Payload: `attributes` `{"r": <device push
  ref>, "c": countdown_id}`, `content-state` `{"e": ends_at}`, `stale-date` = ends_at, `alert`
  with `loc-key` "COUNTDOWN" (the app's own words, e.g. "Countdown"), no `sound` key (the
  message's notification already sounded; whether a start alert without a sound is silent is
  UNVERIFIED, P1), priority 10. Why a channel and not per-device update tokens: an update token
  reaches the server only if the system wakes Plain after the start, which forum reports say it
  does not after a force-quit (UNVERIFIED), and then the activity could not be ended or moved. A
  channel needs no wake. Apple aims channels at large audiences; for 2 to 32 people it works but is
  off the intended path (P3).
- **The view fills itself in** from the App Group record the NSE wrote for the same countdown
  (label, name, photo), matched by `countdown_id`, which the sender also puts inside the encrypted
  message as `countdown.aid` (added to the body only when tier B ships). The server sends the Live Activity push 3 seconds after
  the message's push (`countdownActivityDelay`, server), so the NSE has usually written it. If not, the
  view shows "Countdown" and the time, without a name (UNVERIFIED whether a later render picks the
  record up; §9 P2).
- **What the server learns** (new): that a member of this chat started a countdown, when it ends,
  when it is extended or cancelled, and which devices have Live Activities on. Apple's push
  service sees the same in the payload. By timing, the server can also tell which message row is
  the countdown (the call comes right after that bundle); the random id only keeps the link out
  of the stored data. **Never** the label, the sender's name or the answers.
- **Privacy policy sentence:** "When you start a countdown, Plain's server learns that your chat
  has one and when it ends, so it can show it on your friends' Lock Screens. It never learns what
  the countdown is for or who answered."
- **Retention.** A countdown row lives until its channel is deleted (at most `ends_at` + 15 min,
  and 8 h); activity tokens go with the device's push token (sign-out, revocation, Delete Account).

### 5.4 Old builds

| Build | Sees | Gets |
|---|---|---|
| Before countdowns | "I'm on" as text; answers as 👍 ⏳ 👎 reactions; "+5 min" and "Cancelled the countdown" as text; a nudge as "👋" with mentions | The ordinary notifications. No zero alert, no Live Activity (no token registered, so tier B sends it nothing) |
| With countdowns | Everything | Everything |

### 5.5 Pushes and money

APNs has no published price (none found in Apple's docs); Railway bills egress at $0.05 / GB and CPU at $20 / vCPU-month
([Railway pricing](https://docs.railway.com/reference/pricing/plans), read 2026-12-09).

| Per countdown, 6-person group (5 friends, about 6.5 devices) | Tier A | Tier B adds |
|---|---|---|
| The message | 6.5 (any message costs this) | — |
| Answers | ≤ 6.5, to the sender's devices, usually fewer (the unread rule) | — |
| Zero alert | 0 (each phone scheduled its own) | — |
| Live Activity | 0 | 6.5 starts + 1 end + 2 channel calls |
| Nudge | ≤ 6.5, only if sent | — |

At 1,000 active users each starting 8 countdowns a month (generous): 8,000 countdowns, about
200,000 pushes, about 0.5 GB of egress: **under $0.10 a month**, well inside the $20 budget. CPU and
database load are noise next to message traffic. Android later would need FCM and has no Live
Activity; out of scope.

## 6. Tiers

### Tier A: surely possible, no new entitlement, fully end-to-end encrypted

Everything in §4 except a Live Activity on a phone that has not opened Plain since the countdown
arrived. The server learns nothing new. Live Activities: on the sender's phone at once; on a
friend's phone after they open Plain while it runs.

Status: **possible**. The one device check is P4 (a time-triggered local notification scheduled and cancelled from the NSE). If P4 fails, the zero alert is scheduled by the app instead, which then covers only phones where Plain ran after the countdown arrived; the bubble and the start notification are unaffected.

### Tier B: Live Activity from the start, by push

Gain: the countdown is on every friend's Lock Screen and Dynamic Island from the first second,
which is the owner's picture. Cost: the server and Apple learn "a countdown ending at T in this
chat" (§5.3), one new token per device, one route, one migration, and three unknowns (§9 P1 to
P3). Possible with caveats: push-to-start is documented (iOS 17.2+), but the Lock Screen
permission prompt and force-quit behaviour are only described in forums.

### Tier C: bold

| Idea | Verdict | Why, source |
|---|---|---|
| AlarmKit "Alarm Me" (a button on the countdown, on the recipient's own phone, while Plain is open) | **Possible with caveat** | The recipient chooses it, which is the use Apple describes; it rings through Silent and shows its own countdown Live Activity. Caveats: a permission prompt; Apple says it is "not a replacement for … time-sensitive notifications"; review risk if it looked like a friend setting an alarm on you. A friend setting an alarm on your phone: **not possible** (no background or remote scheduling is documented) and refused anyway ([ALARM]) |
| Apple Watch | **Possible, free** | Notifications and their buttons mirror; Live Activities show in the Smart Stack (watchOS 11+) ([LIVE]) |
| Mac menu bar, CarPlay, StandBy | **Possible, free** | iPhone Live Activities appear there (iOS 26 cycle; [LIVE], [HIGLA]). CarPlay disables buttons |
| Home Screen widget "next countdown" | **Possible, not worth it** | A widget reads the App Group, but a countdown lives minutes; the Live Activity is the right surface |
| Recurring "game night" | **Possible, refused** | A calendar's job; Plain would need a schedule screen and a server cron, against "fewest settings" |
| Calendar hand-off | **Possible, refused for v1** | Countdowns are minutes long; Calendar is for later in the week |
| Deep link to the game, Discord or a party | **Possible, already there** | Put the link in the message: it becomes a card and the countdown rides on it (`card` bodies accept `countdown`). The Live Activity opens the chat, not the link |
| "Who's on now" presence row | **Not possible without the server learning presence** | Presence is a fact about a person's online state at every moment; Plain's server deliberately knows nothing like that. "In" on a countdown is the honest, scoped version |
| Social countdowns breaking through Silent | **Not possible from a friend** | Only AlarmKit alarms the person sets themselves; Critical Alerts are for health and safety, by Apple's approval |

## 7. Risks

| Risk | Handling |
|---|---|
| App Review: Live Activities as "unsolicited messages" (4.5.3) | A friend's countdown is a time-bound event under 8 h that the person joined by being in the chat; the buttons and Can't end it; mute stops it. Tier B starts only for accepted, unmuted chats. Write this in the review notes (`docs/app-review-guide.md`) |
| App Review: notifications (4.5.4) | No marketing, no repeat; Time Sensitive only at zero |
| Notification fatigue | Two alerts per countdown, Out hears nothing more, one nudge by hand, caps in §4.5 |
| Missing filtering entitlement | Unsend cannot cancel a scheduled alert, so Undo Send is withheld on running countdowns; cancels travel as messages |
| Battery | A ticking label only while on screen (1 Hz); the Live Activity's timer is drawn by the system; no polling, no background refresh |
| A phone that never runs the NSE (alerts off for Plain, NSE killed) | No zero alert on that phone; the bubble still counts. Same class of loss as today's notifications |
| Cannot promise | A Live Activity on a friend's phone in tier A; in tier B, on a phone where Plain was force-quit, never opened, or Live Activities are off; that a zero alert rings on a phone in Silent mode (Time Sensitive is not a ringer override) |

## 8. Build plan (small, shippable)

| Step | Size | Ships |
|---|---|---|
| 1. Protocol: `countdown`, `answer`, `countdown_change` members; fixtures; recipient validation; old-build tests | S | Nothing visible |
| 2. Composer (hold Send, + menu, tray chip) and the bubble (ring, digits, zero state, settle) | M | **First useful slice with 3** |
| 3. Answers: capsules, faces row, Answers sheet; notification category with background buttons | M | **Slice 1 = steps 1–3**: friends see it, answer from the notification, see who is in |
| 4. The zero alert: NSE and app scheduling, Time Sensitive capability, the sound, +5 Min and Cancel | M | **Slice 2**: the nudge at zero |
| 5. Local Live Activity (sender at once, friends on open), widget-extension views, Nudge | M | Slice 3 |
| 6. Prototype for tier B (§9) | S | A decision |
| 7. Tier B: token, route, migration 0031, channel fan-out, privacy policy line, App Review notes | L | Slice 4, only if the prototype passes and the owner accepts §5.3 |
| 8. AlarmKit "Alarm Me" | S–M | Only if asked |

## 9. Unknowns and the prototype

| # | Unknown | Proof |
|---|---|---|
| P1 | Does a push-to-start activity appear on a phone where Plain was force-quit, or never started an activity? Does the Lock Screen "Allow" prompt appear, and what happens when ignored? | Test phone (iPhone 14 Pro, iOS 27.2), Plain Dev, sandbox APNs: register the token, then send a start push in four states (running, background, force-quit, after reboot). Record: did it show, did it alert, did the prompt show, did the app wake |
| P2 | Does the activity's view read the App Group, and is it rendered again at `staleDate` (so it can flip to "Now" and pick up a label written after the start)? | Same build: write the record 10 s after the start; set `staleDate` 60 s out; screenshot the Lock Screen at 0, 15, 65 s |
| P3 | Can a broadcast channel end an activity started with `input-push-channel` for a 2-person audience, and how long does it take? | Same build: start on 2 devices, end by one channel push, time it |
| P4 | Can the NSE schedule a time-triggered Time Sensitive local notification, and remove it on a later push? Does it fire in Silent mode (sound off, banner on) and under a Focus? | Test phone: two pushes 30 s apart (countdown, then cancel) and a 2-minute countdown left alone; check the pending list and the delivery |
| P5 | Is a scheduled local Time Sensitive alert delivered under Focus and in the Scheduled Summary as a remote one is? | Test phone with a Focus on |

**Recommended prototype (one evening, test phone only, never the Duo):** P4 first, since tier A's
zero alert rests on it, then P1 and P2, since tier B is worth building only if they pass. Measure:
appears yes/no per state, seconds from push to Lock Screen, whether the label fills in.

## 10. Decisions for the owner

| # | Decision | Recommendation |
|---|---|---|
| D1 | Attach to any message (his idea) or a separate card | **Attach.** One concept; old builds read it as text |
| D2 | Build tier B (server learns "a countdown ends at T in this chat") | **Prototype first**, then yes if P1 and P2 pass; ship tier A meanwhile |
| D3 | Time Sensitive at zero (a first for Plain, which today sends none) | **Yes**, zero only |
| D4 | Nudge by hand, once, after zero | **Yes**; no automatic reminders |
| D5 | Countdowns respect Mute | **Yes**, like everything but mentions |
| D6 | AlarmKit "Alarm Me" on the recipient's own phone | **Later**, only if friends ask |

## 11. Review history

REVIEW-HISTORY
