# People Nearby (2026-12-06)

The owner: "some way to use BLE… so people can add each other when they're at close range…
seamless… on the Passport screen… not too pushy." The Passport gets one row, People Nearby, that
opens in place into the people around you who have it open too, each with Add.

**Second build, 2026-12-07** (nearby-v2): the owner's first real test found nobody. The cause,
the fixes, matching by network, live adds and the API any screen can use are in "The owner's
test" and "The API" below; the device test plan is rewritten.

The first build used Bluetooth LE. Its usage string turned off Plain's page scripts (below), so
the owner chose on 2026-12-06 to move the transport off Bluetooth. It now runs on Wi-Fi with
Bonjour. The token, the sealed card, the server and the UI stayed.

## Research

- **What a browser may not ask for** (WebKit `Source/WebKit/Shared/Cocoa/DefaultWebBrowserChecks.mm`,
  `hasProhibitedUsageStrings`, read at main c489f044eb on 2026-12-06). When an app's Info.plist
  has any of `NSHomeKitUsageDescription`, `NSBluetoothAlwaysUsageDescription`,
  `NSPhotoLibraryUsageDescription`, `NSHealthShareUsageDescription`,
  `NSHealthUpdateUsageDescription`, `NSLocationAlwaysUsageDescription` or
  `NSLocationAlwaysAndWhenInUseUsageDescription`, WebKit logs "[In-App Browser Privacy] … used
  prohibited usage string …" and turns off the app's injected page scripts. Plain lost Dark
  Pages, Reader, Hide Items, Translate, Summaries and post frames that way. Local Network
  (`NSLocalNetworkUsageDescription`) and `NSBonjourServices` are not on the list.
- **Apple's options without Bluetooth.**
  - *Multipeer Connectivity* is deprecated in the iOS 27 SDK ("Use Network Framework instead",
    every class) and TN3151 says to avoid it in new code. It runs on Bonjour anyway, and its peer
    display name and discovery info are one more plaintext field for anyone nearby.
  - *Network.framework Bonjour* (`NWListener` and `NWBrowser` with `includePeerToPeer`) is
    what TN3151 recommends. It reaches phones on the same Wi-Fi network and, through Apple's
    peer-to-peer Wi-Fi, phones with no shared network. It needs the Local Network prompt and the
    service type in `NSBonjourServices`, nothing else. A refusal shows as the browser waiting with
    `kDNSServiceErr_PolicyDenied` (-65570), per TN3179. **Chosen.**
  - *Wi-Fi Aware* (iOS 26) needs the two devices paired first through a system sheet: a
    way to talk to a known device, not to notice strangers.
  - *Nearby Interaction* gives distance and direction over UWB. It needs a token exchanged first
    over another channel, UWB on both phones and its own prompt. It's a possible later polish,
    not a way to find people.
- **What Local Network can't tell.** iOS has no call that says whether Local Network is
  allowed, and no call that asks (TN3179). So Plain keeps one mark, "the person has continued
  past the explanation", and learns a refusal from the browser. The simulator doesn't enforce
  Local Network privacy, so the prompt and a refusal are device checks.
- **What Bonjour can't tell.** No signal strength, so there is no "about one room" floor. Bonjour
  also keeps a service it heard for minutes after the phone walks off. A found phone therefore
  counts as here only while it answers a bare connection every 10 seconds.
- **What "nearby" means now.** Phones on the same Wi-Fi network, or within peer-to-peer Wi-Fi
  range (about a room to a floor), that both have the view open. In a large office or hotel on
  one network, someone farther away who also has People Nearby open can show. Networks that
  isolate clients (most public Wi-Fi) still work over peer-to-peer Wi-Fi.
