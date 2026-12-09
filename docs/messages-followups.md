# Messages: known gaps and follow-ups

Things Messages ships without on purpose, each with what unblocks it and exactly what to do
then. Read this before every Messages release; remove an entry only when its fix lands.

## 1. Notification filtering entitlement (waiting on Apple)

- **Status:** requested 2026-12-06, Apple request ID **N86APMPNY9**, for the TestFlight/App Store
  app's notification extension `dev.abrahamgonzalez.plainbrowser.notifications` (registered that
  day; App Store Connect app 6839659861). Apple answers by email.
- **Owner's decision (2026-12-06):** ship Messages without it, with the caveat below, and patch it
  in when Apple grants it.
- **The caveat users live with until then:** a notification already on the other person's phone
  stays there. An unsend doesn't remove it, an edit doesn't change it, a mute doesn't hide what
  already arrived, and reading on one device doesn't clear the others until Plain opens there.
- **When granted:** follow the checklist in `docs/research/messages-notifications.md` §13, "When
  the filtering entitlement arrives (N86APMPNY9): checklist": what to switch on (the prod
  extension's entitlements file, `filtering: true` at registration), which paths change (clears,
  unsend, the generic row, reaction removals and reactions to others' messages, the reaction
  quote's fallback), what to test, and the docs to update. It gates the 1.0.0 build. Delete this
  entry once it lands.

## 2. Smaller known limits

- **Email code wrong guesses:** five wrong guesses from anyone end the code the owner holds; they
  must ask for a new one. Closing it needs a per-start secret sent back by the app (fix-prod-server
  report).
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
- **Group photos past 30 days with nobody around:** a phone that misses the picture after the
  server deleted its last copy shows it once any member who holds it is online (it asks, they
  send it again). A group whose only other member is that phone loses the photo. Closing it
  means keeping group photos in the account's own sealed data.
- **Group photo and name, left open by the last review (2026-12-09):** (a) a word that won at an
  order only through a false `of` is not in the history log, so a restored phone can show the
  honest word of that order until a repeat comes; (b) a friend's new phone gets a group's name
  only from an admin (as before this lane) or its own account's phones, there is no ask for
  the name; (c) an add that waited for its actor's key (a held commit) sends no photo or name
  when it is applied: the people added ask; (d) Info keeps "The photo changes once it's sent."
  after the photo landed, until Info is opened again.
- **Group photo, minors left by the lead's narrowed review (2026-12-09):** a ref's `expires_at`
  is not bounded from below, so a member can make phones upload fresh copies early; each photo
  word starts its own fetch task with no cap; a change still on its way when the chat is
  deleted can leave its picture's file for up to a minute (the sweep's grace); the App Group
  copy made for a photo that stopped being wanted mid-fetch is covered by code, not by a test.
- **A group this account was removed from shows no photo** (it showed the last one until
  2026-12-09): the phone drops the photo with its key when it learns it is out.
- **A deleted group that comes back has no name until it is told:** the name leaves the disk
  with the chat; the phone asks, and up to three members answer with the name and the photo.
  With all of them offline it shows the members' names meanwhile.
- **A group with no photo is asked about 3 times by each phone:** a phone can't tell "no photo
  yet" from "I missed it", so each phone asks such a group up to 3 times, ever (after a history
  read or a connect check), and nobody answers. Small, once.
- **A removed member's change is refused by the membership check, tested at the core only:** the
  engine harness's server refuses a removed member's post before any member sees it, so no
  engine test injects a signed photo or name from a removed member at a later `seq`
  (`SealOpenTests.groupMetaNamesItsOwnCommitAndNeedsAMember` covers the verdict).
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
