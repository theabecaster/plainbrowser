# People Nearby (2026-12-06)

The owner: "some way to use BLE… so people can add each other when they're at close range…
seamless… on the Passport screen… not too pushy." The Passport gets one row, People Nearby, that
opens in place into the people around you who have it open too, each with Add.

## Research

- **Apple's options.** *MultipeerConnectivity* finds peers and opens sessions over Bluetooth and
  Wi-Fi, but its discovery info is plaintext and it needs the Local Network prompt and Bonjour
  service keys; more machinery than "who is here". *Nearby Interaction* gives distance and
  direction over UWB, but needs a session token exchanged first over some other channel, UWB
  hardware on both phones, and its own prompt: a later polish on top, not a way to find people.
  *CoreBluetooth* LE advertising and scanning is the simplest thing that works on every iPhone and
  iPad Plain supports, needs one prompt, and is what Android can speak later. **Chosen: CoreBluetooth.**
- **What iOS allows.** A foreground peripheral may advertise only service UUIDs and a local name
  (no service or manufacturer data); the name goes in the scan response, which a scanning iPhone
  in front reads. In the background iOS strips the name and moves UUIDs to an overflow area, so
  People Nearby is foreground-only by design. Scanning with duplicates allowed costs battery,
  so the scan is duty-cycled; advertising alone is cheap.
- **Breaker** (the owner's own BLE push-to-talk app, read 2026-12-06): one 128-bit service UUID in
  a legacy advertisement and nothing that names a person; identity travels over GATT; CoreBluetooth
  confined to one serial queue; `ShowPowerAlertKey: false`; a scan duty cycle (continuous when
  alone, on/off once linked); RSSI floors for candidates; no background mode ("an active visible
  session only"); fresh per-trip keys kept in memory. Android interop there is GATT
  read/notify with an MTU check, because Android can't set an arbitrary advertised name. Plain
  reuses the ideas, not code: one serial queue, no alerts, an anonymous advertisement, a GATT
  read fallback for a name that did not arrive, a duty cycle, an RSSI floor, no background mode.
- **Android later.** An Android phone can't advertise a chosen local name, but it can serve the
  same GATT characteristic (the iOS scanner already falls back to reading it) or put the token in
  service data, which an iOS scanner reads. The token, the server and the card don't change.

## Design

- **Broadcast:** a random 16-byte token, as 22 base64url characters in the local name, beside
  Plain's service UUID, and readable from one GATT characteristic. Never a handle or account id.
  Apple caps a foreground advertisement at 28 bytes plus a little scan-response room for the name,
  so the name may arrive cut: a scanner uses it only when it is a whole token, else reads the
  characteristic (at most 2 reads at once, each peer at most every 30 s, 5 s timeout). A new token
  every 4 minutes while open; a token that could not be replaced (offline) leaves the radio at
  9 minutes, inside the server's 10.
- **Replay:** what the server said a token names is trusted 5 minutes, then asked again, so a
  recorded token replayed later can't keep someone listed past the server's own answer.
- **Server (wire §8A):** before advertising, the phone publishes `id = SHA-256("plain.nearby.id.v1\0"
  ‖ token)` with a card sealed by ChaCha20-Poly1305 under `SHA-256("plain.nearby.card.v1\0" ‖ token)`
  (name, handle, key fingerprint). A heard token resolves only for a signed-in caller that is on
  the view itself (mutual presence), never across a block, rate limited, and only for 10 minutes.
- **Why this design.** Swapping cards over GATT alone would keep the server out, but anyone with
  a BLE tool could read every card in range, and nothing could enforce sign-in, blocks or limits.
  Server tokens alone would show the server the name. The hybrid gives the server only what it
  must have (which account holds a token now) and keeps the name between the two phones: the
  server can't open a card, and the radio carries nothing that names anyone. The cost is that
  the server sees who resolved whom; it stores no resolution and logs none.
- **Integrity.** The card's handle must match the server's answer, and Add checks the key the
  server returns against the fingerprint from the person's own phone (a mismatch opens the found
  card, which says so). Nearby is never "verified": a radio relay is possible, unlike a QR scan.
- **When it runs:** only while the drop-down is open, the Passport's home is on screen and Plain
  is in front. Closing stops the radio and ends that one token at the server (`DELETE /v1/nearby/{id}`). Scanning is continuous
  for 20 s, then 4 s on and 4 s off. Phones weaker than −82 dBm are left out; someone not heard
  for 30 s leaves the list.
- **Permission:** iOS is asked only after the row's one-line explanation and Continue. A no shows
  one line and Open Settings; Bluetooth off shows one line. Nothing nags.

## Device test plan (the lead, the owner's Duo plus a second iPhone)

Both phones on Plain Dev from this branch, signed in to two accounts that are not friends.

1. Phone A: Passport, tap People Nearby. The explanation shows; Continue; iOS asks; Allow. The
   row says "Looking for people nearby…". Phone B (not open): A shows nobody after 30 s.
2. Phone B opens People Nearby. Within ~5 s each shows the other with name and handle. Add on A
   opens the conversation with B; send "hi"; B gets the request.
3. Walk B away (another room, ~15 m): B leaves A's list within ~30 s, and returns when back.
4. B closes the drop-down (or the Passport, or goes to the Home Screen): B leaves A's list within
   ~30 s, and A never shows B again until B reopens it.
5. B blocks A in Messages; both reopen People Nearby: neither shows the other.
6. A: Settings > Plain > Bluetooth off, reopen: "Bluetooth is off for Plain." with Open Settings.
   Control Center Bluetooth off: "Turn on Bluetooth to see people nearby." Back on: looking again.
7. Leave A open 5 minutes: B stays listed through a token rotation (no flicker of the row).
8. Duo: unfold and fold with the list open; the list keeps its people. VoiceOver: "Ana is nearby."
   is spoken when someone arrives; Add reads "Add Ana".
9. With a BLE scanner app (nRF Connect) on a third phone: the advertisement shows only the
   service UUID and a 22-character random name that changes every 4 minutes.
10. Battery: 10 minutes open costs no more than ~1 % on the Duo (Settings > Battery).