- **Breaker** (the owner's own BLE push-to-talk app, read 2026-12-06) shaped the first build.
  These ideas carry over: one serial queue, an anonymous advertisement, bounded checks, and no
  background mode.
- **Android later.** Android's NSD can browse and advertise Bonjour on a shared Wi-Fi network,
  but it doesn't speak Apple's peer-to-peer Wi-Fi. The token, the server and the card don't
  change.

## The owner's test, 2026-12-07: why nobody appeared

Two iPhones on TestFlight 2612062316 (production), one home Wi-Fi, both on People Nearby: both
stayed on "Looking…" forever.

- **Production's request log** (Railway HTTP logs, read 2026-12-07): both phones signed up with
  Apple a minute before (fresh installs), then `PUT /v1/nearby` 200 at 05:09:42 and 05:09:52 UTC,
  and `DELETE` at 05:10:35 and 05:10:37: 43 seconds both on the view. **No
  `POST /v1/nearby/resolve` at all.** The app asks the server only after it hears a token, so
  neither phone ever heard the other: the server, the cards and the clock never came into it.
- **Two simulators against the dev server** (`scripts/nearby-pair.sh`, the same code): each
  heard the other and resolved within a second of the second publish (dev log: publish at
  05:29:09, both resolves at 05:29:10, 280-byte answers naming the other), and the list showed
  them (capture `pair-a-found`). The simulator has no Local Network privacy (TN3179).
- **What differs on a phone:** Local Network privacy. The first tap on Continue starts the
  browser and, within a second, the listener; iOS shows its alert, and "may deny the operation
  immediately, before the user has responded" (TN3179). The first build treated a refused
  browser (`failed` with PolicyDenied) as final and never made it again, and a listener that
  was refused or never registered was never made again either: it went on showing "Looking…"
  while advertising nothing. With both phones on their first run, both were in that state.
- **Checked and ruled out:** `NSBonjourServices` lists `_plain-nearby._tcp` exactly, the type
  the code advertises and browses (Info.plist; the row only shows when both keys are in the
  built app, `isAvailable`); the server answered every call 200; mutual presence, the token
  hash and the card are proven by the simulators' resolves; the own-name filter holds this
  phone's names only.

**Fixes** (each with a test that fails without it, `BonjourNearbyTransportTests`):
- Nothing is advertised until the browser is ready, which proves Local Network is allowed.
- A browser that is refused (waiting or failed with PolicyDenied) is made again every 2 s, so
  Allow, in the alert or later in Settings, takes effect while the view stays open.
- A listener that fails, waits on a refusal, or is not registered within 5 s is made again.
- "Looking…" never runs forever: after 20 s with nobody it says "No one nearby yet." with what
  to try, and the pulse stops.
- People on the same Wi-Fi are also matched by the server (below), with no Local Network
  permission at all, so a refusal or a router that drops Bonjour no longer means nobody.

## Design

- **Broadcast:** a random 16-byte token as 22 base64url characters. It's the Bonjour instance
  name of Plain's service `_plain-nearby._tcp`, with no TXT record. Never a handle, an account id
  or a name. A new token every 4 minutes while open, each on a fresh listener (a fresh port);
  Bonjour withdraws the old name with the old listener. A token that could not be replaced (offline) leaves the
  network at 9 minutes, inside the server's 10.
- **Listening and checking.** The phone browses for the service and follows up to 64 phones whose
  instance name is a whole token, never its own (its last 8 names, kept across sessions). Each is
  checked with a TCP handshake every 10 s, at most 4 at once, with a 5 s timeout. A check that
  answers counts as "heard". The other phone closes every connection at once and reads nothing.
- **Bounded against a flood.** The browser's list is read at most once a second, and at most 128
  new names per read. Phones that answered in the last 30 s are checked first, then newcomers;
  one that missed 3 checks in a row is checked only every 60 s and is the first to give up its
  place when 64 are followed. The listener takes at most 16 connections a second.
- **What others can see.** The service name (the token), the phone's Bonjour host record and its
  addresses. Plain adds no name, handle or account id.
- **What rotation does and doesn't hide.** A new token stops naming anyone at the server within
  minutes. It doesn't make the phone unlinkable on the air: while the view is open, someone
  listening on the same network or in peer-to-peer range can tie successive tokens together by
  the host record and the addresses, which stay the same. The port changes with each token, so it
  doesn't add a link. The Bluetooth build had the same limit (the radio address rotates on its own
  clock). It matters only while the view is open, and the host record names a phone only if iOS
  puts the device name in it (device plan step 9).
