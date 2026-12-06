# People Nearby (2026-12-06)

The owner: "some way to use BLE… so people can add each other when they're at close range…
seamless… on the Passport screen… not too pushy." The Passport gets one row, People Nearby, that
opens in place into the people around you who have it open too, each with Add.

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

## Device test plan (the lead, the owner's Duo plus a second iPhone)

Both phones on Plain Dev from this branch, signed in to two accounts that are not friends. Run it
once on one Wi-Fi network, and steps 2 and 3 once more with the two phones on different networks
(one on cellular with Wi-Fi on), which leaves only peer-to-peer Wi-Fi.

1. Phone A: Passport, tap People Nearby. The explanation shows; Continue; iOS asks for Local
   Network with Plain's string; Allow. The row says "Looking for people nearby…". Phone B (not
   open): A shows nobody after 30 s. Page scripts: a page still darkens (Dark Pages) and
   Reader still opens, and Console shows no "prohibited usage string" line for Plain.
2. Phone B opens People Nearby. Within ~5 s each shows the other with name and handle. Add on A
   opens the conversation with B; send "hi"; B gets the request.
3. Walk B away until peer-to-peer Wi-Fi drops (different networks: another floor, ~30 m+): B
   leaves A's list within ~30 s, and returns when back. On one shared network B stays listed;
   that is expected.
4. B closes the drop-down (or the Passport, or goes to the Home Screen): B leaves A's list within
   ~30 s, and A never shows B again until B reopens it.
5. B blocks A in Messages; both reopen People Nearby: neither shows the other.
6. A: Settings > Plain > Local Network off, come back: "Local Network is off for Plain." with Open
   Settings. Settings > Wi-Fi off: "Turn on Wi-Fi to find people nearby." Back on: looking again.
   Note which line Control Center's Wi-Fi button (disconnect only) gives, and whether peers still
   show over peer-to-peer Wi-Fi.
7. Leave A open 5 minutes: B stays listed through a token rotation (no flicker of the row).
8. Duo: unfold and fold with the list open; the list keeps its people. VoiceOver: "Ana is nearby."
   is spoken when someone arrives; Add reads "Add Ana".
9. With a Bonjour browser app (Discovery, or `dns-sd -B _plain-nearby._tcp` on a Mac on the same
   network) on a third device: only a 22-character random instance name shows, no TXT record, and
   it changes every 4 minutes. Note the host name the service resolves to (`dns-sd -L`): it is
   the phone's own Bonjour host name, which iOS already publishes; record what it is.
10. Battery: 10 minutes open costs no more than ~1 % on the Duo (Settings > Battery).
