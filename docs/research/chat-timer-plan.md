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
("I'm on" + 10 min), not a new kind of card. Everyone sees the bubble count down and answers with
one tap (**In**, **Late**, **Can't**), from the notification or the bubble; answers show as faces
on the bubble. Every friend gets the message's one ordinary notification. **Answering In or Late is
"remind me"**: that phone then shows the countdown on its Lock Screen (once Plain has been open)
and rings once at zero with a Time Sensitive alert. People who don't answer get nothing automatic;
the sender can nudge them by hand with a mention. This is fully end-to-end encrypted and needs
**no server change** (tier A). A Live Activity on every friend's Lock Screen from the first second,
without them opening Plain, needs the server to start it, so the server and Apple's push service
learn "this chat has a countdown ending at T" (never the label or the answers) (tier B, only after
a device prototype). Nothing a friend sends can ring through Silent mode; AlarmKit could, but only
as the recipient's own choice (tier C).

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
| Lock Screen "Allow / Don't Allow" for push-started activities | Not in Apple's docs. Forums describe an inline prompt under an activity started by push while the app is in the background or closed, with a second "Always Allow" step; an ignored prompt stays "undecided" and reappears on later starts; a June 2026 report says such a card could not be ended. A suggested way around it: the person's first activity is started by the app in the foreground (tier A does that) | — | UNVERIFIED (threads [825419](https://developer.apple.com/forums/thread/825419), [800669](https://developer.apple.com/forums/thread/800669), [836077](https://developer.apple.com/forums/thread/836077)) |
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
| Review rules | HIG: "don't use push notifications alongside Live Activities for the same updates"; "Always end a Live Activity immediately when the task or event ends"; a dismissal "15 to 30 minutes is adequate" (read 2026-12-09). Guideline 4.5.3: "Do not use Apple Services to spam, phish, or send unsolicited messages to customers, including … Push Notifications, Live Activities". HIG: only for "tasks and events that have a defined beginning and end … don't exceed eight hours"; no ads or promotions; alert only for essential updates; let people turn them off in the app; end promptly (15 to 30 minutes' dismissal is typical) | | VERIFIED [ARG], [HIGLA] |

So **a friend's phone can show a countdown on its Lock Screen in three documented ways**: Plain is
open on that phone (it starts the activity, or schedules its start, itself); the person taps a
control that runs a `LiveActivityIntent` (a Live Activity's own button, a Control Center control,
a Shortcut; whether a notification button can run one is not documented); or a server push starts
it, whose fields Apple's push service and the server can read.

### 2.2 Notifications and AlarmKit

| Question | Answer | Min iOS | Status, source |
|---|---|---|---|
| Can the NSE schedule a local notification for later? | Yes: an Apple engineer: "The NSE will be launched for every notification, and you can create your local notifications in the extension", provided they have visible content; and "app state does not matter, as the extension will be launched in a separate process" (so it works after a force-quit). A time trigger from the NSE specifically: no first-party example | 10 | VERIFIED [F803102] (Oct 2025); the time trigger is device proof P4 |
| Can the NSE remove a pending local notification (a cancel)? | `removePendingNotificationRequests(withIdentifiers:)` is a normal center call; from the NSE not documented | 10 | UNVERIFIED (P4) |
| Must every push show something? | Yes without the filtering entitlement; the fallback is a passive row | | VERIFIED [FILTER] |
| What the NSE may change | `interruptionLevel`, `sound`, `threadIdentifier`, `relevanceScore`, `categoryIdentifier` exist on `UNMutableNotificationContent`; Plain's NSE already lowers levels and sets categories | 15 | VERIFIED (properties); honoured by the system in practice (Plain ships it) |
| NSE limits | About 30 s; 24 MB (Apple engineer, forum 807554); runs only for visible alert pushes with `mutable-content`, not when alerts are off for the app | | VERIFIED [NSE] |
| Time Sensitive | Breaks through Focus and the Scheduled Summary, **not** the Ring/Silent switch; the person can turn it off for the app (iOS offers that on the first one and now and then). For events "happening now or will happen within an hour", never marketing. A local notification can be Time Sensitive (`interruptionLevel = .timeSensitive`). Needs the Time Sensitive Notifications capability, no application to Apple | 15 | VERIFIED [TS], [HIGN], WWDC21 10091; the entitlement key's exact name UNVERIFIED |
| Critical alerts | Apple-approved, for health, safety and public agencies: not for this | | VERIFIED [HIGN] |
| Communication notifications | Already used by Plain: avatar, Focus breakthrough for allowed people. Combined with Time Sensitive: nothing documented | 15 | VERIFIED [COMM]; combination UNVERIFIED |
| Buttons that act without opening Plain | An action without `.foreground` launches the app in the background and calls `didReceive`; usable while locked (files with `.complete` protection unreadable). On Apple Watch the action runs on the iPhone | 10 | VERIFIED [ACTIONS]; time limit undocumented |
| Custom sound | `aiff`, `wav` or `caf`, under 30 s, from the app bundle or `Library/Sounds` (Apple lists shared group containers too; Plain bundles its sound, so it does not matter) | 10 | VERIFIED [SOUND] |
| Reduce Interruptions Focus | Shows only what seems urgent, so it may hold back the normal "sent" notification; the Time Sensitive zero alert is the one that should get through | 18 | Apple support page; behaviour with Time Sensitive UNVERIFIED |
| AlarmKit | Alarms and countdown timers with system UI that break through Silent and every Focus; asks permission (`NSAlarmKitUsageDescription`); a countdown presentation **requires a Live Activity in a widget extension**. Apple: "a great fit for countdowns with a specific interval, like a cooking timer … not a replacement for … critical alerts or time-sensitive notifications". Scheduling from the background or the NSE: undocumented (an unanswered forum question, thread 858914). App Review Guidelines (2026-10-16) do not mention it | 26 | VERIFIED [ALARM]; background UNVERIFIED |
| App Review 4.5.4 | "Push Notifications must not be required for the app to function, and should not be used to send sensitive personal or confidential information. … should not be used for promotions or direct marketing … unless customers have explicitly opted in" | | VERIFIED [ARG] |

So **the zero alert needs no server**: the phone schedules its own local alert for the end time,
from the app (which a notification button launches in the background). Plain schedules it only
when the person asked (In or Late), so Time Sensitive answers a request rather than imposing one;
the NSE only removes an alert the app already set, when the countdown is called off. And **nothing a friend sends can ring
through Silent mode**: Time Sensitive passes Focus, not the switch; AlarmKit does, but Apple scopes
it to alarms and timers a person sets for themselves, and documents no way to schedule one from
the background.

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
for the people who asked for it, and "+5 min" as the sender's snooze. At most two alerts per
person per countdown (the message, and the reminder they chose), unless a person sends a nudge by
hand.

## 4. The experience (recommended)

### 4.1 One concept: a countdown attached to a message

The owner's idea, kept as he said it, and preferred over a separate card: there is no new object
to learn. **The message is the label** ("I'm on", "Rocket League at 9", "Get on"); the countdown is
its deadline. A standalone card would be a second concept with its own label field; with nothing
typed, the attached form already covers it ("On in 20 min" is filled in, below).

**Attaching it (one gesture, two ways in).**
- **Hold Send** (the fast way, while the field has text): a menu of presets, `5 min`, `10 min`,
  `20 min`, `30 min`, `1 hour` (`FixedChoices.messagesCountdownPresets`). A pick sends at once. No
  custom time, no date picker: game nights are minutes away, and a Live Activity cannot outlive
  8 hours. Nothing holds Send today, so the gesture is free.
- **+ menu → Countdown** (the discoverable way; gestures are never the only way, ui-reference):
  the same presets; the pick sits in the tray as a chip (`timer` glyph, "20 min", ×), and Send shows
  even with an empty field. Sent empty, the text is "On in 20 min" (sender's language), so every
  phone, old builds included, reads a real sentence.
- Not offered in a request, a read-only chat, while editing, or on photos and files (a countdown is
  about a moment, and a caption is not where people look). A link in the text is fine: the message
  becomes a card and carries the countdown (the Discord or party link case).

**The bubble.** The text as usual; under it, inside the bubble, a thin ring and the time left in
monospaced digits ("18:42"; "1:05:00" above an hour), ticking once a second while on screen.
Under the bubble, the **answers row**: faces of who answered, In first, then Late (a small clock on
the face), then Can't (dimmed). For a friend who has not answered, while it runs, three small
capsules sit in that row instead: **In**, **Late**, **Can't**. A tap answers; the capsules fold
into their face (`Motion.content`). A tap on the row opens "Answers" (names by answer; change your
own there). While it runs, a double tap on the bubble offers In, Late and Can't instead of the
emoji reactions, so a stray 😂 never wipes an answer (one reaction per person per message).

**At zero.** The ring closes, the digits cross-fade to **"Now"**, and the bubble pulses once
(`Motion.pulseScale`; Reduce Motion: the cross-fade alone). After 15 minutes
(`FixedChoices.messagesCountdownSettle`) it settles to a quiet record under the text: "Ended
9:20 PM · Ana, Leo in". The history never jumps.

**The sender's menu on the bubble** (the message menu): while it runs, **+5 Min** (up to 3 times)
and **Cancel Countdown**; from zero until it settles, **Nudge**, which puts "@Sam @Kai " (everyone
who answered Late or nothing) into the composer for the sender to finish and send. The sender's
own reminder at zero carries the same as a button: "Now · Ana, Leo in", **Nudge**, which opens
the chat with the mentions filled in from the answers Plain has just read (never sent by itself, so
stale counts never ping someone who already answered). Undo Send stays as for any message.

### 4.2 What each phone does

| Moment | Tier A (no server change) | Adds in tier B |
|---|---|---|
| Sent | The message's ordinary notification, under today's rules (sound gates, mute): "Abe: I'm on", subtitle "10 min", buttons **I'm In**, **Late**, **Can't**, which answer without opening Plain. The sender's own phone starts its Live Activity and schedules its own reminder | A Live Activity starts on every eligible friend's Lock Screen and Dynamic Island, with In / Late / Can't on it. Its start is the alert (it lights the screen; sound: P1); the message's row arrives passive beside it |
| A friend answers In or Late | Plain (launched in the background by the button, or open) sends the answer and **schedules this phone's reminder for zero**. If Plain is open, the Live Activity starts now; after a button tap, it starts the next time Plain opens before zero | The activity is already there; Can't ends it |
| A friend answers Can't, or nothing | No reminder, no Live Activity. Can't removes both if an earlier In set them | Can't ends the activity on that phone; no answer leaves it to count down and end |
| Answers arrive at the sender | Faces update when Plain runs; at most one quiet, silent row ("Ana: 👍") as reactions do today | — |
| +5 Min, Cancel, Undo Send | A small line in the chat ("Abe added 5 min", "Abe cancelled the countdown"); a phone holding a reminder drops it at Cancel even while Plain sleeps (best effort, §5.2); +5 Min and Undo Send move or drop it when Plain next runs, so a sleeping phone may ring up to 15 min early or for an unsent countdown | One push moves or ends the activity (best effort, §5.3) |
| Zero | **One reminder**, on the phones of people who answered In or Late: "Abe: I'm on", "Now", Time Sensitive, short distinct sound; on the sender's, "Now · Ana, Leo in" with **Nudge**. Shown even while Plain is open (§5.2). The bubble flips to "Now"; the Live Activity reads 0:00, or "Now" if iOS redraws it at its stale date (P2) | Same |
| After | The bubble settles; the app ends its Live Activity when it next runs (if it never does, iOS removes it after 8 h on the Dynamic Island, 12 h on the Lock Screen) | The server sends the end 15 min after zero |

At most two alerts reach a person per countdown (tier B too), the start and the reminder they asked for,
plus a quiet row (no sound, no banner) for each +5 Min or Cancel, and a nudge if the sender sends
one. Old builds show changes as ordinary messages, with sound per today's gates.
In tier B the activity's start takes the message's place as the first alert.

### 4.3 "Playful, a bit annoying": where the line is

| Owner's wish | Verdict | How |
|---|---|---|
| Attach a timer to any message ("I'm on" + 10 min) | **Possible exactly as said** | §4.1 |
| A notification on every member's phone | **Possible exactly as said** | It is the message's ordinary notification, with answer buttons; mute silences it as it silences any message (a mention of you in a muted group still alerts, as today) |
| A Live Activity on every friend's phone | **Trade-off** | Tier A: on the phones of people who answered In or Late, once Plain has been open. Tier B: on everyone's from the start, but the server and Apple learn the end time |
| A nudge at zero that is hard to miss | **Possible, for those who asked** | Time Sensitive reminder (breaks Focus and the Scheduled Summary unless the person turned that off for Plain) plus a short custom sound. Sending it to people who never asked would be the sender deciding what is urgent for them, which the HIG and guideline 4.5.3 warn against |
| Escalating automatic reminders ("Abe is waiting, 3 min") | **Refused** | HIG: "Avoid sending multiple notifications for the same thing, even if someone hasn't responded"; repeated automatic pushes are the spam 4.5.3 names |
| A poke from the sender | **Possible, by hand** | **Nudge** fills the composer with mentions of who is Late or silent; the existing mention rules and caps (3 a minute per sender per chat; 10 an hour with the group-mentions lane) decide who is alerted. A person chose to be annoying, in words everyone in the chat sees |
| Breaking through Silent mode like an alarm | **Not from a friend** | Time Sensitive does not pass the Ring/Silent switch. Only AlarmKit does, for alarms the person sets themselves (tier C) |
| Haptics and motion | **Possible, small** | One pulse at zero; nothing ticks or loops for decoration (ui-motion) |
| One tap for the recipient to make it stop | **Possible** | **Can't** (notification, bubble, activity); swiping the activity away; Mute on the chat (a nudge that mentions you still alerts in a muted group, as any mention does today) |

### 4.4 Rules for the edge cases

| Case | Rule |
|---|---|
| Several at once | One running countdown per sender per chat: a newer one from the same sender replaces theirs ("Replaced"); a sleeping phone drops the old reminder only if the new message's push reaches its NSE. Another member's countdown never ends yours |
| Who may change it | Only its sender: +5 Min (3 at most), Cancel (any number of times, idempotent), Undo Send |
| Muted chat | No notification, as for any message (mentions of you in a muted group excepted, as today). An answer In given in the bubble still sets a reminder: the person asked for it. But a muted chat's change messages push nothing, so a cancel cannot reach that reminder on a sleeping phone: it rings unless Plain ran first. Muting later removes this phone's reminders for that chat when Plain next runs |
| Focus | The message's notification follows today's communication rules; only the requested reminder is Time Sensitive |
| Blocked person, request, left group | Nothing reaches the person (server rule); a request's message shows as text after Accept, ended or not. Blocking or leaving removes this phone's reminders and activity for that chat when Plain runs |
| Hidden message (Hide), Show Previews | The Live Activity sits on the Lock Screen while the phone is locked, where iOS does not apply the notification preview setting to it. So it shows the label and the name only when Show Previews is Always; at When Unlocked (iOS's default) or Never it shows "Countdown" and the time (whether `privacySensitive()` could redact it only while locked: P2). A hidden message's reminder and activity never show the label. A Hide or an edit after the start updates the reminder and the activity |
| Live Activities off for Plain | Everything else works; Plain never asks to turn them on |
| Locked phone | The buttons answer without unlocking, as Reply does today (`options: []`): someone holding a locked phone could answer for its owner. The same trade Reply already makes; `.authenticationRequired` is the alternative (owner decision D7) |
| The sender's own phone | Always eligible for its own countdown (its own mute does not apply). Its activity starts at the tap with the phone's clock and moves to the server's time when the send is answered; it has no answer buttons, only the faces count |
| Arrives late (offline phone) | Shows the time left; arrives after zero: "Ended", nothing scheduled |
| Clocks | The message carries a duration, not a time. The end is the server's accept time of the message (`at` on its queue row, which the sender also gets in the send's answer) plus the duration, so a sender's wrong clock cannot shorten or stretch it. Each phone counts against its own clock. A message that arrives after its end shows "Ended" |
| Several devices of one person | The reminder is set on the device that answered; another device sets it only after Plain runs there and reads the answer's `self` copy (which no push carries). So Can't on the iPhone may not silence an iPad that answered In earlier: rare, accepted |
| Apple Watch | Notifications and their buttons mirror (the button runs on the iPhone); a Live Activity shows in the Smart Stack (watchOS 11+), with no Watch app |
| VoiceOver | The bubble reads "Countdown, 18 minutes left", updated by the minute; the answers row is one element with its names |
| Reduce Motion | The ring steps by the minute; no pulse; cross-fades only |
| Larger text | Digits scale; the answers row wraps before it truncates |

### 4.5 Limits (`FixedChoices`, each with a reason)

| Limit | Value | Enforced by |
|---|---|---|
| Countdowns per sender per chat | 4 an hour | Sender's app; recipients' apps ignore the countdown part beyond it (every accepted message with a valid countdown counts, cancelled, replaced or unsent too, in `seq` order, so every phone agrees) and show the text |
| +5 Min | 3 per countdown | Both |
| Cancel | unlimited, idempotent | — |
| Reminders | Only for countdowns the person answered In or Late; one per countdown (fixed identifier) | Recipient's phone |
| Live Activity starts (tier B) | §5.3 | Server |

Since reminders and Lock Screen countdowns are opt-in, a spamming member costs others only
ordinary message notifications, already bounded by the sound gates (one sound per 2 min in a DM,
10 min in a group) and the 30-a-minute message limit; Mute, Leave and Block remain. No new switch.

## 5. Protocol and server

### 5.1 Tier A: optional members, no new kind

- **Identity.** A countdown is named by its message: (conversation id, sender account, client id),
  since client ids are unique only per sender. Local identifiers (reminders, activities) use
  `countdownKey` = base64url(SHA-256(`label("plain.countdown.v1")` ‖ conversation id ‖ sender
  account ‖ client id)[0:16]), each id its fixed 16 bytes, so the input has one reading.
- **`text` and `card` bodies** gain optional `countdown`: `{"duration_s": n}`, `60 ≤ n ≤ 14,400`
  (`FixedChoices.messagesCountdownMax`, 4 h; presets 300 to 3,600; with three extensions and the
  15-minute settle a countdown still ends well inside a Live Activity's 8 h); otherwise the member is ignored
  and the message is plain text. The end is the row's server time `at` plus `n` (§4.4, Clocks).
  The label is the text (a card's `text`, else its `title`, else "Countdown"). The NSE checks the
  same bounds before it shows the buttons. An edit changes the label, never the
  countdown. Older builds ignore unknown members (protocol §9), so
  **an old build shows "I'm on" and gets the ordinary notification**; it does not learn the
  deadline (accepted: the composer's empty-field text names it, "On in 20 min").
- **Changes** (`+5 Min`, Cancel) are **messages**, not edits: an edit is `control` with `notify
  none` and never wakes a phone, so a phone holding a reminder could not hear it. A `text` body
  ("+5 min", "Cancelled the countdown"), sent as a **reply** to the countdown message (so old builds
  show what it is about), with `countdown_change`: `{"target": client id, "add_s": 300}` or
  `{"target": client id, "cancel": true}`; both keys, or neither, or any `mentions`, or a reply
  header that does not name the target, and it is a plain message. Valid only from the
  target's sender account, in the same conversation, on a message with a valid countdown, and only
  while it runs (the change's server time before the current end). Applied in `seq` order by the
  app: a cancel is terminal (a tombstone; a change that arrives before its target waits for it);
  each extension adds exactly 300 s, at most three. New builds draw it as a centered line, and
  their NSE shows its notification passive and silent (it may lower, never raise); that quiet row
  still reaches everyone unmuted, Can't included, and counts in the badge until read: the price
  of not having the filtering entitlement. Old builds show the words with a normal notification.
- **Answers are reactions**, keeping every reaction rule (coverage, `target_author`, the `self`
  copy, `seq` order, one reaction per person per message: storage D3). The `reaction` body gains
  optional `answer`: `in`, `late` or `out`, valid only with its fixed emoji (`in` 👍, `late` ⏳,
  `out` 👎) and only on a message that carries a valid countdown; anything else is a plain reaction.
  A person's answer is their current reaction on that message: a newer plain reaction (❤️, from
  an old build or after the countdown settled) or a removal (`remove: true`) means no answer, which
  removes their reminder. Old builds show the emoji; an old build's plain 👍 is not an answer.
- **Unsend** stays as it is. A phone that holds a reminder removes it when the app processes the
  unsend; without the filtering entitlement the unsend reaches no NSE (wire §13), so a phone whose
  Plain does not run before zero still rings, with the unsent label. Accepted and stated here;
  fixed when the entitlement arrives.
- **Nudge** is an ordinary `text` message whose text holds the real mentions ("👋 @ana @leo"), so
  the protocol's `ping` rule (the text must spell the handle, or, with the group-mentions lane, a
  mention range) holds. Everyone in the chat gets it as a message; only the mentioned are pinged,
  under the existing caps (3 a minute per sender per chat on dev; the group-mentions lane adds 10 an
  hour), and in a muted group too, as any mention. A modified client can send it any time, as any
  mention today.
- **The server sees nothing new**: a countdown is a message of the usual size bucket, an answer a
  reaction (whose `quiet` value to the author it already sees today), a change a message, a nudge
  a mention. It cannot tell a countdown from any other message.

### 5.2 The phone

One eligibility rule for every path (`CountdownEligibility`, Messages engine): a reminder or an
activity exists on a phone only while the countdown is valid and running, the person's own answer
is In or Late (the sender: always), the chat is accepted, not muted (unless the answer was given
after the mute), not left or deleted, and the sender not blocked. The app re-evaluates it at every
change it processes (answers, changes, unsend, mute, block, leave, Hide, sign-out), and at every
launch.

- **App.** Schedules the reminder (a time trigger at the end, identifier
  `countdown.<countdownKey>`, so setting it twice replaces it; its sound is a short `caf` in the app
  bundle), starts and ends the Live Activity (start only in the foreground; update and end from
  the background when it runs), and draws the bubble. A notification button launches it in the
  background through the same path as Reply today (`replyFromNotification`, usable while locked
  exactly as far as Reply is): it reads its queue through the countdown's row first (Reply already
  waits up to `replyWait` for the engine), so the end comes from the row's `at`. If the row cannot be read in that time
  (offline), the answer is queued and the reminder waits until the app processes the row; if that
  happens after zero, there is no reminder. Never a reminder at a guessed time. It
  cannot start a Live Activity there (`visibility` error), so that waits for the next foreground.
  The app records each countdown's reminder as fired once its time passes and never schedules it
  again, whatever arrives later.
- **The reminder row** (an amendment to notifications spec §5, which allows only the Messages and
  Mentions rows): identifier `countdown.<countdownKey>`, the chat's `thread-id`, not counted in the
  badge, no `s`. It is removed at Cancel, at Can't, when the chat is opened after it fired, and at
  settle; its In / Late / Can't buttons on a fired or ended countdown do nothing but open the chat.
- **While Plain is open.** Today `willPresent` shows nothing while Plain is active
  (notifications spec §5, "Presentation override"). Plain is a browser, so people are often in it
  on a page: the reminder is the one exception, presented with `[.banner, .list, .sound]` unless its
  own chat is on screen, where the bubble's "Now" says it.
- **NSE.** Display only, as today: category `countdown` (the buttons) and the subtitle on a
  countdown message; on a change message, passive and silent. It keeps no state and writes none of
  Plain's data. One addition, **remove-only**: on a cancel, or on a newer countdown from the same
  sender in the same chat, it removes the pending reminder for that countdown if one exists (the
  notification center's state, not Plain's; the app writes each reminder's chat and sender into its
  `userInfo`, and the NSE removes only when the decrypted cancel or countdown comes from that
  sender in that chat), so a sleeping phone does not ring for something
  called off. It never adds, moves or re-arms a reminder, so no ordering of pushes, replays or
  races can bring one back; only the app creates reminders. An extension seen only by the NSE
  changes nothing: that reminder rings at the old time, up to 15 minutes early, unless Plain runs
  first and moves it. Best effort (device proof P4): a cancel can miss the NSE (alerts off, the
  NSE killed, or APNs keeping only the newest of several pushes for an offline phone), and then
  the old reminder rings.
- **Widget extension** (`PlainWidgets`) gains the `ActivityConfiguration`: Lock Screen (label,
  sender, ring, time left), Dynamic Island compact (ring and "12:04"), minimal (ring), expanded
  (label, time, In / Late / Can't). Its buttons are `LiveActivityIntent`s, which "the system
  launches your app process without opening the app" to perform [INTENT]: they queue the answer
  and set or remove the reminder. Like `OpenPlainIntent` today, the intent types are compiled into
  the app target too, since the app's process performs them. The label and name enter the activity
  only through the app's own start or update, never through a push. The widget extension links
  only `PlainShared` and `DesignSystem`, as today.
- Signposts: `messages.countdown.attach`, `.send`, `.answer`, `.extend`, `.cancel`, `.nudge`,
  `.reminder`, `.activityStart`, `.activityEnd`.

### 5.3 Tier B: remote-started Live Activity

- **New token.** `PUT /v1/devices/me/push` gains optional `activity_token` (the push-to-start
  token, hex), sent whenever `pushToStartTokenUpdates` yields: absent keeps the stored one (old
  builds, plain token refreshes), `null` clears it (Live Activities off), a string sets it. An APNs
  410 on a Live Activity push clears only `activity_token`. Every device with Plain's new build
  registers one, whether or not it ever starts a countdown.
  Migration `0031_activity_tokens.sql` (after dev's 0029 and `report-alerts`' 0030; renumber at
  merge): `devices.activity_token`, `activity_token_at`, and a `countdowns` table (id, conversation,
  sender account, ends_at, channel id, state, expires).
- **Capability.** Broadcast push notifications are enabled for the App ID on
  developer.apple.com (not in Xcode); channels are managed on `api-manage-broadcast.push.apple.com`
  (sandbox: `…sandbox…`) with the same provider token [CHAN].
- **The start rides on the message.** `POST /v1/bundles` gains optional `countdown`
  `{"key", "duration_s"}` beside the sealed envelopes, where `key` is the countdown's
  `countdownKey` (§5.1: a hash of conversation, sender account and client id; the server checks it
  against the bundle's own, so no one can name another person's message), so the server learns it in the
  same request that delivers the message, sets the end from that row's `at` like the phones, and
  needs no window to bind the two. One more effect: for devices that will get the activity, the
  message's own push goes **passive** (list only, no sound), so the activity's start is the one
  alert, as the HIG asks ("don't use push notifications alongside Live Activities for the same
  updates"); devices without an activity token get the message's push as today. Routes for the
  rest: `PATCH /v1/conversations/{id}/countdowns/{key}` `{"add_s": 300}` (3 at
  most) and `DELETE …` from the creating account only, while it runs. A new start by the same
  sender in the same chat ends the previous one. Order is the conversation's `seq`, as on the
  phones: a countdown replaced, cancelled or past its end is terminal, and a late PATCH or DELETE
  for it gets 410 `gone` and sends nothing. Idempotency keys as everywhere. **What it cannot
  check**: that the message really carries a countdown or the same duration; a modified client can
  attach an activity to any message it sends, inside the quotas, and the recipients can see that
  message, its sender, and Can't, Mute and Block. If a phone's activity does not appear (Live
  Activities turned off since its token was sent, the Lock Screen prompt refused: P1), that phone
  got only a passive row for the message: the cost of the one-alert rule, and a reason P1 gates
  tier B.
- **Server checks**, atomic with the insert: the bundle is class `message` with `notify` `normal`
  or `ping` (never a reaction); one countdown per bundle; `60 ≤ duration_s ≤ 14,400`; `add_s` is
  300, at most 3, only while running; a repeated DELETE is a no-op that sends nothing; no channel
  when no recipient device has a token. Quotas: 4 starts an hour per sender per conversation, 12 a
  day per sender, at most 2 running at once per sender; a recipient device gets at most 6 starts
  an hour (the rest skipped); and a breaker that stops new channels above 8,000 live ones, far
  below Apple's 10,000 per environment. Undo Send of a countdown also sends its DELETE.
- **Fan-out.** Every device the bundle itself was addressed to (so never someone it excluded or
  who joined after) whose account would get a push for a `normal` message now (accepted, not
  muted, not blocked), except every device of the sender's account, with an `activity_token`. The server
  creates one broadcast channel for the countdown with `message-storage-policy` 1 (the most recent
  message kept for offline devices, up to 8 h; [CHAN]), sends each device a push-to-start with
  `input-push-channel` and `apns-expiration` at the end (so an offline phone never starts one that
  is over), sends PATCH and DELETE and the end (15 minutes after zero, with a
  `dismissal-date` of now) on the channel with `apns-channel-id` (no `alert` on any of these), each with `apns-expiration` at the start + 8 h (required
  for broadcasts; 0 would store nothing; 8 h is the activity's own longest life), from a job
  retried until then, and deletes the channel after that. Apple says
  deleting a channel may still deliver what it stored, not that it will: an offline phone's end is
  best effort (P3). A job sweeps rows past their
  `expires` (the start + 8 h) so a crash never leaves a channel
  behind, far inside Apple's 10,000-channel limit. Payload: `attributes`
  `{"c": key}`, `content-state` `{"e": ends_at}`, `stale-date` = ends_at, `alert` with
  `loc-key` "COUNTDOWN" (a word in the app's strings, "Countdown") and no `sound` key, priority 10.
  Whether that start alert is then silent: UNVERIFIED (P1).
- **One truth.** The encrypted messages are the truth; the server's copy follows them. The sender's
  outbox makes each PATCH or DELETE after the matching change message is accepted, with its own idempotency key and
  retries; a phone that sees the activity and the bubble disagree trusts the bubble and corrects
  the activity when Plain runs. The activity's `c` is the `countdownKey`, which each phone
  recomputes from the message it opened (conversation, sender account, client id), so an activity
  binds to exactly one message and the label cache is keyed by it.
- **The label arrives on the phone, not through the push.** After a push start the system "wakes
  up your app, and grants it background runtime" [PUSH]: Plain reads its queue, opens the message
  whose `countdownKey` equals the activity's `c`, and updates the activity
  locally with the label, the name and the person's answer buttons, after running the same
  eligibility rule (§5.2); a key that matches no valid countdown it can open ends the activity at
  once. Where both a local and a pushed activity exist, it keeps the pushed one, which the channel
  can still end. A later remote update (+5 Min)
  replaces the whole content state with `{"e"}` and drops the label, so the label must live where a
  push cannot erase it: the app also writes it to an App Group record keyed by `countdownKey` that
  the view reads (whether the view may read it: UNVERIFIED, P2); without that, the label shows only
  until the first remote change. If Plain was force-quit (forum reports: no wake) the activity shows
  "Countdown" and the time until Plain next runs. If
  Plain had already started its own activity for that countdown, it ends the duplicate.
- **Why a channel and not per-device update tokens.** An update token reaches the server only if
  the system wakes Plain after the start; reportedly it does not after a force-quit, and that
  activity could then never be moved or ended. A channel needs no wake, and storage policy 1
  covers phones that were offline. The cost: one channel's updates go to all its devices, so a
  member who blocks the sender, mutes or leaves after the start keeps the countdown (with its label,
  if Plain added one) until Plain runs there (then the app ends it) or the end push. Apple aims channels at large
  audiences; for 2 to 32 people it works but is off the intended path (P3).
- **What the server learns** (new): who started a countdown in which chat, which message it is
  (the countdown rides on its bundle), its duration and end, each change and cancel, and which devices have
  Live Activities on. Knowing which message is a countdown, it can also read meaning into what it
  already sees today: who reacted to that message during the countdown (that someone answered, not
  what), and whom a later mention pinged. **Apple's push service** sees the end time and the countdown's key (a
  random-looking hash) in the clear and, through the shared channel, which devices got the same countdown: the
  chat's membership among Plain users with Live Activities on. **Never** the label, any name, or
  which answer anyone gave.
- **Privacy policy sentence:** "So that a countdown can appear on your friends' Lock Screens,
  Plain keeps a Live Activity token for your phone, and when you start one, Plain's server learns
  which message it is, when it ends and when you change it; Apple's push service learns its end,
  its changes and which phones show it. They never learn what the countdown says or what anyone
  answered."
- **Retention.** A `countdowns` row is deleted with its channel, 8 h after the start, and at once
  (with a DELETE on its channel) when its sender's account is deleted; activity tokens go with the device's push token (sign-out, revocation, Delete Account).
- **Presentations per person** in tier B: the activity's start (lights the screen; the message's
  row arrives passive beside it) and the reminder if they asked: two alerts, as in tier A.

### 5.4 Old builds

| Build | Sees | Gets |
|---|---|---|
| Before countdowns | "I'm on" as text; answers as 👍 ⏳ 👎 reactions; "+5 min" and "Cancelled the countdown" as text, with a normal notification; a nudge as a mention | The ordinary notifications. No reminder, no Live Activity (no token registered, so tier B sends it nothing) |
| With countdowns | Everything | Everything |

### 5.5 Pushes and money

APNs has no published price (none found in Apple's docs); Railway bills egress at $0.05 / GB and
CPU at $20 / vCPU-month ([Railway pricing](https://docs.railway.com/reference/pricing/plans), read
2026-12-09).

| Per countdown, 6-person group (5 friends, about 6.5 devices) | Tier A | Tier B adds |
|---|---|---|
| The message | 6.5 (any message costs this) | — |
| Answers | ≤ 6.5, to the sender's devices, usually fewer (the unread rule) | — |
| Reminder | 0 (each phone scheduled its own) | — |
| Changes, nudge | 6.5 each, only if sent | 1 channel push each |
| Live Activity | 0 | 6.5 starts, 1 end, 2 channel calls |

At 1,000 active users each starting 8 countdowns a month (generous): 8,000 countdowns, about
200,000 pushes, about 0.5 GB of egress: **under $0.10 a month**, well inside the $20 budget. CPU and
database load are noise next to message traffic. Android later would need FCM and has no Live
Activity; out of scope.

## 6. Tiers

### Tier A: surely possible, no new entitlement, fully end-to-end encrypted

Everything in §4 and §5.1 to §5.2. The server learns nothing new. Live Activities: on the
sender's phone at once; on a friend's phone once they answered In or Late and Plain has been in
the foreground (the bubble's capsules do both at once). The reminder: on every phone that answered
In or Late. Status: **possible**. Best-effort parts, stated: a change or unsend may not reach a
phone whose Plain does not run (the old reminder rings), and an activity the app cannot end
lingers until iOS removes it.

### Tier B: Live Activity from the start, by push

Gain: the countdown is on every eligible friend's Lock Screen and Dynamic Island from the first
second, with In / Late / Can't on it: the owner's picture. Cost: the server and Apple learn
"a countdown ending at T in this chat, shown on these phones" (§5.3); one new token per device,
three routes, one migration, a channel per countdown; one extra screen lighting per person; and
guideline 4.5.3 exposure ("unsolicited … Live Activities"), answered by: only accepted, unmuted
chats, quotas, and Can't on the card. Status: **possible with caveats**; the Lock Screen
permission prompt, force-quit behaviour and channel ends are known only from forums (P1 to P3).

### Tier C: bold

| Idea | Verdict | Why, source |
|---|---|---|
| AlarmKit "Alarm Me" (on the countdown, on the recipient's own phone, while Plain is open) | **Possible with caveat** | The recipient chooses it, the use Apple describes; it rings through Silent and shows its own countdown Live Activity. Caveats: a permission prompt; Apple says it is "not a replacement for … time-sensitive notifications"; scheduling it from the background is undocumented, so a notification button could not set it ([ALARM]). A friend setting an alarm on your phone: **refused** (no documented way, and it would be the spam 4.5.3 names) |
| Apple Watch | **Possible, free** | Notifications and their buttons mirror; Live Activities show in the Smart Stack (watchOS 11+) ([LIVE]) |
| Mac menu bar, CarPlay, StandBy | **Possible, free** | iPhone Live Activities appear there (iOS 26 cycle; [LIVE], [HIGLA]). CarPlay disables buttons |
| Home Screen widget "next countdown" | **Possible, not worth it** | A countdown lives minutes; the Live Activity is the right surface |
| Recurring "game night" | **Possible, refused** | A calendar's job; Plain would need a schedule screen and a server job, against "fewest settings" |
| Calendar hand-off | **Possible, refused for v1** | Countdowns are minutes long |
| Deep link to the game, Discord or a party | **Possible, already there** | Put the link in the message: it becomes a card and carries the countdown. The activity opens the chat, not the link |
| "Who's on now" presence row | **Not possible without the server learning presence** | Presence is a person's online state at every moment; Plain's server deliberately knows nothing like that. "In" on a countdown is the honest, scoped version |
| Social countdowns breaking through Silent | **Not possible from a friend** | Only AlarmKit alarms the person sets themselves; Critical Alerts are for health and safety, by Apple's approval ([HIGN]) |

## 7. Risks

| Risk | Handling |
|---|---|
| A Live Activity that cannot be ended | Tier A: the app ends it when it next runs; else iOS removes it after 8 h (Dynamic Island) and 12 h (Lock Screen), showing 0:00 or "Now". Tier B: the channel's end, kept for offline phones |
| App Review 4.5.3 (spam via pushes and Live Activities) | Tier A sends nothing beyond ordinary messages; reminders and Lock Screen countdowns are opt-in. Tier B: accepted, unmuted chats only, quotas, Can't on the card; written in the review notes (`docs/app-review-guide.md`) |
| App Review 4.5.4 | No marketing, no repeats; Time Sensitive only for the reminder the person asked for |
| Notification fatigue | At most two alerts per person per countdown (three presentations in tier B, one silent); no automatic nudges |
| Missing filtering entitlement | Unsend and changes reach a sleeping phone only through the NSE's best-effort reminder replacement; an unsend reaches no NSE. Stated in §5.1 and §5.2 |
| Battery | A ticking label only while on screen (1 Hz); the Live Activity's timer is drawn by the system; no polling, no background refresh |
| Alerts off for Plain, or the NSE killed | Changes may not reach that phone's reminder; the bubble is still right |
| Cannot promise | A Live Activity on a friend's phone before they answer (tier A); in tier B, on a phone where Plain was force-quit (no label), never opened (no token), or Live Activities are off; a reminder ringing in Silent mode (Time Sensitive is not a ringer override); that a change or unsend silences every phone |

## 8. Build plan (small, shippable)

| Step | Size | Ships |
|---|---|---|
| 1. Protocol: `countdown`, `countdown_change`, `answer`; `countdownKey`; fixtures; recipient validation; old-build tests; `messages-protocol.md` §9 updated | S | Nothing visible |
| 2. Composer (hold Send, + menu, tray chip) and the bubble (ring, digits, zero, settle) | M | — |
| 3. Answers: capsules, faces row, Answers sheet; the `countdown` notification category with background buttons | M | **Slice 1 = steps 1–3**: friends see it, answer from the notification, everyone sees who is in |
| 4. Reminders (with `messages-notifications.md` §5's reminder row and presentation exception): `CountdownEligibility`, scheduling and reconciliation in the app, the NSE's remove-only cancel, the Time Sensitive capability, the sound; +5 Min, Cancel, Nudge | M | **Slice 2**: the ring at zero for those who said In |
| 5. Local Live Activity: widget-extension views and intents; start on answer and on open | M | **Slice 3**: the countdown on the Lock Screen |
| 6. Prototype for tier B (§9) | S | A decision |
| 7. Tier B: token, routes, migration 0031, channels, `messages-api.md` (§4, §5, §13, §15), `messages-account-data.md`, privacy policy line, App Review notes | L | Slice 4, only if the prototype passes and the owner accepts §5.3 |
| 8. AlarmKit "Alarm Me" | S–M | Only if asked |

## 9. Unknowns and the prototype

| # | Unknown | Proof |
|---|---|---|
| P1 | Does a push-to-start activity appear on a phone where Plain was force-quit, or never started an activity? Does the Lock Screen "Allow" prompt appear (and after a first local activity?), what happens when it is ignored, and is a start alert with no `sound` silent? | Test phone (iPhone 14 Pro, iOS 27.2), Plain Dev, sandbox APNs: register the token, send a start in four states (running, background, force-quit, after reboot), before and after a first local activity. Record: shown, alert, sound, prompt, app woken, seconds to appear |
| P2 | After a push start, does the woken app manage to open the message and update the activity with its label within its background time? Does the system re-render at `staleDate` so the view can say "Now"? May the view read an App Group record, and does a label survive a remote update that way? | Same build: push the message, then the start 3 s later; screenshot the Lock Screen at 0, 5, 30 s and past the stale date |
| P3 | Does a channel with storage policy 1 end an activity on a phone that was offline at the end and comes back? Does deleting a channel end its activities? | Two phones, one in Airplane Mode across the end |
| P4 | From the NSE: remove a pending local notification by identifier; does a Time Sensitive local notification fire under a Focus and in Silent mode (banner, no sound)? Does the Time Sensitive switch appear after an update that adds the capability, not only after a fresh install (a 2021 forum report says otherwise, [thread 691183](https://developer.apple.com/forums/thread/691183))? | Test phone: schedule from the app, then push a cancel; check the pending list and the delivery |

| P5 | The rest marked UNVERIFIED in §2, each in scope: a notification button running a `LiveActivityIntent` (not relied on); a Time Sensitive and communication notification together (the reminder is not a communication notification); Reduce Interruptions holding the message but passing the reminder; `loc-key` in a push-to-start `alert` (else a literal "Countdown"); the Time Sensitive entitlement key's exact name (Xcode writes it). Out of scope for v1: AlarmKit from the background | The same evening, where a phone can show it; otherwise at implementation |

**Recommended prototype (one evening, test phone only, never the Duo):** P4 first, since tier A's
cancel handling rests on it, then P1 and P2, since tier B is worth building only if they pass.

## 10. Decisions for the owner

| # | Decision | Recommendation |
|---|---|---|
| D1 | Attach to any message (his idea) or a separate card | **Attach.** One concept; old builds read it as text |
| D2 | Who gets the ring at zero: everyone, or those who answered In or Late | **Those who answered.** Ringing everyone means the sender decides what is urgent for friends who never asked; Apple's rules and the owner's "within the guidelines" point the same way. The un-answered get the message's notification and the sender's Nudge |
| D3 | Build tier B (server and Apple learn "a countdown ends at T in this chat") | **Prototype first**, then yes only if P1, P2 and P3 pass; ship tier A meanwhile |
| D4 | Time Sensitive for the reminder (a first for Plain, which today sends none) | **Yes**, the reminder only |
| D5 | Nudge as mentions the sender sends by hand; no automatic reminders | **Yes** |
| D6 | AlarmKit "Alarm Me" | **Later**, only if friends ask |
| D7 | Answer buttons work on a locked phone (as Reply does today) | **Yes**, matching Reply; an answer is low-stakes and visible to the sender |

## 11. Review history

| Round | Reviewer | Findings | Handling |
|---|---|---|---|
| 1 | Codex (`codex exec`, read-only) | 16 blocking, 3 minor (`~/plainbrowser/build/chat-timer-plan-proof/reviews/r1-codex.md`, gitignored, kept on the owner's Mac) | Reminders made opt-in (In or Late), so no unsolicited Time Sensitive alerts and no NSE state; the NSE given a narrow job on pending reminders (narrowed further in rounds 2 and 3); cancel unlimited, changes as replies with tombstones; identity per sender (`countdownKey`); Undo Send kept, its limit stated; nudge carries real mentions; answers keep every reaction rule, with a stated rule for plain reactions; tier B bound to the sender's own message, quotas, PATCH capped, storage policy 1, honest metadata (message linkage, membership to Apple); lifecycle limits stated; "two ways" corrected to three. Not taken: dropping tier B outright (kept behind the prototype, as the owner's Lock Screen picture needs it) |
| 1 | Neon (`agy`, Gemini 4 Neon, plan mode, no commands) | 17 blocking, 2 minor (`r1-neon.md`) | Same overlap as Codex, plus: the reminder shows while Plain is open (exception to `willPresent`); durations anchored to the server's accept time (clock skew); a minimum of 60 s; exact +5 min steps; double tap offers answers on a running countdown; `r` removed from the activity's attributes; Broadcast capability and a channel sweep; the sender's own zero reminder carries Nudge (its "sender-owned T = 0" idea). Not taken: answers in a slot of their own (a new kind breaks builds before 2026-12-09, which show an unknown `control` kind as a message), and changes as `control` (a sleeping phone's reminder could then never move) |
| 2 | Neon | 9 blocking, 3 minor (`r2-neon.md`; it read the round-1 text, so several overlap Codex round 2) | Added: Lock Screen privacy (label only at Show Previews Always), the reminder's Nudge opens the chat instead of sending stale mentions, the muted-chat cancel gap and badge cost stated, change messages without mentions and with a matching reply, sender's own phone rules, locked-phone answers (D7), tier B server checks, bundle-addressed fan-out, concurrent-channel cap and breaker, three-state token, push-to-start expiry, no alerts on updates, the privacy sentence naming Apple's share and the token, a keyed `countdownKey`, every UNVERIFIED item in §9 (P5), spec updates in the build plan |
| 2 | Codex | 10 blocking, 2 minor (`r2-codex.md`) | The NSE was given a record kept in the pending request (superseded in round 3); a new countdown removes the sender's older pending one; buttons read the queue through the row for the server time (offline handling superseded in round 3); fired reminders never re-armed; tier B follows the encrypted messages as the one truth (its id superseded in round 3); durations capped at 4 h so every activity ends inside 8 h; broadcast `apns-expiration` and a retried end job, P3 gates D3; labels kept in an App Group record (P2) since remote updates replace the content state; labels may stay after a block until Plain runs (stated); the reminder row added to the notifications spec; quiet rows and old-build sounds stated; mention caps cited as they are on dev |
| 3 | Codex | 5 blocking, 2 minor (`r3-codex.md`) | The NSE is now remove-only (cancel, replacement): it never adds, moves or re-arms, so no push order can bring a reminder back; an extension it alone sees leaves the reminder up to 15 min early. Offline buttons schedule nothing until the row is read (never a guessed time). Tier B ordered by `seq`, terminal states answer 410; the activity's id is the keyed `countdownKey`, bound to one message; end pushes expire at the start + 8 h and the channel lives that long. Mute wording qualified for mentions. This was the last review round; nothing is left open as BLOCKING by design, only the device proofs in §9 |