- **Replay:** what the server said a token names is trusted 5 minutes, then asked again, so a
  recorded token replayed later can't keep someone listed past the server's own answer.
- **Server (wire §8A):** before advertising, the phone publishes `id = SHA-256("plain.nearby.id.v1\0"
  ‖ token)` with a card sealed by ChaCha20-Poly1305 under `SHA-256("plain.nearby.card.v1\0" ‖ token)`
  (name, handle, key fingerprint). A heard token resolves only for a signed-in caller that is on
  the view itself (mutual presence), never across a block, rate limited, and only for 10 minutes.
- **Why this design.** Swapping cards peer to peer would keep the server out, but anyone on the
  network could read every card, and nothing could enforce sign-in, blocks or limits.
  Server tokens alone would show the server the name. The hybrid gives the server only what it
  must have (which account holds a token now) and keeps the name between the two phones: the
  server can't open a card, and the radio carries nothing that names anyone. The cost is that
  the server sees who resolved whom; it stores no resolution and logs none.
- **Integrity.** The card's handle must match the server's answer, and Add checks the key the
  server returns against the fingerprint from the person's own phone (a mismatch opens the found
  card, which says so). Nearby is never "verified": a network relay is possible, unlike a QR scan.
- **When it runs:** only while the drop-down is open, the Passport's home is on screen and Plain
  is in front. Closing stops the browser, the listener and every check, and ends that one token
  at the server (`DELETE /v1/nearby/{id}`). Someone not heard for 30 s (three missed checks)
  leaves the list.
- **Permission:** iOS asks for Local Network only after the row's one-line explanation ("Find
  each other over Wi-Fi while you both have People Nearby open.") and Continue. The prompt's own
  text is Plain's Local Network string, which names People Nearby. A no shows "Local Network is
  off for Plain." and Open Settings; Wi-Fi off shows one line. Nothing nags.
- **Wired only when it can run:** the Passport shows the row only when Info.plist has the Local
  Network string and lists `_plain-nearby._tcp` under `NSBonjourServices`
  (`BonjourNearbyTransport.isAvailable`).

## Matched by network (2026-12-07)

On Wi-Fi or a wired network (never cellular or a phone's hotspot, where one address is shared
by strangers), the phone asks `POST /v1/nearby/around` with its own live id and a hash of its
local subnet every 2 s for the view's first minute, then every 5 s. The server keeps on that row
a keyed hash of the network it asked from (the public IPv4 address or IPv6 /64, plus the subnet
hash), and answers the other live rows that asked from the same network in the last 15 s:
wire §8A. The subnet is there because one public address is not one network: a carrier's shared
address (CGNAT, common for fixed-wireless and satellite home internet) or a VPN exit holds many
homes (Codex privacy round). Two homes behind one carrier address with the same subnet (many
routers use 192.168.1.0/24) can still match; mutual presence within 15 s, handles only, and the
limits bound what that shows.

- **Why:** phones on one Wi-Fi share one public address, so the server can match two people who
  both have the view open without any radio or permission. It covers Local Network refused, a
  router that drops multicast, and the moment before Bonjour answers.
- **What it shows:** the handle only. The card opens only with a heard token; the server can't
  open it either. When the phone is also heard over Bonjour, the same row gets the name.
- **What it adds for privacy:** nothing the server did not already see (every request carries
  the address); it now keeps an HMAC of it on the live row, forgotten when the row ends or
  expires. "Nearby" is "the same network", as Bonjour on a shared network already was: a big
  office or a hotel can list people farther away who also have the view open. Mutual presence,
  sign-in, blocks and limits hold.
- **Limits:** a phone on IPv4 and another on IPv6 on the same network don't match by network
  (Bonjour still finds them). An older server answers 404; the app stops asking for that session.

## Live adds and matches (2026-12-07)

