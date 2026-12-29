# Messages: notifications that don't bunch up and aren't missed

Research and rules, 2026-12-04, revised after Codex reviews `notif-1` and `notif-2` and the
owner's answers of the same day. Extends `messages.md` §4, §5, §8 ("What gets a push", "Push",
"The app"), §9 and `messages-placement.md` §8. Facts are from Apple's documentation unless
marked; "unverified" means no primary source was found, and each such item has a device proof in
section 11.

**Bottom line.** The server decides; the NSE only displays. Each conversation has at most two
rows: messages, and mentions and replies to you, each replaced in place. Only the first attempt
of a burst may sound; the rest update the row passively and silently. Every alert carries the
server's unread message count as the badge. The app clears rows as the user reads; other devices
are cleared by filtered pushes only if Apple grants the filtering entitlement, else at the next
app open. Muting a group leaves mentions and replies; muting a DM silences it. No reminders, no
Time Sensitive, no setting beyond Mute. Section 9 lists what this design accepts in exchange for
having no client-side state.
## 1. What iOS gives us

| Mechanism | Fact | Source |
|---|---|---|
| `apns-collapse-id` | Merges notifications into one; at most 64 bytes. A remote request's `identifier` is its collapse id, so a later push with the same id replaces the row | [APNs requests](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns), [`identifier`](https://developer.apple.com/documentation/usernotifications/unnotificationrequest/identifier) |
| `thread-id` | Groups rows visually. A grouping key only: there is no remove-by-thread call | [payload keys](https://developer.apple.com/documentation/usernotifications/generating-a-remote-notification) |
| Removing rows | Enumerate `deliveredNotifications()`, filter, then `removeDeliveredNotifications(withIdentifiers:)`, which is asynchronous. Apple DTS: "things should work". From inside the NSE: unverified (P6) | [API](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/removedeliverednotifications(withidentifiers:)), [forum, Feb 2025](https://developer.apple.com/forums/thread/774856) |
| Offline storage | APNs stores **one** notification per bundle id, not per collapse id, usually the latest, up to the `apns-expiration` (at most 30 days) | [APNs requests](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns) |
| `apns-priority` | 10 immediate; 5 and 1 "might get grouped and delivered in bursts", throttled, "in some cases, not delivered" | same |
| Payload | 4 KB max | same |
| NSE runs | Only for alert pushes with `mutable-content: 1` and a title, subtitle or body; not when alerts are off for the app. Apple DTS: it runs for every *visible* push | [Modifying content](https://developer.apple.com/documentation/usernotifications/modifying-content-in-newly-delivered-notifications), [forum](https://developer.apple.com/forums/thread/774856) |
| NSE time | "About 30 seconds", then `serviceExtensionTimeWillExpire()`. If neither calls the handler, the original content shows | same |
| NSE memory | 24 MB, enforced by jetsam (Apple forum replies, not documented). What shows after a kill is not guaranteed: the cited thread reports original content after an early kill (P10) | [forum](https://developer.apple.com/forums/thread/807554), [forum](https://developer.apple.com/forums/thread/64634) |
| Suppressing a push | `com.apple.developer.usernotifications.filtering`, by application to Apple: the NSE passes empty content and nothing shows; push type must be `alert`. It does not make the NSE run | [entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.usernotifications.filtering) |
| Interruption levels | Passive: list only, no screen light, no sound. Active (default): lights the screen, can sound. Time Sensitive: breaks Focus and Scheduled Summary; HIG: only for events "happening now or within an hour". Critical: approved entitlement | [levels](https://developer.apple.com/documentation/usernotifications/unnotificationinterruptionlevel), [HIG](https://developer.apple.com/design/human-interface-guidelines/managing-notifications) |
| Communication notifications | Donate an incoming `INInteraction` of an `INSendMessageIntent`, then `content.updating(from:)` in the NSE. Avatars and group names; they "break through the scheduled notification summary by default, and can also break through a Focus". Outgoing donations "enable proper breakthrough behavior". `INSendMessageIntentDonationMetadata` (iOS 15): `mentionsCurrentUser`, `isReplyToCurrentUser`, `notifyRecipientAnyway` (needs Focus-status permission). Matching a person to a contact needs a contact identifier, email or phone | [communication notifications](https://developer.apple.com/documentation/usernotifications/implementing-communication-notifications) |
| `relevance-score` | 0 to 1; sorts the app's rows; highest is the summary's featured one | [relevanceScore](https://developer.apple.com/documentation/usernotifications/unmutablenotificationcontent/relevancescore) |
| Badge | `content.badge`: 0 clears, nil leaves it. `setBadgeCount(_:)` sets it directly, async with an error | [badge](https://developer.apple.com/documentation/usernotifications/unmutablenotificationcontent/badge), [setBadgeCount](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/setbadgecount(_:withcompletionhandler:)) |
| Hidden previews | `hiddenPreviewsBodyPlaceholder` per category; `%u` is the system's count of rows in the thread, not an app count | [placeholder](https://developer.apple.com/documentation/usernotifications/unnotificationcategory/hiddenpreviewsbodyplaceholder) |
| Silent pushes | Not guaranteed; "don't try to send more than two or three per hour" | [background updates](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app) |
| Apple Intelligence | Summaries iOS 18.1, Prioritize Notifications iOS 18.4, per app, user-controlled. No developer API or payload key found (unverified). Plain's levers: short literal text, honest levels, verified mention metadata | [Apple support](https://support.apple.com/en-us/108781) |
| HIG | "Avoid sending multiple notifications for the same thing, even if someone hasn't responded." In the foreground, update the view or badge instead | [HIG notifications](https://developer.apple.com/design/human-interface-guidelines/notifications) |

## 2. How others handle floods

| App | Bursts | Not missed | Source |
|---|---|---|---|
| iMessage | Groups by conversation | Mentions notify in a muted conversation (Settings, Mentions, Notify Me) | [Apple](https://support.apple.com/en-us/104974) |
| WhatsApp | Mute 8 h, 1 week, always | Muted groups still notify for mentions and replies ("Highlights"); larger groups default to Highlights | [GSMArena, Nov 2024](https://www.gsmarena.com/whatsapp_clarifies_how_muting_group_chats_works-news-65308.php) (secondary) |
| Telegram | Mute per chat | Replies and mentions notify "even if s/he muted the group chat", unless the sender is muted | [Telegram, 2015](https://telegram.org/blog/replies-mentions-hashtags) |
| Slack | "Mentions and direct messages" as a level; mobile push waits 1 min after desktop lock, 10 min after desktop idle | DMs, mentions, thread replies always in Activity | [Slack](https://slack.com/help/articles/201355156) |
| Discord | Per-server "only @mentions"; experimental quieter unread settings for busy servers | Mentions badge | [Discord](https://support.discord.com/hc/en-us/articles/21084266106775) |
| Signal-iOS | Server sends a contentless alert with **one collapse id for every message** (`incoming-message`) and a 30-day TTL; the NSE fetches, posts its own notifications per message with the conversation as thread id, and returns empty content. In-app sound throttle: at most 2 sounds per 5 s. **If another linked device was active recently, it delays the phone's notification 20 s so a read there can cancel it.** Clears notifications per conversation on read and on app activation; mentions notify in muted chats if the user allows | [APNSender.java#L42-L54, L130](https://github.com/signalapp/Signal-Server/blob/413b1506d08f0357e0e71c90caf5775dcb554914/service/src/main/java/org/whispersystems/textsecuregcm/push/APNSender.java#L42-L54), [NotificationService.swift#L118](https://github.com/signalapp/Signal-iOS/blob/bfac545b7c9c0797bed7ef56a6ead8c44fdf6e2d/SignalNSE/NotificationService.swift#L118), [UserNotificationsPresenter.swift#L77, L149-L151, L400-L426](https://github.com/signalapp/Signal-iOS/blob/bfac545b7c9c0797bed7ef56a6ead8c44fdf6e2d/SignalServiceKit/Notifications/UserNotificationsPresenter.swift#L77), [NotificationPresenterImpl.swift#L284-L285, L584-L613](https://github.com/signalapp/Signal-iOS/blob/bfac545b7c9c0797bed7ef56a6ead8c44fdf6e2d/SignalServiceKit/Notifications/NotificationPresenterImpl.swift#L284-L285) |

Signal's NSE entitlements list no filtering entitlement, yet it returns empty content
([entitlements](https://github.com/signalapp/Signal-iOS/blob/bfac545b7c9c0797bed7ef56a6ead8c44fdf6e2d/SignalNSE/SignalNSE.entitlements)).
Whether empty content hides the alert without the entitlement on iOS 27 is unverified (P6).
Signal's design is studied for ideas only; no code is copied.

## 3. What research says

| Finding | Source |
|---|---|
| About 63 notifications a day, mostly messaging; people value messages from people | Pielot, Church, de Oliveira, MobileHCI 2014 ([PDF](https://ic.unicamp.br/~oliveira/doc/MHCI2014_An-in-situ-study-of-mobile-phone-notifications.pdf)) |
| Receptivity depends on content and sender more than timing | Mehrotra et al., CHI 2016 ([PDF](https://discovery.ucl.ac.uk/1502364/1/CHI16.pdf)) |
| Batching three times a day lowered stress; no notifications at all raised fear of missing out | Fitz et al., Computers in Human Behavior 2019 ([PDF](https://static1.squarespace.com/static/57a40c19414fb54f51f8095f/t/614a55faa7b89e25f4e48ad1/1632261627146/2019+Fitz+Batching.pdf)) |
| Bursts annoy and lead people to turn notifications off; bundle into one with a count; OS grouping is not enough | NN/g, 2018 ([article](https://www.nngroup.com/articles/push-notification/)) |

Noise: repeated sounds for one conversation, things not about you, reminders. Missed: mentions,
direct messages, anything silently dropped. The rules below follow that line.

## 4. Who does what

| Part | Does | Never does |
|---|---|---|
| Server | Eligibility, pacing, sound, the badge count, which row a push targets, read positions | Read content |
| NSE | Decrypts, verifies, may lower urgency, sets content, returns. With the entitlement, also handles filtered clear and unsend pushes | Keep state, fetch summaries, reconcile, raise urgency |
| App | Clears rows as the user reads; on open, sets the badge from the server's unread summary and removes rows the summary shows as read | Present anything while active |

| Piece | Rule |
|---|---|
| Read position | Per (device, conversation): `seq`, `at`. Set by `POST /conversations/{id}/read {seq}` only when the app has shown message `seq` on screen. Monotonic: the server keeps the max. Sending never moves it. The account's position per conversation is the max over its devices |
| Badge | The server counts the account's unread **messages** (section 5 says which count) above the account's read positions, and puts the number in every alert's `aps.badge`. The "2 new" caption shows the same number from the unread summary |
| Badge with no account (2026-12-08) | Sign Out, Delete Account, a session ended elsewhere and a ban set the badge to 0 and remove every delivered row; the app clears again at each return to Plain while no account is here. A push the server sent before it heard of the sign-out (offline, or still on its way) reaches the extension after the session file says signed out: it shows only the generic words, passive, silent, with badge 0 (without the filtering entitlement the row cannot be dropped; the app removes it at the next return). The server stops at its confirmation: the token goes and `signed_out_at` is set (`devices.go` `DevicesSignedOut`), and `preparePush` sends nothing to such a device. Rule: `NotificationBadge` |
| Unread summary | `GET /unread`: `{badge, conversations: [{id, unread, pings, read_seq}]}`. Used by the app only |

## 5. Rows, sound and precedence

### Rows

| Row | Identifier (collapse id) | Shows | Notes |
|---|---|---|---|
| Messages | `m.<ref>` | Latest unread message, "4 new" | A reaction to your message uses this row only when the conversation has nothing unread: passive, silent. The next message replaces it. While anything is unread, a reaction pushes nothing |
| Mentions | `p.<ref>` | Latest unread mention or reply to you, "2 mentions" | Replaced only by later pings; ordinary messages never touch it |

Never a third row. `<ref>` is per device (section 6). Every row's `userInfo` holds `s`, the seq
it shows.

### Sound

| Rule | Value (`FixedChoices`) | Why |
|---|---|---|
| The server records an interruption reservation (row, seq, time) in the job's transaction **before** sending. Only a job's first attempt may carry a sound; every retry is passive and silent | — | A lost APNs response or a worker crash can never sound twice |
| The Messages row may sound when no reservation exists for it within the gate, or the account read past the last reserved seq | `dmSoundGate` 2 min, `groupSoundGate` 10 min | One sound per thought in a DM; a group talks for minutes |
| The Mentions row may sound once per gate | `pingSoundGate` 30 s | A string of mentions is one interruption |
| Busy group: 20 or more counted messages in the trailing 10 min; ends below 5 in 10 min. Gate 30 min; updates coalesce into one job per (device, conversation) due 60 s after its first change, never postponed | `busyGroupThreshold`, `busyGroupGate`, `busyUpdateEvery` | A live chat, not a message to you; fewer NSE wakes |
| Another device of the account reports this conversation visible (signal at most 15 s old): hold the alert up to 3 s; a read position covering it cancels the alert | `visibleSignalTTL` 15 s, `visibleHold` 3 s | Quiet while you read on the iPad; an idle iPad never delays |
| Quiet updates are passive and carry no sound | — | Omitting the sound alone still lights the screen |

### Precedence

Top to bottom, first match wins. Counting in the badge follows the same row.

| Case | Push | Sound | Counts |
|---|---|---|---|
| Sender blocked, or conversation is a request | none (a new request: one kind `r` push, below) | — | no |
| `self`, `control` other than `retract`, typing, `notify: none` | none | — | no |
| DM, muted (any `notify`) | none | — | no |
| Group, muted, `normal` or `quiet` | none | — | no |
| `ping` (group muted or not; DM unmuted) | Mentions row | per gate | yes |
| Unmuted, `normal` | Messages row | per gate, else passive | yes |
| Unmuted, `quiet` (a reaction to your message), nothing unread | Messages row, passive | no | no |
| Unmuted, `quiet`, something unread | none | — | no |
| `retract` | Filtered push if the entitlement exists, else none (below) | no | recount |

**Friend requests (owner, 2026-12-07; they alert since 2026-12-28).** A request's envelopes still
never push. A new request queues one push of kind `r`, active and with the sound, as a new
message's is (a retry is passive and silent), once per (recipient, sender) pair, never past a block
or the recipient's report, at most 10 a day per recipient: "Ana wants to add you" (or "@ana …"),
never the message. Wire format: `docs/messages-api.md` §13; rules: `docs/decisions.md`,
"Friend-request notifications".

**Presentation override.** After eligibility and counting, while Plain is active,
`userNotificationCenter(_:willPresent:)` returns no options: no banner, list row or sound. It
applies to every push. Pushes are still sent; the app clears as it reads. Since 2026-12-22 Plain may
then show its own card with the push's words (`InAppNoticeRules`, docs/research/in-app-notices.md):
it only takes away from what the extension decided.

Muted conversations stay bold in the list with their own count. Mute ends at its time; the next
message is evaluated unmuted.

### Clearing and unsend

| Event | With the filtering entitlement | Without it |
|---|---|---|
| Read on this device | The app enumerates delivered rows, keeps those with this conversation's `thread-id` and `s` ≤ the read seq, removes them by identifier | Same |
| Read on another device | A filtered push to this device (collapse id of the affected row, `badge`): the NSE removes matching rows the same way and returns empty content carrying only the badge | No clear push, ever. Rows stay until the app opens and reconciles |
| Unsend | The unsend envelope carries, sealed, the conversation's previous message (seq and text) as the sender saw it. The filtered push carries the recipient's read seq. If that previous seq is above it and the previous message is the unsender's own (a sender vouches only for its own words, `docs/messages-protocol.md` §8 NSE step 9), the NSE replaces the row (passive, silent) with "Ana: <previous message>"; otherwise it removes the row. Returns empty content otherwise | The row stays until the app opens |

The NSE never shows a clear or unsend push: with the entitlement they return empty content;
without it the server never sends them.

## 6. Integrity and privacy

| Topic | Rule |
|---|---|
| Signed context | Adds `notify` and `reply_to` (target client id and its sender account) to the bytes the sender signs (`messages.md` §8 Encryption) |
| NSE verification | `ping` stands only if the decrypted text mentions this account's handle (sets `mentionsCurrentUser`) or the signed `reply_to` names this account (sets `isReplyToCurrentUser`); each flag only when its own check passes. A reply target is the sender's signed claim (the NSE has no history); the server caps pings at 3 a minute per sender per conversation and sends the rest as `normal` |
| Lower, never raise | The NSE may lower a level or drop a sound. Unverifiable or undecryptable: passive "New message", no sound |
| NSE failure | Crash, jetsam or timeout shows the original payload: generic "New message", the row's collapse id and the server's sound choice. Clear and unsend pushes carry the same generic text, so a failed one can show a "New message" row (section 9) |
| Opaque references | `ref` = HMAC-SHA256(device push secret, `label("plain.pushref.v1")` ‖ conversation id), first 16 bytes, base64url (`docs/messages-protocol.md` vector `push_ref`), for `thread-id`, collapse ids, `target-content-id` and `p.r`. The fetch hint is the device's own queue number. The pushed envelope carries only its ciphertext and signature; conversation id, sender and client id travel inside it. No visible identifier is shared between two devices |
| Content | Never in the clear: sealed bytes, opaque refs, counts and levels only |
| Read positions | The server learns, per device, the last seq read in each conversation and when. Only the latest value is kept, no history. Deleted when the device is revoked, when the account leaves the conversation, and with Delete Account (its 35-day deletion list covers restores). Point-in-time backups keep them up to 4 weeks, like all rows |
| Visible signal | Kept 15 s in a row deleted on expiry; never logged |
| `notify` | The server learns, per recipient, whether an envelope is a mention or reply to them, a reaction to their message, or an unsend |
| Hidden previews | Category `msg` registers `hiddenPreviewsBodyPlaceholder` "New message" (a literal, `NotificationChoices.genericBody`; not localized, no `%u`); every message push sets `category: msg` |

## 7. Focus, summaries, not missed

| Need | Rule |
|---|---|
| Focus | The NSE donates an incoming `INInteraction` (sender `INPerson` with an app handle `plain:@ana`, display name, avatar; group name and image) before `updating(from:)`; the app donates outgoing interactions on send. Plain has no contacts access, so iOS can match a Plain person to an allowed contact only if it links them itself (unverified, P4). Otherwise Plain's rows wait under Focus unless the user allows Plain in it. No Time Sensitive, no `notifyRecipientAnyway` |
| Scheduled Summary | Communication notifications bypass it by default. `relevance-score`: mentions 1.0, DM 0.8, group 0.5, reaction 0.1 |
| Ignored for hours | No reminder. Rows, badge and caption stay until read (HIG: don't repeat) |
| Mute menu | Mute ▸ 1 Hour, 8 Hours, 1 Week, Always. In groups its header reads "Mentions and replies still notify." Muted DMs are silent |

## 8. Wording

| Case | Title (from the intent) | Body | Subtitle |
|---|---|---|---|
| DM | Ana | "See you at 8" | — |
| DM, several unread | Ana | latest text | "4 new" |
| Group | Trip | "Ana: See you at 8" | — |
| Group, several senders | Trip | "Ana: See you at 8" | "Ana and 3 more · 9 new" |
| Unnamed group | "Ana, Ben and 2 more" (system) | as group | |
| Mentions row | Trip | "Ana: @you are you in?" | "2 mentions" |
| Comment mention (mention card in a DM; `research/comment-mentions-design.md` §3) | Ana | `Mentioned you on nytimes.com: “<the comment's first line>”`, without a caption `Mentioned you on nytimes.com` | — |
| Reaction | Ana | "Reacted ❤️ to your message" today; iMessage-style quotes are worded and waiting for a source (below, "Reaction quotes") | — |
| Reaction, group | Trip | "Ana: Reacted ❤️ to your message" | — |
| Card, photo, video | Ana | caption's first line, else "Sent a link"; "Photo", "3 Photos"; "Video"; "2 Photos, 1 Video" | — |
| File | Ana | caption's first line, else the file's name ("Packing list.pdf") | — |
| Photo's picture (2026-12-07) | | The first photo of a `media` message shows as the row's picture: the extension fetches its object (`GET /v1/attachments/{id}`, then the presigned URL; not on Low Data Mode, not with Show Previews: Never), checks its length and SHA-256, opens it chunk by chunk to a file and hands iOS a JPEG of at most 1,024 px made by ImageIO's thumbnail path. Only up to 4 MiB sealed and 8 s (`NotificationChoices.picture*`); else, and for videos and files, text only | |
| Unverified or not decrypted | Plain | "New message" | — |

A comment mention row has its own category, `msg.cm`; its `userInfo` holds `plain.cm`
(`<host>/<comment id>`) and the message id, **never the page** (Notification Center keeps
`userInfo` outside Plain's encrypted store; the tap reads the page from the stored card). A tap
opens a regular tab on the page with the comments at the comment, after the app revalidates the
stored card. A card whose comment id is over 24 hours old shows as a passive, silent row.

No exclamation marks, no "You have", no emoji added by Plain. No haptics of Plain's: the
system plays the sound (`ui-reference.md` Haptics rule 10).

### Reaction quotes (owner, 2026-12-07: "make reactions quote the message like iMessage does")

The row names the reaction and what it was to. The wording is built and tested
(`NotificationComposer.reactionText`, `ReactionTarget`, `ReactionNotificationTests`); the extension
has no source for the target yet, so every reaction row says "your message" until the lead picks
one (proposal below). A group row puts "Ana: " first, as every group row does.

| Target (this account's own message) | Plain | iMessage, for comparison |
|---|---|---|
| Text | `Reacted ❤️ to “see you at 8”` | tapback `Loved “see you at 8”`; emoji `Reacted 😂 to “see you at 8”` |
| Photo, photos | `Reacted ❤️ to your photo` / `your photos` | `Loved an image` / `Reacted 😂 to an image` |
| Video, videos, both | `Reacted ❤️ to your video` / `your videos` / `your photos and videos` | `Loved a movie` |
| Photo or video with a caption | the caption's first line, quoted | the caption, quoted |
| Link, no text | `Reacted ❤️ to your link` | the URL, quoted |
| Link with text | the text's first line, quoted | the text, quoted |
| File | the caption's first line, else its name: `Reacted ❤️ to “Packing list.pdf”` | `Loved an attachment` |
| Target unknown (no source, empty after sanitizing) | `Reacted ❤️ to your message` | — |
| The signed `target_author` is not this account | `Reacted ❤️ to a message` | — |
| A removal | nothing: the sender sends it with `notify: none`, so no push (2026-12-07); an older sender's `quiet` removal shows "New message" until the filtering entitlement (§13) | nothing |

iMessage's words are from its notifications as commonly seen (tapback verbs Loved, Liked,
Disliked, Laughed at, Emphasized, Questioned; "Reacted <emoji> to" for emoji reactions since iOS
18); Plain has one reaction kind, so it always says "Reacted <emoji>". Not checked against a
current iOS build on a device.

Rules for the quote:

- Only this account's own message: the row says "your", so a reaction whose signed
  `target_author` is someone else never quotes and never says "your".
- The first line, sanitized as every body (`MessageText.sanitized`), cut at
  `NotificationChoices.reactionQuoteScalars` (80) with "…", inside “ ”. Nothing left: "your
  message", never empty quotes.
- Never a message this account unsent or deleted: a source must drop those before the extension
  reads it.
- Hidden previews: the category's placeholder ("New message") covers it, as every body.
- Quiet as before: passive, no sound, relevance 0.1.

**Where the quote would come from.** The extension cannot read it today. The reaction body names
its target by client id and author only (protocol §9); the extension reads only the trust
snapshot, the session file, avatars and the shared Keychain, and never the database (storage
S3.1, S4.5). Two ways to give it one, neither built (the lead decides):

1. **The reactor seals a preview** (protocol change). `reaction` gains an optional
   `target_preview`: the target's first line as the reactor's device shows it, at most 80
   scalars, sanitized; for a target without words, `target_kind` (`photo`, `photos`, `video`,
   `videos`, `media`, `link`, `file`, plus the file's name as the preview). Inside the sealed body
   only; the server never sees it. Only the target's author's devices use it, and only when
   `target_author` is this account. Older clients ignore it (§9: unknown members are ignored) and
   keep "your message". Costs: the reactor vouches for words that are not its own (a forged
   preview can put words in "your" mouth on your own lock screen; the app's in-chat view never
   uses it), and a preview of a message unsent meanwhile can show until the app opens. Send it
   only for an add, never for a removal.
2. **A local quote file** (storage change, no protocol change). The app keeps, sealed with the
   snapshot key in the App Group, the last 200 of this account's own messages from the last 7
   days: client id, first line (80 scalars) or kind. Written off the main thread with the
   snapshot's durable rename, coalesced; an unsend, an edit, a conversation delete and Sign Out
   rewrite it. Costs: a second copy of the owner's own words outside the database and its
   `secure_delete`, and it lags messages sent or unsent on another device until this app runs.

Neither meets every rule above by itself. Option 1 cannot honour "never an unsent or deleted
message": a reaction delayed past an unsend carries the erased words, and the extension has no
target state to reject it. Option 2 meets it only for unsends this device's app has already
applied. So the rule needs the lead's (or owner's) call before either is built: accept that a
quote can briefly show your own unsent words on your own lock screen until Plain opens, or keep
"your message" whenever the target's state is not known on this device. If that risk is
accepted, 1 is the simpler choice: it covers messages sent from any device and adds no new file
of plaintext on disk, and a forged preview stays inside the reactor's own conversation with
you. Either way the composer already takes the target (`reactionText(_:me:target:)`).

## 9. Accepted limits

| Limit | Why it can happen | Repaired by |
|---|---|---|
| Badge can be stale or move back briefly | Pushes arrive out of order; each carries the count at send time; no badge update when alerts are off | The next push, or the app on open (from the summary) |
| Rows for other conversations missing after a long offline period | APNs stores one notification per app | The badge and the Messages list are the truth |
| A row read elsewhere stays | No entitlement, or the filtered push was not delivered | The next app open |
| An unsent message stays in a row | No entitlement, or the push was not delivered | The next app open |
| The app's clear removes a row a newer push just replaced | Enumerate and remove are not atomic | The next push to that conversation |
| A failed clear or unsend NSE shows "New message" | iOS shows the original payload on failure | The next app open |
| A dropped first push silences the rest of its gate | The reservation is made before sending | The gate's end (2 or 10 min), or a read |
| Focus may hold messages from allowed people | No contacts access to match people | The user allows Plain in that Focus |
| A forged reply-to-you claim pings | The NSE has no history to check the target | The 3-a-minute ping cap; block and report |

## 10. Contract v1 (moves to `messages-api.md`)

| Class | Allowed `notify` | Pushes | Counts |
|---|---|---|---|
| `message` (text, card, media) | `normal`, `ping` | per precedence | yes |
| `message` (reaction) | `quiet` (to the recipient's message), `none` | per precedence | no |
| `control` (unsend) | `retract` (to recipients alerted for it), `none` | filtered, entitlement only | recount |
| `control` (receipts, edits, membership) | `none` | no | no |
| `self` | `none` | no | no |
| typing | not queued; open streams only | no | no |

The server refuses any other pair with 400. Requests and blocks override every row. Device
registration declares `filtering: true|false`; clear and unsend pushes go only to devices that
declare it.

**Push payload.** `aps`: `alert.loc-key` `NEW_MESSAGE`, `mutable-content` 1, `category` `msg`,
`thread-id` `<ref>`, `sound` (`default` or absent), `interruption-level` (`active` or
`passive`), `relevance-score`, `target-content-id` `<ref>`, `badge`. `p`: `k` (m, p, c, x), `r`
(ref), `s` (seq), `rs` (account read seq), `n` (row count), `w` (other senders), `e` (sealed
envelope) or `f` (queue number). Headers: `apns-collapse-id` (row id), `apns-priority` (10 for
alerts, mentions and filtered pushes; 5 for passive updates), `apns-expiration` (7 days for
alerts; 0 otherwise).

**Server tables.** `read_positions` (device, conversation, seq, at); `push_rows` (device,
conversation, row, `reserved_at`, `reserved_seq`, `shown_seq`, `busy_until`); `push_jobs` (one per
device, conversation and row: `deadline`, `attempt`, `state` reserved, sent or failed, claimed
`FOR UPDATE SKIP LOCKED`); `mutes` (account, conversation, `until`); `visible` (device,
conversation, `expires_at`); `push_tokens` gains `push_secret` and `filtering`.

## 11. Tests and proofs

**Deterministic (server, `go test -race`, scripted clock, real Postgres, two workers):** partial
read (read 10 of 12 counts 2); stale read (8 after 10 ignored); sending does not move the read
position; duplicate job claims; crash after APNs accepts and before the commit (retry is silent
and passive); lost APNs response (retry silent); busy job restart before its deadline; gate
boundaries at 1:59 and 2:00 and a clock jump back; mute expiring mid-burst; badge with three
conversations and two devices; ping while a Messages row exists and the reverse; reaction while
unread (no push) and while read (passive on `m.`); unsend of the latest, an earlier and a ping
message; no clear or unsend push to a device without `filtering`; Sign Out with pushes in flight.

**Deterministic (NSE and app, `swift test` with a scripted notification center):** NSE lowers an
unverifiable ping; NSE never adds sound; unsend rebuild or removal from the sealed previous
message; app clear removes only rows with `s` ≤ read seq; foreground override returns no options
for every case.

**On the device** (each asserts what happens *if* the push is delivered):

| ID | Test | Pass |
|---|---|---|
| P1 | 20 DM messages in 60 s, locked | 1 sound; one Messages row with the 20th text and "20 new"; badge 20 |
| P2 | Passive replacement, first delivery, delivery after the user dismissed the row | Replacements silent and dark; a dismissed row comes back once |
| P3 | Group, 5 senders, 50 messages in 5 min, 2 mentions | Messages row sounds once; Mentions row sounds once and is never overwritten; never a third row |
| P4 | Focus with an allowed contact, and with Plain allowed | Record which breaks through |
| P5 | Show Previews Never and When Unlocked | "New message", no content |
| P6 | Entitlement: NSE removes rows and returns empty content with only a badge | Rows gone, nothing shown, badge applied |
| P7 | Read on iPad, phone locked, entitlement on; then off | On: covered rows go, newer stay. Off: rows stay until Plain opens |
| P8 | iPad showing the conversation, message arrives | Phone silent if read within 3 s; alerts otherwise |
| P9 | Phone offline 1 h, three conversations change | Badge right after the first push; the list right on open |
| P10 | NSE startup failure, jetsam at 24 MB, timeout, keys unavailable before first unlock | A generic row in the right identifier, never two rows |
| P11 | Unsend the latest, an earlier and a mention, entitlement on | Row rebuilt or removed as in section 5 |
| P12 | Foreground in a conversation and on a page | No banner, no sound, no list row |
| P13 | NSE cost, 100 pushes | p95 under 300 ms; memory peak under 12 MB |

## 12. Changes to messages.md

1. §4 "Notifications" and decision 4: the badge and the "2 new" caption count unread messages;
   the server computes the badge and sends it in every alert.
2. §5 Tier 1 "Mute": a muted group still notifies for mentions and replies; a muted DM is
   silent. "Notifications": at most two rows per conversation, updated in place.
3. §8 "Sending, exactly once": notification jobs are created for every recipient device, open
   stream or not; the foreground delegate shows nothing.
4. §8 "What gets a push": the mention flag becomes the `notify` value; contract v1 (section 10)
   replaces the prose; blocks never push, and a request pushes once, kind `r` (2026-12-07).
5. §8 "Push": rows, the reservation before sending and silent retries, sound gates, busy jobs,
   the visible signal, priorities and expirations. "Silent pushes are not used" stays; clear and
   unsend pushes are filtered alert pushes, sent only with the entitlement.
6. §8 Encryption: `notify` and `reply_to` join the signed context; the unsend envelope carries
   the previous message for rebuilding the row.
7. §8 "The app": the NSE still writes nothing durable; with the entitlement it may remove rows
   and return empty content.
8. §8 Server tables: read positions, push rows and jobs, mutes with an end, visible signals,
   push secrets and the `filtering` flag.
9. §9 Privacy: read positions (what and when, latest only, deletion as section 6), the visible
   signal and `notify`.
10. §13/§14: apply for the filtering entitlement; proofs P1 to P13; the accepted limits of
    section 9.

## 13. When the filtering entitlement arrives (N86APMPNY9): checklist

Apple request **N86APMPNY9** for `com.apple.developer.usernotifications.filtering` on the
notification extension `dev.abrahamgonzalez.plainbrowser.notifications`. **It does not gate the
App Store 1.0** (owner, 2026-12-09; it did until then): 1.0 ships without it, and it goes into
the first update after Apple grants it (`docs/app-store-submission.md` item 0). Until then nothing
below is switched on, and every device registers `filtering: false`. This section is the one list; other
docs point here (`docs/messages-followups.md` §1, `docs/app-review-guide.md` "Notifications",
`docs/feedback.md`).

**Switch on (prod bundle only; Plain Dev keeps signing without it):**

1. Check the App ID `dev.abrahamgonzalez.plainbrowser.notifications` shows the entitlement in the
   developer portal, and regenerate its provisioning profiles.
2. `PlainNotifications/PlainNotifications.entitlements` is shared by Plain and Plain Dev
   (project.yml, target `PlainNotifications`). Split it as the app's is (`Plain.entitlements` /
   `Plain.dev.entitlements`, picked by `PLAIN_BUNDLE_SUFFIX`), and add
   `com.apple.developer.usernotifications.filtering` = true to the prod file only. Signing Plain
   Dev with it fails provisioning.
3. Register `filtering: true` only where the extension has it:
   `MessagesEngine+Account.swift` `registerPushToken` sends `filtering: false` today. Read the
   grant from the build, not a flag the user can change (for example an Info.plist key the prod
   configuration sets, `PLAIN_NOTIFICATION_FILTERING`), and add it to `pushKey`
   (`MessagesEngine+Delivery.swift`) so every installed device registers again once.
4. Server: nothing to switch. It already sends kind `c` (clear) and `x` (unsend retract) only to
   devices with `push_filtering` (`server/internal/devices/push.go`, the `kind == "x" &&
   !in.filtering` gate and the `no_filtering` skip; flow tests in `push_flow_test.go`). Check the
   production server runs that code.

**What changes, path by path:**

| Path | Without (today) | With | Code |
|---|---|---|---|
| Read on another device | No clear push; rows stay until Plain opens | Kind `c`: the extension removes rows of the thread with `s` ≤ the read seq and returns empty content with the badge | `NotificationDecision.clear`, `NotificationPresenter` `.clear`, `NotificationRows.read` (built, tested) |
| Unsend | No retract push; the row keeps the unsent text until Plain opens | Kind `x`: the row is removed, or rebuilt from the unsender's previous message (§5 "Clearing and unsend") | `.unsend`, `NotificationComposer.rebuilt` (built, tested) |
| A filtered push that fails a step | never sent | Empty content, nothing shown (`.nothing`) | `NotificationProcessor.decide` |
| A message push the extension cannot open or verify (no snapshot, unknown or blocked sender, chat not in the snapshot, bad signature, too old) | Generic "New message", passive, no name | Decide, then build: drop the row (empty content, badge kept) for the cases that are known not to show (blocked sender, conversation gone, signed out); keep "New message" for the cases that may be real (fetch failed, keys locked before first unlock, timeout), so nothing is missed | `NotificationComposer.plan` `.generic`, `NotificationPresenter.unopened`, `NotificationService.serviceExtensionTimeWillExpire` (fallback content) |
| Reaction removal | Senders from 2026-12-07 send it `notify: none` (no push); an older sender's `quiet` removal shows "New message" | Empty content | `bodyText` returns nil for a removal: map that to empty content instead of `.generic` |
| Reaction whose `target_author` is not this account | "Reacted ❤️ to a message" | Empty content (a reaction to someone else's message is not yours to be told about) | `NotificationComposer.reactionText` |
| Reaction quote with no readable target (§8 "Reaction quotes") | "Reacted ❤️ to your message" | Unchanged: still news, still quiet. Drop only when the source says the target was unsent or deleted | `reactionText(_:me:target:)` |
| Friend request answered elsewhere | Row stays until Plain opens | A retract (an `x`-style push for kind `r`) could remove it; not built, needs a server job (`docs/decisions.md`, "Friend-request notifications") | `NotificationRows.requestAnswered` |
| Muted chat, push already on its way | Shown passive and silent | May return empty content | `NotificationComposer.plan` (`muted`) |

**Test before the update that turns it on** (device, TestFlight build, two accounts; proofs of §11):

- P6: a clear push removes rows and shows nothing; the badge applies.
- P7: read on the iPad with the phone locked: covered rows go, newer rows stay. Then a device that
  registered `filtering: false` (Plain Dev) still gets no clear push.
- P11: unsend the latest, an earlier and a mention: rebuilt or removed as §5 says.
- A reaction removal from an older build shows nothing; a reaction to someone else's message in a
  group shows nothing; a reaction to your message still shows, quiet.
- An undecryptable push (snapshot removed, or a blocked sender) shows nothing; a push whose fetch
  times out still shows "New message".
- Unit tests: flip the cases above in `NotificationsTests` and `ReactionNotificationTests`, and the
  server flow tests with `filtering: true` (`push_flow_test.go`).

**Then:** update the "Without" lines of §5 and §9, `docs/app-review-guide.md` "Notifications",
`docs/app-store-readiness.md` (the entitlement row), and delete `docs/messages-followups.md` §1 and
the `docs/feedback.md` line.
