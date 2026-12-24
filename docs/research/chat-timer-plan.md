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
| `LiveActivityIntent` | "the system launches your app process without opening the app, performs the intent, and starts the Live Activity" (for a button or Shortcut the user taps). Whether a notification action or the NSE can run one: not documented; assume no | 17 | VERIFIED [INTENT]; the NSE/action part not tested (not relied on) |
| Can a push start one? | Yes, **push-to-start**: the app reads `Activity<A>.pushToStartTokenUpdates` (no activity needs to have been started to get the token), sends it to its server; the server sends `apns-push-type: liveactivity`, topic `<bundle id>.push-type.liveactivity`, payload `event: "start"`, `attributes-type`, `attributes`, `content-state`, `timestamp`, and a required `alert`; optional `stale-date`, `relevance-score`, `input-push-token: 1` or `input-push-channel` (iOS 18) | 17.2 | VERIFIED [PUSH] |
| App not running | The system "starts a new Live Activity, wakes up your app, and grants it background runtime" to get the update token | 17.2 | VERIFIED [PUSH] |
| App force-quit / never opened | After a real force-quit (swiped away in the app switcher) the pushed activity appeared **and** Plain Dev was woken in the background about 1 s later, so the woken app can fill in the label. The forum reports of "no wake" did not reproduce. The token exists only after Plain ran once (read at the first launch, before any activity) | — | **VERIFIED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1); "no wake after force-quit" **REFUTED** on iOS 27.2.1 |
| Permission | No prompt to start from the app; Live Activities are on by default and the user can turn them off per app (`areActivitiesEnabled`, `activityEnablementUpdates`). Users can remove any activity from the Lock Screen (state `.dismissed`) | 16.1 | VERIFIED [AUTH], [LIVE] |
| Lock Screen "Allow / Don't Allow" | **It appears, for every Live Activity of an app the person has not answered yet**: "Allow Live Activities from Plain Dev?", Don't Allow / Allow, inline under the card on the Lock Screen. It showed under a push-started activity (app never had one, app killed, app force-quit) **and under one Plain started itself in the foreground**, so "start the first one locally" does not avoid it. Ignored, it stays undecided and shows again under every later activity. While undecided the card still shows on the Lock Screen and counts down; the locally started one also showed in the Dynamic Island, the push-started one did not in the one capture; no update token was ever delivered (`input-push-token`), and the app ended both kinds normally | — | **VERIFIED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1); the plan's "a first local activity avoids it" **REFUTED**. Not tested: what Allow or Don't Allow does next (tapping it changes a setting on the phone) |
| Budget | Priority 10 counts toward an hourly budget, 5 does not; `NSSupportsLiveActivitiesFrequentUpdates` raises it; no documented limit on push-to-start per hour; no published number of concurrent activities (`targetMaximumExceeded`, `globalMaximumExceeded` exist) | 16.1+ | VERIFIED [PUSH], [ERR]; numbers not documented |
| Size | Attributes + content state ≤ 4 KB; a token push ≤ 4,096 bytes; a broadcast ≤ 5 KB | | VERIFIED [LIVE], [APNS], [BCAST] |
| Lifetime | 8 h active, then up to 4 h more on the Lock Screen (12 h total) | | VERIFIED [LIVE] |
| Counting without updates | `Text(timerInterval:countsDown:)` and `ProgressView(timerInterval:countsDown:)` tick on their own: **no push is needed while counting** | 16 | VERIFIED (SwiftUI docs) |
| The moment it ends | `staleDate` marks it `.stale` (`context.isStale`), but **the system does not redraw the view at the stale date by itself**: 15 s past it the card still read "live" and its timer 0:00. Only an update (the app's, or a push) redraws it | | VERIFIED [LIVE]; re-render **REFUTED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1) |
| Alert on start or update | "lights up the screen and by default plays the notification sound"; shows the expanded Dynamic Island, a banner without one; `AlertConfiguration` text shows only on Apple Watch | | VERIFIED [HIGLA], [LIVE] |
| Where it shows | Lock Screen, Dynamic Island (compact, minimal, expanded), StandBy, Apple Watch Smart Stack, CarPlay Dashboard, the paired Mac's menu bar, iPad Lock Screen. iOS 27: Dynamic Island in landscape (`isDynamicIslandLimitedInWidth`) | 16.1–26, 27 | VERIFIED [LIVE], [HIGLA], [W26] |
| Can app code change a `liveactivity` push before it shows? | **No documented hook.** The NSE runs only for alert pushes with `mutable-content` [NSE]; the system decodes `content-state` with default JSON and "wakes the widget extension to render the UI" [PUSH]. The activity's view "runs in its own sandbox … can't access the network" [LIVE] | | VERIFIED as "not documented"; treat as impossible |
| Can the view read the App Group? | **Yes.** The view read a label the woken app wrote to the App Group's defaults; it showed after the app called `update` with the same content (within about 1 s of the push). No re-render on a store change alone | | **VERIFIED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1) |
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
| Can the NSE schedule a local notification for later? | Yes: an Apple engineer: "The NSE will be launched for every notification, and you can create your local notifications in the extension" [F803102]. On the phone the NSE replaced the app's pending reminder with one 40 s out (same identifier, time trigger, Time Sensitive) while Plain Dev was not running; it fired on time, marked Time Sensitive | 10 | **VERIFIED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1) |
| Can the NSE remove a pending local notification (a cancel)? | Yes: the NSE removed the app's pending reminder by identifier with Plain Dev in front, killed, and force-quit (pending list before: the reminder; after: empty) | 10 | **VERIFIED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1) |
| Must every push show something? | Yes without the filtering entitlement; the fallback is a passive row | | VERIFIED [FILTER] |
| What the NSE may change | `interruptionLevel`, `sound`, `threadIdentifier`, `relevanceScore`, `categoryIdentifier` exist on `UNMutableNotificationContent`; Plain's NSE already lowers levels and sets categories | 15 | VERIFIED (properties); honoured by the system in practice (Plain ships it) |
| NSE limits | About 30 s; 24 MB (Apple engineer, forum 807554); runs only for visible alert pushes with `mutable-content`, not when alerts are off for the app | | VERIFIED [NSE] |
| Time Sensitive | Breaks through Focus and the Scheduled Summary, **not** the Ring/Silent switch; the person can turn it off for the app (iOS offers that on the first one and now and then). For events "happening now or will happen within an hour", never marketing. A local notification can be Time Sensitive (`interruptionLevel = .timeSensitive`). Needs the Time Sensitive Notifications capability, no application to Apple | 15 | VERIFIED [TS], [HIGN], WWDC21 10091. Key `com.apple.developer.usernotifications.time-sensitive`: **VERIFIED** (test phone, iPhone 14 Pro, iOS 27.2.1, Plain Dev, sandbox APNs, 2026-12-09; §9.1): signed in a profile Xcode made on test Mac 2; after an **update** (not a fresh install) `timeSensitiveSetting` read enabled and the reminder showed "TIME SENSITIVE" on the Lock Screen. The App Store Connect API cannot switch the capability on (not in its `capabilityType` list); Xcode signed in to the team does. Breaking through a Focus: not tested (turning on a Focus changes the phone's settings): device checklist |
| Critical alerts | Apple-approved, for health, safety and public agencies: not for this | | VERIFIED [HIGN] |
| Communication notifications | Already used by Plain: avatar, Focus breakthrough for allowed people. Combined with Time Sensitive: nothing documented | 15 | VERIFIED [COMM]; combination not needed (the reminder is not a communication notification) |
| Buttons that act without opening Plain | An action without `.foreground` launches the app in the background and calls `didReceive`; usable while locked (files with `.complete` protection unreadable). On Apple Watch the action runs on the iPhone | 10 | VERIFIED [ACTIONS]; time limit undocumented |
| Custom sound | `aiff`, `wav` or `caf`, under 30 s, from the app bundle or `Library/Sounds` (Apple lists shared group containers too; Plain bundles its sound, so it does not matter) | 10 | VERIFIED [SOUND] |
| Reduce Interruptions Focus | Shows only what seems urgent, so it may hold back the normal "sent" notification; the Time Sensitive zero alert is the one that should get through | 18 | Apple support page; behaviour with Time Sensitive not tested (a Focus setting): device checklist |
| AlarmKit | Alarms and countdown timers with system UI that break through Silent and every Focus; asks permission (`NSAlarmKitUsageDescription`); a countdown presentation **requires a Live Activity in a widget extension**. Apple: "a great fit for countdowns with a specific interval, like a cooking timer … not a replacement for … critical alerts or time-sensitive notifications". Scheduling from the background or the NSE: undocumented (an unanswered forum question, thread 858914). App Review Guidelines (2026-10-16) do not mention it | 26 | VERIFIED [ALARM]; background not tested (out of scope, D6) |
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
| Sent | The message's ordinary notification, under today's rules (sound gates, mute): "Abe: I'm on", subtitle "10 min", buttons **I'm In**, **Late**, **Can't**, which answer without opening Plain. The sender's own phone starts its Live Activity at once (provisional; after a reboot, at its first clock sample) and schedules its own reminder once the server accepts the message | A Live Activity starts on every eligible friend's Lock Screen and Dynamic Island, with In / Late / Can't on it. Its start is the alert (it lights the screen; sound: P1); the message's row arrives passive beside it |
| A friend answers In or Late | Plain (launched in the background by the button, or open) sends the answer and **schedules this phone's reminder for zero**. If Plain is open, the Live Activity starts now; after a button tap, it starts the next time Plain opens before zero | The activity is already there; Can't ends it |
| A friend answers Can't, or nothing | No reminder, no Live Activity. Can't removes both if an earlier In set them | Can't ends the activity on that phone; no answer leaves it to count down and end |
| Answers arrive at the sender | Faces update when Plain runs; at most one quiet, silent row ("Ana: 👍") as reactions do today | — |
| +5 Min, Cancel, Undo Send | A small line in the chat ("Abe added 5 min", "Abe cancelled the countdown"); a phone holding a reminder drops it at Cancel even while Plain sleeps (best effort, §5.2); +5 Min and Undo Send move or drop it when Plain next runs, so a sleeping phone may ring up to 15 min early or for an unsent countdown | One push moves or ends the activity (best effort, §5.3) |
| Zero | **One reminder**, on the phones of people who answered In or Late: "Abe: I'm on", "Now", Time Sensitive, short distinct sound; on the sender's, "Now · Ana, Leo in" with **Nudge**. Shown even while Plain is open (§5.2). The bubble flips to "Now"; the Live Activity reads 0:00 until an update draws "Now" (Plain's write, or the server's zero in tier B): iOS does not redraw it at its stale date (§9.1 P2c) | Same |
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
| One tap for the recipient to make it stop | **Possible** | **Can't** (notification, bubble, activity, and their VoiceOver actions, A2) stops both the reminder and the card on this phone at once while the countdown runs, offline too (§13.7), and answers Can't. After zero the reminder has rung and nothing more will; the card shows "Now" without buttons and leaves at settle, or at once by a swipe (a card still drawn with buttons, §13.4 row 13, also stops on Can't). Swiping the card away removes only the card (it stays gone, §13.4 row 11); the reminder the person asked for still rings, since iOS gives no reliable sign of a swipe while Plain sleeps. Mute silences the chat's notifications but keeps a reminder the person asked for (§14.8 R5) |

### 4.4 Rules for the edge cases

| Case | Rule |
|---|---|
| Several at once | One running countdown per sender per chat: a newer one from the same sender replaces theirs ("Replaced"); a sleeping phone drops the old reminder only if the new message's push reaches its NSE. Another member's countdown never ends yours |
| Who may change it | Only its sender: +5 Min (3 at most), Cancel (any number of times, idempotent), Undo Send |
| Muted chat | No notification, as for any message (mentions of you in a muted group excepted, as today). An answer In given in the bubble still sets a reminder: the person asked for it. But a muted chat's change messages push nothing, so a cancel cannot reach that reminder on a sleeping phone: it rings unless Plain ran first. Muting later never removes a reminder or card the person asked for (amended 2026-12-09, §14.8 R5): Can't stops it |
| Focus | The message's notification follows today's communication rules; only the requested reminder is Time Sensitive |
| Blocked person, request, left group | Nothing reaches the person (server rule); a request's message shows as text after Accept, ended or not. Blocking or leaving removes this phone's reminders and activity for that chat when Plain runs |
| Hidden message (Hide), Show Previews | The Live Activity sits on the Lock Screen while the phone is locked, where iOS does not apply the notification preview setting to it. So it shows the label and the name only when Show Previews is Always; at When Unlocked (iOS's default) or Never it shows "Countdown" and the time (whether `privacySensitive()` could redact it only while locked: P2). A hidden message's reminder and activity never show the label. A Hide or an edit after the start updates the reminder and the activity |
| Live Activities off for Plain | Everything else works; Plain never asks to turn them on |
| Locked phone | The buttons answer without unlocking, as Reply does today (`options: []`): someone holding a locked phone could answer for its owner. The same trade Reply already makes; `.authenticationRequired` is the alternative (owner decision D7) |
| The sender's own phone | Needs no answer for its own countdown, and its own mute does not apply; it stays subject to `Eligible` (§13.6: a sender who leaves loses the effects, P16). Its activity starts at the tap with an end of the tap's server-time estimate plus the duration (G2; after a reboot, once the first sample arrives: without one Plain starts nothing) and moves to the server's time when the send is answered; it has no answer buttons, only the faces count |
| Arrives late (offline phone) | Shows the time left; arrives after zero: "Ended", nothing scheduled |
| Clocks | The message carries a duration, not a time. The end is the server's accept time of the message (`at` on its queue row, which the sender also gets in the send's answer) plus the duration, so a sender's wrong clock cannot shorten or stretch it. Each phone counts in server time, from a sample of the server's clock kept on its continuous clock (G2); before its first sample after a reboot the bubble counts against the wall clock and Plain times nothing. A message that arrives after its end shows "Ended" |
| Several devices of one person | The reminder is set on the device that answered; another device sets it only after Plain runs there and reads the answer's `self` copy (which no push carries). So Can't on the iPhone may not silence an iPad that answered In earlier: rare, accepted |
| Apple Watch | Notifications and their buttons mirror (the button runs on the iPhone); a Live Activity shows in the Smart Stack (watchOS 11+), with no Watch app |
| VoiceOver | The bubble reads "Countdown, 18 minutes left", updated by the minute; the answers row is one element with its names |
| Reduce Motion | The ring steps by the minute; no pulse; cross-fades only |
| Larger text | Digits scale; the answers row wraps before it truncates |

### 4.5 Limits (`FixedChoices`, each with a reason)

| Limit | Value | Enforced by |
|---|---|---|
| Countdowns per sender | 4 an hour in a chat, 12 a day | The sender's app hides the choice; tier B's server starts no card past 4 an hour in a chat. Never makes a countdown void: every phone and the server agree on what is one (§13.0, §14 L3) |
| +5 Min | 3 per countdown | Both |
| Cancel | unlimited, idempotent | — |
| Reminders | Only for countdowns the person answered In or Late, and the sender's own; one per countdown and account (fixed identifier) | Recipient's phone |
| Live Activity starts (tier B) | §5.3 | Server |
| Wait for a tier B start before the message push | 10 s (`messagesCountdownStartWait`: one alert per device, the card's start or the message's push; a start not sent by then gets the normal push) | Server (§13.5 step 3) |
| A reminder made late by a clock correction | rings once within 60 s after the end, else removed (`messagesCountdownLateReminderGrace`: late only by the correction, it still helps; later it is noise) | Recipient's phone (§13.3 step 4) |
| Lost channel creates (tier B) | at most 100 unpaid (each counted as a channel; at the cap the pool stops creating and alerts: a lost create is rare, so 100 means something is wrong) | Server (§13.5 pool) |

Reminders and Plain's own cards are opt-in (In or Late); tier B's card reaches every eligible
friend, bounded by the server's quotas (4 started an hour per sender per chat, 2 cards per device). So a
spamming member costs others at most those cards and ordinary message notifications, already bounded by the sound gates (one sound per 2 min in a DM,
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
  **an old build shows "I'm on" and gets the ordinary notification**; it learns the deadline
  only from the compatibility line the sender adds (§12, "⏱ 10 min"), or from "On in 20 min" when nothing was typed.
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
  A person's answer is their current reaction on that message **while the countdown runs**: a
  newer plain reaction (❤️, from an old build) or a removal (`remove: true`) accepted before the end
  means no answer, which removes their reminder. After the end answers are frozen (§13.2): a later
  reaction is an ordinary reaction and changes nothing. Old builds show the emoji; an old build's plain 👍 is not an answer.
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
- **A tier A server sees nothing new**: a countdown is a message of the usual size bucket, an answer a
  reaction (whose `quiet` value to the author it already sees today), a change a message, a nudge
  a mention. It cannot tell a countdown from any other message. **The boundary:** a phone attaches
  the clear server part (§5.3) only when its server advertises tier B (`countdowns` in its answer
  to device registration, set whenever the tier B code is deployed). Against
  such a server it attaches it to **every** countdown and change, also when no card starts
  (quotas, no qualifying device), so a replacement is never missed (L7); that server then
  learns what V2 lists for every countdown. Against a server that does not advertise it, nothing is
  attached and the line above holds. **No stale capability:** every bundle from a countdown-aware
  build carries `features_seen`, the server feature set it was prepared against (from the latest
  response). A server whose set differs answers `409 features_changed` with its current set before
  it stores anything; the outbox re-prepares that bundle (adding or dropping the server part) and
  sends it again with the same idempotency key. So a phone that registered before tier B was
  deployed cannot send an honest replacement without the server part, and a queued bundle is
  prepared against the server it reaches. An old server ignores the field (S20), so
  a phone never relies on an old advertisement: a bundle carries a server part only when the
  features came from a response received in the last 10 minutes (else the outbox first asks for
  them: one small request), and a rollback stops advertising `countdowns` 1 h before the old
  server is deployed, after every existing row has expired (§13.5 "Rollback and drain"). An old server
  that still receives one late keeps nothing of it (§13.5 "Rollback and drain"), so V1 holds.

### 5.2 The phone

One eligibility rule for every path (`CountdownEligibility`, Messages engine): a reminder or an
activity exists on a phone only while the countdown is valid and running, the person's own answer
is In or Late (the sender: always), the chat is accepted, not left or deleted, and the sender not
blocked; mute never removes what was asked for (amended 2026-12-09: the predicates of §13.6
replace this paragraph). The app re-evaluates it at every
change it processes (answers, changes, unsend, mute, block, leave, Hide, sign-out), and at every
launch.

- **App.** Schedules the reminder (a time trigger at the end, identifier
  `countdown.<accountTag>.<countdownKey>` (§13.3), so setting it twice replaces it; its sound is a short `caf` in the app
  bundle), starts and ends the Live Activity (start only in the foreground; update and end from
  the background when it runs), and draws the bubble. A notification button launches it in the
  background through the same path as Reply today (`replyFromNotification`, usable while locked
  exactly as far as Reply is): after the tap's intake, immediate selection and any stop (§13.7), it reads its queue to its head, bounded by `replyWait` (§13.7), before validating and scheduling (Reply already
  waits up to `replyWait` for the engine), so the end comes from the row's `at`. If the row cannot be read in that time
  (offline), the answer is queued and the reminder waits until the app processes the row; if that
  happens after zero, there is no reminder. Never a reminder at a guessed time. It
  cannot start a Live Activity there (`visibility` error), so that waits for the next foreground.
  A reminder is consumed only as §13.3 says (delivered, removed by the NSE, its fire moment
  reached, or removed past the late grace, step 4), never merely because a time passed by Plain's
  estimate otherwise; a consumed reminder is
  never armed again (G8), and a reminder made late by a clock correction follows §13.3 step 4.
- **The reminder row** (an amendment to notifications spec §5, which allows only the Messages and
  Mentions rows): identifier `countdown.<accountTag>.<countdownKey>`, the chat's `thread-id`, not counted in the
  badge, no `s`. It is removed at Cancel, at Can't, when the chat is opened after it fired, and at
  settle; its buttons follow §13.7 after the bounded queue read: on a countdown running again
  (a late extension, T9) In, Late and Can't answer even though the reminder fired; on one not
  running In and Late only remove the stale row, and Can't also makes this phone's local stop.
- **While Plain is open.** Today `willPresent` shows nothing while Plain is active
  (notifications spec §5, "Presentation override"). Plain is a browser, so people are often in it
  on a page: the reminder is the one exception, presented with `[.banner, .list, .sound]` unless its
  own chat is on screen, where the bubble's "Now" says it.
- **NSE.** Display only, as today: category `countdown` (the buttons) and the subtitle on a
  countdown message **only while it may still run**: the NSE computes server now from the sample
  Plain keeps in the App Group with its continuous-clock moment (G2; valid only in the same boot
  session), or, with none, from the wall clock (stated: a wrong clock may then show buttons late,
  and a tap is ignored, §13.7); at or after the message's `at` + duration (an extension it has not
  seen can only make the countdown run longer, so a button may then be missing, never wrong) it
  shows the message without the category, the subtitle "Ended" (T5); on a change message, passive and silent. It keeps no state of its own and writes none of
  Plain's data, with one exception that §13.3 defines: it writes removal marks into the App Group and
  reads the verification records Plain keeps there. One addition, **remove-only**: on a cancel, or on a newer countdown from the same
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
  (label, time, In / Late / Can't); the Lock Screen card carries the same three buttons for a recipient while it runs (§13.7). Its buttons are `LiveActivityIntent`s, which "the system
  launches your app process without opening the app" to perform [INTENT]: they queue the answer
  and set or remove the reminder. Like `OpenPlainIntent` today, the intent types are compiled into
  the app target too, since the app's process performs them. The label and name enter the activity
  only through the app's own start or update, never through a push. The widget extension links
  only `PlainShared` and `DesignSystem`, as today.
- Signposts: `messages.countdown.attach`, `.send`, `.answer`, `.extend`, `.cancel`, `.nudge`,
  `.reminder`, `.activityStart`, `.activityEnd`.

### 5.3 Tier B: remote-started Live Activity

- **New token.** `PUT /v1/devices/me/push` gains optional `activity_token` (the push-to-start
  token, hex) and `activity_tag` (the signed-in account's `accountTag`, opaque to the server, copied
  into every start's attributes so a card names its account, §13.4), sent whenever `pushToStartTokenUpdates` yields: absent keeps the stored one (old
  builds, plain token refreshes), `null` clears it (Live Activities off), a string sets it. An APNs
  410 on a Live Activity push clears only `activity_token`. Every device with Plain's new build
  registers one, whether or not it ever starts a countdown. Every registration of a build that
  knows countdowns also carries `features: ["countdown1"]`; the server targets only devices whose
  latest registration carried it, so a device that installs an older build (TestFlight allows it)
  re-registers without it and is no longer targeted. A build that removes countdowns must, before
  it re-registers, remove every `countdown.` request, end every card and delete the App Group
  records (the ones with words), and **keep** the local records that hold no words (consumed,
  cuts, local stops and marks, the action log) until their G12 retention, so a later build with
  countdowns never arms a consumed reminder again (G8) or lifts a cut by mistake.
  **Downgrade to an already shipped older build** (TestFlight allows it) cannot clean up: what the
  newer build armed still rings once, and its cards stay until the server's end or the system's
  limit; stated, since no older binary can be changed. **Gaps are found by the database itself,
  for every write:** the countdown migration installs, on every table of the Messages store, SQL
  triggers (after insert, after update, before delete) that run for **any** writer, the older
  binary included, since SQLite stores them in the database. Every such table gains two columns,
  default 0: `cd_mark`, which the countdown-aware build sets on every insert and bumps on every
  update, and `cd_del`, which only the aware build's delete path sets to 1 (in an update that also
  bumps `cd_mark`) immediately before it deletes the row, in the same transaction; nothing else
  ever sets `cd_del`. A trigger logs a write into `cd_foreign_writes` (the table, the row's
  conversation where it has one, and the time) whenever the write did not carry the aware build's
  mark: an insert with `cd_mark` 0, an update that left `cd_mark` unchanged, a delete of a row whose
  `cd_del` is 0 (an old build's delete, whoever wrote the row). The
  triggers use only tables of the same database, and the store's statements name their columns
  (checked by a test against the shipped builds' SQL), so the older build's writes still succeed. The
  log's own times are not trusted (the older build's wall clock may be wrong). Instead the aware
  build keeps `last_aware_now`, the server now of its latest sample (G2), advanced only after the
  start-up step below. **At start-up, in one transaction, before anything else:** it reads the log;
  for each conversation named (every conversation when an entry names none) it stores an **open
  gap** starting at the current `last_aware_now`; it deletes the log entries it read; and it marks
  `last_aware_now` frozen until those gaps are closed. With the first sample of this run it closes
  every open gap at that sample's server now (until then every countdown of the conversation counts
  as inside the gap), then unfreezes `last_aware_now`. A crash at any point leaves either the log
  or the open gaps, never neither. A build that **removes** countdowns keeps the columns and
  triggers (its migration drops nothing) and never writes `cd_mark` or `cd_del`, so its writes are
  logged as foreign exactly as an older build's. A countdown is **history incomplete** when its life (from its `at` to its settle,
  both server time) overlaps a gap of its conversation; one whose `at` is after the gap's end is not
  affected. Such a countdown is treated
  as **history incomplete** on this phone: no reminder, no card, and its
  bubble shows "Ended" once its end passes (a cancel stored as plain text in the gap cannot be
  recovered).
  Migrations `0039_countdowns.sql` (0039, the next free number after messages' 0038_comment_mentions) and `0040_countdown_activity_tag.sql`: `devices.activity_token`, `activity_token_at`, `activity_tag`, and a `countdowns` table (id, conversation,
  sender account, ends_at, channel id, state, expires, plus `published_e`, `published_z`, `published_w`).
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
  updates"); devices without an activity token get the message's push as today. The changes
  ride the same way (no separate routes): `countdown_change` `{"key", "add_s": 300}` or `{"key",
  "cancel": true}` on the change message's bundle, and `{"key", "unsend": true}` on the sender's
  unsend bundle, applied inside the conversation lock in `seq` order with the fold's own checks
  (§13.5); a bundle never fails for them. A new start by the same sender in the same chat ends the
  previous one. Idempotency keys as everywhere. **What it cannot
  check**: that the message really carries a countdown or the same duration; a modified client can
  attach an activity to any message it sends, inside the quotas, and the recipients can see that
  message, its sender, and Can't, Mute and Block. If a phone's activity does not appear (Live
  Activities turned off since its token was sent, the Lock Screen prompt refused: P1), that phone
  got only a passive row for the message: the cost of the one-alert rule, and a reason P1 gates
  tier B.
- **Server checks**, atomic with the insert: the bundle is class `message` with `notify` `normal`
  or `ping` (never a reaction); one countdown per bundle; `60 ≤ duration_s ≤ 14,400`; the rest of §13.5's
  checks; no channel when no recipient device has a token. Quotas, which skip the card and never the countdown (§13.5): 4 started an hour per sender per conversation, at most 2 running at once per sender, and a
  recipient device at most 2 started countdowns before their settle; and a breaker that stops new channels above 8,000 live ones, far
  below Apple's 10,000 per environment. Undo Send of a countdown carries `{"key", "unsend": true}`.
- **Fan-out.** Every device the bundle itself was addressed to (so never someone it excluded or
  who joined after) whose account would get a push for a `normal` message now (accepted, not
  muted, not blocked), except every device of the sender's account, with both an `activity_token`
  and an `activity_tag`. The server
  creates one broadcast channel for the countdown **per push environment** among its targets
  (sandbox, production; §13.5) with `message-storage-policy` 1 (the most recent
  message kept for offline devices, up to 8 h; [CHAN]), sends each device a push-to-start with
  `input-push-channel` and `apns-expiration` at the end (so an offline phone never starts one that
  is over), sends each +5, the zero and the end (15 minutes after zero, or at once after a
  cancel, replacement or unsend, with a `dismissal-date` of now) on the channel with `apns-channel-id` (no `alert` on any of these), each with `apns-expiration` at the start + 8 h (required
  for broadcasts; 0 would store nothing; 8 h is the activity's own longest life), from the
  countdown's publisher (§13.5), retried until then. The channel is leased from the pool for the
  countdown's whole life and released at the start + 8 h, so storage keeps the end for an offline
  phone that long; the pool then deletes it. Apple says
  deleting a channel may still deliver what it stored, not that it will: an offline phone's end is
  best effort (P3). A job sweeps rows past their
  `expires` (the start + 8 h) so a crash never leaves a channel
  behind, far inside Apple's 10,000-channel limit. Payload: `attributes`
  `{"c": key, "a": activity_tag, "o": "p"}` (§13.5 Pushes is the schema), `content-state` `{"e": ends_at, "z": 0 or 1, "w": stamp}` (every content, start, update and end, §13.5) with `aps.timestamp` = the stamp, `stale-date` = ends_at, `alert` with
  `loc-key` "COUNTDOWN" (a word in the app's strings, "Countdown") and no `sound` key, priority 10.
  Whether that start alert is then silent: not measured (a screenshot cannot hear; device checklist C3).
- **One truth, one direction** (§13.0, G1). The encrypted messages are the truth; the server's row
  follows the sender's own bundles with the fold's own checks (§13.5), so it equals the fold for an
  honest sender. A pushed card's end and zero are only the server's to write; the app writes the App
  Group record, re-sends the card's own content to redraw it, and ends the card when the fold or the
  person says so (§13.4). The activity's `c` is the `countdownKey`, which each phone recomputes from
  the message it opened (conversation, sender account, client id), so an activity binds to exactly
  one message and the label record is keyed by it.
- **The label arrives on the phone, not through the push.** After a push start the system "wakes
  up your app, and grants it background runtime" [PUSH]: Plain reads its queue, opens the message
  whose `countdownKey` equals the activity's `c`, and updates the activity
  locally with the label, the name and the person's answer buttons, after running the same
  eligibility rule (§5.2); a key it cannot match yet waits for a queue read that started after it saw
  the card (§13.4 row 8), and a card the fold says should not be there ends (§13.6). Where both a local and a pushed activity exist, it keeps the pushed one, which the channel
  can still end. A later remote update (+5 Min)
  replaces the whole content state with `{"e", "z", "w"}` and drops the label, so the label must live where a
  push cannot erase it: the app also writes it to an App Group record keyed by `countdownKey` that
  the view reads (VERIFIED 2026-12-09, §9.1); without that, the label shows only
  until the first remote change. If Plain is not woken (after a force-quit it was woken on the tested phone, §9.1 P1c, but the system does not promise it) the activity shows
  "Countdown" and the time until Plain next runs. If
  Plain had already started its own activity for that countdown, it ends the duplicate.
- **Why a channel and not per-device update tokens.** A per-activity update token does not exist
  while the Lock Screen "Allow" prompt is undecided (§9.1), and reaches the server only if the
  system wakes Plain after the start, which it did on the tested phone but does not promise; an
  activity without one could then never be moved or ended. A channel needs no wake, and storage policy 1
  covers phones that were offline. The cost: one channel's updates go to all its devices, so a
  member who blocks the sender, mutes or leaves after the start keeps the countdown (with its label,
  if Plain added one) until Plain runs there or the end push; then Plain ends it only as `CardKept` says (§13.6): a mute ends only a card the person did not ask for (G5, P8). Apple aims channels at large
  audiences; for 2 to 32 people it works but is off the intended path (P3).
- **What the server learns** (new): who started a countdown in which chat, which message it is
  (the countdown rides on its bundle), its duration and end, each change and cancel, and which devices have
  Live Activities on. Knowing which message is a countdown, it can also read meaning into what it
  already sees today: who reacted to that message during the countdown (that someone answered, not
  what), and whom a later mention pinged. **Apple's push service** sees the end time and the countdown's key (a
  random-looking hash) in the clear and, through the shared channel, which devices got the same countdown: the
  chat's membership among Plain users with Live Activities on. **Never** the label, any name, or
  which answer anyone gave.
- **Privacy policy sentence (owner-approved 2026-12-11, in both copies of the policy):**
  "Countdowns on the Lock Screen: to show a countdown on your friends' Lock Screens, Plain's server
  and Apple's push service learn which message it is, when it ends and when it changes, never what
  it says or what anyone answered. The server deletes this 8 hours after the countdown starts, or,
  when you delete your account, at once except an anonymous record of its end, which goes at those
  8 hours." The policy's push-token sentence now says "push tokens", for notifications and
  countdown cards (the Live Activity token is the second one). Terms, item 6 (owner-approved): "A
  countdown puts a card on your friends' Lock Screens: use it only for plans you share with them."
- **Retention.** A `countdowns` row is deleted 8 h after the start; when its sender's account is
  deleted, its sender, conversation and targets go at once and an anonymous teardown record (key, expiry,
  channel leases, published content, repairs) stays until the start + 8 h (§13.5 row 9), when the
  row would have gone anyway; channels,
  which hold no account data, are deleted by the pool once released; activity tokens go with the device's push token (sign-out, revocation, Delete Account).
- **Presentations per person** in tier B: the activity's start (lights the screen; the message's
  row arrives passive beside it) and the reminder if they asked: two alerts, as in tier A.

### 5.4 Old builds

| Build | Sees | Gets |
|---|---|---|
| Before countdowns | "I'm on" as text; answers as 👍 ⏳ 👎 reactions; "+5 min" and "Cancelled the countdown" as text, with a normal notification; a nudge as a mention | The ordinary notifications. No new reminder and no new Live Activity (no `countdown1` feature registered, so tier B sends it nothing). A phone downgraded from a build with countdowns may keep a reminder or card it already had (§5.3, S19) |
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
| App Review 4.5.3 (spam via pushes and Live Activities) | Tier A sends nothing beyond ordinary messages; reminders and Plain's own cards are opt-in. Tier B: accepted, unmuted chats only, quotas, Can't on the card; written in the review notes (`docs/app-review-guide.md`) |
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
| 7. Tier B: token, routes, migrations 0039–0040, channels, `messages-api.md` (§4, §5, §13, §15), `messages-account-data.md`, privacy policy line, App Review notes | L | Slice 4, only if the prototype passes and the owner accepts §5.3 |
| 7a. Publish lock (countdowns lane L3, §13.5 The publisher): every channel send and every start runs under the countdown's publish lock, one outside call at a time, re-reading the row and the published content inside it. Named items: (1) the advisory publish lock on the key, taken by the publisher, account deletion (row 9) and the expiry (row 10) in the lock order of §13.5; (2) the job fence re-checked under the lock before each call; (3) **stale start stamp** (Codex L2.5 round 2, 2026-12-13): a start's stamp, taken once per run, can go stale when the 60 s job lease expires and another worker finishes the start and publishes an update, so a late start would carry an older content than the channel. Under the lock, a start re-reads the published content and sends its current (e, z, w). Failing test first: `TestCountdownStartAfterLeaseExpiryCarriesNewestContent` (server/internal/devices): run A takes the start's stamp and stalls; its lease expires; run B finishes the start and publishes an update with a higher w; run A resumes and must send no start with a w below the published one | M | Nothing visible; required before tier B ships |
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

### 9.1 Device results (2026-12-09)

Test phone only (iPhone 14 Pro, iOS 27.2.1, Plain Dev), never the Duo; no setting on the phone
changed. A throwaway build (branch `chat-timer-proto`, never pushed; its code, the device log and
the screenshots are in `~/plainbrowser/build/chat-timer-plan-proof/prototype/`, gitignored): the app
logs every launch, token and activity event to the App Group; the NSE obeys a `proto` member in a
push (remove or replace the pending reminder); the widget extension draws a Live Activity whose
label comes from the App Group. Pushes went to Apple's **sandbox** host with the dev environment's
APNs key (read from the dev Railway service into a private scratch file, never printed, deleted
afterwards; production untouched). A real force-quit is an XCUITest swipe in the app switcher; the
Lock Screen and Dynamic Island were read from screenshots and the accessibility tree.

| # | Question | Result | How |
|---|---|---|---|
| P4a | The NSE removes a pending reminder while Plain is not running | **VERIFIED**: removed with Plain Dev in front, killed, and force-quit (pending list before/after) | Reminder scheduled for +600 s, app killed or swiped away, alert push with `mutable-content` |
| P4b | The NSE moves it | **VERIFIED**: the NSE replaced it (same identifier, +40 s); it fired on time, Time Sensitive | Same; delivered list read afterwards |
| P4c | A background push wakes Plain to move or cancel it | **VERIFIED**: `content-available` woke Plain Dev in the background after a kill **and after a swipe-away** in the app switcher; it removed the reminder | Silent push; the app's log shows `appState=background` |
| P4d | Time Sensitive | **VERIFIED** that the entitlement works after an update (setting enabled, banner marked "TIME SENSITIVE" on the Lock Screen). **Not tested**: a Focus or Silent mode (both are settings on the phone) | Snapshot of `UNNotificationSettings`, Lock Screen tree |
| P1a | Push-to-start token without any activity ever | **VERIFIED**: `pushToStartTokenUpdates` yielded at the first launch | App log |
| P1b | A pushed activity appears when Plain was killed / never had one | **VERIFIED**: on the Lock Screen within about 1 s; Plain Dev was woken in the background | Screenshot `1-…`, app log |
| P1c | … after a real force-quit | **VERIFIED**: appears, and Plain Dev **is woken** (forum "no wake" REFUTED here) | `2-…`, `4-…` |
| P1d | The Lock Screen prompt | **VERIFIED, and wider than the plan assumed**: "Allow Live Activities from Plain Dev?" (Don't Allow / Allow) under the first and every later activity until answered, **also under an activity Plain started itself in the foreground** (`3-…`). Undecided: the card shows and counts; no update token arrives; the locally started one showed in the Dynamic Island, the pushed one did not in the one capture | Screenshots and trees |
| P2a | The woken app fills the label from the App Group | **VERIFIED**: written to the App Group and `update` with the same content: the card read "I'm on" within about 1 s of the push, after a force-quit too | `2-…` |
| P2b | What shows when the message arrives late | "Countdown" and the time, until Plain writes the label (`1-…`) | Fill switched off |
| P2c | Redraw at the stale date | **REFUTED**: no redraw; 15 s after the end the card still read "live", timer 0:00 (`5-…`) | Screenshot past the end |
| P3 | Channels | **Not tested**: the Broadcast capability is not on for Plain Dev's App ID, and the App Store Connect API cannot switch it on. Lead step | — |
| C14 | ActivityKit orders the app's own `update` against a push by `timestamp` (older dropped), both arrival orders (§13.4's write stamps rest on it) | **App-only half passed (2026-12-10, test phone, Plain Dev, iOS 27; throwaway branch `chat-timer-c14`, local only).** A local card requested with `w` = wall + 60: an update at the **same** stamp is applied (new content and the new App Group label drawn); an update 30 s **older** is ignored: the card keeps its content and is **not** redrawn (the newer App Group label does not show), Plain's read of `content` still shows the applied content, and `contentUpdates` yields nothing, so an ignored write misleads neither the read nor the observation; an **unchanged** content re-sent at the same stamp redraws the card with the new label; 20 such redraws in 70 ms all apply, the last label drawn; an `end` with a stamp **30 s older** than the card's still ends it (so Plain's end does not rest on its stamp being above the card's). A card requested with no stamp margin: updates at the request's wall second (rounded down) and older are ignored, so the request's own stamp is the request moment, between t1 and t2 (§13.4 Stamps). **Channel half open:** the push-versus-app orders ((a) to (e) in §15) and (f) a push-to-start landing after the channel's stored end. It needs the Broadcast capability on Plain Dev's App ID, which the owner turns on (2026-12-10); the sandbox key is read from the dev service by name only (owner, 2026-12-10). Prepared as one command (`build/chat-timer-plan-proof/c14/c14all.zsh channel`, through the queue's `local` host): it creates one sandbox channel, runs both orders and deletes the channel and the key copy at exit | — |
| P1e | Start alert sound, after a reboot | Not tested (a screenshot cannot hear; no reboot of the phone) | Device checklist |

What changes in the design (each carried into §13 and §14):

1. **The prompt is the first thing a person meets.** Every phone shows "Allow Live Activities from
   Plain?" under the first countdown on its Lock Screen, whoever started it, and keeps asking until
   answered. Plain never adds words of its own to it. Don't Allow turns Plain's Live Activities off
   (Live Activities off: §14, S2; what Don't Allow does next is untested: §15 C13). Tier B is still worth building: the card shows while undecided.
2. **Zero needs a redraw.** The system does not redraw at the stale date, so the card would sit at
   0:00. The view draws its ring and time from `Text(timerInterval:)` and a ring that closes by
   itself, so 0:00 with a closed ring is the zero state on a card nobody updated; "Now" shows when
   Plain or the server updates it (tier B sends one update on the channel at zero, `"z": 1`, §14 S9).
3. **No per-device update token while undecided**, which confirms the channel design (§5.3): a
   channel needs no token.
4. **A woken app after a force-quit** (observed on this phone, not promised) let the label reach the
   pushed card in about a second; the design does not depend on it: without a wake the card stays
   "Countdown" and the time until Plain runs (§14 S7).
5. **The NSE can move a reminder**, but stays remove-only as reviewed in round 3 (a move by the NSE
   could be replayed out of order); a background push could wake the app instead, which tier A does
   not need.

## 10. Decisions for the owner

| # | Decision | Recommendation |
|---|---|---|
| D1 | Attach to any message (his idea) or a separate card | **Attach.** One concept; old builds read it as text. **Decided by the owner, 2026-12-09 (§12)** |
| D2 | Who gets the ring at zero: everyone, or those who answered In or Late | **Those who answered.** Ringing everyone means the sender decides what is urgent for friends who never asked; Apple's rules and the owner's "within the guidelines" point the same way. The un-answered get the message's notification and the sender's Nudge. **Decided, 2026-12-09** |
| D3 | Build tier B (server and Apple learn "a countdown ends at T in this chat") | **Prototype first**, then yes only if P1, P2 and P3 pass; ship tier A meanwhile. **Decided, 2026-12-09: "Go for everyone"**; the prototype passed P1 and P2 (§9.1), P3 waits for the Broadcast capability |
| D4 | Time Sensitive for the reminder (a first for Plain, which today sends none) | **Yes**, the reminder only. **Decided, 2026-12-09** |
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

## 12. Owner decisions (2026-12-09)

Decided by the owner on 2026-12-09, after this plan's three review rounds:

| # | Decision | What it means here |
|---|---|---|
| D1 | **Attach to any message.** Hold Send and pick a time, or + › Countdown; the message text is the label. No separate card | §4.1 as written |
| D2 | **At zero, ring only people who tapped I'm In or Late.** Everyone else is reached by the sender's manual Nudge | §4.2, §5.2 as written |
| D4 | **The reminder at zero is Time Sensitive** (the reminder only) | The capability is on Plain Dev's App ID (Xcode, 2026-12-09); the App Store App ID needs the same (lead step) |
| D3 | **"Go for everyone"**: the countdown on every friend's Lock Screen from the first second. He accepts that the server and Apple learn which message is a countdown and when it ends, never the words or who answered; the privacy policy gets a sentence | Tier B is built after tier A, behind a server flag, with the §5.3 privacy sentence. **To show the owner before deploy** (§14.8 R19): the server never learns an answer's value, but knowing which message is a countdown it can tell that a member reacted to it and when (it sees every reaction's existence today) |
| — | Old builds show the text "with a plain '⏱ 10 min' style line and still notify" | When the person typed words, the sender adds a last line `⏱ 10 min` (the duration in the sender's language) to `text`; the countdown member says the suffix's UTF-16 length (`line`) and new builds hide exactly that suffix when it starts with "\n⏱" (§14 T25; an invalid `line` hides nothing and leaves the countdown valid), the NSE too. With nothing typed the text is "On in 10 min" and no line is added. An edit re-appends the original suffix exactly, when the original had one |
| — | Tone: "a little bit playful, annoying, but within the guidelines of what we can and can't do" | Nudge by hand, the Time Sensitive ring for those who asked, the pulse at zero; nothing automatic beyond that |

2026-12-10: asked whether the first version should ship without tier B, the owner answered **"Keep
it, keep fixing."** Tier B stays in the first version; its reconciliation was redesigned (§13.0,
§14.12).

2026-12-10, later: asked whether a tapped In or Late may show on a pushed card only at its next
update (the cut proposed after gate round 10, §14.12), the owner answered **"Answer must show at
once."**, and then **"stop cutting corners, do it properly"**. So Plain redraws a pushed card
whenever its record changes (§13.4), no behaviour is cut to pass a review, and the gate is both
reviewers with no blocking finding.

Names in this lane: the lane's **step B** is tier A plus D1, D2 and D4; its **step C** is tier B (D3).

## 13. State machines

Redesigned 2026-12-10 after gate round 7 (§13.0). This section and §14.0 to §14.6 are the whole
rule set; the review records in §14.7 to §14.11 are history and override nothing here. For the
phone side, the executable model of §13.8 is the source: where the prose and the model disagree,
the model says what Plain does and the prose is fixed.

Every phone computes a countdown's shared state with one pure function, `CountdownTimeline`
(MessagesCore): a **fold in `seq` order** over the countdown message and its stored events
(changes, answers, plain reactions, unsend), each with its conversation `seq` and server time `at`.
Events are stored when they arrive and the fold runs again whenever one lands, so the same events
give the same result on every phone in any arrival order. "Ended" is not stored: it is `server now ≥
end`, read after the fold. What this phone did (armed, consumed, cards seen) is a separate local
record, never part of the shared state. **Upgrade:** the fold reads only events stored by a build
that knows countdowns; a countdown whose own message was stored by an older build is void on this
phone (its text and ⏱ line show), and a change or answer stored by an older build is a plain
message or reaction. No backfill: an older build kept no countdown members to rebuild from.

### 13.0 Why tier B was redesigned

Rounds 4 to 7 found 2, 2, 4 and 4 blocking tier B items, each fixed by a new rule that the next
round broke. Read as a set they come from three root causes:

1. **Two writers of one card.** The server (by channel pushes) and the app (by `update`) both wrote
   the pushed card's end, in two clocks, so the app had to guess who wrote last and compare it with
   the bubble: the conflict test (R7, R30), the `s` and `x` fields, the queue read "after the
   server's write", the order of card rows (r4 Codex 5, r5 Neon 6 and 7, r6 Neon 6, r7 Codex 1, r7
   Neon 1 and 2).
2. **Two judges of validity.** The server re-implemented the phones' rule that makes a fifth
   countdown in an hour void, from different inputs (its own log; the phones count what each holds),
   so for an honest sender its copy could disagree with the bubbles. That needed the conflict test,
   a 24-hour start log and flag-off exceptions (R12, R38, R41, S20; r5 Neon 10 and 11, r6 Neon 10
   and 11, r7 Neon 5 and 10).
3. **Several meanings of "gone".** A card the server ended, one the person swiped, one a reboot or
   "Live Activities off" removed, and one Plain evicted to make room each had their own restart
   rule, and the 2-card ranking mixed cards Plain cannot start or end with ones it can (R8, R9, R31,
   R35; r5 Neon 5 and 7, r6 Neon 7 and 14, r7 Neon 4).

**The redesign keeps every owner decision (§12) and everything §9.1 proved, and replaces those rules
with four:**

- **One truth, one direction.** The encrypted messages decide. The sender's own bundles carry the
  same facts to the server (start, +5, cancel, unsend) in the same `seq` order, and the server
  applies them with the **same** checks as the fold (§13.5), so its copy equals the fold for every
  honest sender. Validity is shape and provenance only (§13.1: a request's message, a resend or snapshot copy, and a message stored by an older build are void); no count of earlier countdowns makes one void, so
  every phone and the server agree on what is a countdown. Quotas only decide whether a card
  **starts** (§13.5), never what the countdown is.
- **One writer per field.** A pushed card's end and zero (`e`, `z`) are written only by the server;
  a local card's only by Plain. Words, answer, buttons and this phone's clock offset live in the App
  Group record, written only by Plain. Plain never re-times a pushed card; to redraw one it re-sends
  the card's own content at that content's own stamp, which ActivityKit does not treat as older,
  while any later server write carries a higher stamp (§13.4), so nothing compares two ends: the
  conflict test is gone.
- **The fold can only end a card.** When the fold or this person's choices say a card should not
  be there (§13.6 `CardKept`), Plain ends it, whoever started it. Nothing else runs in that
  direction.
- **Gone is gone until a reboot.** A card that leaves without Plain ending it (the server's end, a
  swipe, Live Activities off, the system) gets no new card for that countdown in this boot session.
  Plain never ends a pushed card to make room; it only refrains from starting its own.

Costs, stated: a sender's modified client can make its own countdown's card show a time its bubble
does not (L8); a card lost to a reboot may come back, one lost any other way does not (S8); the
hourly cap no longer makes a countdown void, it only hides the choice in the sender's app and skips
the server's card (L3).

### 13.1 The countdown (shared; one per message)

Shared states: **void** (never a countdown), **running** (`now < end`), **ended** (`now ≥ end`),
**cancelled**, **replaced**, **unsent**. `end` = the countdown message's `at` + `duration_s` + 300 s
× the extensions accepted so far in the fold. **Settle** is `end` + 15 min.

| From | Event (in `seq` order) | Who may | Accepted when | To | Otherwise |
|---|---|---|---|---|---|
| — | a `text` or `card` message with a valid `countdown` member (§5.1, T6) and no `countdown_change` member | its sender's account | the conversation was accepted on this phone **when the message was stored** (a request's message is void forever, P15); it is not a `resend` copy or a history snapshot copy (T15). Nothing else: no count of earlier countdowns (L3) | running or ended | **void**: the message is text, its ⏱ line shows (§12) |
| running | `countdown_change` `add_s` = 300 | the countdown's sender account | the change's `seq` > the countdown's; its `at` < the end the fold holds at that point; fewer than 3 extensions so far; a `message`-class reply (never a reaction) whose header names the target, with no `countdown` member, no `mentions`, `cancel` absent | running, end + 300 s (a phone that read "ended" reads running again if `now` < the new end, T9) | not a change; the message shows as a reply ("+5 min") |
| running | `countdown_change` `cancel: true` | the sender account | the change's `seq` > the countdown's; its `at` < the end the fold holds at that point; a `message`-class reply whose header names the target, with no `countdown` member, no `mentions`, `add_s` absent. No extension count: cancel is unlimited | **cancelled** | not a change, shown as a reply |
| cancelled | another cancel, valid or not | the sender account | — | cancelled: no effect, shown as a plain reply, no second line | — |
| running | a newer non-void countdown, same sender, same chat | the sender account | its `seq` > this one's and its `at` < this one's end | **replaced** | — |
| any but void | a valid `unsend` of the countdown message | its sender's account | the existing recipient rule (§9 `unsend`: 24 h) | **unsent** | the existing rule |
| any | an `edit` of the countdown message's text | its sender | the existing edit rules | same state, new label | an edit never changes the countdown |
| — | an edit, unsend or Delete of a **change** message | — | — | no effect: an accepted change is an event, not its bubble (T23) | — |

Nothing else changes a countdown: answers and plain reactions never do.

### 13.2 One person's answer (shared; per countdown, per account)

The fold reads every reaction by that account on the countdown message, in `seq` order, and keeps
only those with `seq` > the countdown's `seq` and `at` < the end the fold holds at that point, while
the countdown is running at that point. After the countdown ends, is cancelled, replaced or unsent,
the answers are **frozen** as they stood; later reactions are ordinary reactions and never change
them.

| From | Event (a reaction by the account) | To |
|---|---|---|
| none, In, Late, Can't | 👍 with `answer: in` (⏳ `late`, 👎 `out`) | In / Late / Can't |
| In, Late, Can't | any other reaction (❤️), a reaction with a mismatched `answer`, or `remove: true` | none |
| — | any reaction by the countdown's sender | ignored: the sender is the host, has no answer and no face (a DM shows one face: the friend's) |
| — | a reaction from an account that is not a member at its envelope's version | refused by the existing reaction rules |

Storage keeps every countdown event in its own table (`countdown_event`: the countdown's message,
kind, account, value, `seq`, `at`), so the fold and the frozen record survive later reactions and
restarts.

**One local order (G14).** Every local event of an account on a countdown takes a durable,
strictly increasing local number `lc` (one counter per account on this phone) **at intake**: the
first thing any process does with a tap (the app, a notification action, a card's intent) is one
atomic append to the **intake journal**, an App Group file under its own file lock that holds the
counter, before any queue read, await or other work. The events: each **answer action** made on this
phone (an In, Late or Can't tap, and a plain reaction or a reaction removal on the countdown
message; one of the last two made while this phone shows the countdown ended is not L while it is
pending, and when it settles it is **landed** if the fold counted it, because the true end was later
(an extension this phone had not read), else **ignored**, an ordinary reaction), each **cut** this phone learns
(G11), and each **local stop** (§13.7) and its undoing. The **action log** keeps per action its `lc`, value (In, Late, Can't, or none for a
plain reaction or removal), `client_id`, the server-time moment when a sample exists, where it was
made (the app, a card, or a notification whose countdown this phone did not hold yet), and its
outcome: **pending**, **landed** (with its `seq`), **refused**, **dropped late** (the outbox's
drop at the end, or a send the server accepted at or after the end: its self copy is read and the
fold does not count it, model `outcome`), or **ignored** (a tap §13.7 did not turn into an answer; an ignored tap is not an
answer action anywhere below). The serial queue moves each journal entry into the store in the transaction that
queues its send. An action becomes **landed** only in the transaction that stores its own accepted
event (its self copy, matched by `client_id`) in the fold, so "landed" always means the fold holds
it; a send the server accepted whose self copy has not been read yet stays pending, and one whose
self copy the fold does not count (accepted after the end) is dropped late, decided by the rule
below exactly like the outbox's drop. Outcomes are derived from the log and the fold at every read,
never stored apart from them. The outbox sets
refused or dropped late in the transaction that settles or drops the send, and never deletes an
action. **A send is in flight until its reply** (model round 6): the outbox sends one action at a
time, in `lc` order, and checks the end on this phone's clock when it sends (at or after it, the
action is dropped late). The request then leaves unchanged, with the action's value and
`client_id`. The server takes it whenever it arrives, even after the sending process died, the
account signed out or zero passed, and judges it against its own fold then: an answer it takes at or
after the end is not counted, and its self copy settles the action as dropped late (above). The
reply settles the action only while the process that sent it still waits for it. A process killed
with a send out, or a reply that never comes back, leaves the action pending, and the outbox sends
it again; the server answers a retry of an action it already took (the same device and `client_id`)
with the copy it stored, never with a second event. The order of `lc`
is the order the person acted on this phone; no server-time estimate, sample or later clock
correction changes it.

**The effective answer** of an account on this phone, one rule whether the countdown runs or has
ended, recomputed at every pass. Let L be the account's latest answer action (highest `lc`) on the
countdown:
- **L pending:** L's value, at once (it wins over everything the fold holds, another device's
  answer of this account included). An older action is never used again, whatever happens to L.
- **L dropped late:** L's value, when L has a server-time moment before the end (it was made with
  a sample while the countdown ran), unless the fold holds an answer event of this account from
  another device with an `at` later than L's moment. **Every other dropped-late action counts as not
  made** and the fold decides: one without a moment (made before the first sample after a reboot:
  no trustworthy clock says it was made in time), and one whose moment is not before the end (for
  example a notification tap on an unread countdown that had already ended).
- **Otherwise** (L landed, L refused, or no L): **the fold**, by `seq` (T24). A landed L is in the
  fold at its own `seq`, so whatever came after it (a plain reaction from this device, another
  device's Can't) wins by `seq`, and L is never brought back.
So the answer changes after the end only by facts: L's outcome, or another device's pre-end answer
arriving late (a later answer of the same person). Plain suspended or killed through zero loses
nothing: L and its outcome are in the log before and after. An extension that makes the countdown
run again changes nothing in this rule; a cancel, replace or unsend ends everything anyway.

**A notification tap on a countdown this phone does not hold yet** (§13.7), and a stop made by one,
is logged with the chat and message the notification named. It is L at once like any action (the
selection shows it, and never reverts when the queue settles it); every effect needs the countdown
held (`Eligible`), so nothing else reads it before the message is read, and a stop's mark acts at
once all the same (§13.7). When the message
is read, **one transaction** promotes every entry for it in its original `lc` order: actions become
ordinary actions if the message carries a valid countdown, else **ignored** (the server never answered it); a stop becomes an
ordinary stop, or is cleared with its mark when the message is not a valid countdown; a newer In or
Late among them clears an older stop as §13.7 says; then normal retention applies (G12). Entries
whose message is never read, and their marks, are deleted at the tap + 1 day + 4 h 30 min (the
longest a countdown sent before the tap can act), sign-out or not.

**A local stop** (§13.7) overrides the effective answer for effects: while the latest of this
account's local stops and In or Late actions on the countdown (by `lc`) is a stop, this phone's
effects for it stay off.

### 13.3 This phone's reminder (local; identifier `countdown.<accountTag>.<countdownKey>`)

Local record per account and countdown (G12): `armed` (Plain added a request and has not removed
it), with `redacted` (the request's words are only "Countdown", as for a hidden message), and
`consumed`. Delivered rows are what the notification center reports, not a state. **Who
acts:** Plain adds, replaces and removes; the NSE only removes (L1, S14); the system fires.

**One serial owner.** Every countdown effect on this phone (passes, answer taps from the app,
a notification or a card, record writes, redraws, card starts and ends, reminder adds and
removals, sign-out) is a job on one serial queue, run one at a time to its end; a job never yields
the queue while it waits on a system call (no actor re-entrancy). Each job reads the fold, the
settings and the signed-in account when it starts. So a pass that started before a Hide, a Can't or
a sign-out finishes before that job begins, and the next pass sees it. **The queue drains the
intake journal (§13.2) in `lc` order:** for an account, an entry is processed only after every
lower entry is settled; a queue read takes an `lc` when it starts, and validates only taps with a
lower `lc` (one made while it was in flight waits for the next read, model round 9), so an action never reaches the outbox, and an add or start never runs,
ahead of an earlier tap. **Two exceptions run outside the queue: the stop's fast path and a tap's
immediate selection** (§13.7). So that they never race the queue, **every** app-originated system call
sequence for a countdown, queue jobs included (a card's read-update-read, a card start or end, a
reminder add, replace or removal), holds that countdown's **effect lock** (an App Group file lock
per account and key) for its whole sequence and reads what it writes from inside the lock.
Record writes, any writer, also hold the countdown's **record lock** (file reads and writes only).
Lock order: effect lock, then record lock, then journal lock; the record and journal locks are
never held across a system call or while waiting for a lock earlier in that order.

**Crash-safe records** (G13). Before an add Plain records `arming` with the request's fire moment;
after the add and its read-back, `armed`. Before a removal, `removing` (kept with the state it came
from). At the start of every pass, before step 1, each open record is resolved against the system's
lists, the final fact first: delivered, or a fire moment 2 s or less ahead or past, is **consumed**;
pending is **armed** (a `removing` that never ran is taken again by step 2); missing otherwise is
**consumed** when it was confirmed `armed` (iOS dropped it, or the NSE removed it), and **none** only
when it was `arming` (the add never landed) or `removing` (Plain's removal landed). A pending request under `countdown.<accountTag>.<key>` with no record is recorded armed, with its fire moment. **Consumed and pending are two facts**: `consumed` only forbids a new add; a request still pending is removed by step 2 and sign-out whenever `Wants` fails or its words must not show, whatever its record says. A request pending while the record says **consumed** came from an add that iOS applied after the reminder was consumed (it rang, or its fire moment passed while the add was out, G8): a running Plain removes it at once, without the effect lock, and the record stays consumed (model round 4). A failed add
or replace is cleaned up by a removal with its read-back, like any removal (consumed wins over
none).

**The extension's removals.** The identifier carries `accountTag`, a short keyed hash of the
account, so a request belongs to one account. Before its first add for a countdown Plain writes a **verification record** into the App Group (account, chat, sender, the countdown's `seq`, its key, the fire moment of the request Plain last added or is adding, and the countdown's **end** in server time as the fold held it at that write, updated before every add or replace and at every pass that sees an extension)
and keeps it until the countdown's local records go (G12), through every replace; the NSE checks a
cancel or a newer countdown against this record, not against a pending request, so a cancel that
lands while Plain is between a removal and an add is still checked and marked. The NSE acts only for
the account it decrypted for, and the record's account must match. The NSE's removal mark is
authoritative. Plain and the NSE share one file lock in the App Group for a countdown, its **effect lock** (§13.3 "One serial owner"):
- **Plain** takes the lock (inside a background task), checks the mark, adds or replaces only for
  an unmarked key, checks the mark again after the add returns, and releases. An add or card start
  caused by an entry runs only after every stop entry with a lower `lc` has closed its intents
  (the ordered drain above). A marked key at
  either check: Plain removes its request (read back) and records consumed. iOS counts an add's
  interval from when it takes the add, so an add it applies late fires late: the pass replaces it
  like any moved fire moment (step 4), past the late grace it is removed (consumed), and one found
  pending after its reminder was consumed is removed at once (below). This replaces the old
  10-second rule (model round 4). **A stop mark** (a local stop, §13.7) is checked at
  the same two points and also before and after every card start; an add or start under a stop
  mark is undone the same way, but recorded **none**, not consumed (the read-back still records
  consumed if it fired), since a newer In or Late here clears the stop.
- **The NSE** writes its mark first, then removes outside the lock, then waits for the lock until
  its own deadline and, holding it, removes again (catching an add that was in flight); still
  locked at its deadline, it removes without it. An NSE killed after its mark has left the mark,
  which every add's second check and every pass reads; killed after its first removal, it has done
  the removal too. (Model round 6: with the removal first, an NSE killed between its removal and its
  mark left no mark, so an add of Plain's that landed after the removal rang at the old end.) Before
  the first unlock it can read no record and removes nothing (§13.9, R2).
- **Every pass** checks the marks first: a key with an NSE mark and a request still pending is
  removed and consumed; a key with a stop mark is removed and recorded none (consumed only when the
  read-back shows it fired).
So a mark wins whenever Plain or the NSE runs after it. **Stated, best effort** (exact windows in
§13.9): a request can still ring after a cancel when the NSE did not run or was killed before its
first removal (S14), or when the system completes Plain's add after the NSE's removal and Plain died
or was suspended before the add's second check (R1 ordering (2)); Plain's next pass removes the
delivered row.

**A pass** runs only after a queue read has finished (never in the middle of one; bounded to 30 s
of waiting), at launch, foreground, every processed change, `significantTimeChange`, and each zero
and settle while Plain is open. Its steps are not a plan made once: after each call the pass computes its next work again from
the durable facts and the system's lists, and it ends when there is none (the model's
`queueWork`), so a fact that changes during a pass is read before the next call. Its steps, in
this order:

1. **Consume.** Every armed request that is no longer pending and that Plain did not remove (it
   fired, the NSE removed it, iOS dropped it), at any time: **consumed**, for good (G8). A request
   can fire between this read and a removal: so **every removal Plain makes** (steps 2, 3, 4 and
   sign-out) is read back, and one whose identifier is then among the delivered rows, or whose fire
   moment (the one Plain asked for) is already past, is recorded **consumed**; otherwise none, and
   the pass adds it again while `Armable` holds. A removal inside the due window, before the fire
   moment, is consumed only if it rang (its row delivered), else none and added again (model round
   12, lead-approved: the model's `firedEvidence` reads the row and the fire moment, never the
   window). A request that a stored +5 made early is removed even when due (model round 9), by the
   same rule: consumed only if it rang, otherwise none, and the pass adds it for the new end. If it
   rings in those 2 s before the removal reaches iOS, that is R1 (1). A
   request is **due** when its own fire moment (its trigger's next date) is 2 s or less ahead or
   past.
2. **Remove.** Plain removes (none, or consumed by the read-back): every armed request whose `Wants`
   (§13.6) no longer holds; a due request that is not `redacted` while its message is hidden (it is
   not replaced, and its words must not show; a due request that is already `redacted` stays);
   **while there is no sample** (G2 forbids a replace), every pending request that is not `redacted`
   while its message is hidden (its words must not show and it cannot be swapped for a redacted
   one; the person loses that reminder rather than its words showing); and any request still pending
   at settle.
3. **Budget.** The armed requests left and every countdown that is `Armable` but for the budget are
   ranked together by end, soonest first, ties by key; the first 20 hold a place
   (`messagesCountdownReminderBudget`). A due request always holds its place and ranks first. An armed one below 20 is removed (none, or consumed by step 1's read-back); an
   **unarmed** candidate within 20 is **armed**: a time-interval request for `end` − server now
   (G2), that interval computed from Plain's clock right before the call, never when the pass
   decided to add, so a stalled pass never adds a request that rings late; at or past `end` the
   add is not made, except step 4's late-grace ring; the words (redacted after a Hide) are read
   right before the call too; every add, here and in step 4, records `redacted` for the words it carries. An armed one within 20 is left to step 4. An add that fails (notifications off) is cleaned up
   by a removal read back as in step 1 (consumed wins over none).
4. **Replace.** An armed request that is not due is replaced in place (a removal and an
   add under the same identifier: the removal is read back as in step 1, and when it crossed a
   firing the countdown is consumed and nothing is added) when its fire moment
   moved by more than 2 s (an extension, a new server-time sample), at every `significantTimeChange`
   pass (even if unchanged), or when its words changed (an edit, a Hide or unhide: a hidden message's reminder says only
   "Countdown"; the sender's "Ana, Leo in"). The new interval is `end` − server now, never less than 2 s, and only while
   the countdown runs. **A stored extension does not wait for this step** (model round 6): the old
request would ring before the new end, so a running Plain removes it at once, without the effect
lock, like every removal it owes (§13.9), and records none; step 3 adds it for the new end. So a
call that stalls while holding the lock never lets the old request ring early. An add whose call
was out when the extension was stored is checked against the stored end after its call, like the
marks, and removed when it would ring early. **The late grace** (`messagesCountdownLateReminderGrace`, 60 s: a reminder
   late only by a clock correction still helps; later it is noise) is checked **before** anything
   else in this step, due requests included: with a sample, once server now ≥ `end` + 60 s every
   pending request of the countdown is removed and recorded **consumed** whatever the read-back
   says: the `removing` intent is written with its outcome already decided (**consumed**), so a
   crash between the intent and the call resolves to consumed, never none (an explicit consumption rule, beside step 1's: the person's zero has passed by more than
   the grace, so, as after a firing, a late extension does not arm it again, G8, T9); while `end` ≤ server now < `end` +
   60 s a request that would fire at or after `end` + 60 s, or whose server now + 2 s is not before
   `end` + 60 s, is removed (consumed, as above); one whose fire moment is more than 2 s ahead is
   replaced to fire at server now + 2 s; a due one is left. Before the end, a due
   request is left exactly as it is; only step 2 touches it. A replace that fails is cleaned up as in step 3.

**Sign-out** records a sign-out intent for the account (G13), runs step 1 for it, then removes every
pending request **and every delivered row** under `countdown.<accountTag>.`, each read back like any
removal (consumed stays, G12), ends every card of the account and deletes its App Group records,
then closes the intent. An open sign-out intent is finished first at the next launch, before any
pass; the next sign-in starts from that. A tap still in the intake journal when the intent opens is
drained as a tap of an account not signed in, so it is ignored: an answer tapped a moment before
signing out can be lost (model round 3). It stays lost if the person signs in again before the
queue drains it: the journal marks it at sign-out (model round 8). An action already in the outbox stays with the account
(G12) and is sent at its next sign-in.

| # | From | Event | To |
|---|---|---|---|
| 1 | none | `Armable` and a budget place (steps 3) | **armed** |
| 2 | armed | step 4 | armed (the same identifier, replaced) |
| 3 | armed | step 2 | **none** (Plain's removal) |
| 4 | armed | step 3, below the budget | none |
| 5 | armed | step 1 | **consumed** |
| 6 | consumed | anything | consumed |
| 7 | none | `Armable` again (Can't then In, an extension that makes it run again, a budget place) | armed |

**Delivered rows** (in any state) go at chat open, at settle, at Hide, at an edit, when a late
extension makes the countdown run again (T9: its "Now" would be wrong), and when `Wants` stops
holding. Never at zero, at firing, or at a Show Previews change (iOS applies Show Previews itself).
A delivered sender reminder keeps the names it fired with.

### 13.4 This phone's Live Activity (local; at most one per countdown)

**A card** shows `c` (the key), `a` (the `accountTag` of the account it belongs to: Plain sets it
on its own cards; for pushed cards each device registers its `activity_tag` with its activity token
and the server copies it into the start's attributes) and `o` (its origin: `p` for one the server started, `l.<id>` for
one Plain started, `<id>` the start intent Plain recorded before the request, G13) in its attributes; `o` decodes as optional, and a card without it is a pushed one and, in its content, `e` (the end, Unix seconds,
**server time**), `z` (1 at zero: "Now") and `w` (the card's **stamp**, whole Unix seconds, below).
The view draws the time as `e` − the clock offset in the App Group record (G2: server now as Plain
uses it minus the wall clock; 0 without a record),
and the label, sender, answer and buttons from that record (G9). Without a record it shows
"Countdown" and the time. The view never reads `w`.

**Stamps** (on a pushed card one stamp names one content; a local card has one stamp for life). ActivityKit takes a `timestamp` with every update and end
(`aps.timestamp` in a push) and ignores one "older than a previous update or push payload"
(Apple's documentation of `update(_:alertConfiguration:timestamp:)` and
`end(_:dismissalPolicy:timestamp:)`, read 2026-12-10). Older, not equal: a write at the stamp the
card already shows is applied. Every write to a card carries, as its timestamp, the `w` in the
content it writes, so the stamp and the content always travel together:
- **Pushed card** (tier B): the server takes a new stamp for every new content it publishes,
  strictly above its previous one, and never reuses a stamp for another content (§13.5). So two
  writes with the same stamp carry the same `e`, `z` and `w`, whoever sends them.
- **Local card**: Plain is its only writer. Just before the request Plain reads the wall clock
  and sets `w` = that time in whole seconds, rounded up, + 60 s. It requests the card with content
  carrying `w` − 1 (data only: the view never reads `w`), then at once writes the same content with
  `w` at timestamp `w` and reads the card back. **The read-back is the proof**, not a clock
  comparison: a write ActivityKit ignores is not reflected in the card's `content` (C14,
  2026-12-10), so a read showing `w` means the card's start stamp is at or below `w` and every later
  write at `w` applies; Plain records the card **verified** (G12). A read still showing `w` − 1 (a
  clock moved forward past `w` during the request, however briefly), a failed write, and a local
  card found live (by its `o`) whose intent was never closed as verified (Plain stopped between the
  request and the record) are ended by Plain (its own end, below; none), and the pass may start a
  new one. A verified card keeps its `w` for life: every later write to it uses the same stamp, and
  Plain serializes its own writes to a card (each awaited before the next), so the last call wins.
  No later write to a local card reads a clock, so a clock set back or forward never makes one
  older.

**Writers (one per field).**
- **Pushed card**: `e`, `z` and `w` only by the server (start, +5, zero, end; §13.5). **Plain
  redraws it without writing a field of the server's:** it reads the card's content and calls `update` with that
  content, unchanged but for `d` (the revision of the record it draws, Plain's own; docs/decisions.md, "A countdown card shows the answer tapped on it"), at timestamp `w` from that same content. If a server write with a higher stamp
  is already on the card, Plain's redraw is older and ignored; if one lands after it, the server's
  wins. Either way the screen shows the server's newest content, and Plain needs no counter, no
  budget of redraws and no clock to redraw, as often as the record changes.
- **Local card**: `e` and `z` only by Plain, at the card's stamp: at start (a provisional card: the
  tap's server-time estimate + duration), when the server accepts its message, at each accepted
  extension, and `z` at zero. A local card is requested with no push type, so no push reaches it.
- **The App Group record** (words, answer, buttons, clock offset): only Plain.
- **Plain's end of any card** uses timestamp `w` + 10 years, from the card's content: a server row's
  stamps never pass its start + 8 h and a minute (§13.5), and an unverified local card's start is
  above its `w` only by a clock change during the request (a jump of years is not covered by the
  bound, but by the device result below), so the end is above every write the card can normally
  get, and it reads no clock. On the device an `end` stamped 30 s below the card's stamp still
  ended it (C14, 2026-12-10), so the end does not rest on this bound; the bound is kept so the end
  is also never "older" by the documented rule. Plain records `ending` (G13) before the call; the card is Plain's
  own end once it is no longer live; one still live at the next pass is ended again.

**The redraw rule.** Plain starts observing a card's `contentUpdates` when it first sees the card
(from `activityUpdates`, or the list of live activities at launch), before its first read of it, so
every write after that read reaches Plain. Plain writes the App Group record first, then redraws. A redraw is: read the
card's content, call `update` with it at its `w`, then read the card again; while the `w` read now
differs from the one just sent, redraw again at the new one. Plain also redraws a card whenever its
`contentUpdates` yields a `w` other than the last one Plain redrew under since its last record
write. Why both: the system may show a server write before Plain's read reports it; that write was
drawn either after the record was written (so it shows the record) or before (so its `w` reaches
Plain and Plain redraws at it). After a relaunch Plain remembers nothing about redraws: its first
pass redraws every live card once. Plain writes a record, and so redraws, only when something the
view shows changes: words, sender, answer, buttons, or the clock offset by more than 2 s since the
offset last written (§13.3's 2 s); a Hide or a Show Previews change that redacts is a record change
like any other, so a redaction can always be drawn.

**This phone's record per account and countdown (G12):** the cards Plain has seen live (activity
id, boot session), the ones Plain itself ended, and which local cards are verified (Stamps). A boot session is the system's boot time. Card
decisions are made in the same pass as §13.3's, so after a queue read; a pass that has not yet read
a late extension may end a card at the earlier settle, which is at or after the true zero (3 × 5 min
= 15 min at most).

**The card steps of a pass, in this order:** (1) forget cards seen in an earlier boot session (row
12); (2) resolve every open `ending`, a stop's included (G13: one no longer live is Plain's own end, never gone), then record as gone every card seen live in this one that is no longer live and that Plain did
not end or begin to end (row 11); (3) end what must go: first every card of row 8a (another account, no account, a stop mark), then every card of row 8left (a conversation the signed-in account has left, held or not, pushed or local), then a local card under a pushed one (row 3), extra pushed
cards of one countdown (row 14), every matched card whose `CardKept` fails (row 7), and unmatched
pushed cards only by row 8 (a card is matched by its key **and** its `a`; a card without `a`, which no
build of this plan makes, cannot be tied to an account and is ended by row 8a) (no other rule reads them: their countdown is not known yet), and
unverified local cards (Stamps); (4) room (row 9);
(5) write the App Group record of every card that is live or about to start, and delete a
countdown's record only when no card of that account and countdown is live or about to start (a
local card ended under a pushed one keeps the shared record); (6) start local cards while `CardStartable` (row 2), each after its record is
written; (7) re-time local cards (row 5) and redraw by the redraw rule (row 4).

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

A card Plain never saw live (a pushed card swiped before Plain ran) is not recorded: Plain may start
a local one later while `CardStartable`.

### 13.5 The server's countdown (tier B; one row per started countdown)

The server reads `countdown` and `countdown_change` beside the sealed envelopes of `POST
/v1/bundles`, inside the conversation lock that gives the bundle its `seq`, so it applies them in
`seq` order. **A bundle never fails for a countdown reason**: anything not taken is skipped (no row
change, no card, the message delivered and pushed as any other, `"countdown": "skipped"` in the
answer, never retried). Each check below is the fold's own (§13.1), so for an honest sender the row
equals the fold at every `seq`.

| # | From | Event | Checks (all, else skipped) | To |
|---|---|---|---|---|
| 1 | — | a bundle with `countdown` `{"key", "duration_s"}` | class `message` with `notify` normal or ping; no `countdown_change`; not an unsend; `key` = the countdown key of this bundle's conversation, sender and client id; `60 ≤ duration_s ≤ 14,400`; no row with that key | first, the sender's older running row in this chat with `ends_at` > this bundle's `at` goes **replaced** (row 5), **whatever follows**; then, only if the quotas below pass and at least one device qualifies: **running**, `ends_at` = `at` + duration, the qualifying devices recorded as its targets, and the publisher woken (it starts the card on each). Otherwise no row (skipped) |
| 2 | running | `countdown_change` `{"key", "add_s": 300}` on a bundle | the row's conversation and sender are the bundle's; no `countdown` member and not both `add_s` and `cancel`; class `message` with `notify` normal or ping, not an unsend; the bundle's `at` < `ends_at`; fewer than 3 extensions | running, `ends_at` + 300 s; the publisher woken (it sends the new `e`) |
| 3 | running | `{"key", "cancel": true}` | the row's conversation and sender are the bundle's; no `countdown` member and not both `add_s` and `cancel`; class `message` with `notify` normal or ping, not an unsend; the bundle's `at` < `ends_at` (no extension count: cancel is unlimited and idempotent) | **cancelled**; the publisher woken (it sends the end) |
| 4 | any but unsent | the sender's ordinary unsend of that message (the `countdown_change` `unsend` member is not needed, so an old build's unsend counts) | the row's conversation and sender are the bundle's; the unsend names the row's `seq`; the wire's 24 h unsend rule | **unsent**. Only the state changes, never the published content or its stamp: the publisher woken sends the end only if no end was stored yet (the row was running), resends a stored end APNs has not accepted with its own stamp, and else does nothing |
| 5 | running | row 1 for a newer countdown | — | **replaced**; the publisher woken (it sends the end) |
| 6 | running | `ends_at` passes (the publisher's due time) | — | running; the publisher sends `z` = 1 |
| 7 | running, past zero | settle passes (the publisher's due time) | — | **settled**; the publisher sends the end, `{"e", "z": 1, "w"}`, dismissal now |
| 8 | running, before or past zero | the sender is banned | — | **cancelled**; the publisher woken (it sends the end) |
| 9 | any | the sender's account is deleted | — | **teardown**, in the deletion's own transaction, which first takes the countdown's publish lock as a transaction lock (waiting at most for the one outside call in progress, since a run holds the lock for one call at a time, each with a 10 s timeout), so no send prepared before the deletion goes after it: the sender, conversation and targets are deleted at once (V6); the **teardown record** keeps only the key, `expires_at` (the start + 8 h), per environment the channel lease and what APNs accepted, the published content and whether anything was ever published, the stored end, and every outstanding repair (its channel and due times, publisher step 2) with the publisher's job row, which the record keeps due; every held message push is settled in the same transaction before the targets go: a hold whose start was accepted or unknown is sent passive, one with no start or only refusals is sent as today's normal push (one alert at most, step 3), and the job is closed. The publisher, woken in the same transaction, sends the end (the stored one, else a new one) unless nothing was ever published (then it sends nothing), runs the repairs it keeps, and keeps the record and its leases until `expires_at` |
| 10 | any | `expires_at` (the start + 8 h) | — | under the publish lock (as row 9), the row or teardown record is deleted and its channel leases released (the end's storage has expired); the pool deletes the channels |

- **One lock order for every server operation** (so no two can wait on each other): the
  conversation lock; the sender's advisory lock; device advisory locks in ascending id; the
  per-environment channel lock; countdown publish locks in ascending key; countdown row locks in
  ascending id; the pool lock. An operation takes only a subsequence of these, always in this order
  (a membership, block, mute, sign-out or token change that touches several rows locks them in
  ascending id; the publisher takes its publish lock, then the row, and when a call cycle converts a
  reservation into a lease, or expiry or teardown releases a reservation or lease, the channel lock
  is taken **first**, then the publish lock, then the row, and the row is re-read after all three). A transaction PostgreSQL
  aborts for a deadlock or serialization failure anyway is retried from the start (at most 5
  times, with backoff), and nothing outside the database happens before its commit (G13).
- **Always on.** Every countdown start and change is handled on every server with this code (S18).
  An old server ignores the members (S20).
- **Admission quotas** (they skip the card, never the countdown; counted from the rows themselves, which live
  8 h, so no separate log; a row counts from its admission whatever its starts did, a failed
  channel or an all-normal fallback included, until it leaves the count as below): at most 4 admitted rows per sender per chat in the rolling hour
  before `at`; at most 2 running per sender; no new channel above 8,000 live ones. **Admission is atomic across chats:** row 1 reads and counts these inside the bundle's transaction after taking, last and in this order, a transaction advisory lock on the sender and one on each candidate device in ascending id (locks nothing else takes), so two starts in different chats that share a sender or a device are counted one after the other and never both pass on the same free place. The channel limit is counted under one more such lock, per push environment, taken after those: it counts the pool's channels that are not yet deleted (free, leased, released, deleting, a creation in flight) plus every unpaid create debt.
- **Qualifying devices**: every device the bundle itself was addressed to (never one it excluded or
  that joined later), whose account would get a push for a `normal` message now (accepted, not
  muted, not blocked either way, not banned), never a device of the sender's account, whose latest registration lists `features` `countdown1`, with an `activity_token` and `activity_tag` in the device's push environment, and with fewer than 2 countdowns started
  there that are still running (not cancelled, replaced or unsent) and before their settle (L2). Their copy of the message's push is decided by their start's outcome (publisher step 3: passive when the start was accepted or is unknown, normal otherwise), so each gets one alert; every other device gets the message's push as today.
- **Pushes**: every one carries `aps.timestamp` = the stamp `w` of the content it carries and `"w"`
  in that content (§13.4). **Every content, start, update and end alike, is `{"e", "z", "w"}`**:
  the end in server time, `z` 0 or 1, the stamp. The start is per device (`event: start`, attributes `{"c": key, "a": the device's registered `activity_tag`, "o": "p"}`,
  content `{"e", "z", "w"}`, the published content, `stale-date` ends_at, `alert` with `loc-key`
  "COUNTDOWN" and no sound, `input-push-channel`, `apns-expiration` ends_at); updates and the end go
  on the countdown's channel for each push environment (storage policy 1, `apns-expiration` the start + 8 h, priority 10, no alert); a start goes to a device in its own environment. `e`
  is always server time.
- **The publisher** (one per countdown; it publishes the row's current state, not the events that
  led to it). The row keeps, beside its state, the **published content** (`e`, `z`, `w`, whether it
  is an update or the end, and whether APNs accepted it). No change to a row takes a stamp; a change
  sets, in its own transaction, the publisher's job row (one per countdown, durable) due now and
  increments the row's generation, so no wake lives only in memory; the job is also due at
  `ends_at` and at settle, and the publisher picks up every due job at start-up. A run takes the
  countdown's publish lock (an advisory lock on the key, taken only by the publisher, account deletion (row 9) and the expiry (row 10)) for **one outside
  call at a time**: it takes the lock, re-reads the row and the published content, makes one call
  (one channel send or one start, with a 10 s timeout), records its result, and releases the lock
  before the next call; so a countdown's channel gets one publish at a time, and a waiter (a
  deletion, the expiry) waits for at most one call. Each run does, in order:
  1. In one transaction, lock the row and compute the **target** from the row as it is now:
     nothing once an end was accepted; the stored end itself while one is stored and not yet
     accepted (**an end, once stored, is final**: retried with its own content and stamp whatever
     the row or the clock does after); the **end** when the row is cancelled, replaced, unsent,
     settled or deleted; else an **update**; both carry `e` = `ends_at` and `z`. **Zero is stored,
     never re-derived:** the row keeps `zero_for`, the `ends_at` for which zero was reached; `z` = 1
     while `zero_for` = `ends_at`. The publisher sets `zero_for` = `ends_at` (in step 1's transaction)
     once the database's clock reaches `ends_at`; only an accepted extension, which moves `ends_at`,
     makes `z` 0 again. So a server clock stepped back never turns "Now" back into a countdown, and
     each `ends_at` has at most one zero. The server's clock for deadlines and stamps is G2's
     server now, read after the row lock is taken, and stamps never go back (`w` = max of it and the published `w` + 1). If the target equals the published content, keep its stamp; else take a **new
     stamp** `w` = max(server now in whole seconds, the published `w` + 1) and store the target as
     the published content, not yet accepted. Commit before sending: a stamp is stored once and
     never names another content, so a retry or a crash re-sends exactly what its stamp named.
  2. If the published content is not yet accepted on every channel of the countdown (one per push
     environment among its targets, **leased from the channel pool**, below, in step 1's
     transaction), send it on each channel not yet accepted, acceptance kept per channel (the first one too: the
     same content and stamp as the starts, so the channel's stored message is never older than a
     card); on acceptance mark it accepted if it is still the published content. A failure retries the run, with backoff, until
     `apns-expiration`. A send whose outcome is unknown (a timeout, a crash during the call) may
     still reach APNs later and become the channel's stored message. So each one records a
     durable **repair** on its channel: the publisher re-sends the channel's current published
     content, with its own stamp, 1 min, 5 min and 30 min after the unknown send (the job stays due
     for them, an accepted end included). A repair is done only when APNs accepts it; a repair
     that fails is retried with backoff, and a repair whose own outcome is unknown records its own
     repairs at 1, 5 and 30 min, all until the channel's `apns-expiration` (the start + 8 h), after
     which nothing on the channel can be delivered.
  3. While the row is running, send a start, with the published content (step 1 takes its first
     stamp), to each target device whose start APNs has not accepted. **At most one alert per
     device:** a start is retried only after a definite refusal (an APNs answer that it was not
     accepted), with the device's current token, while the hold below lasts; a start whose outcome is unknown (a timeout, a crash during the
     call) is never retried, since APNs may have it and a second start would be a second alert; it
     is the stated best effort of P3 (that phone may get no card, and has the message's passive
     row). **The message push waits for the start's outcome:** a target's copy of the message push
     is held (at most 10 s, `messagesCountdownStartWait`) and then sent passive when its start was
     accepted or its outcome is unknown, and as today's normal push when its start was still refused at the
     end of the wait, could not be sent (no channel: a refused create, the create-debt cap, a reservation
     the pool could not fill) or did not happen within the wait. A device whose normal push has gone
     gets no start for that countdown, ever. **One
     decision per device, taken once:** each target has a `disposition`, empty, then **start** or
     **normal**, set under the row lock before either outside call: a start attempt first sets
     start (if still empty) in the transaction of its fence, which also checks both deadlines
     against G2's server now read after the lock (the hold's deadline, the bundle's `at` + 10 s, and
     `ends_at`; equal counts as past): past either, it sets normal instead (if still empty) and sends no start; the wait's deadline,
     and recovery after a crash for every overdue hold, sets normal only if it is still empty; whichever commits first wins and the other path does nothing. A start
     that finds normal set is not sent; the normal push is sent only under normal. **Start stays
     start for the whole hold:** a definite refusal leaves it start and the next attempt is a retry
     (above). At the hold's deadline, under the lock: if some attempt was accepted or any outcome is
     unknown (one in flight included), the held push goes passive and no further attempt is made;
     if every attempt was definitely refused, the disposition moves to normal, the normal push goes
     and no start is ever sent again. A refusal that arrives after the held push went passive
     changes nothing (the device has the passive row and no card: stated, as an unknown start). The held push is a durable job row; after a crash
     it is decided from that record (an open start intent is an unknown outcome, so passive). So each device gets at most one alert for the
     message, the card's start or the message's push (an unknown start that never arrives leaves
     only the passive row, stated above). A
     target is a **device**, not a token. **The start's fence:** for each start, in one transaction
     that locks the row (every change to the row, rows 2 to 10, and every membership, block, mute,
     sign-out or token change of a target device takes the same row lock first, through the device's
     targets), the server checks the row is still running, the target still qualifies (a member,
     not blocked either way, not muted, signed in, `features` still listed, Live Activities token
     present) and reads the device's **current** activity token, then records the start's intent
     with that token and commits; the call follows, under the publish lock. So every change is
     either before the fence (no start is sent) or after it. After it, the two kinds differ: a
     **countdown-wide** change (rows 2 to 10) publishes its content or end on the channel after the
     start, so the started card gets it; a **target-only** change (this device's member leaves, is
     removed, blocks either way, mutes, signs out, loses `features` or its token) can stop only
     later starts, because a channel cannot end one device's card without ending everyone's. A start
     already past the fence for that device stays until Plain runs there and a condition it can
     see fails (`CardKept`: not a member, a block made by this account, signed out; muted and
     never asked, P8; a block the sender made is invisible to the phone, P7, so such a card stays
     to the end push), the end push, or the system's limit,
     the channel cost §5.3 states; before Plain runs it shows what S23 says (normally "Countdown" and
     the time). APNs may still deliver an offline phone's
     start after the channel's end; whether a card started then receives the channel's stored end is
     device check C14 (§9.1). Until C14 shows it, such a card keeps its start content until Plain
     runs there (`CardKept` fails, so Plain ends it) or the system's limit, the best effort of P3. A target that no longer qualifies is dropped
     for good; a rotated token is not a reason to drop: the next attempt (after a definite refusal, above)
     uses the current token. An unknown start is never followed by another, so a rotation never
     makes two cards.
  4. Under the row lock, compare the row's **generation** (a counter every change to the row
     increments, read in step 1) with the one now: if it moved, run again from step 1; else set the
     next due time: `ends_at` while `z` is 0, settle after it; none once an end was accepted and
     no repair is due. A change that lands during a run is never lost.
  Stamps only grow and publishes on a channel are one at a time; a card never applies an older stamp (an equal one is the same content, §13.4),
  so a late send never moves a card back. The stored message for an offline phone is the last one
  APNs received: normally the newest, after an unknown send the repairs make it the newest again;
  a send that reaches APNs after its last repair can leave an offline phone's card stale until Plain
  runs there (it then ends or keeps it by `CardKept`) or the system's limit, the same best effort
  as P3. A row has at
  most 9 published contents (start, 3 extensions, up to 4 zeros, end), so its stamps stay within a minute of
  the server's clock and below its start + 8 h and a minute; a start or update that lands late is
  older than what the card shows and ignored (§13.4).

- **Rollback and drain.** A server without this code is never deployed while countdown rows,
  teardown records or pool channels live: the rollback first stops admitting new rows and
  **keeps advertising `countdowns` and applying server parts to existing rows** (changes, cancels,
  unsends, replacements' ends) until every row and record has passed `expires_at`; then it stops
  advertising and answers `409 features_changed` to any bundle prepared against `countdowns`, for 1
  h; only then is the old server deployed. A bundle carries a server part only when its features
  came from a response less than 10 minutes old **at each dispatch, retries included**, and a
  request is bounded by the server's own request timeout (the server ends any request older than
  it; a client retry is a new dispatch); so normally no bundle the old server receives carries a server
  part. One sent earlier and delivered late still could; the old server keeps nothing of it: it
  decodes a bundle into a struct with no field for these members, ignoring unknown members (wire
  §3, `httpx.DecodeJSON`), and its request log carries no request data (`httpx.TestRequestLogCarriesNoRequestData` on dev), so nothing is stored or logged (a test runs the
  pre-countdown server tag against such a bundle). The pool deletes every channel it knows before the old server is deployed.
  Create debt (a lost create Apple may still complete) can outlive the drain: such a
  channel is harmless while no countdown code runs (no publish uses it, and nothing else creates
  channels for the app, so it cannot exhaust Apple's limit), and it is adopted as free, then
  reclaimed, at the first listing after this code is deployed again; the debt records stay in the
  database across the rollback for that. S20's old server is the one before this code was ever
  deployed, when no rows exist.
- **The channel pool** (one owner of every channel's life, per app and push environment). Apple's
  channel API (Apple's "Sending channel management requests to APNs", read 2026-12-10): a create
  (`POST /1/apps/<bundleId>/channels`, body `message-storage-policy` and `push-type`
  `LiveActivity`) answers 201 with the new channel's id in `apns-channel-id` and echoes the
  request's `apns-request-id`; it takes no key of the caller's and stores no metadata; reading a
  channel returns only its storage policy and push type; `GET /1/apps/<bundleId>/all-channels`
  lists the ids of every live channel; a channel serves one environment only. So a lost create
  answer cannot be tied to its attempt by anything Apple keeps. The pool makes it unnecessary:
  - **One creator.** Only the pool creates or deletes channels of its app and environment, one call
    at a time, under one advisory lock (no other server may own them; a second deployment on the
    same app and environment is refused at start-up by a marker row). Before a create it records
    `creating` with the moment of the call; after, the id, **free**. A create whose answer was lost
    (a timeout, a crash during the call) becomes **create debt**: absence from a listing never closes
    it, since no bound on when Apple completes a create is assumed. An id Apple lists that the pool
    does not know can only come from one of its own lost creates (whenever it completed), so it is
    recorded **free** at whichever listing first shows it, never guessed, and pays off the oldest
    debt. The pool lists every 10 minutes. **Capacity counts debt as channels:** the limit of 8,000
    counts every channel not yet deleted plus every unpaid debt, so even if every debt completes the
    channels stay at or below 8,000, 2,000 below Apple's 10,000. Debt is capped at 100 (a
    `FixedChoices` value: a lost create is rare, so 100 means something is wrong): at the cap the
    pool stops creating and alerts the operator, and new countdowns get no card (the quota path:
    the message and its push as today, §13.5 quotas) until debt is paid; reserved and leased
    channels keep working. Debt is never cleared by time.
  - **Reservations and leases.** Row 1's admission reserves one channel place per push
    environment among its targets in the pool's count, in its own transaction under the channel
    lock (so the limit counts reservations too); the publisher turns a reservation into a lease of
    a free channel in step 1's transaction (asking the pool to create one when none is free). A
    reservation the pool cannot fill (Apple answers the channel limit) is released and that
    environment's targets get no start. **Capacity is counted once per place:** the limit counts
    every channel not yet deleted, every create in flight, every unpaid debt, and every reservation
    **not yet backed** by one of those. A create made to fill a reservation backs it (the place moves
    from the reservation to the create, then to the free channel and the lease, never counted twice);
    if that create is lost, its debt keeps backing the place, and the reservation waits for a free
    channel like any other. **A reservation is owned by its row** and has exactly one
    end, each in one transaction under the channel lock: it becomes a lease (the publisher, step 1);
    or it is released when the row reaches an end before any lease (cancelled, replaced, unsent,
    settled or torn down with nothing published in that environment, or `expires_at`, row 10, which releases
    reservations as well as leases), or when that environment has no target left that could still
    get a start (all dropped, or `ends_at` passed with no start accepted there). A create in flight
    or a create debt never holds a reservation: the reservation waits for a free channel and is
    released by these rules whatever the pool does. A drain therefore ends with no reservation. A lease is released only at `expires_at` (row 10). A channel is never leased twice:
    a released channel's stored message belongs to another countdown, so it is deleted, never
    reused.
  - **Deletion.** Under its lock, in one transaction, the pool moves a channel that is **released**
    (row 10), or **free** and reclaimed (beyond 20 spares, or free for more than a day, or a drain),
    to **deleting**; leasing takes only a free channel under the same lock, so a channel being
    deleted can never be leased and a leased one is never deleted. Then it calls Apple's delete and
    records **deleted**; a reconcile re-deletes a `deleting` id Apple still lists and records deleted
    one it no longer lists. So a delete never races a publish.
    A leased channel Apple no longer lists is recorded lost; its cards end when Plain next runs on
    each phone after their settle (`CardKept`), or at the system's limit.

### 13.6 The predicates

One account, one countdown, on this phone.

Every predicate reads one answer, the account's **effective answer** (§13.2, one rule whether
running or ended), and a **local stop** (§13.7) makes every predicate
below that keeps an effect fail.

- **`Asked`**: this account's effective answer is In or Late, and no local stop holds, or this
  account sent it (accepted by the server; for a card, also while its own send is pending: the
  provisional card).
- **`Eligible`**: signed in as this account; a member of the chat; the sender not blocked by this
  account (a block made here or synced from its other devices; a block the sender made is invisible
  here, P7); the countdown not void, cancelled, replaced or unsent; its message above any Delete
  Conversation `through_seq`; not **history incomplete** (§5.3: an older build wrote to that chat's
  data while the countdown was not yet settled, so a cancel may be missing; a pass removes its reminder and ends
  its card like any other `Eligible` failure); not suppressed (G11).
- **`Answerable`** (a button answers): `Eligible` without "not suppressed": signed in, a member,
  the sender not blocked by this account, not void, cancelled, replaced or unsent, above any
  `through_seq`, not history incomplete. A suppressed countdown is answerable, so the tap that lifts the cut (G11) can be
  made after a rejoin or an unblock.
- **`Wants`** (keeps a reminder): `Eligible` and `Asked` (the sender only once accepted).
- **`Armable`** (a new reminder): `Wants`; notifications authorized; running; not consumed; at least
  5 s left; a budget place (§13.3 step 3).
- **`CardKept`** (keeps a card, any origin): `Eligible`; the effective answer is not Can't and no
  local stop holds; `Asked`, or the
  card is pushed and the chat is not muted; before settle; no earlier card of this countdown went
  **gone** in this boot session (§13.4 row 11); and, for a provisional card, its send still pending
  and before its provisional end.
- **`CardStartable`** (Plain starts a local card): `CardKept` as a local card (so `Asked`); running
  with at least 30 s left; Live Activities enabled; Plain in the foreground; no card for this
  countdown live; fewer than 2 cards live on this phone, any origin; no start of it refused by the
  system since Plain last came to the foreground (its activity limit or an error: the answer and
  the reminder go on, and the card is tried again at the next foreground; model round 9, lead
  2026-12-11). With several candidates, the
  soonest end first, ties by key, while room lasts. Consumption and the reminder budget never apply
  to cards.

### 13.7 Buttons (notification, card, bubble)

**Can't stops this phone first, without waiting for anything.** A Can't from a notification, a
card or a bubble, whenever it is tapped (running, after zero, offline, without a sample), first
**removes the request** `countdown.<accountTag>.<key>` (pending and delivered) with no lock, no
journal and no clock: a process killed after this call has already removed the reminder, and one
killed before it never took the tap (§13.9). This removal changes no record: the reminder's record
changes with the journal append below (an armed reminder becomes none, or consumed when it fired),
so a process killed between the two leaves it `armed`, which the next pass finds missing and records
consumed (R1b, model round 6). Then it makes **one intake-journal append** (§13.2), under its file lock, holding the stop with its `lc`, a
**stop mark** for that account and countdown key (beside the NSE's marks, §13.3), and the stop's
intents (G13): `removing` for the request and `ending` for every card of that account and key, each
marked as a stop. Then, outside the serial queue, it removes the request
`countdown.<accountTag>.<key>` (pending and delivered) and ends those cards (Plain's own end, which
applies whatever the card's stamp, §13.4). **Each of these calls is fenced:** it is made while
holding that countdown's **effect lock** (an App Group file lock per account and key; the journal
lock is held only for durable state transitions, never across a system call, so a stalled call on
one countdown never delays a tap on another), and only if its intent is still open and no In or Late with a higher
`lc` **validated as an answer** (below) exists for that key (a newer tap not yet validated, or one
settled ignored, never suppresses a stop's calls); afterwards it closes its intent under the same lock (a validation of a newer In, below, takes the same
effect lock). **The stop waits for the effect lock only until its deadline** (the same as the
NSE's, well under a second): when a stalled call holds the lock that long, the stop removes and ends
without it, then closes its intents. That is safe: an add or start in flight checks the stop mark
after its call and undoes what it made (§13.3); a validation of a newer In needs the effect lock, so
it cannot run while the stalled call holds it; and a stop's removal is recorded as Plain's own
(none), so if a newer In was validated just before, the pass that follows its validation adds the
reminder again (model `stopWithoutLock`, property `stopActsAtOnce`). The serial queue
closes a stop's open intents itself (doing the removal or end if still due, by the same fence)
before it runs anything caused by a higher entry. So an older stop never removes a newer In's
reminder: either it acted before the In's add (which waits for it in the ordered drain), or it finds
the newer In already validated and does nothing; and an In that is not (yet) an answer never stops a
Can't from acting at once.
Recovery reads these intents like any other: a stop's removal is Plain's own removal (**none**, or
**consumed** when the read-back shows it fired), never "missing, so consumed"; a stop's end is Plain's
own end, never gone; so a later In restores both. The notification and the card carry the key,
so this needs no queue read, no fold and no clock (G2: removals need no time). A job that is in the
middle of a system call when the stop lands is not interrupted, and need not be: every add and card
start checks the marks before and after its call (§13.3, the same rule as for the NSE's mark), and
removes what it just made under a marked key; every pass checks the marks first. Then a serial job
moves the stop into the action log with its `lc` (§13.2). A local stop lasts until a newer In or
Late **is validated as an answer** (below: the countdown held, running and `Answerable`): that
validation, in the ordered drain, clears the stop mark **only if** the In's `lc` is above the
stop's, under that countdown's effect lock, so an older In never clears a newer Can't, and an In that answers
nothing (ignored) never clears a stop. An **unread** In or Late (its countdown not yet held, §13.2)
with a higher `lc` clears the stop in the drain too: it is promoted later and never validated
again, and it is the person's latest intent (model counterexample, round 1). A Can't that turns out to
answer nothing when it is validated (read or unread: the countdown void, cancelled or not
answerable) clears its own stop, since there is nothing to stop; an unread entry that is drained
after its countdown was read is validated like a read one (model round 3). A tap is validated
at its own moment (its server time as Plain knew it then), never at the time the drain runs, and
only after a queue read to the head that began after the tap, so a +5 Plain had not read yet
never makes a tap made before the true end count as late (model round 3). The same read decides
whether a plain reaction came after the end. An action dropped or accepted late that cannot show
a moment before the end (no sample, or a moment at or after it) answers nothing, so the answer
before it stands (model round 3). Stops are kept as G12 keeps lifts. Only then does the tap go on as an answer, below.

**Every tap shows at once** (§12, "Answer must show at once"). Right after its intake append, and
before any queue read, outside the serial queue, the tap first checks, under the countdown's **record lock** (below),
that its account is the signed-in one and no sign-out intent is open; if not, it is settled
ignored at once and writes and draws nothing (a stop still removes that account's own request,
§13.7, which is cleanup, never a new record). Otherwise it rewrites the App Group record of that
account and key under the record lock, which is held only for file reads and writes, never across a
system call, so it is taken at once. Then it redraws every card of that account and key, matched by
`(a, c)` (the redraw rule, §13.4), under the effect lock: at once when it is free, else as soon
as the call that holds it ends (the tap's redraw waits for the lock; it is never handed to the
holder, which may be the NSE and cannot draw). A redraw reads the record as it is when it draws,
so the latest write is what shows, whichever tap or job wrote it. So the bubble shows the tap at
once and a card at once, or right after a call already in progress on that countdown (property
`tapDrawnAtOnce`); a tap that lands while Plain is killed is drawn by the first pass after the
relaunch, which redraws every live card (§13.4 row 4).
**One exception to immediate intake: a Can't during a card start** (design (b), §13.9). A Can't
that arrives while one of Plain's own card starts is in flight makes its first removal at once, then
waits in memory, with every tap after it, in order, until that start has landed; the serial queue
takes no new work until they are taken (intake first). While they wait, the selection shows the last
tap taken, not the waiting ones; the wait is the start call's own length. A process killed while
they wait loses them, like any tap killed before its intake (R1b): no Can't was shown, so no stop
holds, and the reminder its first removal took is recorded consumed (above). Taps are taken in the
order they arrived (model `tapsTakenInOrder`, `everyTapTaken`).
**The selection a record shows is always computed, never patched,** by one function used for every
surface (record, card, bubble, notification): the newest journaled tap of that account and key
that is not yet settled (by `lc`); else, on a suppressed countdown (G11) without a lift **that is
still running**, none; else the effective answer (§13.2), which after the end is the frozen answer
shown as it is (G11, P5). Every
record write, the queue's and the fast path's alike, computes it under the record lock (never the
effect lock, which is only for system calls); settling a
tap (validated or ignored) is itself followed by a record write, so an ignored tap disappears and a
newer unsettled tap stays shown, whatever order the writes ran in.

**Every tap is settled.** A journaled tap that the steps below do not turn into an answer is
settled **ignored** in the action log (not an answer action: it is never L, never pending, never
clears a stop); a Can't that is ignored only because it came after the end keeps its local stop,
and one that answers nothing (void, cancelled, not answerable) clears it, as above.

In, Late and Can't answer the countdown **as it is now**. A button in the background first reads
the queue to its end, bounded by `replyWait` as Reply does (§5.2), so a late extension already
accepted is in the fold. When the read does not reach the head in that time (offline), the tap is
validated against what this phone holds: so In, Can't, In offline ends with the stop lifted and the
reminder armed again at once, not when the network returns (model round 4). A timeout belongs to
its read: it ends that read and covers only the taps made before that read started; a tap made
while it was in flight waits for a read of its own, bounded by `replyWait` in turn (model round 11:
an older read's timeout judged a newer In against an end a +5 had already moved). A read that timed
out never counts for an unmatched card (§13.4 row 8). Then:

- **Without a sample** (after a reboot, G2), "running" cannot be read from a clock: a tap is
  validated by the fold alone (held, not cancelled, replaced or unsent, `Answerable`) and counts at
  once as the latest action for what needs no time (the selection shown, removals, clearing an older
  stop); nothing is armed or started until a sample (G2); the outbox decides at dispatch, after the
  first sample, whether it is sent or dropped late, and a dropped-late tap without a moment counts as
  not made (§13.2).
- **This phone holds the countdown, it is running and `Answerable`** (§13.6; a suppressed one is
  answerable, so the tap that lifts a cut can be made): the tap answers (the reaction is queued,
  it counts at once as the latest action, §13.2) and a pass follows. A consumed reminder or a gone card never
  changes this: after a late extension a card still showing answers again (T9).
- **It holds it and it is not running or not `Answerable`**: nothing is sent; a notification's row
  goes; after a Can't the card is already ended (the local stop, above); after an In or Late it is
  left to the pass that follows (§13.4 row 7 ends it when `CardKept` fails; otherwise it is redrawn
  without buttons).
- **It does not hold it yet.** A notification button (the extension read the message, but the
  read did not reach it in time, offline): the answer is queued as §5.2 says and shown at once,
  but the outbox holds it (and every later action, in order) until the row is read and the action
  validated, so an answer to a countdown that turns out void or not answerable never leaves the
  phone (model round 5, `ignoredAnswerNeverSent`); it is dropped by the outbox if the countdown
  ended before it left (T24); no reminder is armed until the row is read. A card button (only the key is known): nothing is sent, and the card
  is left to §13.4 row 8. In fact the view of such a card has no record for its key and draws no
  buttons, so this tap cannot happen (model `unmatchedCardSendsNothing`); a card's buttons exist
  only on a countdown this phone holds, where a card tap is the same as a bubble tap.

### 13.8 The executable model (2026-12-10)

Prose reviewed by an adversary does not converge: every rewrite of a rule opened new readings
(gate rounds 22 to 25 stayed at 2 to 4 blocking findings each). So §13.2 to §13.7 are also an
executable model, and **the model is the source**: where this section's prose and the model
disagree, the model says what Plain does, and the prose is fixed.

- **Where.** `Packages/PlainKit/Tests/CountdownModelTests` (pure Swift, no UIKit, ActivityKit,
  UserNotifications, files or network): `Model/World.swift` (states and events),
  `Model/Derived.swift` (the fold, the effective answer, the selection, the predicates of §13.6,
  the App Group record), `Model/Reducer.swift` (what each event does; every outside call is an
  intent, a call and a result, G13), `Model/Properties.swift` (the invariants),
  `Model/Explorer.swift` (the search), `Model/Rules.swift` (the tables, row by row). It later
  becomes the production reducer's test oracle: `CR`, `CE` and `CN` tests replay its traces
  against the real engine.
- **What it holds.** One countdown from a sender to account R, who has two phones; the server's
  log, fold and publisher (stamps, the end is final). Per phone: the stored events, the intake
  journal and action log, cuts and stops, the reminder's record and iOS's pending request and
  delivered row, the NSE's mark and verification record, the cards (content, stamp, what each
  draws) and Plain's card records, the App Group record, the clock (sample error, used mark, boot
  session, first unlock), the account, notification and Live Activity permission, and three
  processes (the serial queue, a tap's fast path, the NSE) sharing the effect lock. Plain's process
  is dead, suspended, running in the background or in the foreground; only a running one acts, its
  own computation takes no time, and only system calls can stall. The sender S's phone is optional
  (`senderPhone`): its provisional card before the send is accepted, its card and reminder with the
  names of who is in, and S as an observer of R's answer. Time is whole ticks of server time; the 2 s, 5 s and 30 s
  thresholds are one tick.
- **Events** (every source in §14): the sender's +5, cancel, unsend and replacement and the
  account's deletion; the send accepted or failed; R leaving and rejoining the chat, Delete
  Conversation, a history gap, and a countdown void from the start; each stored event reaching each
  phone in any order, and a queue read to the
  head; the push-to-start and each channel content, in any order, late or never; In, Can't and a
  Late and a plain reaction on either phone, read or unread, with or without a sample; a Can't
  killed right after its first removal; the outbox's send (dropped at the end, else on the wire)
  and the server taking it later, accepted or refused, its reply delivered or lost, whether or not
  the process that sent it still lives (round 6); one queue step, fast-path step or NSE step at a time
  (so every interleaving of calls and their results); the stop's and the NSE's lock deadlines; the
  reminder firing; a swipe or system end of a card; iOS dropping the request; any add, card start,
  card end or redraw call failing; notifications or Live Activities turned off or on; a redraw
  overtaken by a newer write; the app killed between any intent and its call or result, relaunched,
  backgrounded, suspended (only while its pass waits for a call or is done); every call (an add, a
  removal, a card start, update or end) applied by the system by its own event, in the order made
  for its subsystem, whether or not the process that made it still lives (a killed process loses
  its continuation, never a call it made); the NSE killed between receiving the push, its first
  removal, its mark and its second removal; a queue read that times out at `replyWait`; a tap that
  arrives while a card start is in flight and waits for it; a retry the server answers with the copy
  it stored (it keys an action by phone and `lc`); S leaving
  the chat, rejoining and blocking R; another countdown's push-to-start (an unmatched card); a reboot (cards gone,
  sample gone, the App Group unreadable until the first unlock); a new sample with a different
  error (server now moving back is held by the mark); the wall clock set by hand; Hide; sign-out
  and sign-in as R or another account; block and unblock; mute.
- **Properties.** Always: `ringsAtMostOnce` (G8), `noRingAfterStopOrCancel` (a stop or NSE mark
  rings nothing, nor a consumed reminder, nor a request before an end this phone had stored, nor
  one at or past `end` + grace on this phone's clock, except
  a ring with the witness of a residual R1 ordering below), `tapShowsAtOnce`, `tapDrawnAtOnce` (every card
  live at the tap draws it once the effect lock is free; after a crash, the next process's first
  pass redraws it), `stopActsAtOnce` (no request and no card under a closed stop, except R1 (2) and
  R5), `atMostOneCardPerCountdown` (one pushed card always; one card once the pass converged),
  `serverNowNeverBack`, `nothingReadsTheWallClock` (the queue's
  next work is the same with the wall clock moved, except a local card's stamp), `answerSentOnce`
  (an action enters the server's log at most once), `answerIsTheTap` (every answer the server stores
  from a phone has the value of the tap it came from, as the tap arrived), `tapsTakenInOrder`, `unmatchedCardSendsNothing` (a card of a
  countdown not held draws no buttons), `unmatchedKeptUntilRead` (Plain ends an unmatched pushed
  card only after a qualifying read, or by row 8a, a stop or sign-out), `noCardAfterCant` (§13.9,
  with the R5 bound in time, round 7), `pushedTimeFromServer` (a pushed card shows only contents
  the server's channel published, L8; round 8),
  `answerCorrect` in every state (below), `ignoredAnswerNeverSent` (an action that turned out to
  answer nothing never reached the server), `staleHidesButtons` (a card drawn at or after its
  stale date shows no buttons). Whenever a
  phone's Plain runs and has nothing left to do: `reminderOnlyWhileWanted`, `reminderWhileWanted`,
  `reminderAtTheEnd`, `recordsMatchSystem`, `cardOnlyForSignedInAccount`, `cardOnlyWhileKept`,
  `cardWhileStartable`, `localCardVerified`, `localCardFollowsFold`, `recordFollowsFacts`,
  `cardDrawsRecord`, `hiddenWordsNeverShown`, `endedShowsEnded`, `stopLiftedByNewerIn`,
  `deliveredRowOnlyWhileWanted`, `staleDateFollowsClock`, `unmatchedEndsAfterRead`,
  `stopMatchesHistory` and `reminderMatchesHistory` (the stop, and a pending reminder, against the
  oracle below rather than the reducer's predicates); signed out or as another account:
  `signedOutClean` (no reminder, delivered row or record of R's) and `cardOnlyForSignedInAccount`
  for any account. On S's phone: `senderReminderWhileWanted`, `senderReminderOnlyWhileWanted`,
  `senderReminderAtTheEnd`, `senderNamesCurrent` (without R once S blocked R, P7), `provisionalCardEnds`,
  `senderCardOnlyWhileKept`, `senderCardFollowsFold`, `senderLeavesNoEffects` (P16, R40: a rejoin
  does not bring them back). Always: once every published content reached a phone, no pushed card
  shows buttons past its end (`endedShowsEnded`, §13.9). After every pending push, read, dispatch
  and step has run: `progress` (no livelock, no request left on the wire, no tap left waiting),
  `everyTapTaken` (every tap is taken, unless its process was killed while it waited), `phonesConverge` (both phones and every pushed card
  show the server's end and state), `answerCorrect` (the selection each phone shows, and S's view
  once it read everything, equals an independent replay: the server's log replayed on its own, and
  each tap judged by the facts its drain or promotion read (stored events, account, block, history
  gap), never by the reducer's decisions; the latest action unless the server counted or refused
  it, a late one only with a moment before the end and no other phone's counted answer after that
  moment; cuts, lifts and frozen answers included; skipped only where no surface shows an answer:
  void, unsent, Delete Conversation, never accepted), `answerReachesFriends` (every action that was
  an answer and was not refused reaches the server, unless the outbox dropped it after the end as it
  read the end then), `reminderMatchesHistory` and `cardMatchesHistory` (no reminder and no local
  card where that replay says none is wanted).
- **Assumptions** (each a device check, §15): C14 (a, c) an update at the card's own stamp redraws
  from the App Group record as it is now; C14 (b, d) an older stamp is ignored and leaves the
  content as it was, in either arrival order; C14 (e) Plain's end ends any card; C14 (f) a late
  push-to-start gets the channel's stored message (explored both ways); iOS fires a pending request
  at its moment unless removed; iOS and ActivityKit apply one app's calls in the order made, per
  subsystem (notifications; Live Activities), across process launches, and the NSE's removals in
  their own order; a removal reaches iOS within one tick (Apple removes on a secondary thread; the
  plan's "milliseconds"), and every notification call within one tick; `Activity.request` is
  synchronous (the card exists when it returns), so a start lands within a tick; `Activity.end`
  and `update` do not throw; an add's interval counts from when iOS takes it; a restart keeps pending
  requests and applies the notification calls already made, ends live cards at a reboot and at Live
  Activities off, and rings nothing with notifications off. Not assumed: a redraw at the
  `staleDate` (§9.1 P2c refuted it; C15).
- **Assumption: every ActivityKit call lands within one tick** (round 7, lead 2026-12-11). A
  start, an update and an end each take effect within a tick of being made, in the order made, as
  notification calls do. Evidence: C14's harness logs each call's duration (`took=<ms>` for every
  `update` and `end`); the device pass writes the numbers here. If a call takes longer, the person
  sees the card's previous state until the call lands. A card being ended after a Can't, a sign-out
  or a cancel stays on the Lock Screen that long; a redraw shows the old time, answer or words
  (a +5, a Hide) that long. Reminders and the bubble are not affected, because they never wait
  for ActivityKit. The R5 time bound (§13.9) rests on this assumption.
- **Residuals R1 to R5 (stated, not property failures):** exact windows and what the person sees
  in §13.9. A wrong ring is counted apart only with the witness of its ordering: a removal
  submitted within the last tick and not yet applied (R1 (1), `lateRemovalRings`), a request
  whose add iOS applied after Plain died or was suspended with no Plain run since (R1 (2),
  `Request.checked`), a process that read the change and died before its removal (R1 (3),
  `orphaned`), an NSE killed after its mark and before its removal with no Plain run since (R1 (4),
  `nseOrphaned`), a process killed while its next reminder work was a removal (R1 (3), round 7);
  rings for changes the phone never got, an NSE killed before its mark included
  (R1 (4)), are counted apart too (`unknownChangeRings`). Any other wrong ring fails.
  A card after a Can't fails `noCardAfterCant`, except a pushed card until the first finished pass
  of Plain after it appears (R5, owner-accepted, §13.9). Tests: `CR.stopRemovalAfterCrashOnRelaunch`, `CN.markRemovalAfterExtensionDeath`.
- **Outside the model**, each covered elsewhere: S's phone's system calls (the same code as R's
  phones, whose call lifetimes the model proves; `SenderPhone` checks only S's own rules: names,
  the provisional card, leave and block); several countdowns (the reminder budget, §13.3
  step 3, and room, §13.4 row 9: `CR.reminderBudget`, `CR.extraLocalCardsEnded`); a second pushed
  card (unreachable: one start per device, row 14); the server's channel pool, repairs, quotas,
  locks and rollback (§13.5: the `GO` tests); words and edits (G9, G10: `CR`, `CV`); retention
  times (G12). Round 9 (lead 2026-12-11), each with the code test that covers it instead:
  - Population: three extensions (the model allows 1; `CR.lateStoredThenExtended` and the code
    property test's extension sequences); more than two phones of an account
    (`CE.countdownFlowsThroughTheEngine`, three devices).
  - iOS timing the model folds into one tick: the delivered list showing a ring late, an
    `activityStateUpdates` or `contentUpdates` event arriving late, a removal or end slower than a
    tick. The code property test (`CountdownEffectsPropertyTests`, product code piece 5) drives
    `CountdownEffects.reconcile` against a fake notification centre and a fake ActivityKit that
    delay, reorder within one queue, and drop each of these, and asserts the model's properties.
  - Presentation and system settings: Focus, Low Power, Background App Refresh off, banner and
    grouping. They change how a ring shows, never whether it was scheduled: local notifications
    do not need the app to run (`CN.fallbackHasNoButtons`, and the code property test with
    Background App Refresh off: no pass between taps).
  - Push tokens: rotation, null and environment (`GO.tokenLifecycle`, `GO.rotatedTokenRetargeted`,
    `GO.nullTokenClears`, `GO.tokenFollowsEnvironment`).
  - The widget's render timing on screen wake (C15, device-dependent; the model assumes no redraw).
  - Per phone, by the plan (round 11): the signed-in account (a device's session), notification and
    Live Activity permission (iOS settings, §13.6 `Armable`, `CardStartable`), a history gap (that
    phone's own data, §5.3), and a refused card start, which is tried again at that phone's next
    foreground (§13.6 `CardStartable`: a person's action, so no property can require it).
- **The search.** `ExplorerTests`: every interleaving to the stated depth, depth-first with
  states deduplicated by the whole state (equality, not a hash, so no two states merge) and
  deepened one level at a time until a state cap; every state is checked against the always and
  quiescent properties; every 31st new state is also run to completion for the eventual ones (a
  sample: the eventual properties are not checked on every state); a state that fails is not
  expanded further, so a clean result needs no failure anywhere. From four seed states
  (nothing held; both phones holding the countdown; phone 0 In with its reminder and card; both In)
  in six scenarios (answers; reminders with the NSE, Hide and reboot; cards with pushes, wall
  clock and reboot; people: sign-out, block, mute; members, failed calls, permissions and
  suspension; the sender's phone with Late; every card scenario with C14 (f) true and false), each
  state checked; random walks of 60 events over every family, with C14 (f) both ways and with S's
  phone; a check that every
  row of the tables in §13.3 and §13.4 is a model branch, a property or stated outside, and that
  the search reached every branch (`tablesMatchPlan`, `coverage`). Four caps
  (`PLAIN_COUNTDOWN_MODEL`, `docs/testing.md`): quick, the default in `check.sh` tiers 1 and 2 and
  tier 3's package run, 20,000 states per depth, every seed to depth 3 at least, 80 walks per seed
  (ExplorerTests at most 30 s, DifferentialTests at most 30 s alone); smoke, by hand only,
  150,000 states per depth, every seed to depth 4 at least, 400 walks per seed (about 4 minutes);
  full, the run each model round reports and the one `check.sh --all` queues on its own as a build
  job on test Mac 2 (the full walk counts run only under `check.sh --all`), 2 million states per
  depth, every seed to depth 6 at least, 4,000 walks per seed (about an hour); slow, by hand only,
  8 million, depth 7 at least, 20,000 walks. Every test run goes through the
  shared job queue on the test Macs; never GitHub Actions.
- **What the model changed** (counterexamples and decisions, each now in the prose above): an
  answer the server accepted at or after the end is dropped late, decided like the outbox's drop
  (§13.2); an unread notification tap is L at once for the selection (§13.2); a tap's redraw waits
  for the effect lock instead of being handed to its holder, which may be the NSE (§13.7); the
  stop waits for the lock only until its deadline (§13.7); a card in an open `ending` or stop
  intent that is gone is Plain's own end (§13.4 step 2); a pass computes its next work again after
  each call (§13.3); the request's fire moment is read through the clock Plain uses, so a held
  clock never makes it look moved; a late-grace replace targets server now + 2 s and a request
  that cannot ring before `end` + 60 s is removed (the old wording replaced forever at a stopped
  clock, §13.3 step 4); a tap that starts the app queues the first pass's redraw like any launch;
  the residual R1. Round 2: a removal is made before its durable record (§13.7, §13.3, §13.9); a
  person's sign-out, block, leave or Delete Conversation removes first too, and an add checks
  `Wants` again after its call; an unread In lifts an older stop, an ignored one never does
  (§13.7); the delivered row goes by its own rule; the record's offset is server now minus the wall
  clock (§13.4); the stale date is written but not relied on (§13.9); a failed redraw is retried;
  removals never stall a pass and never wait for the effect lock; a pass removes under a stop mark
  as under an NSE mark; a history gap is found only by a running Plain. Round 3: iOS applies a removal
  asynchronously, so a removal is submitted and applied later, and a ring in between is R1
  ordering (1); calls reach iOS in order; an add's interval is computed at its call; Hide acts at
  once (R4); R's leave and Delete Conversation never end the shared channel; S's card starts after
  a late accept; an unread action on a countdown that turns out void or not answerable is ignored
  and its stop cleared; opening the chat removes the delivered row; the answer oracle reads only
  history; a ring is exempt only with a witness of an R1 ordering; Plain can be suspended at any
  moment; a tap still in the journal at sign-out answers nothing. Round 4: every call is the
  system's once made and lands by its own event, process alive or not; an add's interval counts
  from when iOS takes it, so a slow add is replaced by the pass (the 10-second rule is gone); a
  request pending under consumed is removed at once; the NSE runs in steps and can be killed
  between them; a read that times out validates the tap locally (an offline In after Can't lifts
  the stop at once); S's leave and S's block; an unmatched pushed card ends after a qualifying read
  and never draws buttons; suspension only while a pass waits for a call or is done. Round 5 (Codex
  round 4, and the owner's "no card after a Can't"): a Can't waits for a card start in flight and
  ends every card first (design b); the outbox holds an unread action until it is validated and
  retries a send whose reply was lost (the server keeps one copy); every notification call lands
  within a tick and Hide removes an add with words still in flight; a card drawn after its stale
  date has no buttons; the answer oracle checks every state against what the phone has stored.
  Round 6 (Codex round 5): a send is in flight until its reply, and the server takes it whenever it
  arrives (§13.2); this phone's own leave or Delete Conversation is stored on it at once; a stored
  +5 removes the old request at once, without the lock, and every ring is checked against the end
  the phone stored; a Can't's first removal changes no record (R1b); the NSE writes its mark before
  its removal; taps that wait for a start are taken before the queue's next work, in order, and
  every answer the server stores must carry the value tapped. Round 7 (Codex round 6): a leave's cut
  takes its local number when the phone stores the leave (G11 as written), never later in the
  queue; a ring at exactly `end` + grace fails; a process killed owing a removal is R1 (3); every
  ActivityKit call lands within a tick, and `noCardAfterCant` bounds the R5 flash in time. Round 8
  (Codex round 7): a learned cut acts at once (it suppresses from when it is stored, and the
  reminder's removal goes without the effect lock), not when the queue drains it; a tap still in
  the journal at sign-out stays lost after a new sign-in; a button's queue read may run across one
  tick boundary, zero included; L7 and L8 have their own configuration, a modified sender's client
  (`modifiedClient`: changes without a server part, a server end one tick later or earlier), where
  the server's row and channel follow the server parts only. Round 9 (Codex round 8, fixed by class,
  lead 2026-12-11): the 2 s due window is its own step (`dueWindow`), and a request a +5 made
  early is removed inside it too; a queue read starts and ends as two events, takes an `lc` at
  its start, stores the log as it was then, and validates or qualifies only what came before it
  (ghosts `readsDone`, `seenLc`; property `tapValidatedAfterItsRead`); a notification action that
  answers nothing takes its row (`notifTap`, property `rowGoesWhenActionAnswersNothing`); consumed
  stays consumed, checked on its own (`consumedStaysConsumed`, now §13.3 row 6's property); a
  refused card start waits for the next foreground. Round 10 (lead 2026-12-11, a restructure with
  no change to the rules above): the effects are one reconcile, a pure `desired` (the reminder
  request, the row, the cards, the record, from durable facts and the clock) and one diff against
  what the system holds, run by every trigger; a removal's lock-free path is a property of the
  call, not a separate decision. The reminder's record has three writers (the intent, the call's
  result, the read-back), S's too. Order is by `lc` only: a tap is validated once a read whose
  start `lc` is above its own has finished, and an unmatched card qualifies once a read reached
  the head from at least its `seenLc`. The properties read a ghost trace the events append to,
  never the reducer's own fields. Round 11 (Codex round 10, fixed by class, lead 2026-12-11): every
  "kept until" rule has an event the model must enable and a property that fails if it never
  comes: an unmatched pushed card owes a queue read of its own (`readOwed`; `unmatchedCardEnds`,
  quiescent and after completion), and a sign-out finishes (`signOutFinishes`); the taps, the
  stop's intents, the records and rows were already queue work that `progress` requires. A read's
  timeout belongs to its attempt: enabled only while that read is in flight, it covers only the
  taps below its start `lc`, and the trace keeps that start on its own (regression test
  `timeoutBelongsToItsRead`); the NSE's and the stop's deadlines act only on what was owed when
  they began (an NSE mark and a stop mark fence every add after them). The account's settings
  follow the account (§13.6 and G11 for blocks; Messages keeps the Hide marks in the account's
  sealed settings record, `docs/decisions.md`, and a mute is the account's conversation state,
  `docs/messages-api.md` §7): a block, an unblock, a Hide, an unhide and a mute made on one phone are
  account events in the server's log, stored there at once and reaching each other phone like
  any stored event; a stored block takes that phone's sender cut with its own `lc` (G11), a stored
  Hide acts at once there as on the phone that made it, and `blockReachesEveryPhone` requires a
  phone that stored a block to keep no reminder, row or card of the sender's countdown. Answers,
  leaves and Delete Conversation already went through the log; sign-out, notification and Live
  Activity permission and a history gap are per phone (outside list). Round 12 (Codex round 11,
  fixed by class): no obligation depends on a fact that does not bear on it. A read needs only a
  running Plain signed in: before S's send is accepted, or after it failed, a read returns no
  event (`visibleLog`) and still finishes, so a tap is validated and an unmatched card ends
  whether or not the send went through (`unmatchedCardEnds` and the convergence checks no longer
  skip a send that failed; regression test `strayEndsWhenSendFails`). The properties and the
  oracle read facts written at events, never a decision of the reducer: a card is gone for this
  boot when the event that took a seen card away without Plain's end says so (a swipe, Live
  Activities off, the channel's end); a tap is unread when the events stored at its intake hold no
  countdown; a consumed record names its cause, judged at the write from the facts (iOS fired or
  dropped it, the NSE's mark, R1b's unrecorded removal, the fire moment Plain asked for past, the
  late grace), and a record consumed with no cause fails `consumedStaysConsumed`, which also
  requires a reminder that rang to be recorded consumed. `Wants`, `Armable`, `CardKept` and
  `CardStartable` in the properties come from the history oracle and those facts (regression test
  `ghostFactsNotDecisions`: a reducer that decided gone or consumed on its own fails). The stop's
  checks too (`stopActsAtOnce`, `noCardAfterCant`): the stop is the history's (the Can't in the
  tap log, its moment the intake), and each exemption is a witness written at its events, never
  the reducer's stop intents, op kinds or record: R1 (1) a removal issued and not yet applied
  (counted at the issue and the landing); R1 (2) a request no running Plain has seen since iOS
  added it; an add on its way when the stop was taken (marked by the Can't's intake, carried by
  the call to the request) whose continuation still waits for its second mark check; R1 (3) the
  crash event found the request pending with no removal issued while a ring would be wrong (the
  oracle's `ringWrong`, which also judges every ring); a card's end decided or called. Regression
  test `stopExemptionsFromEvents`: a reducer that skips the stop's removal or a card's end keeps
  its own stop intent open and still fails.

**Results, round 2 (2026-12-10, commit with this text; GitHub Actions, the slow tier, the
explorer clean in 31 minutes).** Every property held. Iterative deepening with a cap of 4 million
states per depth found no failure, and every seed was searched completely to these depths:
- Answers: 11 from nothing held, 10 from held, 8 from the two In seeds.
- Reminders: 8, 9, 7 and 7.
- Cards: 9, 9, 7 and 7, with C14 (f) both ways (8 from held when it fails).
- People: 9, 10, 9 and 9, both ways.
- Members, failures and suspension: 7, 8, 7 and 7, both ways.
- The sender's phone: 10, 10, 9 and 9.

That is 1.0 to 3.95 million distinct states per seed, every one checked, plus a completion check
on about one state in 31. Random walks: 20,000 walks of 60 events from each seed, with every event
family enabled, three ways (C14 (f) holds, it fails, and with S's phone): 1.2 million states per
seed. `tablesMatchPlan` and `coverage` pass: every modeled row was reached.

Round 1 (before the round-2 events) was clean at the depths it then had: 10 and 8 for answers, 8
for reminders, 8 or 9 for cards and 9 for people.

Counterexamples the explorer found on the way, each fixed in the model and then in the prose
above:
- The late-grace replace looped forever at a stopped clock (it compared with server now, not
  server now + 2 s).
- A tap that started the app did not redraw the cards a crash had left behind.
- A process that owed a stop's or a mark's removal and died before the call rang once. This is now
  the stated residual R1.
- Three were the checker's own errors: the limited phone had no fast path; the tap property
  checked cards that started after the tap; the completion launched the app before a due request
  fired, which iOS does first.
- Round 2: a removal waited for the effect lock behind a stalled call (a queue read of a cancel, a
  sign-out, a block, a history gap), so the reminder rang; now no removal waits for the lock
  (§13.9). A pass did not remove under a stop mark after a crash. A failed redraw left a tap
  undrawn; it is retried now. Four were the checker's own errors: a removal call modelled as able
  to stall; the wall-clock check moving values an unsampled phone never derived; convergence
  checked for a send the server never accepted; a history gap appearing with no Plain running.

**Results, round 3 (2026-12-10, commit with this text; GitHub Actions, the slow tier, the
explorer clean in 35 minutes).** Every property held. Ten scenario configurations, four seeds
each (nothing held, held, p0 In, both In), a cap of 4 million states per depth, every interleaving
searched completely to these depths:
- Answers: 8, 9, 7 and 7.
- Reminders: 8, 8, 7 and 7.
- Cards: 8, 8, 7 and 7, with C14 (f) both ways.
- People: 9, 9, 8 and 8, both ways (8 from nothing held when C14 (f) fails).
- Members, failures and suspension: 7 from every seed, both ways.
- The sender's phone: 9, 10, 8 and 8.
- Void: 12 from every seed (the whole space, 0.7 to 1.7 million states).

The depths are one or two lower than round 2's because round 3 has more events (removals applied
later, chat open, crashes between a read and its removal, clock samples of 2) and the cap is the
same: 0.99 to 3.7 million distinct states per seed, every one checked, with a completion check on
about one in 31. Random walks: 20,000 walks of 60 events from each seed, every event family, three
ways (C14 (f) holds, it fails, with S's phone): 1.2 million states per seed. `tablesMatchPlan` and
`coverage` pass, with coverage walks on each scenario's own events as well as on all of them.

Counterexamples the explorer found in round 3, each fixed in the model and then in the prose above:
- The removal iOS applies later was not enabled on a phone with the limited events (a checker
  error).
- An add whose redaction was read at the intent showed words after a Hide: redaction is read at
  the call. An add landed during a ring re-added the reminder: the add's second check removes it
  when a delivered row exists, and reconcile reads a pending request before an unfinished
  removal's decision.
- An unread entry drained after its read skipped validation; an ignored Can't kept its stop; a
  valid tap was judged at the drain's time against a fold missing a +5: taps are judged by their
  own moment after a read to the head that began after them, and the queue read stays enabled
  until then (a livelock otherwise).
- A late action with no moment hid an earlier In: it answers nothing now. A row of an account not
  signed in stayed: Plain removes it. Opening the chat did not remove the delivered row.
- A tap still in the journal at sign-out was lost: stated in §13.3 (Sign-out).
- The oracle's own errors: it trusted the reducer's actions, used the true server time for a
  phone with no sample, picked taps after the end, judged a tap against a +5 sent after it, and
  treated a tap made while the sender was blocked as live after the unblock.

**Results, round 5 (2026-12-11, tier 1 only: a build job on a test Mac, macOS `swift test --filter
CountdownModelTests`, -O, a cap of 1 million states per depth; the slow tier is still owed).**
Commit 41e0d1446 (logs `runs/t1-a52b178ac.log` and `runs/t1-41e0d1446.log` in the lane's proof
folder; the same counts both times, so deduplication by the whole state merged nothing the hash
had kept apart). Every property held in every scenario. Every interleaving searched completely,
from nothing held, held, p0 In and both In:
- Answers: 8, 8, 6 and 6.
- Reminders: 7, 7, 6 and 6.
- Cards: 6 from every seed, with C14 (f) both ways.
- People: 7, 8, 7 and 7 (C14 (f) failing: 7, 8, 7 and 7).
- Members, failures and suspension: 6, 7, 6 and 6, both ways.
- The sender's phone: 8, 8, 6 and 6.
- Void: 10 from every seed (the whole space below the cap).
Random walks: 4,000 walks of 60 events from each seed, three ways (C14 (f) holds, it fails, with
S's phone): 240,000 states each. `tablesMatchPlan` and `coverage` pass. R5, three designs: design 0
(round 4: the Can't neither waits nor ends cards first) fails `noCardAfterCant` at once, as it
must; design 1 (b, local cards only) holds, every interleaving to 8, 8, 7 and 7; design 2 (b with
push-to-start, the owner-accepted bound: a pushed card after a Can't ends at Plain's first finished
pass) holds, 7, 7, 6 and 6. The depths are lower than round 3's because the cap is a quarter of the
slow tier's and round 5 has more events (waiting taps, lost replies, the stale render).

**Results, round 6 (2026-12-11, tier 1 only, as round 5; the slow tier is still owed).** Commit
01f98ae84 (log `runs/t1-01f98ae84.log` in the lane's proof folder). Every property held in every
scenario, the round-6 ones included (`answerIsTheTap`, `tapsTakenInOrder`, `everyTapTaken`, the
ring checked against the stored end). Every interleaving searched completely, from nothing held,
held, p0 In and both In:
- Answers: 8, 8, 6 and 6.
- Reminders: 7, 7, 6 and 6.
- Cards: 6 from every seed, with C14 (f) both ways.
- People: 7, 8, 7 and 7, both ways.
- Members, failures and suspension: 6, 7, 6 and 6, both ways.
- The sender's phone: 8, 8, 6 and 6.
- Void: 10 from every seed.
Random walks: 4,000 walks of 60 events from each seed, three ways. `tablesMatchPlan` and
`coverage` pass. R5: design 0 fails `noCardAfterCant`, as it must; design 1 holds to 8, 9, 7 and
7; design 2 (the owner's bound) holds to 7, 7, 6 and 6. The depths equal round 5's although a send
now takes two events (sent, then taken by the server).

**Results, round 7 (2026-12-11, tier 1 only; the slow tier is still owed).** Commit a41232699 (log
`runs/t1-a41232699.log`). Every property held in every scenario, the round-7 ones included (the
cut ordered when its leave is stored, the ring at `end` + grace, the R5 time bounds). Every
interleaving searched completely, from nothing held, held, p0 In and both In:
- Answers: 7, 8, 6 and 6.
- Reminders: 7, 7, 6 and 6.
- Cards: 6 from every seed, with C14 (f) both ways.
- People: 7, 8, 7 and 7, both ways.
- Members, failures and suspension: 6, 7, 6 and 6, both ways.
- The sender's phone: 8, 8, 6 and 6.
- Void: 10 from every seed.
Random walks as round 6. `tablesMatchPlan` and `coverage` pass. R5: design 0 fails
`noCardAfterCant`, as it must; design 1 holds to 8, 9, 7 and 7; design 2 to 7, 7, 6 and 6.
Answers from nothing held went from 8 to 7: each stored leave now writes its cut at once. The
round-7 time ghosts are clamped to server now − 2 (they are only compared as "more than a tick
ago"), so equal states stay equal for the search.

**Results, round 8 (2026-12-11, tier 1 only; the slow tier is still owed).** Commit e83407104 (log
`runs/t1-e83407104.log`). Every property held in every scenario, the round-8 ones included
(`pushedTimeFromServer`, a cut acting when learned, a journal tap lost at sign-out, a read across
zero). Every interleaving searched completely, from nothing held, held, p0 In and both In:
- Answers: 7, 8, 6 and 6.
- Reminders: 6, 7, 6 and 6.
- Cards: 6 from every seed, with C14 (f) both ways.
- People: 7, 8, 7 and 7, both ways.
- Members, failures and suspension: 6 from every seed, both ways.
- The sender's phone: 8, 8, 6 and 6.
- Void: 10 from every seed.
- Modified client (L7, L8): changes without a server part 8, 9, 8 and 8; server end later 8, 10,
  8 and 8; server end earlier 8, 10, 8 and 8; with 1,000 random walks of 60 events per seed.
Random walks as round 6. `tablesMatchPlan` and `coverage` pass; coverage reaches the round-8
orderings (`G11.leaveCutAtStore`, `signOut.journalTapLost`, `13.7.readCrossesZero`). R5: design 0
fails `noCardAfterCant`, as it must; design 1 holds to 8, 8, 7 and 7; design 2 to 7, 7, 6 and 6.
Reminders from nothing held and members from held went from 7 to 6: a read may now cross a tick.
The run took 3,543 s on test Mac 2 (about 250 s on the local slot).

### 13.9 When no Plain process runs at the moment that matters (2026-12-10)

A wrong ring and a card that still offers buttons after zero have one cause: the change is known,
but no Plain process runs when it must act (killed, suspended, the phone locked since a restart).
This section says what closes each without the process, and what is left, with its exact window.

**Cards: the server's zero update closes it (tier B). The stale date does not.**
- An expiry the system enforces was the first thing checked. `staleDate` turns an activity stale
  (`isStale`), but the system does not redraw the card at that date: 15 s past it the card still
  read live, screen on (§9.1 P2c). So the stale date hides nothing by itself. Plain still writes
  it with every content, because it costs nothing: the server sets `stale-date` to the end; Plain
  sets the end converted to the wall clock with its own offset (G2), and writes it again when that
  offset moves (model `staleDateFollowsClock`). The view hides the buttons when `isStale` (model
  `renderCard`, property `staleHidesButtons`), so any
  redraw after the date shows no buttons. Device check C15 asks whether a screen wake redraws a
  stale card.
- What closes it is the zero update the server already sends on the channel (`"z": 1`, R15).
  ActivityKit redraws a pushed card from a push, with no Plain process. The model checks it:
  once every published content has reached a phone, no pushed card shows buttons past its end
  (`endedShowsEnded`).
- **Residual R3, for the owner.** A card shows 0:00 with a closed ring and keeps its In, Late and
  Can't buttons past zero when both hold: (a) it is a local card (tier A, or tier B before the
  push-to-start arrived), or the phone had no network at zero so the zero update has not landed;
  and (b) no redraw since zero has taken effect (Plain not running, or running with its redraw
  stalled or failed). A delayed or lost zero push keeps it too, network or not. The window ends
  when a redraw or end takes effect, the zero update lands, or the settle end lands. What the person sees: a tap on a button starts Plain in the background (the
  App Intent), which answers nothing (G3) and redraws the card to "Now" or "Ended"; a Can't still
  stops this phone's reminder and card (§13.7).

**Hide acts at once (model round 3).** Hide is a person's action, so it acts before anything
else, like a stop: it removes a pending request with words without the effect lock (the pass adds
it again redacted), removes a delivered row with words, rewrites the App Group record redacted,
and then redraws the cards one call each. **Residual R4:** Plain killed or suspended between Hide
and the card redraws, or a redraw that stalls while Plain runs (the redraw's own call, or an earlier
call holding the effect lock), leaves a card showing the message's words on the Lock Screen until a
redraw takes effect (a channel update, from the redacted record, or Plain's own once it runs) or the card
ends. When an add with words is still on its way to iOS (no request yet), Hide submits a
removal behind it, which takes it as it lands (calls land in order), whatever happens to Plain. A
ring with words after Hide only happens inside R1 ordering (1) (the removal reached iOS after the
fire moment; model round 5).

**Rings: no system mechanism makes a scheduled local notification conditional.** iOS fires a
pending local request at its moment. It has no expiry, no condition and no hook at delivery (the
NSE runs only for remote pushes). So Plain makes the window as small as it can be:
- **Every removal Plain owes is made first and recorded after.** A Can't removes the request and
  its delivered row before its journal append (§13.7); the NSE writes its mark, which every add's
  second check reads, and then removes (§13.3); a sign-out, a block, a leave and a Delete
  Conversation on this phone remove the countdown's request and row before anything else, without
  the effect lock, so a stalled call never holds them back. This phone's own leave, rejoin or
  Delete Conversation is also stored on the phone at once, as its own log entry, so no pass arms
  again what it removed (model round 6). **No removal waits for the effect lock:** whenever a
  running Plain sees `Wants` end for a pending request (a queue read of a cancel, a history gap, a
  person's action, a mark), or a stored +5 make it ring before the new end (§13.3 step 4), it
  removes at once, even while a stalled call holds the lock; removals are idempotent and
  need no time (G2). A second removal under the effect lock then catches an add that was in
  flight, and every add checks `Wants` again after its call, as it checks the marks, and records
  a request it finds gone as consumed only with evidence that it fired. A process
  killed after the first removal has done the removal. A Can't killed before it never took the tap.
- **Residual R1, the exact window (owner-accepted, 2026-12-10: "Accept the rare stale ring";
  docs/feedback.md).** The reminder rings once at the old end after a change that ends it (or a
  second time, or past the late grace) only in one of these orderings:
  (1) the removal reached iOS too late: iOS removes pending requests asynchronously, so a Can't, a
  sign-out, a read of a cancel, or a stored +5 inside the request's 2 s due window, made within
  that delay before the fire moment can still ring,
  whether or not Plain still runs. The delay is Apple's (a secondary thread, milliseconds); the
  model assumes every notification call (add or removal) reaches iOS within one tick of being
  made, so a removal is never held longer behind an earlier add, and the ring counts as (1) only
  while a removal made within the last tick is outstanding (the model's bound is one whole tick).
  (2) Plain's own add was submitted, then a stop or an NSE mark removed first (or the reminder
  rang, or its fire moment passed, while the add was out), and the add completed in iOS while
  Plain was dying or after it died or was suspended, so its second check never ran, with no Plain
  process running between that completion and the fire moment (a running one removes it at once,
  G8 included). An add that iOS takes late also fires late, so this ordering can ring past the late
  grace.
  (3) The process that learned the change (one that ends `Wants`, or a +5 that makes the request
  ring early) or that owed a removal (a clock sample that moved the ring to or past the late grace)
  was killed before that removal call, with no Plain process running again before the fire moment.
  (4) The NSE was killed by the system between receiving the push and its first removal, and no
  Plain process ran (when it had written its mark) or read the change (when it had not) before the
  fire moment.
  A running process removes at once, with no lock (model `blocksTick` and the lock-free removal).
  What the person sees: one "Now" notification for a countdown that was changed; opening it shows
  the countdown cancelled or ended, and no answer is sent. The model holds each ordering as events
  with a witness (R1 (1): the removal still outstanding; (2): `Request.checked` false; (3):
  `orphaned`; (4): an NSE killed after its mark and before its removal, `nseOrphaned`, or before its
  mark, counted with changes the phone never got); a wrong ring without its witness fails, a ring
  before an end this phone had stored included.
- **R1b.** A Can't killed right after its first removal, before its journal append: the tap is
  lost, so the person still shows In to everyone, and the Can't button stays on the card until
  Plain's next pass redraws it. The reminder then depends on how far it had come. **A confirmed
  armed request** (its add returned, the record `armed`): the first removal is iOS's once made, so
  a Plain that runs again before iOS applies it neither keeps nor re-adds it (the removal is still
  outstanding and the record still says armed, so nothing is added), and once iOS applies it the
  read-back records it consumed (G8, never twice): no ring, except R1 (1) when the removal had not
  reached iOS at the fire moment (model round 11; the round 8 text said it rang at zero). **An add
  not yet made, or not finished** (no request yet, or the record `arming`): the removal takes what
  the add brings, the read-back finds nothing fired, and the next pass adds it again for the In
  that is shown. It rings at zero only if that pass runs while the add still has its lead time
  before zero (`Armable`, §13.6); Plain may stay dead through zero (killed, not
  launched again), and then no reminder rings, as for any In whose Plain does not run (model round
  12).
- **No card after a Can't (owner, 2026-12-11: R5 is not acceptable).** The property
  `noCardAfterCant` (always): no card of the countdown appears on the phone while a Can't's stop
  holds, and every card live when the Can't was taken is already being ended. Design (b), in the
  model (`cantWaitsForStarts`): a Can't that arrives while one of Plain's own card starts is in
  flight removes the reminder at once and then waits, with every tap after it, in order, until that
  start has landed (`Activity.request` returns with the card, so the wait is the call's own
  length); when it is taken, its first step ends every card of the countdown without the lock,
  before its journal append, like its first removal; an end is the system's once made and cannot
  fail (`end` does not throw). A tap that waits and whose process is killed before it is taken is
  lost, like any tap killed before its intake (R1b): no Can't was shown, so no stop holds. For
  cards Plain starts, the property holds in every state the explorer reaches. **Residual R5
  (owner-accepted 2026-12-11: "Keep, accept the flash").** The server's push-to-start cannot be
  stopped this way, so for it the property is bounded: a pushed card that appears after the Can't
  is being ended once the first pass of a running Plain has finished (model `Card.checked`). iOS starts the card from
  the push before Plain runs ("When the system receives the ActivityKit push notification on a
  device, it starts a new Live Activity, wakes up your app", ActivityKit documentation), and APNs
  "may reorder notifications" and store them (UserNotifications documentation), so the one start
  the server sends at the countdown's creation can reach the phone after the person answered Can't
  there. The card then shows until Plain, woken by it, ends it (about a second, §9.1), longer if
  that wake is killed or suspended before its end call, or the phone is locked since a restart (then
  until Plain next runs, or the first unlock). The model bounds it (round 7): while Plain runs
  without a break, the card is gone within one tick of the latest of the Can't, the card's
  appearance and the start of that run; once a finished pass has seen it, within one tick. That
  bound assumes ActivityKit applies each call within a moment, as iOS applies notification calls; a
  call that stalls longer keeps the card until it lands (§13.8 assumptions; C14's harness times
  each call). Closing it would need tier B without push-to-start; the owner keeps push-to-start.
- **A change the phone never got** (no network and no push, or a lost push) rings at the old end
  too. That is not R1: no process on this phone knew it (model `unknownChangeRings`).
- **Option B (not chosen; the owner accepted R1, 2026-12-10): the server rings.** The server would send the reminder as an alert
  push at zero, only if the countdown still runs. The server cannot read answers (they are
  end-to-end encrypted, §14 V2), so it would push to every recipient, and each phone's NSE would
  drop the push unless this account's answer is In or Late, which needs the filtering entitlement
  for every ring, not only for an offline Can't (or the answer sent to the server in the clear, a
  privacy change this plan does not make). A push needs no Plain process and carries the end
  state, so R1 closes for every change the server knows. Its cost: no
  ring at zero without network (APNs holds one push, and `apns-expiration` at the late grace drops
  it); APNs delay, usually under a second but not promised; and the filtering entitlement
  (`com.apple.developer.usernotifications.filtering`, requested from Apple, pending). The model
  holds option A (the local reminder with bracketed removals), which the owner chose: a reminder
  that rings offline at the exact moment matters more than a wrong ring in a window of
  milliseconds.

**Follow-up: option B, once Apple grants the filtering entitlement (owner, 2026-12-10).** Option A
ships now. When Apple grants `com.apple.developer.usernotifications.filtering` (requested, pending;
docs/feedback.md has the open item), the zero reminder moves to the server:
- **Server:** a job sends one alert push per recipient device at zero (moved by each +5, dropped at
  cancel, replacement, unsend, account deletion and settle), `mutable-content`, Time Sensitive,
  `apns-expiration` at the late grace, carrying the countdown key and its end. It cannot read
  answers (V2), so it sends to every recipient.
- **Notification extension:** it reads this account's answer and stop for the key from the App
  Group (class C, §13.9) and drops the push (the entitlement's empty content) unless the answer is
  In or Late, no stop holds and the end it carries matches; before the first unlock it cannot read
  them and drops it.
- **Phone:** Plain no longer adds a local request for the countdown; existing removals stay for
  requests added before the change.
- **What it changes:** residual R1 closes, because no process has to remove anything for a ring to
  stay silent; the cost is no ring without network at zero. The model gets the server ring and the
  extension's decision as events, and `noRingAfterStopOrCancel` loses its R1 exemptions.
- **The extension's timeout (model round 12).** An extension that has not called its content
  handler when its time runs out (or that is killed) lets iOS deliver the original push as sent:
  it rings, after a Can't or a stop too. So option B keeps one stated residual in place of R1: the
  ring at zero when the extension timed out, and `noRingAfterStopOrCancel` gets that timeout as
  its witness when option B is modeled. Option A, the model today, has no server ring, so no
  property changes now.

**Before the first unlock (decided).** The App Group files the NSE and the card view read (the
verification record, the clock record, the App Group record) use file protection
`completeUntilFirstUserAuthentication` (class C), like the message store; keychain items use
`afterFirstUnlock`. Class D (none) would make which countdowns exist and when they end readable on
a phone stolen before its first unlock; class A (complete) would make the NSE blind on every locked
phone. So before the first unlock after a restart, and only then:
- The NSE shows the generic passive row ("New message", no words, no buttons) and removes nothing
  (model `nse.lockedNoRemoval`).
- **Residual R2.** A reminder added before the restart, for a countdown cancelled while the phone
  stays locked since the restart, rings at its old end: one "Now" on a phone nobody has unlocked
  since it restarted. The first unlock lets Plain run and remove it.
- Cards: a restart ends every card (iOS). A push-to-start that arrives before the first unlock
  draws from its content only: the time, the ring and "Now" at zero, without words, answer or
  buttons, because the view cannot read the record (S23). It stays until the first unlock lets
  Plain run, even for a countdown this phone stopped with Can't (R5).

## 14. Edge cases

Owner, 2026-12-09: "this feature adds a lot of edge cases; I need to ensure it is implemented
properly and correctly." Each row is decided by one of fourteen general rules where it can be, and names
the test that proves it. **Tests:** `CB` = `MessagesCoreTests/CountdownBodyTests`, `CT` =
`MessagesCoreTests/CountdownTimelineTests` (the fold), `CC` = `MessagesCoreTests/CountdownClockTests`,
`CE` = `MessagesTests/CountdownEngineTests`, `CR` = `MessagesTests/CountdownReminderTests` (the three
predicates, the reminder and activity planners, with a fake notification center and a fake activity
host), `CN` = `MessagesTests/CountdownNotificationTests` (the NSE's plan and its removals), `CV` =
`FeatureUITests/CountdownViewTests`, `UI` = `PlainUITests/…/CountdownTests` (fixtures), `GO` =
`server/internal/countdowns` Go tests, `DEV` = the device checklist (§15; the lead runs it). A row
marked **(C)** belongs to tier B (step C).

**The gate** (owner, 2026-12-10, "Second independent Codex"): while Neon is out of quota, the
second reviewer is a separate Codex round with a different lens, not shown the first round's
findings. Building starts when both Codex rounds have no blocking finding and device check C14 has
passed (§9.1); a Neon round runs when its quota is back, before the countdown ships.

### 14.0 General rules

- **G1 One truth, one direction, one writer per field** (§13.0). The encrypted messages decide
  everything; `CountdownTimeline` (§13) computes the same shared state on every phone from the same
  events, in any arrival order. The server (tier B) applies the same facts with the same checks from
  the sender's own bundles (§13.5). A pushed card's time is the server's, a local card's Plain's;
  words and buttons are Plain's. The fold reaches a card only by ending it (§13.4 row 7).
- **G2 Server time, on a monotonic clock.** **The server's clock never goes back:** every time the
  server issues (each envelope's `at`, the `Date` header, deadlines such as `ends_at` and settle
  compared against now, and stamps) comes from one function, server now = the later of the wall
  clock and the last value it issued. **The high-water mark is durable:** before issuing any value
  above its stored mark, the server stores mark = that value + 1 s (one small write at most once a
  second), and at start-up, before it accepts a request or runs a publisher, it starts from the
  stored mark, so no value issued before a crash, a response's `Date` or a deadline decision
  included, is ever issued lower again (a restart may move time on by up to 1 s). One
  process issues them (a second deployment is refused by the marker row, §13.5 pool), and it reads
  this clock after taking the locks a decision needs, never a value from before a lock wait. So an
  event later in `seq` never has an earlier `at`, a deadline once passed stays passed, and a wall
  clock stepped back makes the server's time stand still until it catches up. `end` is the server's
  `at` of the countdown message plus durations. A phone keeps one sample `(server time from a response's Date header, the continuous clock at
  the middle of that request's round trip)`, taken only from a response whose round trip was 2 s or
  less. A new sample replaces the kept one when its request **started** after the kept one's (so a
  slow response that overtakes a newer one never wins), whatever server time it reports: the
  server's own clock never goes back, so a sample reporting less than the projection means the
  server held still, and the new baseline is right. The **server now Plain uses never moves back**:
  it is the later of the new projection and the last value Plain used, so after a server-side hold
  Plain's time also holds until the projection catches up, then follows it.
  The **projection** is the sample's server time + the continuous time since; the server now Plain
  uses is the later of the projection and the **used high-water mark**. **One clock record, one
  owner:** the app keeps a single App Group record (the sample's server time, its continuous-clock
  moment, the continuous moment its request started, the boot session, and the used high-water
  mark). **Only the app writes it**, and every write (a new sample, the boot session, a raised
  mark) is a read-modify-write under the clock record's file lock: re-read, keep the newer sample by
  request start, keep the higher mark of the same boot session, write. Before any value above the
  stored mark is used the app stores mark = that value + 1 s (at most once a second), so a relaunch
  in the same boot never uses a lower value. Taps, card intents and notification actions run in the
  app's process, so they are this writer. The NSE only reads the record (same boot session only) and
  writes nothing to it: its one use of time is display (§5.2: whether a notification still shows
  buttons), where a value a little behind the app's shows a button slightly longer and the tap is
  then validated by the app (§13.7), so no decision of any process uses a value below one the app
  used. One writer under one lock: no update can be lost. In
  a new boot session the record is ignored until a new sample. **Without a sample from this boot session** (after a
  reboot, before the first good response) Plain makes no new timing decision: it arms, replaces,
  starts and re-times nothing, and keeps what is pending and live (interval requests keep their
  intervals across a reboot); the bubble shows the time against the wall clock until a sample
  arrives. Without a sample: an answer tap is logged (§13.2), queued and counts at once as the latest action; the
  outbox **dispatches a countdown answer only after a sample from this boot session**, whatever the
  network (being online is not enough: every response may be too slow to sample), and decides then
  whether it is sent or dropped late; while no response qualifies, the answer stays queued and shows
  as pending; a block or leave records its cut at the latest `at` of that sender's or chat's countdowns
  this phone holds, marked provisional and raised to the server now of the first sample (G11);
  settle and other time-based clean-ups wait for the sample; removals that need no time (Can't,
  Hide, block, leave, sign-out, unsend) act at once. A reminder is a time
  interval (`end` − server now), set and replaced as §13.3 says. A card's `e` is always server time;
  Plain writes the clock offset (server now − wall now) into the App Group record at every write
  (a move of 2 s or less alone causes no write, §13.4), and the view subtracts it. Plain's redraws,
  local updates and ends read no clock after a local card's start is verified (§13.4); only the
  server's publisher reads the server's clock for a new stamp. Nothing uses a time zone or a calendar except "Ended 9:20 PM",
  formatted in the current zone.
- **G3 Act only while running.** A phone arms, starts or draws answer buttons only while server now
  < end; after that it shows the record. One exception, decided: a reminder already armed that a
  clock correction shows to be late rings once within 60 s after the end, else it is removed
  (§13.3 step 4). One exception it cannot avoid: a card nobody redrew since
  zero keeps the buttons it was last drawn with (the system does not redraw at the stale date, §9.1
  P2c, §13.4 row 13); a tap on one answers nothing (a Can't still stops this phone's card and reminder, §13.7). A countdown this phone first holds after its end shows
  "Ended" and gets no local effects unless an extension makes it run again.
- **G4 Only the sender changes it, only while it runs**, validated in `seq` order against the end
  the fold holds at that point (§13.1); anything else is text.
- **G5 The predicates** are defined once, in §13.6. **Mute never removes anything a person asked
  for**: it silences pushes, and it ends only a pushed card nobody asked for (P8). A phone where
  Plain does not run keeps what it had (best effort, stated per row), except what the NSE may remove
  and what the server ends.
- **G6 Answers are reactions with a fixed emoji and `answer`,** folded in `seq` order, frozen at the
  end (§13.2).
- **G7 Two kinds of limit, each a `FixedChoices` value.** (a) **Refuses one change**, the same on
  every phone and the server: a fourth extension, a change after the end, a change from anyone but
  the sender. Validity itself is shape only (§13.1, T6): no count makes a countdown void. (b)
  **Limits a presentation only**: the reminder budget (20 per phone), cards (Plain starts one only
  while fewer than 2 are live; the server starts one on a device only while fewer than 2 it started
  there are before settle), the sender's app hiding Countdown in the composer (4 an hour in a chat,
  12 in a rolling day across chats), and the server's start quotas (§13.5).
- **G8 Once only.** A consumed reminder is never armed again for that countdown and account on this
  phone. A card gone without Plain ending it gets no new card for that countdown and account in this
  boot session (§13.4 rows 11, 12).
- **G9 One redaction rule.** The Live Activity shows the label, the sender's name and answer names
  only when the message is not hidden (Hide, or a card in a Hide Media chat) and iOS's Show Previews
  is Always; otherwise "Countdown" and the time, with no name of any kind. The reminder is a
  notification: iOS applies Show Previews to it, and Plain replaces its words with "Countdown" only
  for a hidden message. Read at every write, at launch and foreground; a setting changed while Plain
  sleeps takes effect at its next run (stated). The App Group record of a countdown is deleted when
  no card of that account and countdown is live or about to start (§13.4 step 5) and at sign-out; at Hide it is rewritten without words or names (the offset and
  the buttons stay); block, leave and delete end the card, so its record goes with it.
- **G10 One text rule.** `CountdownText.display` strips the compatibility line (§12, T25) of a
  **non-void** countdown only (a void one, T15, P15, T6, shows its text whole, line included)
  wherever the words show: the bubble, a quote, Copy and Share, the edit field, the notification, the reminder,
  the Live Activity.
- **G11 Suppression by cut.** A **cut** is recorded per account (without a server-time sample, provisionally, G2): for a leave or removal, the server
  `at` of the membership change that took this account out of the chat (a chat cut); for a block
  that enters this account's block list on this phone (made here or synced), the later of server now
  at that moment and the latest `at` of that sender's countdowns this phone holds (a sender cut). A
  countdown is **suppressed** when its `at` ≤ the later of its chat's cut and its sender's cut,
  whether held then or arriving later. Each cut takes a local number `lc` when this phone learns it
  (§13.2's one local order) and suppresses from that moment, before the queue reaches it: the
  reminder's removal goes at once, without the effect lock (model round 8); raising a provisional cut's time at the first sample changes its time,
  never its `lc`, and is not a new cut; a new cut is one learned later, with a new `lc`. A **lift** is
  an In or Late action made on this phone on that countdown whose `lc` is above the `lc` of every
  cut that suppresses it. It holds while that action is what the effective answer comes from (§13.2:
  L pending, L dropped late and counted, or the fold's answer being L's own landed event), so the
  answer and its lift stand or fall together; a refused send, a later action, a local stop, or a
  newer cut undoes it. Order is decided by `lc` alone, so a tap made without a sample is ordered
  against cuts exactly as one made with it. On a
  suppressed running countdown this phone shows as selected only an answer tapped here after the
  cut (so a tap on In sends In even when the fold already holds In); after the end the frozen answer
  shows as it is (P5). The sender never answers their own countdown, so a sender who left has no
  lift: the effects stay off on the sender's devices (P16).
- **G12 Local records are per account.** Reminder records (arming, armed, removing, consumed, `redacted`), the NSE's removal marks, the action log and its lifts, local stops, cards seen and verified, kept by account and
  countdown key; cuts by account and chat or sender. All but armed survive a sign-out (sign-out
  clears armed after its own step 1, §13.3); a countdown's until a
  day after its end, a cut until a day plus 4 h 30 min after it (the longest any countdown it covers
  can act: 4 h, 3 extensions, settle). Another account on the same phone never inherits them.
- **G13 Every outside effect is an intent, then reconciled.** Each call whose result lives outside
  Plain's own store (a notification add or removal, an activity start or end, an App Group record;
  on the server an APNs push, a channel's creation or deletion) follows one pattern: (1) record the
  intent durably, with what is needed to recognize its result; (2) make the call; (3) record the
  result. Every pass on the phone, and the server's publisher at start-up and on every run, first
  resolves each open intent against what the system lists now (pending and delivered requests,
  live activities, the channels Apple lists for the app), and **a final fact always wins over an
  unfinished intent**: a confirmed armed request that is missing is consumed, never none; a card
  Plain was ending that is gone is Plain's own end, never gone; an end the server stored is sent as
  stored. A record is changed only by the serial queue (§13.3) on the phone, by the two fast paths of
  §13.7 (system calls under the countdown's effect lock, record writes under its record lock), or appended by the intake journal under its file lock
  (§13.2, a stop's intents included), and under the row
  lock on the server. Every rule below that says "add", "remove", "end", "start", "create", "delete" or
  "send" means this pattern.
- **G14 This phone's effects are computed from durable facts, never captured at a moment.** No
  decision depends on Plain running at a given instant (zero, settle, a send's drop): every input
  (the fold, the action log with each action's local order and outcome, cuts, local stops, the records of G12) is stored
  before it is acted on, and every pass recomputes the effective answer (§13.2), its lift (G11) and
  the predicates (§13.6) from them. One answer feeds every predicate. **The person's own stop acts
  first:** a Can't tapped on this phone removes this phone's reminder and card at once, at any time,
  before any queue read, sample or fold (§13.7); only a newer In or Late tapped here undoes it.

### 14.1 Time and order

| # | Case | Behaviour | Test |
|---|---|---|---|
| T1 | Sender's clock wrong | No effect: end is the server's `at` + duration | `CT.endComesFromServerTime` |
| T2 | Recipient's clock wrong | Bubble and reminder follow server time (G2). Every card's `e` is server time and its view subtracts the clock offset Plain writes with the record (G2); a pushed card Plain has not written yet shows the server's end against the phone's clock (stated) | `CC.serverNowFromSample`, `CR.reminderUsesServerTime`, `CR.cardOffsetFromSample` |
| T3 | Clock changed by hand | The sample is on the continuous clock, so server now does not jump; at `significantTimeChange` and launch the reminder is set again; a sleeping phone's interval trigger keeps its interval; a card's stamps read no clock after its start, so its later writes still apply (§13.4) | `CC.wallClockJumpIgnored`, `CC.lateSampleRejected`, `CC.olderRequestNeverWins`, `CC.serverHoldAccepted`, `CC.usedMarkSurvivesRelaunch`, `CN.extensionOnlyReadsClock`, `CC.clockWriteKeepsHigherMark`, `CN.readsClockRecordSameBoot`, `CC.serverNowNeverBack`, `GO.dateHeaderNeverBack`, `CC.noDecisionWithoutSample`, `CR.provisionalCutWithoutSample`, `CR.rescheduleOnTimeChange`, `CR.cardStampsIgnoreWallClock` |
| T4 | Time zone change, DST | No effect (instants only) | `CT.noCalendarMath`, `CV.endedTimeFollowsZone` |
| T5 | End already past when stored | Ended, no buttons, no local effects (G3) | `CT.storedAfterEndIsEnded`, `CR.nothingAfterEnd` |
| T6 | `countdown` member malformed | Defensive parse: not an object, `duration_s` missing, not an integer, a string, null, bool, outside 60…14,400: **void**, the text stays. A fraction anywhere makes the whole body malformed, by the protocol's existing JSON rule (senders never send one) | `CB.memberShapes`, `CB.fractionIsMalformed` |
| T7 | Phone off or offline for the whole countdown | As T5 | `CT.storedAfterEndIsEnded` |
| T8 | Arrives with seconds left | Running; buttons show; a reminder needs ≥ 5 s left, an activity ≥ 30 s | `CR.minimumLead` |
| T9 | +5 sent before zero, received after | The fold accepts it (its `at` < end at its place); the countdown runs again where now < new end; a reminder already consumed is not armed again (G8) and its delivered "Now" row goes (§13.3); a card still showing answers again (§13.7) | `CT.lateExtensionReopens`, `CR.firedNeverRearmed`, `CR.buttonsFollowCurrentState` |
| T10 | +5 sent after zero | Refused (G4); shown as the reply "+5 min" | `CT.extensionAfterEndRefused` |
| T11 | Cancel sent before zero, received after the ring | The record says "Cancelled"; the ring already happened | `CT.lateCancelStillCancels` |
| T12 | Answer before the countdown message | Stored as an event; folded once the countdown lands | `CE.answerBeforeCountdown` |
| T13 | Extend or cancel before the countdown message | The same | `CE.changeBeforeCountdown` |
| T14 | Duplicate or replay | Dropped by the existing replay rule (sender, client id); the fold keys events by it | `CT.duplicateEventCountsOnce`, `CE.replayIgnored` |
| T15 | Only a `resend` copy or a history snapshot copy arrives | **Void**: text with its ⏱ line, no record, no answers (no original `at` to trust). A history **log** record (the envelope with its `seq` and `at`) is folded like the queue's | `CE.resendIsVoid`, `CE.snapshotIsVoid`, `CE.historyLogRecordCounts` |
| T16 | Edit while it runs | The label changes in the bubble, reminder and activity (G9 applies); the countdown is untouched; the edit field shows the text without the ⏱ line and the send adds it back | `CE.editChangesLabelOnly` |
| T17 | Unsend of the countdown, any state | Unsent (§13.1, the existing 24 h recipient rule); reminder removed and activity ended where Plain runs; an unsend reaches no NSE, so a sleeping phone may still ring (stated); tier B: the server ends the channel | `CT.unsendFromAnyState`, `CR.unsendRemoves`, `GO.unsendEndsChannel` (C) |
| T18 | Delete Conversation (`through_seq`) | Effects removed for countdowns at or below `through_seq`; newer ones stay. Plain has no Delete for one message that left (only for one that never did) | `CR.orphansRemoved` |
| T19 | Hidden message, Hide Media | G9; the bubble is the cover until shown; answers stay possible from the menu once shown. The card is redrawn redacted at once, however often it was redrawn before (§13.4). A reminder due within 2 s is not replaced: Plain removes it if it is not `redacted`, and leaves one that already is (§13.3 step 2) | `CR.hiddenRedacts`, `CR.hideAlwaysRedactsCard`, `CR.hiddenDueRequestHandling`, `UI.hiddenCountdownShowsCover` |
| T20 | Disappearing messages | Plain has none: not applicable | — |
| T21 | A reply quoting a countdown | The quote shows the words (G10), no ring | `CV.quoteHasNoLine` |
| T22 | Copy, Share; Plain has no Forward | The words only (G10) | `CV.copyDropsLine` |
| T23 | Edit, unsend or delete of a **change** message (+5, Cancelled) | No effect on the countdown: an accepted change is an event | `CT.changeBubbleRemovalKeepsEffect` |
| T24 | An answer tapped offline or before the server accepts it | Counts on this phone at once (reminder, activity); the outbox sends it; if the countdown ended before it leaves, the outbox drops it (never a post-end answer); the latest action here wins over everything while pending, an older one is never used again, and once it lands the fold decides by `seq`, so a later plain reaction from this device or another device's later answer wins (§13.2) | `CE.pendingAnswerCountsLocally`, `CE.outboxDropsLateAnswer`, `CE.overlayThenSeq`, `CE.laterTapSupersedes`, `CE.refusedLatestNeverRevivesOlder`, `CE.landedThenClearedStaysCleared`, `CR.droppedAtEndKeepsEffects`, `CR.effectiveAnswerFromLog`, `CE.dispatchNeedsSample` |
| T25 | The ⏱ compatibility line | The countdown member carries `line` (the UTF-16 length of the suffix the sender added, newline included); new builds strip the last `line` units only if they start with "\n⏱"; else the text shows whole (an old device's edit, a user's own ⏱ line). The composer reserves the suffix's length inside the text limit | `CB.lineStrippedOnlyWhenMarked`, `CB.textLimitReservesLine`, `CB.voidKeepsLine` |

### 14.2 People

| # | Case | Behaviour | Test |
|---|---|---|---|
| P1 | Sender with several devices | Each sender device that runs Plain before zero schedules its own reminder once the server accepted the countdown (mute never applies, G5); the sending device starts a **provisional** card at the tap (end = the tap's server-time estimate + duration, G2), re-timed to the server's end on accept, ended if the send fails or is not accepted before the provisional end | `CR.senderAllDevicesRemindable`, `CE.provisionalActivity` |
| P2 | Recipient with several devices | Each device follows the account's answer when Plain runs there (self copy); Can't on one removes the other's only when Plain runs there (stated) | `CE.answerSelfCopy`, `CR.otherDeviceFollows` |
| P3 | Answer shown on the account's other devices | Self copy (existing) | `CE.answerSelfCopy` |
| P4 | Member joins mid-countdown | The bundle was not addressed to them: they never see it | `CE.lateJoinerSeesNothing` |
| P5 | Member leaves, is removed, rejoins | Leaving removes their effects; their earlier answer stays recorded; rejoining restores nothing: they answer again if it still runs (and if their devices got it) | `CR.leaveRemoves`, `CR.rejoinNeedsNewAnswer` |
| P6 | Recipient blocks the sender; unblocks | A sender cut (G11): effects removed at once; unblocking restores nothing until they answer In or Late again here | `CR.blockRemoves`, `CR.suppressionCut` |
| P7 | Sender blocks a member mid-countdown | The sender's phone drops that member's face from then on; the member's phone keeps its reminder (they asked) | `CE.blockedMemberFaceDropped` |
| P8 | Muted chat | No notification for the countdown, as for any message in a muted chat (a mention of you in a muted group still alerts). Mute never removes a reminder or card the person asked for (G5): they say Can't to stop it. A pushed card nobody asked for ends (§13.6 `CardKept`); the server starts none in a muted chat | `CR.muteKeepsAskedReminder`, `CR.muteEndsUnaskedPushedCard` |
| P9 | "Hidden chat" (Face ID until you leave) | Plain has hidden messages and Hide Media: T19 | `CR.hiddenRedacts` |
| P10 | The sender's account deleted or banned | Phones keep the messages and what people asked for (reminders). Tier B: the server cancels (ban) or deletes (deletion) its row and ends the channel at once; the card is gone (G8): no local card for it this boot, when Plain had seen it live (a pushed card Plain never saw may be followed by a local one, §13.4) | `GO.accountDeleteEndsChannels`, `GO.accountDeleteAnonymizesAtOnce`, `GO.teardownSendsStoredEnd`, `GO.banEndsCards`, `CR.serverEndIsGone` (C) |
| P11 | Signed out | Every reminder, card and App Group record of the account removed (its local records stay, G12); every card ends at once, an unmatched pushed one too (§13.4 row 8); a pushed start that lands while no account is signed in is ended at the next run | `CR.signOutRemovesAll`, `CR.signOutRemovesDelivered`, `CR.signOutIntentResumed`, `CR.pushedWithoutAccountEnded` (C) |
| P12 | Start Fresh, new device | History log records fold normally; snapshot copies are void (T15); the new device follows G3 and G5 | `CE.restoredHistoryFollowsRules` |
| P13 | DM | One face, the friend's; the sender has none | `UI.dmCountdown` |
| P14 | Group of 2 to 32 | Faces: up to 4, then "+N" (seen faces' pattern); the Answers menu lists all | `CV.answersRowCaps`, `UI.groupCountdown` |
| P15 | A request's countdown | Void forever (stored while a request), before or after Accept | `CE.requestCountdownVoidAfterAccept` |
| P16 | The sender leaves or is removed mid-countdown | It keeps running for the others; a chat cut on the sender's devices (G11) removes their effects, and nothing lifts it | `CR.senderLeaves` |

### 14.3 Limits and abuse

| # | Case | Behaviour | Test |
|---|---|---|---|
| L1 | Second countdown, same sender, same chat | The newer replaces the older (§13.1); the server ends the older's card (§13.5 row 5). The NSE removes the older's pending reminder only when the new body is valid (with no `countdown_change` member), its account, sender and chat match the verification record (§13.3), its `seq` is above the countdown `seq` stored there, and the new countdown's server `at` (from its queue row) is before the end stored there, the same condition the fold uses (§13.1), never the push's arrival against a local fire moment; a field missing, no removal. That removal consumes the older reminder (§13.3 step 1). **Superseded (2026-12-14):** superseded by "one running countdown per chat (2026-12-14)" — see `docs/decisions.md` | `CT.newerReplacesOlder`, `CN.replacementRemovesOnlyOlder` |
| L2 | Several senders' countdowns at once | Independent; each rings only for its own answers. Plain starts a local card only while fewer than 2 cards are live and, when more than 2 are, ends only its own local cards, latest end first; it never ends a pushed card for room. The server starts a card on a device only while fewer than 2 it started there are running and before settle. More than 2 show only (a) while pushed cards arrive over local ones, or, defensively, if a duplicate start ever arrives (§13.4 row 14; the retry policy sends none, §13.5), until Plain's next pass; (b) when a start APNs delayed lands for a countdown already cancelled, replaced or unsent; (c) when a pushed card's end push is missed or late (§5.3, best effort), so the card outlives its row (a cancel, replacement or settle frees the server's place while the card still shows) and no longer counts on the server. Plain ends (b) and (c) when it runs (`CardKept`: stopped, or past settle); otherwise they show until the system's limits (stated) | `CR.noStartWithTwoLive`, `CR.extraLocalCardsEnded`, `CR.lateStartForStoppedEnded`, `CR.pastSettleCardEnded`, `GO.deviceCardCap` (C) |
| L3 | Rapid create and cancel | No count makes a countdown void; each newer one replaces the sender's older (L1). The sender's app hides Countdown at 4 in the rolling hour in that chat and 12 in a rolling day across chats, counting this account's non-void countdowns it holds in any state by server time. The server starts no card past 4 started in the rolling hour in that chat or 2 running for that sender (the message still goes) | `CT.noCountMakesVoid`, `CE.senderDailyCapHidesChoice`, `GO.startQuotas` (C) |
| L4 | Extend spam | 3 at most (G7 a) | `CT.atMostThreeExtensions` |
| L5 | Nudge spam | Nudge is offered on the sender's devices from zero until settle, only for a countdown that ended by time (never one cancelled, replaced, unsent or void), only while the sender is still a member, and while at least one current member other than the sender (not left, removed, blocked or deleted) answered Late or nothing; it only fills the composer, and the same predicate is read again when it is tapped (a stale menu fills nothing); the server's mention caps bound what is sent. No "once" promise | `CE.nudgeTargets`, `CE.nudgeOnlyAfterTimeEnd`, `CE.nudgeExcludesSender`, `UI.nudgeFillsComposer` |
| L6 | Answer flip-flopping | The latest by `seq` wins; the sender's quiet row is replaced in place; the server's message rate limit bounds it | `CT.latestAnswerWins` |
| L7 | Modified client: a countdown without the server part | Tier A for everyone. Against a server that advertises tier B, every countdown message from this build carries the server part (§5.1), so only a modified client omits it. When such a countdown replaces the sender's earlier tier B countdown, the server never sees the replacement and its older card keeps running on phones until Plain runs there (the fold says replaced, so `CardKept` fails and Plain ends it) or the row's settle; stated, and as L8, only the sender's own countdown is affected | `CE.countdownFlowsThroughTheEngine`, model `modifiedClient` (§13.8) |
| L8 | Modified client: server end ≠ encrypted end (C) | The card shows the server's time, the bubble and the reminder the message's (G1); the fold still ends the card when it stops (cancel, replace, unsend, Can't) and at its own settle. Only the sender's own countdown can be affected: the server binds the key to the bundle's sender | `CR.pushedTimeNeverRewritten` (C), model `modifiedClient` (§13.8) |
| L9 | A pushed card whose key this phone cannot match (C) | Kept as "Countdown" until a queue read that started after Plain first saw it has reached the queue's head (the server commits the message before it sends the start, so that read holds it; a read that fails, times out or stops early does not count); then ended if nothing matches | `CR.unresolvedKeyKeptUntilCaughtUp`, `CR.unresolvedKeyKeptOnFailedRead`, `CR.unmatchedOnlyByRow8` (C) |
| L10 | Old builds' reactions | Never `answer`: a 👍 from an old build is a plain reaction (clears nothing once frozen) | `CT.plainThumbIsNotAnAnswer` |
| L11 | Forged `line` (compatibility line) | Stripped only if the last `line` units start with "\n⏱" (T25); at worst a sender hides their own last line | `CB.lineStrippedOnlyWhenMarked` |

### 14.4 System

| # | Case | Behaviour | Test |
|---|---|---|---|
| S1 | Notifications denied | Bubble, answers and activities work; no buttons in notifications, no reminder; no prompt or nag | `CR.deniedSchedulesNothing` |
| S2 | Live Activities off, or Don't Allow | Everything else works; Plain never asks. Cards that leave are gone for this boot (G8). Tier B: Plain sends `activity_token: null` when it next runs; until then that phone may get a passive row and no card (stated) | `CR.activitiesOffSkips`, `GO.nullTokenClears` (C) |
| S3 | Time Sensitive off for Plain | The reminder arrives as an ordinary notification | `DEV C2` |
| S4 | Focus, Do Not Disturb, Reduce Interruptions at zero | Breaks through only if Plain's Time Sensitive is allowed there; else held as iOS decides | `DEV C1`, `DEV C8` |
| S5 | Silent mode | No sound (Time Sensitive is not a ringer override); banner and vibration per settings | `DEV C1` |
| S6 | Low Power Mode | The reminder fires; the activity keeps counting | `DEV C4` |
| S7 | Force-quit | The NSE runs and pushes woke Plain on the tested phone (§9.1, an observation, not a promise); the scheduled reminder fires; without a wake a pushed card stays "Countdown" unless a readable App Group record for that account and key already exists (S23) | §9.1 P1c, P4a; `DEV C9` |
| S8 | Restart mid-countdown | Pending reminders survive (system); a card a reboot removed is forgotten, not gone: started again in the foreground if startable | `CR.rebootForgetsCards`, `DEV C5` |
| S9 | Zero with Plain not running | 0:00 and a closed ring (no redraw, §9.1 P2c); tier B: the channel's `"z": 1` update shows "Now" | `CV.zeroCardState`, `CV.zeroHidesButtons`, `GO.zeroUpdateSent` (C) |
| S10 | 8 h and 12 h limits | 4 h + 3 × 5 min + 15 min < 8 h | `CT.maxLifetimeInsideEightHours` |
| S11 | No Dynamic Island, iPad | The Lock Screen card (system) | `DEV C6` |
| S12 | Apple Watch, CarPlay, StandBy | Mirrored by the system; CarPlay disables buttons | `DEV C6` |
| S13 | Notification buttons on a locked phone, previews hidden | The row says "New message"; In, Late, Can't answer without unlocking (`options: []`, as Reply) | `CN.categoryButtonsOptions`, `DEV C10` |
| S14 | The NSE out of time or memory | The generic passive row, no buttons; a cancel it missed leaves the old reminder, as does Plain killed between a stalled add returning and its removal after the NSE gave up (§13.3). It removes a reminder only after every check it can make: the change body is valid, its reply names the target, the target's key equals the reminder's, same account, sender and chat as in the verification record (§13.3), the pushed row's `seq` above the countdown `seq` stored there, and the change's server `at` before the end stored there (the fold's own condition, §13.1; an end stored before an extension Plain has not processed yet makes the NSE skip a valid late cancel: the stated best effort, the reminder may then ring, and Plain's next pass removes it if it has not); it checks this record whether or not a request is pending, and marks, then removes, then removes again under the lock (§13.3, model round 6); a field missing, no removal (L1 for a replacement) | `CN.fallbackHasNoButtons`, `CN.cancelRemovesOnlyMatching` |
| S15 | A push-to-start that never arrives (C) | That phone got only the passive row (the message's push was passive for it, §5.3; stated). If the person answers In or Late, Plain starts a local card at its next foreground (`CardStartable`); unanswered, no card | `CR.localStartWhenNoPushedActivity` (C) |
| S16 | Token missing, stale, rotated (C) | Sent at every yield, at sign-in and at device registration; `null` when off; a 410 clears it only if the stored token is still the one that failed | `GO.tokenLifecycle` (C) |
| S17 | APNs sandbox vs production (C) | The activity token follows its device's push environment | `GO.tokenFollowsEnvironment` (C) |
| S18 | Server countdowns always on (C) | Every valid countdown start (subject to quotas and qualifying devices), replacement, change, zero and end run unconditionally on every server with this code (§13.5) | — (always on) |
| S19 | Old build in the chat | The text with its ⏱ line and the normal notification; its 👍 is a reaction; no face | `CB.oldBuildReadsText`, `CT.plainThumbIsNotAnAnswer`, `CE.preUpgradeCountdownIsVoid`, `CE.downgradeGapIncompleteHistory`, `CE.foreignInsertLogged`, `CE.foreignDeleteOfAwareRowLogged`, `CE.gapBoundedByRestart`, `CE.gapInServerTimeNotOldClock`, `CE.gapOpenedBeforeCheckpointMoves`, `CE.removalBuildWritesLogged`, `CE.postGapCountdownUnaffected`, `CE.olderBuildWritesSucceedWithTriggers`, `CE.foreignUpdateLogged`, `CE.foreignDeleteLogged`, `CE.gapMarksUnsettledCountdowns`, `GO.featuresGateQualification` |
| S20 | New build, old server (C) | The old server ignores unknown members: the bundle goes as any message, nothing is retried, no card starts; phones fall back to tier A | `GO.unknownMembersIgnored` (C) |
| S21 | Many pending reminders | At most 20 pending countdown reminders per phone (`messagesCountdownReminderBudget`), the soonest ends; iOS keeps 64 in all | `CR.reminderBudget` |
| S22 | Live Activity buttons on a locked phone | `LiveActivityIntent`: the app answers in the background | `DEV C10` |
| S23 | Push-to-start after a reboot, before Plain runs (C) | Before the first unlock the App Group record cannot be read (its file protection lasts until the first unlock), so the card shows "Countdown" and the time. After an unlock, before Plain runs, it shows the record Plain last wrote for that key if one is kept (written under G9 at its last write, rewritten at a Hide), else "Countdown" | `DEV C11` |
| S24 | Plain redraws a pushed card while the server writes it (C) | Plain re-sends the card's own content at its own stamp; a server write it has not seen has a higher stamp and wins in either arrival order; Plain redraws again when the card's `w` changes under it or after a write it had not read (§13.4, the redraw rule). Rests on device check C14 | `CR.redrawAtCardStamp`, `CR.redrawFollowsNewServerStamp`, `CR.redrawConfirmedAfterUpdate`, `CR.observeBeforeFirstRead` (C), `DEV C14` |
| S25 | Plain relaunched or killed with cards live | Nothing about redraws is kept or needed: the stamp is in the card; the first pass after a launch redraws every live card once | `CR.redrawAfterRelaunch` |
| S26 | Many redraws (answers flipped, edits, Hide and unhide, clock samples) | No limit on redraws; a clock offset that moved 2 s or less alone redraws nothing; a redaction always draws (T19) | `CR.unlimitedRedraws`, `CR.offsetRedrawThreshold` |
| S27 | A local card's writes | One stamp for the card's life (the wall clock + 60 s at its start), verified by a write at it read back right after the request (an ignored write is not in the read, C14), its record written before the start, its writes serialized; its end at the stamp + 10 years (§13.4) | `CR.localCardFixedStamp`, `CR.unverifiedLocalCardEnded`, `CR.readBackVerifiesStamp`, `CR.clockChangeDuringRequestUnverified`, `CR.appGroupWrittenBeforeLocalStart`, `CR.endStampAboveEveryWrite` |
| S28 | The server's publishes: retries, a crash before a send, an unsend after the end, a change during a send (C) | The publisher sends the row's current state; a stamp is taken once per new content and stored before the send, so a retry re-sends the same content and stamp; an unsend after an end changes no stamp and publishes nothing more; publishes on a channel are one at a time; once an end is stored no new content is made (repairs and retries of that end, and sends already outstanding, may still arrive, §13.5) | `GO.stampTakenOncePerContent`, `GO.retryResendsSameStamp`, `GO.unsendAfterEndPublishesNothing`, `GO.publishesOneAtATime`, `GO.nothingAfterEnd`, `GO.endStoredIsFinal`, `GO.changeDuringRunNotLost`, `GO.jobSetInChangeTransaction`, `GO.poolAdoptsUnknownChannel`, `GO.poolSingleCreator`, `GO.channelPerEnvironment`, `GO.leaseNeverReused`, `GO.deleteOnlyReleased`, `GO.unknownIdAdoptedAtListing`, `GO.freeChannelsReclaimed`, `GO.repairsAfterUnknownSend`, `GO.repairDoneOnlyWhenAccepted`, `GO.unknownRepairRepairs`, `GO.deletionWaitsForSend`, `GO.lockHeldPerCall`, `GO.targetRecheckedAtSend`, `GO.oldUnsendEndsCard`, `GO.featuresGateTargets` (C) |
| S29 | Two starts at once in different chats sharing a sender or a device (C) | Admission is atomic: the second is counted after the first commits, so no quota is passed twice (§13.5) | `GO.concurrentStartsShareQuota`, `GO.channelCapAtomic`, `GO.reservationCounted` (C) |
| S30 | Plain killed mid-pass; a Hide, Can't or sign-out during a pass; an NSE removal during a replace | One serial queue runs every countdown effect to its end, draining the intake journal in `lc` order, except the stop's fast path and a tap's immediate selection (§13.7); every system call for a countdown, these and the queue's, holds its effect lock, and every record write its record lock (§13.3); reminder records go arming, armed, removing and are reconciled with the system's lists at every pass; the NSE's removal mark makes Plain remove its own add (§13.3); Plain killed between a Can't's stop mark and its removal call leaves the reminder until a Plain process runs again, which removes it first (residual R1, §13.8) | `CR.stopRemovalAfterCrashOnRelaunch`, `CR.serialEffectsQueue`, `CR.pendingRemovedWhateverRecord`, `CN.verifiesAgainstAppGroupRecord`, `CN.accountMustMatch`, `CR.armingReconciled`, `CR.missingArmedIsConsumed`, `CR.failedAddReadBack`, `CR.adoptsUnrecordedPending`, `CR.nseMarkBeatsReplace`, `CR.nseMarkCheckedEveryPass`, `CR.slowAddRemoved`, `CN.markBeforeLock`, `CR.endingIntentNotGone` |
| S31 | Two pushed cards for one countdown (C); a local card ended under a pushed one | Plain keeps the first pushed card seen and ends the others (§13.4 row 14); the shared App Group record stays while any card of the countdown is live | `CR.duplicatePushedCardsKeepOne`, `CR.originFromAttributes`, `CR.missingOriginIsPushed`, `CR.sharedRecordKept` (C) |
| S32 | Plain suspended or killed through zero with an answer pending; the fold holds another answer; a lift pending at zero; Can't tapped after zero, offline or without a sample | The action log keeps every action, its local order and its outcome (dropped late included), so every pass computes the same effective answer and lift (§13.2, G11, G14); cuts and taps are ordered by local number, never by a time estimate; a Can't stops this phone's reminder and card at once, outside the serial queue, and a local stop holds until a newer In or Late here (§13.7); a notification tap on a countdown not yet read shows at once as this person's latest answer (§13.2), takes effect (reminder, card, sending) only once its message is read and validated, and is deleted at the tap + 1 day + 4 h 30 min if never read | `CR.suspendedThroughZeroKeepsEffects`, `CR.effectiveAnswerOneForAll`, `CR.liftFollowsTap`, `CR.cutOrderedByLocalNumber`, `CR.provisionalCutRaiseKeepsLift`, `CR.unreadNotificationTapResolved`, `CR.unreadActionExpires`, `CR.stopDuringActiveAdd`, `CR.olderInNeverClearsNewerStop`, `CR.journalDrainedInOrder`, `CR.staleStopNeverRemovesNewerIn`, `CR.ignoredTapSettled`, `CR.unsampledTapDroppedLateNotMade`, `CR.stopEndsUnmatchedCard`, `CR.otherAccountCardEndedOffline`, `CR.untaggedCardEnded`, `CR.tapShowsBeforeQueueRead`, `CR.systemCallsHoldEffectLock`, `CR.recordWritesHoldRecordLock`, `CR.selectionComputedNeverPatched`, `CR.suppressedShowsNoSelection`, `CR.staleAccountTapWritesNothing`, `CR.tapRedrawWaitsForLock`, `CR.stopActsAtLockDeadline`, `CE.acceptedAfterEndIsLate`, `CR.suppressedAfterEndShowsFrozen`, `CN.expiredArrivalNoButtons`, `CR.selectionNeverOlderLc`, `CR.effectLockPerCountdown`, `CE.endedShownReactionSettles`, `CR.pastGraceIntentConsumed`, `CR.unvalidatedInNeverSuppressesStop`, `CE.droppedLateAfterEndNotMade`, `CR.pastGraceConsumed`, `CN.validityByServerAtAgainstEnd`, `CR.stopRemovalReconciledAsPlains`, `CR.unreadStopPromotedInOrder`, `CE.landedOnlyWithSelfCopy`, `CE.postEndReactionNotAnAction`, `CR.cardAccountBound`, `CR.cantStopsLocallyFirst`, `CR.cantAfterZeroStops`, `CR.localStopUntilNewTap` |
| S33 | A cancel, leave, block or mute during a start; the target's token rotates while the publisher waits (C) | Each start passes a fence under the row lock that every such change also takes, so a change is before it (no start) or after it; after it a countdown-wide change (cancel) publishes its end on the channel, while a target-only change (leave, block, mute) stops only later starts and the card already started is ended by Plain on that phone (§5.3's channel cost); a target is a device, so a rotated token is used on the next attempt, never a reason to drop it; a start is retried only after a definite refusal, never after an unknown outcome, and the message push waits for the start's outcome, so a device gets one alert (§13.5 step 3) | `GO.startFence`, `GO.unknownStartNeverRetried`, `GO.dispositionDecidedOnce`, `GO.zeroStoredPerEndsAt`, `GO.serverClockNeverBack`, `GO.clockMarkSurvivesRestart`, `GO.lockOrderNoDeadlock`, `GO.channelLockFirstForLeases`, `GO.deadlockRetried`, `GO.clockReadAfterLock`, `GO.startStaysStartDuringHold`, `GO.allRefusedThenNormal`, `GO.startFenceChecksDeadlines`, `GO.refusalAfterHoldChangesNothing`, `GO.drainKeepsProtocolForRows`, `GO.capacityCountedOncePerPlace`, `GO.drainStopsAdvertising`, `CE.featuresFreshWithinTenMinutes`, `GO.messagePushFollowsStartOutcome`, `GO.noChannelNormalPush`, `GO.cancelDuringStart`, `GO.memberChangeDuringStart`, `CR.fencedStartEndedOnLeave`, `GO.rotatedTokenRetargeted` (C) |
| S34 | A channel create whose answer is lost, many times; a rollback with lost creates outstanding (C) | Each lost create is debt counted as a channel until Apple lists an unknown id; at 100 debts the pool stops creating and alerts; free and released channels move to deleting under the pool lock, exclusive with leasing; debt survives a rollback and is adopted at the next deploy (§13.5) | `GO.createDebtCounted`, `GO.createDebtCap`, `GO.debtPaidByAdoption`, `GO.freeToDeletingExclusive`, `GO.debtSurvivesRollback`, `GO.reservationOwnedByRow`, `GO.reservationReleasedAtEnd`, `GO.reservationReleasedNoTargets`, `GO.drainLeavesNoReservation` (C) |
| S35 | A forward clock correction after an armed reminder's end; a Hide before the first sample after a reboot; a countdown whose life overlaps a downgrade gap; a build that removes countdowns, then one that has them again | Late by a correction: rings once within 60 s after the end, else removed (§13.3 step 4, G3); Hide without a sample removes every unredacted pending reminder of the message (step 2); history incomplete fails `Eligible` and `Answerable` (§13.6); a removal build deletes words but keeps consumed, cuts, stops, marks and the action log to their retention (§5.3) | `CR.lateCorrectionGrace`, `CR.lateCorrectionPastGraceRemoved`, `CR.graceCheckedBeforeDue`, `CR.graceReplaceWithinDeadline`, `CR.hideWithoutSampleRemoves`, `CR.historyIncompleteNotEligible`, `CE.removalBuildKeepsTombstones` |

### 14.5 Accessibility and motion

| # | Case | Behaviour | Test |
|---|---|---|---|
| A1 | VoiceOver on the bubble | "Countdown, 18 minutes left" (rounded up; "1 minute left", "less than a minute left"; "Now"; "Ended"; "Cancelled"; "Replaced"); the value "Your answer: In"; no announcements while it counts; "Countdown ended" announced once at zero only if that chat is on screen | `CV.voiceOverLabel`, `CV.announcesOnlyAtZero` |
| A2 | VoiceOver actions | On the bubble: I'm In, Late, Can't (a recipient while it runs); Add 5 Minutes, Cancel Countdown, Nudge (the sender, when offered); the answers row is one element "Ana and Leo in, Sam late" whose activation opens Answers | `CV.voiceOverActions`, `UI.answerWithVoiceOver` |
| A3 | Reduce Motion | The ring steps by the minute; the digits still count (text, not motion); no pulse at zero; the capsules crossfade into the face | `CV.reduceMotionSteps` |
| A4 | Larger text | Digits scale; the answers row wraps before it truncates; capsules stay ≥ 44 pt tall | `CV.lineAndCapsules`, matrix `17-ax3` |
| A5 | Right to left | Layout mirrors; digits stay left to right; the ring fills clockwise | `CV.rtlDigits` |
| A6 | Contrast | Ring and digits use the bubble's ink and secondary ink | matrix `17-dark` |
| A7 | Haptics | None for ticking, answers or zero (the zero pulse is visual only; §4.3 amended); the system's own for the hold-Send menu | review |

### 14.6 Privacy

| # | Case | Behaviour | Test |
|---|---|---|---|
| V1 | A server without tier B (it does not advertise `countdowns`) | Nothing new stored or logged: a message, a reaction, a reply, a mention; the phone attaches no server part (§5.1), and one delivered late after a rollback is decoded away unread (§13.5) | `CE.wireCarriesNothingNew`, `CE.serverPartOnlyWhenAdvertised`, `CE.featuresChangedReprepares`, `GO.featuresSeenMismatchRefused`, `GO.oldServerDiscardsCountdownMembers` |
| V2 | A server with tier B deployed (C): it **receives** the server part of every countdown sent while it advertises `countdowns`, and **keeps** (8 h, the row) only those it starts a card for; a skipped one gets no row of its own, though a valid one still ends the sender's older running row by replacement (§13.5 row 1) | Which message is a countdown (key, conversation, sender), its duration, end, changes and cancel, which devices got its card, its channel, and which devices have activity tokens; kept 8 h, no other log. Answer **values** stay encrypted; it already sees who reacted and when, so it can guess that someone may have answered, never what (an old build's plain 👍 looks the same) (§5.3) | `GO.storedFieldsInventory` (C) |
| V3 | Tier B: Apple (C) | End time, the key and which phones share a channel | — (stated, §5.3) |
| V4 | Logs, server (C) | No label, key, token or account id | `GO.noTokensInLogs` (C) |
| V5 | Logs, app and extensions | No label, key, token or account id in any countdown log line | `CE.countdownLogsCarryNoFields` |
| V6 | Retention (C) | `countdowns` rows and their targets deleted 8 h after the start; with the sender's account, everything naming the account at once, the anonymous teardown record at the start + 8 h (§13.5 row 9); channels deleted by the pool once released; tokens with the device's push token | `GO.sweepDeletesExpired`, `GO.accountDeleteAnonymizesAtOnce`, `GO.releasedChannelsDeleted` (C) |
| V7 | Lock Screen text | G9 | `CR.lockScreenRedaction` |

Rows: 25 time, 16 people, 11 limits, 35 system, 7 accessibility, 7 privacy: **101**. Every row has an
automated test except the `DEV` rows (S3, S4, S5, S6, S11, S12, S22, S23: 8), the `—` rows (T20 not
applicable, S18 always on, V3 a statement of Apple's view: 3) and A7 (a review item: 1); S7 is device-only too (§9.1 P1c, P4a, C9: 9 device rows in all); S13 and S24 have both.

### 14.7 Review round 1 (2026-12-09)

Codex: 31 blocking, 4 minor (`edge-r1-codex.md`); Neon: 21 blocking, 4 minor (`edge-r1-neon.md`). All
taken, in these rules: the fold with "ended" as a reading of time, validation in `seq` order against
the end held at that point and `seq` above the target (Codex 1, 2; Neon 2, 3); three predicates
(Codex 3); sender's provisional activity, mute never removes what was asked (Codex 4, 20; Neon 11,
17); limits in three kinds, the hourly cap per chat over what the phone holds, the daily cap the
sender's and the server's (Codex 5, 6; Neon 1); a reminder budget (Codex 7; Neon 24); NSE removals
with full validation and the stated gaps (Codex 8, 9; Neon 22); the continuous clock (Codex 10, 11;
Neon 7); the reminder's local record and fired detection (Codex 12; Neon 5); provisional answers and
late answers dropped (Codex 13; Neon 17); answers as stored events, frozen at the end (Codex 14;
Neon 4); snapshot and resend copies void (Codex 15; Neon 23); unsend from any state (Codex 16);
changes as events (Codex 17); `through_seq` (Codex 18); requests void forever (Codex 19; Neon 10);
activity eviction, dismissal per boot (Codex 21; Neon 6); bubble-wins by a local replacement, the
changes ride on the bundle in tier B (Codex 22, 23; Neon 13: §5.3 amended below); unresolved keys
kept (Codex 24); passive rows stated (Codex 25; Neon 8); conditional 410 and token at sign-in (Codex
26; Neon 19); the flag stops starts only (Codex 27); one redaction rule (Codex 28; Neon 9); the
server's view of reactions stated (Codex 29); the checklist (Codex 30, 32; Neon 15, 21); §9.1 claims
as observations (Codex 31); the marked compatibility line (Codex 33; Neon 14); VoiceOver actions
(Codex 34; Neon 25); Nudge without "once" (Codex 35; Neon 16); account deletion (Neon 12); defensive
member parsing (Neon 18); app-side log test (Neon 20).

**§5.3 amendments (tier B), from this round:** `+5 Min` and Cancel ride on `POST /v1/bundles` as
`countdown_change` `{"key", "add_s"}` or `{"key", "cancel": true}` beside the change message's
envelopes, checked against the server's end with that bundle's own `at`, so the server applies them
in `seq` order and no separate request can race (the PATCH and DELETE routes are dropped; Undo Send
of a countdown carries `countdown_change` `{"key", "unsend": true}` on its unsend bundle). The
channel sends one update at zero with `content-state` `{"e": end, "z": 1}`, drawn as "Now". The flag
off stops new starts only.

### 14.8 Review round 2 (2026-12-09): the resolutions

**History.** Since the redesign of 2026-12-10 (§13.0, §14.12), §13 and §14.0 to §14.6 are the whole
rule set; nothing in this table or the paragraphs after it overrides them. §14.12 says where each
rule went.


Codex: 19 blocking (`edge-r2-codex.md`); Neon: 15 blocking, 6 minor (`edge-r2-neon.md`). Each rule
below overrides any earlier sentence of this plan that disagrees; the row tests named in §14 cover
them, with the tests added here.

| # | Rule | From | Test |
|---|---|---|---|
| R1 | **NSE cancel removal** needs every check it can make: the change body is valid, its reply names the target, the target's key equals the pending reminder's key, the pushed row's `seq` is above the countdown `seq` stored in the reminder's `userInfo`, and the push lands before the reminder's own fire date (the end the app set from server time on this phone's clock; a push carries no `at`, and a row's `at` is never after its arrival). A field missing: no removal (the app decides). Amended after code review B1 | Codex 1, Neon 18 | `CN.cancelRemovesOnlyMatching` |
| R2 | **App and NSE race.** The app reconciles reminders only after a queue drain finishes, never in the middle; an NSE removal it overtakes with a stale schedule survives at most until its next drain (best effort, stated) | Codex 2 | `CR.reconcileAfterDrain` |
| R3 | **Once armed, consumed.** A reminder the app armed that disappears without the app removing it (fired, the NSE, iOS) is consumed and never armed again, whatever the time says; the app records its own removals | Codex 3, Neon 6 | `CR.vanishedReminderConsumed` |
| R4 | *(Superseded by R32.)* **Leave and block suppress until a fresh answer.** The local record keeps `suppressed_through_seq` (the conversation's `seq` at leave or block); a reminder or card needs an answer with a higher `seq` | Codex 4, Neon 1 | `CR.rejoinNeedsNewAnswer` |
| R5 | **Mute never removes what was asked for**; it silences notifications only. §4.3, §4.4, §5.2 amended. Unanswered tier B cards never go to a muted chat (the server's fan-out skips muted devices; the app never starts one) | Codex 5, Neon 2 | `CR.muteKeepsAskedReminder` |
| R6 | **Local starts need an answer.** Plain starts a card itself only for In, Late or the sender; an unanswered person's card comes only by push (tier B). A dropped push-to-start leaves the passive row only (S15 amended) | Codex 6 | `CR.unansweredNeverStartsLocally` |
| R7 | **Conflicts end the pushed card, always in server time.** The app compares the pushed `e` (server time, kept in the local record) with the bubble's end (server time), and treats a server end, cancel or replacement the bubble does not show as a conflict: it ends the pushed card (allowed in the background) and starts a local one at the next foreground if startable. A skewed clock is never a conflict | Codex 7, 15; Neon 8 | `CR.conflictEndsPushedCard` (C) |
| R8 | **Dismissed only when seen.** A dismissal is only ActivityKit reporting `.dismissed`; a card simply gone (a channel end, the system, a reboot) may start again in the foreground while startable and before settle | Codex 8 | `CR.goneIsNotDismissed` |
| R9 | **One cap for both origins.** Whenever Plain runs: running countdowns by soonest end (ties by key) ahead of "Now" cards before settle; the top 2 stay, local or pushed; the rest end (eviction) | Codex 9, Neon 7 | `CR.activityCapSoonestFirst` |
| R10 | **Late arrival suppresses only while past.** A countdown first held after its end gets effects again if a valid extension makes it run (unless consumed, R3) | Codex 10 | `CR.lateStoredThenExtended` |
| R11 | **Pending answer overlay.** This device's own answer on its way overrides the fold for this device until its self copy lands; then the fold decides by `seq`. A failed or expired send, or one accepted after the end, drops the overlay | Codex 11 | `CE.pendingAnswerOverlay` |
| R12 | **Cap and replacement are sender-wide**, folded over the sender's countdowns in the chat at every read; an unsent countdown keeps its row and counts; the window is prior `seq` below and `0 ≤ at − prior.at < 3,600 s` | Codex 12, Neon 13 | `CT.hourlyCapRolling`, `CE.earlierCountdownLandsLate` |
| R13 | **Bundles never fail for countdown reasons (C).** `POST /v1/bundles` with `countdown` or `countdown_change` always takes the encrypted message; metadata it refuses (quota, terminal state, ownership, conversation mismatch) is skipped: no fan-out, normal message pushes, `"countdown": "skipped"` in the answer, never retried. `countdown` and `countdown_change` ride only on class `message` bundles, never together; `unsend: true` only on the countdown sender's `unsend` bundle, any state, within 24 h; the server checks the key against the bundle's sender and conversation | Codex 13, 14; Neon 10 | `GO.bundleNeverRejectedForCountdown` (C) |
| R14 | **Buttons.** The Lock Screen card shows In / Late / Can't for a recipient while it runs; a button on an ended or fired countdown (notification or card) is a quiet no-op that removes the stale row or card | Neon 14 | `CR.staleButtonIsNoop` |
| R15 | **The zero update (C).** A server job sends `{"e": end, "z": 1}` on the channel at zero, moved by each +5, dropped at cancel, replace, unsend and account deletion; channel updates and ends go at priority 10 | Neon 11 | `GO.zeroJobFollowsChanges` (C) |
| R16 | *(Superseded by R37.)* **Delivered rows too.** Every move out of `Remindable`, and every Hide, edit or preview change, removes the delivered reminder with that identifier as well as the pending one; the sender's reminder content ("Now · Ana, Leo in") is replaced when answers change | Codex 16, Neon 5 | `CR.deliveredRowRemoved` |
| R17 | **Redaction split (G9 amended).** The reminder is a notification: iOS applies Show Previews to it; Plain redacts it only for a hidden message. The Live Activity shows the label and names only at Show Previews Always and not hidden; the App Group label is deleted when previews stop being Always | Neon 4 | `CR.lockScreenRedaction` |
| R18 | *(Superseded by R36, §13.5.)* **Predicates (G5 amended).** `Remindable`: running (or extended back, R10); In/Late after `suppressed_through_seq`, or the sender once the server accepted it; signed in; a member; sender not blocked; above any `through_seq` deleted; not consumed; ≥ 5 s left; within the budget. `ActivityStartable`: the same with ≥ 30 s left, Live Activities enabled, Plain in the foreground. `ActivityRetained`: started, not Can't, In/Late or the sender (tier A) or any answer but Can't (pushed), until settle | Neon 3, 9 | `CR.predicates` |
| R19 | **What the server can tell (C)** is stated in §12 D3 for the owner: never an answer's value, but which members reacted to a countdown and when | Codex 19 | — (statement) |
| R20 | **Composer limits.** The sender's app hides Countdown only for its own caps (4 an hour in the chat, 12 a day); never for a recipient's caps | Neon 16 | `CE.senderDailyCapHidesChoice` |
| R21 | *(Superseded by R39.)* **Time changes.** At `significantTimeChange` every pending reminder is set again from server time, unconditionally | Neon 17 | `CR.rescheduleOnTimeChange` |
| R22 | **A second cancel** (amended at the gate, Neon gate 16): once cancelled, any later cancel, valid or not, has no effect and shows as a plain reply, no second line | Neon 19 | `CT.duplicateCancelPlain` |
| R23 | **Requests are per device** (stated): void on a device that stored it as a request; a device that first sees it after Accept (Start Fresh) folds it, which by then has almost always ended | Neon 20 | `CE.requestCountdownVoidAfterAccept` |
| R24 | **Small ones.** The sender has no answer double tap on their own countdown; Nudge shows only while it has targets; Plain sends the push-to-start token again when Live Activities turn back on | Neon 21 | `UI.senderHasNoAnswerMenu` |
| R25 | **Checklist** (§15): expectations per surface; delivery measurements are observations, not pass rules, where iOS or APNs decide | Codex 17, 18; Neon 15 | — |
| R26 | *(Superseded by §13.3.)* **Arm, keep.** The lead time (≥ 5 s) only decides whether a reminder is armed; an armed one is kept until it fires, and a delivered one until the chat opens or settle. Leaving `Remindable` for any other reason removes both (R16) | Codex r3 1 | `CR.leadOnlyForArming` |
| R27 | *(Superseded by R40.)* **The sender who leaves** keeps that countdown's effects off on that device for good, rejoined or not | Codex r3 2 | `CR.senderLeaves` |
| R28 | *(Superseded by R32.)* **Suppression ends only with a tap on this device.** After a leave or block, a reminder or card comes back only for an answer tapped on this device after the suppression (an answer's `seq` alone cannot tell old consent from new) | Codex r3 3 | `CR.rejoinNeedsNewAnswer` |
| R29 | *(Superseded by R33.)* **Tombstones outlive sign-out.** Consumed reminders and dismissed cards stay recorded by countdown key through a sign-out, deleted a day after the countdown's end | Codex r3 4 | `CR.tombstonesSurviveSignOut` |
| R30 | **One conflict test** (replaces §14.9 Neon #2's "matches neither clock"; amended at round 7). §13.4 row 6: the app writes `s` (the server-time end) beside its converted `e`, so content without `s` is the server's own and its `e` is server time. The test runs only after a queue read that finished after the server last wrote the content, and compares that `e` with every end the fold has held (the first and each accepted extension): within 2 s of one of them is no conflict (a channel update that lags behind a +5 the queue already brought is not one). The phone's clock never enters the test | Codex r4 5, Neon gate 6 | `CR.conflictUsesRawPushedEnd` (C) |
| R31 | **A server end is never a dismissal** (replaces §14.10 Neon #9). Every end the server sends on a channel or to a device carries `content-state` `"x": 1` with its final state (the end mark; `e` and `z` as before). The app tells the two apart by the card's last content: `.dismissed` with `"x": 1` is a server end, gone not dismissed (R8); without it, not ended by the app, and with Live Activities enabled, a person's swipe (a dismissal; §13.4 rows 9, 10). A server end the fold disagrees with (still running) is an R7 conflict: a local card may start at the next foreground while `CardStartable` holds (P10 too) | Codex r4 6, Neon gate 7 | `CR.serverEndIsNotDismissal`, `GO.endCarriesMark` (C) |
| R32 | **Suppression by cut** (replaces R4 and R28; amended at round 7). A **cut** is recorded per account (without a server-time sample, provisionally, G2): for a leave or removal, the server `at` of the membership change that took this account out of that chat; for a block made on this phone, server now at the block (G2), and at least the latest `at` of that sender's countdowns this phone holds. A countdown of that chat or sender is **suppressed** when its `at` ≤ the later of its chat's cut and its sender's cut, whether it was held then or arrives later. A **lift** is an In or Late tapped on this phone on that countdown after the later cut; it counts while its send is pending and for good once its own `client_id` lands in the fold; a failed or dropped send, Can't, or a newer cut (a later leave or block) undoes it. On a suppressed countdown that is running, this phone shows no answer selected for this account, so a tap on In sends In even when the fold already holds In; after the end the frozen answer shows as it is (P5) | Neon gate 2, r6 9, 16 | `CR.suppressionCut`, `CR.rejoinNeedsNewAnswer`, `CE.suppressedShowsNoAnswer` |
| R33 | **Tombstones per account** (amends R29): consumed reminders, dismissed cards and lifts are kept by account id and countdown key, cuts by account and chat or sender, through a sign-out; a countdown's until a day after its end, a cut until 4 h 15 min plus a day after it (the longest any countdown it covers can still act). Another account on the same phone never inherits them | Neon gate 3 | `CR.tombstonesPerAccount` |
| R34 | **Consumed, whatever the time** (§13.3): an armed request gone without Plain removing it is consumed, before or after its fire date, whether the system fired it, the NSE removed it (L1 too: a void fifth countdown's removal consumes the fourth's reminder, stated) or iOS dropped it. "Fired" is no state; delivered rows follow §13.3's own rule | Neon gate 4 | `CR.vanishedReminderConsumed`, `CR.nseRemovalConsumes` |
| R35 | **One ranking for cards** (§13.5): live pushed cards and would-be local ones are ranked together; a countdown below the top 2 is never started, so nothing starts only to be evicted; a sender's provisional card ranks like any other | Neon gate 5 | `CR.activityCapSoonestFirst`, `CR.noStartBelowTopTwo` |
| R36 | **Predicates**: §13.5 replaces R18 (`Eligible`, `Wants`, `Armable`, `CardWanted`, `CardStartable`, `CardKept`); R26's "arm, keep" and R16's removals are restated in §13.3 | Neon gate 1, 6 | `CR.predicates` |
| R37 | **Reminder words and rows** (amends R16, R17): a Show Previews change never touches a reminder (iOS applies it). An edit, Hide, unhide, or a change in the sender's "Ana, Leo in" replaces an armed reminder in place. A delivered row goes at chat open, settle, Hide, an edit, a late extension that makes it run again, and loss of `Wants` (a late replace, Can't or none included); a delivered sender reminder keeps its first names | Neon gate 8 | `CR.deliveredRowRemoved`, `CR.previewsNeverTouchReminders` |
| R38 | **The daily cap** (L3, R20): a rolling 86,400 s. The sender's app counts this account's non-void countdowns it holds across chats, cancelled, replaced and unsent included, by the message's server time. The server (tier B) counts the starts it made for that sender in its start log over the last 24 h (a skipped countdown is no start; the log is kept 24 h, V2, V6); its per-chat hour cap counts every countdown it logged. All windows are rolling | Neon gate 10 | `CE.senderDailyCapHidesChoice`, `GO.dailyCapRolling` (C) |
| R39 | **Time changes force** (amends R21 and §14.9 Neon #5): a pass started by `significantTimeChange` replaces every armed reminder from server time even when its moment and words are unchanged; other passes keep §14.9 #5's skip | Neon gate 9 | `CR.rescheduleOnTimeChange` |
| R40 | **The sender's loss of membership** (amends R27): a leave or a removal of the sender is a chat cut (R32); the sender never answers their own countdown, so nothing lifts it: the effects stay off on the sender's devices for good. No separate mark | Neon gate 11, r6 12 | `CR.senderLeaves` |
| R41 | **Flag off (C)** (S18): with the flag off the server makes no new start and no new channel and counts no start; it still applies `countdown_change` (+5, cancel, unsend) to rows already live and still reads a new `countdown` to end the sender's older live channel in that chat (replace). Zero and end jobs run as before | Neon gate 14, r6 11 | `GO.flagOffStopsStartsOnly` (C) |

Round 3 (2026-12-09): Codex, 4 blocking (`edge-r3-codex.md`): R26 to R29 above. Neon
could not run (its quota was exhausted: "Individual quota reached … Resets in 1h31m", `edge-r3-neon.md`);
its rounds 1 and 2 are taken in full.

Round 4, gate close (2026-12-09, after steps B and C were built; the owner's gate wants both
reviewers on the final table): Codex (`edge-r4-codex.md`) confirms R26 to R29 each resolve their
round 3 finding, and finds 2 blocking in the code-review amendments: R30 and R31 above. **The code
does not yet follow R30 and R31** (it still accepts either clock, and may record a server end as a
dismissal); that change and their tests belong to the build step after the gate passes. Neon could
not run again (quota, `edge-r4-neon.md`). Codex re-read R30 and R31: PASS (`edge-r5-codex.md`).

Round 5, gate close (2026-12-09 night): Neon (`edge-gate-neon.md`), 10 blocking, 7 minor, all taken:
§13.3 to §13.5 rewritten as the one source for this phone's reminder, card and predicates (Neon 1,
4, 5, 6, 13), and R32 to R41 (Neon 2, 3, 8, 9, 10, 11, 14), R31 with the server's end mark (Neon
7), R22, §13.1 rows 1 to 3, L1, L3, L8, S18, T21, A1, P16 and the device-row count (Neon 12, 15,
16, 17). **Where R32 to R41 or §13.3 to §13.5 differ from an earlier rule (R4, R16, R18, R21, R27,
R28, R29), the later text wins.** The gate passes when Codex and Neon both read this text with no
blocking finding.

Round 6 (2026-12-10): Codex (`edge-r6-codex.md`) 4 blocking, 1 minor; Neon (`edge-r6-neon.md`) 11
blocking, 7 minor; all taken at round 7: §13.3 to §13.5 rewritten again (`Wants` = `Eligible` and
asked; non-void; consumption decided first in every pass; no interval of 1 s or less, a due request
left alone; notifications authorized; the block this account made; provisional cards; unresolved
pushed cards outside the ranking; the card's `s` field; dismissal only with Live Activities on;
"Now" cards ordered; the budget ranked), R30 (a lagging channel update is no conflict), R32 (the
cut defined, lifts undone by a newer cut, "while running"), R33, R40 (a chat cut, no separate
mark), R41 and S20 (flag off still applies changes), L2, P11, C5, V2 and V6 (the start log), R26
marked superseded.

Round 7, the last the lead allowed (2026-12-10): Codex (`edge-r7-codex.md`) 2 blocking (a queue read
must start after the server's write for R30; card buttons after a late extension vs R14), Neon
(`edge-r7-neon.md`) 5 blocking (R30 timing and pass order, the reminder budget against removals,
the top 2 without settle, the start log's fields). **The gate did not pass.** Four of the seven are
tier B (the pushed card reconciled with the encrypted fold); the lead decides the cut (HANDOFF).

### 14.9 Code review of step B (2026-12-09)

Codex round 1 (`b-code-r1-codex.md`): 20 blocking, 5 minor, all fixed in one commit: the NSE's
check against the reminder's own fire date (R1 amended), a parked answer keeps its row's server
time, this account's answer is the fold's with only a live pending send over it (R11), only changes
the fold accepted are drawn as lines, one reconcile at a time with a dirty flag and a pass after
every change of messages, reminders whose countdown left the inputs go, delivered rows follow
privacy and stops even when fired, an armed reminder is kept across zero, the time change no longer
drops reminders, tombstones live beside the store so a sign-out keeps them (R29), suppression is
written by triggers at leave and block (R4), sign-out clears reminders and cards, the card records
are written off the main thread and only for cards that exist, a pass at each zero and settle while
Plain is open, a stale card button ends the card, zero re-measures the row (the capsules go, Nudge
comes from the members), VoiceOver hears the time as it is and one announcement at zero, the ring
starts when its cell reaches the screen, the ticker reads only visible cells, the reminder inputs
only the last six hours, the composer's caps from the store, and a countdown waits for its link's
card like any send.

Codex round 2 (`b-code-r2-codex.md`): 14 blocking, 4 minor. Fixed: a body with both `countdown` and
`countdown_change` is neither (#1); an `id_reused` answer settles with no server time and the
message's own copy brings it, so a countdown never counts from a guess (#2); an answer that never
left before its countdown stopped is dropped with its local reaction, never sent late (#3, T24); the
pending answer overlay reads the outbox, not the shared reaction row (#4); the background flush waits
for reactions too (#5); a card button whose countdown this phone cannot find yet leaves the card to
the planner (#6); the six-hour window is server time for accepted countdowns (#7); a reminder pass
waits, bounded to 30 s, while the engine reads the queue (#8, R2); sign-out's clearing runs in the
same serial loop after the pass on its way (#9); a delivered reminder whose words changed goes
(#10, R16); opening a chat and each zero and settle make a pass (#11); the edit limit counts the
line (#12); an own countdown not yet accepted shows a provisional card and never arms a reminder
(#13); the notification test used two clocks (#14); a wall-clock change reloads open chats, so a bubble
converts its end again (#15); a composer at its cap asks the store again, at most once a minute
(#16). Left, minor: the answers row is reached through the cell's Answers action, not as
its own VoiceOver element (#17); the cap fold reads the conversation's countdown origins (#18).

Neon round (`b-code-neon.md`, after Codex round 2): 13 blocking, 5 minor. Fixed: blocks are read
from the `block` table (the suppression trigger, the sender's block, faces and Nudge), and a block
makes a pass (#1); a pushed card's end is a conflict only when it matches neither the server's clock
nor this phone's, and a zero not yet pushed is no conflict (#2, R7); an answer from a notification or
a card waits for its pass before Plain may be suspended (#3); a hidden message's notification gets no
countdown category, its covered bubble no ring, time or answers, and its delivered row is swept like
any message row (#4); an armed reminder with the same moment and words is left as it is (#5); a
history-log fill records its countdown, the follow-up Undo Send of a self copy carries the tier B
member, and a held envelope keeps the server's time (#6); a provisional card starts at its send time
and survives an `id_reused` answer (#7); a link card with no words keeps its card optimistically and
its reminder says the card's title (#8); the list preview drops the line (#9); the composer's room
counts the line, and the hold menu is not offered with attachments (#10); the ring and time take
taps (#11); VoiceOver does not hear the countdown's actions twice (#12b); capsule rows wrap from
where they start and the time line is clamped (#13); install skips under test isolation and a ban
ends the cards (#17); the ticker stops while Messages sits under a web tab (#15). Left: an emoji reaction on a running countdown clears the answer by design
(L10, #12a); a card-only countdown from a modified client with no words shows no ring (#8b; Plain
always sends words); the cell sets its spoken label each tick (#16); the request preview strip and the card's tap
target (#18); a delivered sender reminder keeps its first "Ana, Leo in" (#5b).

### 14.10 Code review of step C (2026-12-09)

Codex round 1 (`c-code-r1-codex.md`): 7 blocking. Fixed: an Undo Send that follows a countdown
still on its way carries `{"key", "unsend": true}` (#2); a pushed card that disagrees with the
encrypted countdown ends once the phone has caught up, and the bubble's card may start in its place
(#3, R7); a pushed card whose message is not here stays while the queue has not been read to its end
since launch and goes after, and sign-out ends every card at once (#4, L9, P11); one card per
countdown, a pushed one kept over a local one, and which cards this phone started is kept across
launches (#5); muting ends an unanswered pushed card, In and Late keep theirs (#6, R5); any number in
the countdown members is skipped, never a refused bundle (#7, R13). Left by design: the migration is
0034 as assigned, so this branch alone has a gap until 0031 to 0033 land (#1); the server refuses to
start on the gap, which is the intended guard.

Neon round (`c-code-neon.md`): 8 blocking, 8 minor. Fixed: a pushed card whose message is not here
waits for a queue read that finished after it was seen, and that read starts at once, in the
background too (#1); Live Activities on or off are sent at launch and at every foreground, one push
registration runs at a time, and sign-out registers afresh (#2); an environment change drops the
activity token, and the token takes its own lock (#3); an empty channel list deletes nothing and a
refused provider token is dropped (#4); a restore drops the backup's countdowns and their jobs (#5);
the start job asks again who may get it (ban, block either way, leave, mute) (#6); a ban ends the
cards of countdowns at Now too (#7); a channel is counted only once stored (#8); a resent copy under
a new id carries no countdown (#10); a change must be a message, never a reaction (#13); a purge is
no zero (#14.1). Left, minor: a pushed card the server ended may be recorded as dismissed (#9); a
duplicate may be ended twice and cards are updated each pass (#11); unicode-escaped member names
(#12); the purge's auth flag and notify (#14.2, #14.3); the moved-to read and the running count in
the ops view (#15); `e` is a number of seconds, declared `Double` (#16).

### 14.11 Design read (2026-12-09)

Codex (`design-codex.md`, matrix rows se, 17, 17-dark and the two frame strips): 4 blocking, 2
minor. Fixed: at zero the digits fade out before "Now" fades in, so two words never share pixels,
and the re-measure at zero leaves the flip alone (#1, `strip-zero-flip.png` after the fix); the three capsules are equal, none looks picked before a tap (#2); Late's clock is larger and
Can't's face less faded (#3). Left: the settled record names who was in and the faces repeat them
(#4, kept: the faces open Answers, the record is the line old builds and VoiceOver read); the fold
strip shows only its ends, because screenshots are slower than the fold (#5); the accessibility,
wide and Duo rows (#6) ran in a second matrix part. Neon could not open the images in headless plan
mode (its file reads are refused), so its design read did not run.

### 14.12 Redesign of tier B (2026-12-10)

The owner, asked on 2026-12-10 whether to ship the first version without tier B: **"Keep it, keep
fixing."** Seven gate rounds of point fixes had not converged on tier B (2, 2, 4, 4 blocking a
round), so §13 was redesigned from the three root causes in §13.0 instead of patched again. Where
each earlier rule went:

| Rules | Now |
|---|---|
| R7, R30, R31 (conflict test, `s`, the end mark `x`), §14.9 Neon #2, §14.10 Codex #3 | Retired: one writer per field (§13.4); the fold only ends a card (G1); L8 |
| R12's server side, R38's server log, R41, S20's flag clause | Retired: validity is shape only (§13.1); the server's quotas count its own rows and only skip cards (§13.5) |
| R12 (the hourly cap makes a countdown void) | Retired: the cap hides the choice in the sender's app only (G7, L3) |
| R8, R9, R31's dismissal half, R35 | §13.4 rows 9, 11, 12 (gone until a reboot; Plain never ends a pushed card for room) |
| R13, R15 | §13.5 |
| R14 | §13.7 (buttons act on the countdown as it is now) |
| R1 | S14, L1 |
| R2, R3, R16, R21, R26, R34, R37, R39 | §13.3 (one pass, in four ordered steps) |
| R4, R27, R28, R32, R40 | G11 |
| R29, R33 | G12 |
| R5, R6, R10, R18, R36 | §13.6 |
| R11 | §13.2 (this device's overlay) |
| R17 | G9 |
| R19 | V2, §12 D3 |
| R20 | G7 |
| R22 | §13.1 |
| R23 | P15 |
| R24, R25 | unchanged (small rules; §15) |

Server changes this implies (migration 0034 edited in place; it has never been applied outside a
test database): no `countdown_starts` (the start log) and no `countdown_device_starts`; the per-chat
and per-sender quotas read `countdowns`, the per-device one reads `countdown_targets`; a valid start
replaces the sender's older row before any quota or the flag is read. Client changes: no hourly-cap
voidness in the fold; a card's `e` is server time and the App Group record carries the clock offset;
Plain never re-times a pushed card; cards seen and gone per boot session; no eviction of pushed
cards.

**Gate round 8** (2026-12-10, on the redesign; `edge-r8-codex.md`, `edge-r8-neon.md`): both
reviewers say root causes 2 and 3 are gone; Neon says 1 is gone, Codex not (Plain's redraw could
still overwrite a server write it never saw). Codex 7 blocking, 2 minor; Neon 7 blocking, 1 minor;
all taken: the write stamp (`w`, ActivityKit's documented "older timestamp is ignored") orders
every card write, so Plain's redraw can never hide a server write and a stale job or retry is
ignored (Codex 1, 6; Neon 8); cancel without the extension count (Codex 3, Neon 1); `Answerable`
for buttons, so a lift can be tapped (Codex 2, Neon 2); buttons read the queue first and the
offline notification tap is queued (Neon 3); Plain's own card end goes back to none, and the card
steps have an order (Neon 4); §5.3 without the old routes and the unsend row checked (Neon 5);
sign-out runs the consume step first and clears armed, failed adds handled where they happen (Neon
6); the provisional card in server time and Hide rewriting the record (Neon 7); the budget never
evicts a due request and a removal that crossed a firing is consumed (Codex 4, 5); L2's bound
corrected for starts APNs delayed (Codex 7); the settle wording and the room tie-break (Codex 8, 9).

**Gate round 9** (confirming; `edge-r9-codex.md`, `edge-r9-neon.md`): both reviewers now say all
three root causes are gone. Still blocking: Codex 3, Neon 7, all mechanics of the redesign, none a
new source of truth: a Hide redraw overtaken by a server write (Codex 1), a replace that crosses a
firing (Codex 2), L2 without missed end pushes (Codex 3), redraw stamps reused or below a second
(Neon 1), Plain's end stamp on a slow clock (Neon 2), a late channel publish overwriting the stored
end (Neon 3), a stale card button ending a card (Neon 4), "due" defined by the end instead of the
request (Neon 5), removals in steps 2 to 4 and sign-out not read back (Neon 6), a §14 P1 row left
on the phone's clock by a splice error that had also overwritten §9's P1 (Neon 7, both fixed);
minor: stamps in §13.5's push list, L4's G7 letter. **All written into §13 and §14 after round 9;
not yet re-read by either reviewer** (the lead allowed one confirming round). The stamps rely on
ActivityKit's documented ordering, now device check C14.

**Gate round 10** (last allowed; `edge-r10-codex.md`, `edge-r10-neon.md`; findings split into "blocks
building" and "test detail"): Codex confirms all ten round-9 fixes; Neon confirms seven. **The gate
is not passed**: blocks building, Codex 2 and Neon 4, all in one place, the redraw stamps of §13.4
and §13.5: the redraw counter `k` is not kept across a relaunch (Neon 2); past `k` = 59 a Hide could
not redact (Codex 1, Neon 3); a local card's stamps come from a clock that can go backwards (Codex
2, Neon 4); an unsend of an already ended row takes a new stamp that makes the pending end job drop
itself, and when a job picks its stamp is stated two ways (Neon 1). Test details, to become rows
when the design is settled: `CR.redrawCounterSurvivesRelaunch`, `GO.concurrentStartsShareQuota`,
`CR.appGroupWrittenBeforeLocalStart`, `CR.redrawOnNewServerStamp`,
`CR.unresolvedKeyKeptOnFailedRead`, `CR.hiddenDueRequestHandling`. Device check C14, which the
stamps rest on, is open (§9.1).

**Proposed after round 10, rejected by the owner** (§12, 2026-12-10: "Answer must show at once."):
drop Plain's redraws of pushed cards, so no `k`
exists. The server stays the only writer of a pushed card and sends one more update a few seconds
after the start, so the label the woken app wrote shows (§9.1 P2a); Plain only ends a pushed card
(stamp far ahead), and ends it at Hide or when previews stop being Always (privacy wins over the
card). A local card keeps its own last stamp and always moves it forward. An unsend of an ended
row changes its state, not its stamp. Cost, an owner call: on a pushed card a tapped In or Late
shows as selected only at the card's next update (+5, zero), while the bubble, the reminder and
the sender see it at once.


**After round 10: the redraw redesigned, not cut** (2026-12-10). Root cause of all six round-10
blockers: Plain squeezed its own stamps into the gaps between the server's (`w` + k), which made a
finite budget (k ≤ 59, so a Hide could run out), a counter to keep across launches, and a wall clock
for local cards; and on the server a row change took a stamp while jobs published snapshots of
events, so a state change after the end could make the pending end drop itself. The redesign removes
each piece instead of patching it:
- **One stamp names one content, and equal is not older** (§13.4). Plain redraws a pushed card by
  re-sending the card's own content at that content's own stamp. No `k`, no budget, nothing to keep
  across a launch, no clock; a server write Plain has not seen carries a higher stamp and wins.
  Plain re-reads after each redraw and follows `contentUpdates`, so a server write drawn before
  Plain's record write is redrawn at its own stamp (Neon r10 #6).
- **A local card has one fixed stamp** for its life, chosen at its start; its writes are serialized
  and read no clock (Codex r10 #2, Neon r10 #4). Plain's end of any card is the card's `w` + 1 day (since round 12: + 10 years, §13.4).
- **The server publishes state, not events** (§13.5): one publisher per countdown takes a stamp only
  for new content, stores it before sending, and publishes one at a time; an unsend after an end
  changes no stamp and publishes nothing (Neon r10 #1).
- The four test details are design text now: the record written before a local start (pass step 5,
  Neon r10 #5), the unmatched card kept across failed reads (row 8, L9, Neon r10 #7), `redacted` on
  an armed reminder (§13.3, Neon r10 #8), atomic quota admission across chats (§13.5, Codex r10 #4).
  Rows S24 to S29 name their tests.

Every round-10 finding is answered in the design; none is left as a test detail.

**Gate round 11** (`edge-r11-codex.md`; Neon did not run: its quota was exhausted). Codex closes the counter, budget, offset and clock findings and all but two former test details; it reports 16 blocking and 2 minor, with no test-detail class. Root causes: the phone's effects had no single serialized owner and no crash-safe records (Codex 6, 8, 9, 10, 11, 12), and the server's publisher left a stored end, a change during a run, the global channel count and account deletion undecided (1, 2, 3, 15). All written in: one serial queue and reconciled reminder records (§13.3), the NSE's removal mark, observation before the first read, a verified local stamp, one rule for duplicate pushed cards (row 14), unmatched cards only by row 8, the shared record, the pending-answer overlay against `seq` (§13.2, T24), buttons on a card not redrawn at zero (G3, row 13), Nudge only after a time end (L5), the final stored end, the run's generation, the channel lock, deletion at once, one content schema (§13.5; §5.3's payload was missed and fixed after round 12).

**Gate round 12** (Codex only; Neon's quota still exhausted; `edge-r12-codex.md`): 11 of 16 closed;
12 blocking, 2 minor. Root cause of 9 of them (1 to 9): each outside effect (a notification add, an
activity end, a channel's creation, a wake of the publisher, the deletion's end) had its own crash
and order rule, so every round found the next window. Redesigned as one rule, **G13**: every
outside effect is a durable intent, then the call, then the result, and every pass or publisher
run first resolves open intents against what the system lists, a final fact always winning. On it:
reminder records that never turn a confirmed armed request into none, failed adds cleaned by a
read-back removal, a shared App Group file lock between the NSE and Plain with marks checked every
pass, `ending` before Plain's end and an end at `w` + 10 years, a verified local start that also
checks the continuous clock, a durable publisher job set in each change's transaction, channels per
push environment created and swept by the same pattern, and account deletion fenced by the publish
lock. The other three were text: §5.3's payload with `z`, §5.3's mute ending only a card nobody
asked for, the compatibility line kept on void countdowns (G10). Minors: G9's record deletion, the
publisher's bound (9 contents).

**Gate round 13** (Codex only; `edge-r13-codex.md`): 8 of round 12's 12 closed; 8 blocking, 1
minor, all in two places. (a) The server's channel lifecycle: Apple's channel creation returns an id
with no way to tie it to a creation attempt, so a crash between the call and the record, the orphan
sweep, account deletion and the 8 h sweep each race it (Codex 5 to 8). (b) Inferring the system's
start stamp of a local card (a clock moved forward and back during the request; the end's + 10
years is a constant, not a bound) and the NSE's lock timeout (Codex 1 to 3). Plus the stale "1 day"
in S27 and §15 C14, fixed. Not yet redesigned: (b) depends on what C14 shows (whether a write that
ActivityKit ignored is visible to Plain's read), and (a) needs one owner of channel lifetimes
outside the countdown rows. Neon has not reviewed rounds 11 to 13 (quota).

**After round 13** (2026-12-10; Neon out of quota, so the second reviewer is an independent Codex
round with a different lens, and a Neon round stays owed). The two root causes, each made one rule:
- **One owner of every channel's life: the pool** (§13.5). Apple's create answers only the new id
  (201, `apns-channel-id`), takes no caller key and keeps no metadata, so a lost answer cannot be
  tied to its attempt. The pool is the only creator for its app and environment, under one lock;
  an id Apple lists that the pool does not know can therefore only be its own lost create, and is
  recorded free, never guessed or deleted. Countdowns lease channels and release them after their
  end; only released channels are deleted. Account deletion and the 8 h sweep are a teardown run by
  the publisher (rows 9, 10), so nothing else ever sends or deletes beside it.
- **The NSE's mark is authoritative and every doubt is silent** (§13.3): the mark goes first, Plain
  checks it before and after every add under a shared lock, an add that stalls past 10 s is removed
  as in doubt, and every pass removes a marked pending request.
Waiting on C14: the local card's start stamp (and whether a write ActivityKit ignored shows in
Plain's read), and how a push's stamp orders against Plain's writes.

**Gate round 14**, two independent Codex rounds (`edge-r14a-codex.md`, correctness lens, 8 blocking;
`edge-r14b-codex.md`, a fresh "how does this break for a real user" lens not shown the first, 18
blocking). Root causes and the one rule each now follows:
- **An uncertain call is never assumed finished** (G13 sharpened): a channel create whose answer
  was lost stays open and counted for 5 min before Apple's list is trusted; an end is sent again 5
  min after any send whose outcome was unknown; a notification add that may complete late is a
  stated best-effort case, with the mark still winning whenever Plain or the NSE runs after it.
- **Capacity and lifetime belong to the pool**: admission reserves channel places; leases last to
  the start + 8 h, so an offline phone's stored end is never deleted early; teardown keeps a stated
  record (key, expiry, leases, what was published) and sends nothing when nothing was published.
- **Verification lives where both sides read it**: the NSE checks an App Group record, not a pending
  request; identifiers carry the account; §5.2 now allows the NSE's marks.
- **Every decision is re-taken at the moment it acts**: start targets re-checked at send; the
  ordinary unsend ends the server's card (old builds included); a dropped overlay never undoes
  effects after the end; a late or slow server-time sample is rejected and nothing is timed
  without one after a reboot; a card's origin is in its attributes.
- **Versions**: `features` gates targeting; no backfill from older builds (void); a server
  rollback drains first. Nudge excludes the sender. Minor wording fixed.

**Gate round 15** (`edge-r15a-codex.md` 12 blocking, `edge-r15b-codex.md` 13, largely the same
items). Root cause: round 14 still leaned on a bound Apple does not document ("no request lives 5
min at APNs") and left several rules stated in one place but not where they act. Now: no bound on
Apple is assumed anywhere: unknown channel ids are adopted at whichever listing shows them, inside a
2,000-channel margin, free channels are reclaimed, and unknown sends get durable repairs at 1, 5
and 30 min with the remaining case stated as P3's best effort; account deletion and expiry wait on
the publish lock; the teardown record lives to the start + 8 h everywhere; pushed starts carry `o`;
`features` gates qualification itself; the effects answer is frozen at the end; server now never
moves back; the provisional cut and queued taps without a sample; the account-qualified identifier
everywhere; the NSE's verification record carries the fire moment; a downgrade's leftovers stated
and its gap marked "history incomplete"; swiping a card stops only the card.

**Gate round 16** (`edge-r16a-codex.md` 5 blocking and 3 minor, `edge-r16b-codex.md` 10 blocking
and 3 minor, overlapping). Root causes and the one rule each now follows:
- **Effects were captured at a moment** (the effects answer "recorded at zero", a lift undone by
  a dropped send, a Can't that waited on a queue read). G14: this phone's effects are computed at
  every pass from durable facts (the fold and a tap log that keeps every tap and its outcome), one
  effective answer feeds every predicate and the lift, and a Can't stops this phone's reminder and
  card first, at any time, with a local stop until a newer In or Late. Sign-out removes delivered
  rows too, as a resumable intent. Answers dispatch only after a sample, not merely online.
- **Absence was read as completion** (a lost channel create closed at the next listing). A lost
  create is debt, counted as a channel until Apple lists an unknown id, capped at 100 with creation
  stopping at the cap; free and released channels move to deleting under the pool lock, exclusive
  with leasing; debt survives a rollback and is adopted at the next deploy. A repair is done only
  when APNs accepts it, and an unknown repair schedules its own.
- **No linearization point for starts.** Each start passes a fence under the row lock that every
  row change and every target change also take; a target is a device, so a rotated token is used,
  never dropped; the publish lock is held for one outside call at a time, which bounds a deletion's
  wait. A start delivered after the channel's end is device check C14 (f), with Plain's run as the
  stated fallback.
- **Stated cases**: a modified client's replacement without the server part (L7); answers frozen
  after the end in §5.1; §5.4 qualified for a downgrade; the reboot placeholder depends on the
  first unlock (S23); Can't's one tap works after zero.
- **C14's app-only half ran** (§9.1): equal stamps apply, older ones are ignored and not drawn, an
  ignored write is not in the read, an unchanged redraw draws the new record, and an older `end`
  still ends a card. So a local card's start stamp is now proved by a write read back (no clock
  comparison), which closes the "excursion during the request" item.

**Gate round 17** (`edge-r17a-codex.md` 9 blocking and 3 minor, `edge-r17b-codex.md` 8 blocking and
3 minor; the app-only C14 results accepted by both). Root causes and the one rule each now follows:
- **No single order for this phone's own events.** The effective answer mixed a tap log with the
  fold by ad hoc precedence, so an old tap could come back and an unsampled tap could not be
  ordered against a cut. Now every local event (answer actions, plain reactions and removals
  included; cuts learned; stops) takes a local number; only the latest action counts, a landed one
  defers to the fold by `seq`, an older one is never revived, and lifts compare local numbers,
  never time estimates. Notification taps on an unread countdown resolve when it is read, or expire.
- **The stop waited behind the queue.** A Can't is a removal mark written and acted on outside
  the serial queue; every add and card start checks marks before and after its call.
- **Words or late rings left when a rule could not act.** Without a sample, Hide removes the
  unredacted request instead of keeping it; a correction that shows the end passed rings once
  within 60 s, else removes; history incomplete is part of `Eligible`; a removal build keeps
  the once-only records.
- **A shared channel cannot end one device's card.** The fence now separates countdown-wide changes
  (published on the channel) from target-only ones (stop later starts; Plain ends the started card).
- **Ownership of reservations**: each has one end, under the channel lock, so a drain ends with none.
- **Privacy boundary stated**: the server part goes only to a server that advertises tier B, then
  for every countdown (V1, V2).
- Minors: §4.2 zero, §4.4 clocks, §5.2 reminder row, §5.3 channel rationale, the stamp summary and
  the publish lock's users. Can't after zero is promised only where a button still shows.

**Gate round 18** (`edge-r18a-codex.md` 7 blocking and 2 minor, `edge-r18b-codex.md` 9 blocking and
2 minor). Root causes and the one rule each now follows:
- **Order was assigned after asynchronous work.** Every tap is first one atomic append to an App
  Group intake journal that assigns its local number; a stop's mark and its removal and end intents
  go in that same append, so recovery reads them as Plain's own reversible removal and end; an In
  clears a stop only when its number is higher; unread stops promote with their actions in one
  transaction, or expire. "Landed" is set only with the self copy in the fold. Plain reactions after
  the end are ordinary reactions, never countdown actions.
- **A decision taken before its facts were known.** The message push of a tier B target waits (10
  s, durable) for its start's outcome, so each device gets one alert; an unknown start is never
  retried. A bundle states the server features it was prepared against and is re-prepared on `409
  features_changed`, so no cached capability drops a server part. The late grace is checked before
  the due exemption, and a replacement must fit inside it.
- **Identity and history made explicit.** A card carries its account's tag (`a`), matched with the
  key; a downgrade gap is found by a per-chat watermark over every event class.
- Minors: §5.2 consumption and reminder-row buttons defer to §13.3 and §13.7; the sender's
  eligibility, the reminder limit, the quota summary, the invisible sender-side block.

**Gate round 19** (`edge-r19a-codex.md` 5 blocking and 4 minor, `edge-r19b-codex.md` 8 blocking and
3 minor). Root causes and the one rule each now follows:
- **Intake order was assigned but not enforced.** The serial queue drains the journal in `lc`
  order; a stop's fast-path calls are fenced by the journal lock (only while its intent is open and
  no newer In exists) and the queue closes them before anything a newer entry causes; every tap is
  settled, an unanswered one as **ignored**; a stop clears only at a newer In's validation;
  without a sample a tap is validated by the fold and a dropped-late tap without a moment counts as
  not made; a stop mark or another account's tag ends any card at once, matched or not.
- **Gaps by provenance, not by highest `seq`**: every stored row says whether a countdown-aware
  build wrote it.
- **One decision, taken once, under one lock**: a device's disposition (start or normal push);
  capacity counted once per place; features fresh within 10 minutes and a drain that stops
  advertising, so a rollback never receives a server part.
- Minors: "at most one alert", the serial owner's exception, the schema's `a`, L2's duplicates.

**Gate round 20** (`edge-r20a-codex.md` 7 blocking and 2 minor, `edge-r20b-codex.md` 7 blocking and
2 minor). Root causes and the one rule each now follows:
- **A decision read a proxy instead of the fact it stands for.** The NSE now checks the change's
  server `at` against the fold's end kept in the verification record (the fold's own condition),
  never arrival against a local fire moment; only a *validated* newer In stops a stop's calls;
  every dropped-late action without a moment before the end counts as not made; zero is stored per
  `ends_at`, never re-derived from a clock; a start's fence checks both deadlines on the database's
  clock; a refusal after the hold changes nothing more.
- **Downgrade writes detected by the database, not by guesses about rows**: triggers installed by
  the migration log every insert, update and delete the aware build did not mark, for any writer.
- **The drain keeps the protocol for existing rows** and stops advertising only after they expire,
  then 1 h of `409` before the old server; features must be fresh at each dispatch.
- Past the late grace a reminder is consumed, explicitly. Untagged cards are ended. Minors: S28,
  L2, the sender's reminder after acceptance.

**Gate round 21** (`edge-r21a-codex.md` 8 blocking and 1 minor, `edge-r21b-codex.md` 6 blocking and
1 minor). Root causes and the one rule each now follows:
- **The server's clock could go back.** G2 now makes it monotonic at the source: every `at`,
  `Date` header, deadline and stamp comes from one never-decreasing server now, read after the
  locks a decision needs. That alone closes the late-`seq` extension with an earlier `at`, a
  settle undone, a fence passing on a pre-lock time and a phone's sample stuck behind a step back.
- **One lock for unrelated work.** The intake journal's lock covers only durable transitions; each
  countdown's system calls run under its own effect lock.
- **Feedback waited on validation.** A tap writes its selection (by `lc`) and redraws before any
  queue read, per the owner's "Answer must show at once".
- **Decisions without an end state.** A start stays start for the whole hold and moves to normal
  only when every attempt was refused; past-grace removal writes its outcome into the intent;
  an old build's delete is told apart by a delete-only marker; a downgrade gap ends when the aware
  build runs again; a reaction made while the phone showed ended settles by the fold.
- **Rollback privacy rests on what the old server keeps**, verified in code: unknown members are
  decoded away, bodies are not logged. Minors: P10, V2.

**Gate round 22** (`edge-r22a-codex.md` 4 blocking and 2 minor, `edge-r22b-codex.md` 4 blocking and 3
minor). Root causes and the one rule each now follows:
- **A guarantee that held only in memory or only in one place.** The server's clock mark is
  durable (stored 1 s ahead, restored before any work); a phone accepts the sample of the newest
  request, whatever it reports, since the server never goes back, and clamps its own use.
- **Fast paths without the queue's discipline.** Every write for a countdown, queue jobs included,
  holds the countdown's effect lock and reads inside it; the selection a record shows is computed
  from the journal and the effective answer at every write, never patched.
- **A time from an untrusted clock.** Downgrade gaps are measured in server time from the aware
  build's own samples; the NSE shows buttons only while the message may still run.
- Minors: the serial owner's two exceptions, §5.2's order, P5, V2's received versus kept.

**Gate round 23** (`edge-r23a-codex.md` 4 blocking and 2 minor, `edge-r23b-codex.md` 4 blocking and 2
minor). Root causes and the one rule each now follows:
- **State the rule needs was not durable or not ordered.** The phone's clock is one App Group
  record with a used high-water mark stored ahead, read by the extensions; a downgrade gap is
  opened in one transaction before the checkpoint moves; a removal build's writes are logged as
  foreign.
- **Fast paths skipped a fence or waited on one.** The tap's fast path checks the account and any
  sign-out first, writes the record under a record lock that is never held across a system call,
  and leaves the card's redraw to a call already in progress; cards are matched by `(a, c)`.
- **One display function**: the selection includes G11's suppression.
- **One server lock order**, with deadlock retries.
- Minors: V2's replacement, G2's equation, §5.2's read to the head, P8.

**Gate round 24** (`edge-r24a-codex.md` 4 blocking, `edge-r24b-codex.md` 3 blocking and 2 minor).
Root causes: rules left over from the round before (record writes still "under the effect lock";
suppression shown as none after the end) and two handoffs without a closing step. Now record writes
and the selection are under the record lock only; a holder of the effect lock releases it only
after confirming, under the record lock, that the latest record revision was drawn; any process
that uses a clock value above the shared mark raises it first; the channel lock comes first
whenever a lease or reservation changes. Minors: S7, the sender's first-sample start.

## 15. Device checklist (the lead runs it; test phone only, never the Duo)

Start state for every row: Plain Dev from the lane's branch, signed in on the test phone and on a
second account elsewhere (simulator or the lead's other device), notifications allowed, Time
Sensitive on for Plain Dev, Show Previews Always, the phone unlocked unless a row says otherwise.
"Pass" is what must be seen; anything else fails the row.

| # | Steps | Pass |
|---|---|---|
| C1 | The other account sends "I'm on" + 5 min; answer In on the phone; turn on a Focus that does not allow Plain Dev but allows Time Sensitive; lock; wait for zero. Repeat with Silent mode on | Within 5 s of zero the reminder shows on the Lock Screen marked Time Sensitive, through the Focus; with Silent on, no sound |
| C2 | Settings › Plain Dev › Notifications › Time Sensitive off; repeat C1 | No banner through the Focus; the row is in Notification Center after it |
| C3 | Tier B build, phone locked, Show Previews Always: the other account sends "I'm on" + 10 min | Pass: a card appears and the message's row is passive. Observed (not pass rules): seconds to appear, seconds to "I'm on", whether the screen lit, whether a sound played |
| C4 | Low Power Mode on; answer In on a 5 min countdown; lock | The reminder at zero ± 5 s; the card's time counts down meanwhile |
| C5 | (a) Answer In on a 10 min countdown; restart the phone; do not open Plain until zero. (b) Repeat; open Plain with at least 1 min left | (a) The reminder at zero ± 5 s; note whether the card survived. (b) A card again after opening Plain |
| C6 | An iPad and an Apple Watch on the same account; a phone without the Dynamic Island (simulator iPhone SE); StandBy; CarPlay simulator | The card on each Lock Screen and in the Watch's Smart Stack; the reminder on the Watch; CarPlay shows the card without buttons |
| C7 | Tap Allow under a Plain Dev card once | Later cards show with no prompt; a pushed card shows in the Dynamic Island; tier B: +5 on the channel moves the card's time |
| C8 | Allow Time Sensitive for Plain Dev (the default); turn on Reduce Interruptions; repeat C1. Then turn Time Sensitive off for Plain Dev and repeat | Pass: with Time Sensitive allowed, the reminder shows at zero ± 5 s. Observed, not pass or fail (S4: iOS decides): with it off, whether the reminder was held, and whether the countdown's own message was held |
| C9 | Swipe Plain Dev away in the app switcher; the other account sends a countdown (tier B) | The card appears; it shows "I'm on" within 5 s if Plain was woken, else "Countdown" (note which) |
| C10 | Show Previews When Unlocked; lock; the other account sends a countdown; press In on the notification, then (tier B) Late on the card, without unlocking | The message's row shows no words (iOS's hidden previews); the card shows "Countdown" and the time with no label or name; both answers reach the other account (observed: seconds) |
| C11 | Tier B: restart the phone, do not unlock or open Plain; the other account sends a countdown | The card shows "Countdown" and the time; after unlocking and opening Plain, "I'm on" |
| C12 | Tier B, channels (P3), with the Broadcast capability on: (a) +5 while locked, (b) zero, (c) Airplane Mode from before zero until 20 min after it, then off, (d) cancel | Pass: (a) the time moves, (b) "Now" shows, (c) the card ends after reconnecting, (d) the card ends. Observed: seconds for each |
| C13 | Tap Don't Allow under a card (after C7, on a fresh install of Plain Dev) | Later countdowns show no card; Plain sends `activity_token: null` at its next run (server log has no token, the device row's column is empty) |
| C14 | Tier B, with a way to update a live pushed card (the Broadcast capability, or the update token once Allow is answered): (a) a pushed card at stamp `w`; Plain writes a new record and redraws at `w`; (b) a +5 at `w` + 1 lands; Plain then redraws with the content it read before the +5, at `w`; (c) Plain redraws at `w` + 1; (d) Plain redraws at `w` + 1 and a zero update at `w` + 2 lands after it; (e) Plain ends the card at `w` + 2 + 10 years; (f) a push-to-start for the countdown lands after the channel's end was published | (a) the new record shows; (b) the +5's time stays (the redraw is older, ignored); (c) the record shows with the +5's time; (d) "Now" shows; (e) the card ends; (f) the card receives the stored end, or else the result is recorded and §13.5 step 3's stated fallback (Plain ends it when it runs) stands. The app-only half (local card: equal applied, older ignored and not drawn, unchanged redraw drawn, an older end still ends) passed 2026-12-10 |
| C15 | A card past its `staleDate` with Plain not running (killed), on the test phone: leave the screen on 30 s past the date, then lock and wake it | Whether a screen wake redraws a stale card (`isStale`, buttons hidden). Yes narrows R3 to the time the screen stays on; no leaves R3 as stated (§13.9). P2c already showed no redraw with the screen on |