- Add on a person sends the request with `met` and the person's **meet code** (the first 16
  bytes of SHA-256(`"plain.nearby.met.v1\0"` ‖ their published id), wire §8A). Their phone
  knows its own codes for 10 minutes and, while People Nearby is shown, lists "Wants to add
  you" with Accept, at once. A code is never consumed, so several people can add one phone.
- Shown only while People Nearby is on screen, only from someone this phone found nearby, and
  only for a `met` in the DM between the two (a `met` in a group would offer an Accept that
  accepts the group). The server can compute a meet code from the id, so the live add is a
  convenience, never proof that the person is near.
- The DM can reach the other phone before its first message made it a request at the server
  (both members start accepted), and a stored conversation never turns back into a request, so
  the phone asks the server whether its side is a request before it offers Accept (found by
  the two-simulator test).
- Add on someone who already added you accepts: two people who both tap Add are friends.
- Accept turns both sides to Friends live: the accepter at once, the adder when the server's
  `request_accepted` arrives (`MessagesService.accepts`).
- Never "verified": a network can be relayed. A key that doesn't match the fingerprint from the
  person's own card opens the found card, as before.

## The API (for any screen)

People Nearby's screens build on `FeatureUI.PassportNearby` (one per Passport host,
`PassportCoordinator.nearby`) and its `session: Nearby.NearbySession`. Both are `@Observable`
and main-actor.

| What | Where | Meaning |
|---|---|---|
| Run it | `nearby.setShown(true/false)` from a screen's appear/disappear, and false while Plain is in the background (Add Friends does both) | The radio and the server asks run only while some screen shows it and Plain is in front. The Passport's drop-down (`toggle()`, `setVisible`, `setActive`) was removed 2026-12-08: Add Friends is the one place |
| Permission | `session.phase` | `.explaining` (never asked: show one line and Continue, which calls `session.allow()`), `.starting`, `.looking`, `.denied` (Local Network off: Open Settings; people on the same Wi-Fi still show), `.wifiOff`, `.unsupported`, `.failed(.offline/.busy/.other)` (`retry()` for `.other`) |
| Nobody yet | `session.isQuiet` | Looking 20 s with nobody: say so with what to try, stop the pulse |
| The live list | `session.people` | In the order first found. `Person`: `accountID`, `handle`, `name` (empty when matched by network only), `k`, `via` (`.radio`, `.network`), `meetCode` |
| Where you stand | `nearby.relation(person)` / `relation(accountID:)` | `.none` (Add), `.adding`, `.sent`, `.wantsYou(requestID:)` (Accept), `.accepting`, `.checking` (a friend on this phone whose accept the server is asked about, a moment), `.friends(conversationID:)` (Message: only once the server says they accepted), `.failed(line)` |
| Who added you | `nearby.incoming` | People who added this phone from People Nearby while it was shown, even if not on your list: `from`, `requestID` |
| Act | `await nearby.add(person, coordinator:)`, `await nearby.accept(incoming)`, `nearby.open(accountID:coordinator:)` | Add (accepts when they already added you), Accept, Message |
| On the network | `session.onLocalNetwork` | Wi-Fi or wired: the server matches too |

