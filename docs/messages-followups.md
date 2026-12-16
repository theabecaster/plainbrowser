# Messages: known gaps and follow-ups

Things Messages ships without on purpose, each with what unblocks it and exactly what to do
then. Read this before every Messages release; remove an entry only when its fix lands.

## 1. Notification filtering entitlement (refused by Apple)

- **Status:** refused by Apple (owner, 2026-12-16). Requested 2026-12-06, Apple request ID **N86APMPNY9**, for the TestFlight/App Store
  app's notification extension `dev.abrahamgonzalez.plainbrowser.notifications` (registered that
  day; App Store Connect app 6839659861).
- **Owner's decision (2026-12-06, 2026-12-09):** ship Messages and 1.0 without it, with the caveat
  below.
- **The caveat users live with:** a notification already on the other person's phone
  stays there. An unsend doesn't remove it, an edit doesn't change it, a mute doesn't hide what
  already arrived, and reading on one device doesn't clear the others until Plain opens there.
- **To check, without the entitlement (not started):** a later push with the first one's
  `apns-collapse-id` replaces the notification on screen. An edit could then show the new words and
  an unsend "Message unsent", both passive and silent. Check what it tells the server, the
  reading-elsewhere case and the push budget before building it.
- **If a new request is ever granted:** follow the checklist in `docs/research/messages-notifications.md` §13, "When
  the filtering entitlement arrives (N86APMPNY9): checklist": what to switch on (the prod
  extension's entitlements file, `filtering: true` at registration), which paths change (clears,
  unsend, the generic row, reaction removals and reactions to others' messages, the reaction
  quote's fallback), what to test, and the docs to update.

## 2. Smaller known limits

- **Email code wrong guesses:** five wrong guesses from anyone end the code the owner holds; they
  must ask for a new one. Closing it needs a per-start secret sent back by the app (fix-prod-server
  report).
- **Sign-up caps raised for launch (2026-12-09):** 500 new accounts a day, 5,000 in total (was 50 and
  200). Email sign-ups stay bounded by the 90 sign-in emails a day (`PLAIN_MAIL_DAILY_BUDGET`,
  Resend's free tier); passkey and Apple sign-ups are not. Budgets sized for 200 accounts that may
  need to rise with the cap: the 8 GiB history cap (1.6 MiB an account at 5,000), the database
  volume (`PLAIN_DB_VOLUME_BYTES`) and the report-storage worst case (decisions, same date).
- **Card pictures past 30 days:** link card images aren't kept past the server's 30-day
  attachment life (messages-account-data.md §5).
- **Pin limit:** reaching the pin limit says nothing.
- **Group photos and older builds:** a phone on a build before group photos (2026-12-09) shows no
  group photo, and keeps the name it had when a member who is no admin renames the group. It
  does not send the photo to people it adds: they get it from whoever changed it last, or by
  asking. When it says the group's name again it sends no `of`, so it can put back a name a
  member had just changed (its own name stands as the newest on every phone).
- **Group photo still on its way:** after 20 s Info says "The photo changes once it's sent." and
  frees the menu, so a second change can be queued behind the first.
- **No group photo or name for up to about three weeks after a restore:** nothing asks for
  them (asks were removed, lead 2026-12-09). A phone whose stored ref was gone when it came
  (a restore after the server deleted the copy, a deleted chat that came back) shows no photo,
  and a group name it only ever had from a repeat is not in its history log, until someone
  changes them, adds a member from a phone that holds them, or a member's phone sends its
  fresh copy of the photo (each phone on a day between the 16th and the 23rd after the last
  upload). The account's own other phone sends both at once when it is online.
- **A removed member's change is refused by the membership check, tested at the core only:** the
  engine harness's server refuses a removed member's post before any member sees it, so no
  engine test injects a signed photo or name from a removed member at a later `seq`
  (`SealOpenTests.groupMetaNamesItsOwnCommitAndNeedsAMember` covers the verdict).
- **Group photo and name, left open by the reviews (2026-12-09):** (a) a word that won at an
  order only through a false `of` is not in the history log, so a restored phone can show the
  honest word of that order until a repeat comes; (b) an add that waited for its actor's key
  (a held commit) sends no photo or name when it is applied; (c) Info keeps "The photo changes
  once it's sent." after the photo landed, until Info is opened again; (d) a ref's `expires_at`
  is not bounded from below, so a member can make phones upload fresh copies early; (e) each
  photo word starts its own fetch task with no cap; (f) envelopes and history records that
  wait, opened, for a key or a commit (`held_envelope`, `history_inbox`, `history_wait`) are
  not cleared with a group: a `group_meta` among them can hold a name or a photo's key until
  it drains (and is then ignored) or expires; clearing them lost ordinary messages; (g) two phones of
  one account that use the same client id for two different sends make one line for both, so
  the second record is not forgotten with the chat (it takes a broken or changed sender on
  the user's own account); (h) a new ref for the picture held takes the place of a fetch under
  way: either order has a case where a member with a bad ref delays the picture, and that
  member can change the photo anyway; (i) a group this account was removed from shows no
  photo or name (it showed the last ones before): the phone drops them when it learns it is out.
- **A member with a changed app can change a group's photo or name without a line:** a repeat's
  `of` can't be checked, so one sent with `of` at its own `seq` is the newest word on every
  phone, with no line saying who (protocol §9, "Known limit"). Any member may change them
  anyway; the line is what is missing. Closing it needs the change itself to travel, signed,
  with every repeat.
- **No photo at group creation:** New Group asks for people and a name; the photo is set in Info.
- **A group photo can't be reported as a picture:** Report on the chat reports the group and the
  messages chosen; reports carry no profile or group photos (they carry message envelopes).
- **"Removed" vs "left":** when several membership changes apply at once, a read-only chat can say
  "removed" when you left (fix-delivery report).
- **Second bubble for copies:** a message resent to someone after they accepted shows as a second
  bubble on the sender's other devices, and reactions or replies to the copy don't link back.

## 4. Keyboard and Return key: left from fix-keyboard-layouts (2026-12-06)

- **Hardware keyboard Return** in the Site Comments composer (Return posts, Shift-Return makes a
  new line) is unverified: the simulator never delivers a hardware key to a text view. Check it on
  an iPad or the Duo with a keyboard in the device pass. The chat composer's key commands have unit
  coverage (`FeatureUITests/ComposerReturnKeyTests`, 40ef1a3f, which calls the `UIKeyCommand`
  handlers directly); a real hardware key in the chat composer is still for the device pass too.
- **Report note on iPhone mini:** the fix is unconfirmed there; the test's search keyboard stayed up
  over the report.
- **Not Now on small phones, AX3 and landscape code steps** is one scroll away, sometimes peeking
  over the keys. Accepted by the design round.
- **Duo inner landscape, code step with an error:** "Messages" is cut at the top of the words
  column. The heading step-aside isn't wired into the two-column layout yet.