A presence line ("2 people nearby") reads `session.people.count` while shown. Debug scenes:
`-PlainPassport nearby-found | nearby-quiet | nearby-network | nearby-sent | nearby-incoming |
nearby-matched` (and the first build's `nearby-ask`, `-looking`, `-denied`, `-off`, `-offline`).

## In a conversation (2026-12-08, nearby-in-chat)

The owner: "expand the nearby feature to show an indicator in the chat thread when the other
person is nearby, or in a group chat think of a clever elegant way to show when others are nearby.
Don't have any permission or enable prompt; keep the one we have now, and only show when enabled
from where we can do it today."

**When People Nearby runs today (read on dev af2aeda3).** Turn On in Add Friends' Nearby section
once (kept: `plain.addFriends.nearbyOff` absent). From then on `NearbySession` runs only while Add
Friends is on top of the Passport sheet, Plain is in front and no sheet covers it
(`AddFriendsModel.apply`). The session itself lives with one Passport presentation
(`PassportHost`), and the server names someone only to a caller that is on the view too (mutual
presence, wire §8A). So "near" means: you both have Add Friends open, near each other.

**What that allows for a thread.** Almost nothing. On an iPhone the thread is under the Passport
sheet while Add Friends runs, and Message from a People Nearby row closes the Passport first, which
closes the session and empties the list before the conversation shows. The only window is a wide
screen (the Duo's inner screen, an iPad) with a thread in the side pane behind the Add Friends sheet.
This lane builds the mark on top of the session as it is and does not widen when it runs: no new
prompt, no new setting, nothing starts from a thread.

**What was built.**
- `Nearby.NearbyPresence.shared`: a mirror of the running session's list (the session feeds it on
  every change; one owner stays the session). Settled: shown after 2 s on the list, gone 6 s after
  leaving it (`nearbyMarkAppearDelay`, `nearbyMarkLeaveDelay`), emptied at once when the session
  closes or goes. Live state only: nothing is stored, sent, or written into a message.
- `MessagesUIModel.nearby(in:)` narrows it to the conversation's accepted friends
  (`NearbyPresence.qualifying`): a DM's other person, a group's members who are friends. Never this
  account, someone blocked, anyone with a request open either way, a DM waiting for its accept, or
  a read-only chat. A group member who is not your friend gets no mark even when near (the
  conservative reading of "friends or members": a member who has not accepted the group can't be
  told apart from the member list).
- The mark: People Nearby's waves (`Glyph.looking`) in white on an accent plate at the avatar's lower
  trailing corner, in the thread's header and on each near member in Info (a tap on the title, as
  always). A group's plate carries the number from two ("5"), so it reads the same from one to
  many. It sits over the corner, so the title never moves. VoiceOver: "Ana Reyes, Nearby", "Run
  club, 4 members, 2 nearby". The conversation list is left alone: groups load their members only
  when opened, and the list's corner marks ask for something.

**Proposal for the owner (not built): the smallest change that makes it useful.** Run People
Nearby while a conversation with a friend is on screen too, only when it is already on (Turned On
in Add Friends and never turned off), in a friends-only mode:
1. One `PassportNearby` for the app instead of one per Passport, so a thread can call `setShown`.
2. Friends-only rows: `PUT /v1/nearby` gains a scope; the server names such a row (resolve and
   around) only to accounts with an accepted conversation with it. Without this, opening any chat
   would make you visible to strangers with Add Friends open: a real widening.
3. Never `allow()` from a thread: if iOS has not asked yet, the thread uses the same-network server
   match only (no radio, no Local Network prompt).
4. Mutual as today: the friend shows when they have your chat, any chat, or Add Friends open.
5. The section's footer then says so ("Visible to people nearby with Add Friends open, and to
   friends while you're in Messages.").
Cost: a server change and a migration column, battery while a thread is open (Bonjour checks and
the server ask; the ask could slow to 10 s in a thread), and one more line in the privacy answers.

**Two-phone check owed to the device pass.** Two phones, accounts that are friends with a DM, both
People Nearby on. A opens Add Friends; B opens Add Friends: each lists the other. On a Duo or iPad
(A) with the DM in the side pane behind Add Friends: the plate appears on Ana's avatar within ~3 s;
B closes Add Friends: the plate goes within ~10 s (6 s after the list drops them); A closes Add
Friends: it goes at once. Blocked or a pending request: never. Nothing about it in either
history after.

## Beyond one network: location, evaluated and not built (2026-12-07)

The brief asked whether a server match on a coarse, ephemeral location ("both open right now,
within ~150 m") should back up Wi-Fi for friends on cellular or different networks.

- **What it would add:** two people who are not on one network and whose phones can't reach
  each other over peer-to-peer Wi-Fi. That gap is small: Bonjour with `includePeerToPeer`
  already finds a phone across the table with no shared network, as long as Wi-Fi is on (not
  joined) and Local Network is allowed.
- **What it costs:** a second permission (Location When In Use; allowed for a browser, and Plain
  already has the string for pages), a new kind of data at the server (where an account is,
  while the view is open) for the privacy manifest and the App Store answers, and strangers
  within a cell in a dense city. Telegram removed its People Nearby in 2024 after abuse by
  scammers, and researchers had earlier located users by trilaterating its distances.
- **Decision:** not built. Network matching covers the shared Wi-Fi case without any
  permission, and peer-to-peer Wi-Fi covers the table. Revisit if the device plan (step 3)
  shows two phones on different networks don't find each other.

## Two-simulator test

`PLAIN_DEV_AUTH_SECRET_FILE=<file> scripts/nearby-pair.sh` on a test Mac: two iPhone 17
simulators, two fresh dev-server accounts, both open People Nearby; each must list the other,
Ana adds Ben, Ben sees "Wants to add you" live and accepts in place, and both show Friends.
The simulator has no Local Network privacy, so the alert's path is the device plan's step 1.
It runs in Debug only: the test sign-in exists only in Debug builds.

## Device test plan (the lead, the owner's Duo plus a second iPhone)

Both phones on Plain Dev from this branch, **freshly installed** (the first-run alert is what
failed on 2026-12-07), signed in to two accounts that are not friends. Run it once on one Wi-Fi
network, and steps 2 and 3 once more with the two phones on different networks (one on cellular
with Wi-Fi on but not joined), which leaves only peer-to-peer Wi-Fi.

1. **First run, the alert.** Phone A: Passport, People Nearby. The explanation shows; Continue;
   iOS asks for Local Network with Plain's string. Wait 5 s before answering, then Allow. The
   row goes to "Looking for people nearby…" without closing and opening it again. Phone B, not
   open: after 20 s A says "No one nearby yet." Page scripts: a page still darkens (Dark Pages),
   Reader still opens, and Console shows no "prohibited usage string" line for Plain.
2. **Finding each other.** Phone B (also a fresh install) opens People Nearby and allows the
   same way. Within about 2 s each shows the other with name and handle.
3. **Live add.** A taps Add on B: A's row shows the check ("Request sent"); B's row shows "Wants to add
   you" with Accept within a second or two. B taps Accept: both rows show Message. Message
   opens the conversation.
4. **Both tap Add.** With a third account C near A: A and C both tap Add on each other; the
   second Add accepts, and both show Message.
5. **Local Network off.** A: Settings > Plain > Local Network off, come back: "To find more
   people nearby, allow Local Network." with Open Settings, and B still listed by handle
   (matched by network). Turn it back on: B gets the name again within a few seconds.
6. **Leaving.** B closes People Nearby (or the Passport, or goes to the Home Screen): B leaves
   A's list within ~10 s on one network (~30 s over peer-to-peer Wi-Fi only), and A never shows B
   again until B reopens it. Walk B away on different networks until peer-to-peer Wi-Fi drops:
   B leaves within ~30 s.
7. **Blocks.** B blocks A in Messages; both reopen People Nearby: neither shows the other, by
   radio or by network.
8. **Wi-Fi off.** Settings > Wi-Fi off: "Turn on Wi-Fi to find people nearby." Back on: looking
   again. Note what Control Center's Wi-Fi button (disconnect only) gives.
9. **Rotation.** Leave A open 5 minutes: B stays listed through a token rotation (no flicker).
10. **Duo:** unfold and fold with the list open; the list keeps its people. VoiceOver: "Ana is
    nearby." when someone arrives, "Leo wants to add you." on a live add; Add reads "Add Ana".
11. **On the air** (a third device with a Bonjour browser, or `dns-sd -B _plain-nearby._tcp` on
    a Mac on the same network): only a 22-character random instance name, no TXT record,
    changing every 4 minutes. Note the host name it resolves to (`dns-sd -L`).
12. **Battery:** 10 minutes open costs no more than ~1 % on the Duo (Settings > Battery).
