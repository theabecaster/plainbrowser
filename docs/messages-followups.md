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
  group photo, and keeps the name it had when a member who is no admin renames the group. It also
  does not send the photo to people it adds: they get it from whoever set it, or from an admin on
  a current build at their next connect check.
- **Group photo still on its way:** after 20 s Info says "The photo changes once it's sent." and
  frees the menu, so a second change can be queued behind the first; the line is lost when Info
  closes (Codex round 3, minor). Closing it means keeping the change's state per group until
  the outbox settles it.
- **Group photo from a word only a repeat brought:** such a phone never passes the photo on, so
  a group where nobody who saw the change is left shows a new member none until the next change.
- **Group photos past 30 days with nobody around:** a phone restored after the server deleted the
  photo's last copy shows it once an admin or whoever set it comes online (they send it again). A
  group whose only keeper is that restored phone loses the photo. Closing it means keeping group
  photos in the account's own sealed data.
- **A removed member's change is refused by the membership check, tested at the core only:** the
  engine harness's server refuses a removed member's post before any member sees it, so no
  engine test injects a signed photo or name from a removed member at a later `seq`
  (`SealOpenTests.groupMetaNamesItsOwnCommitAndNeedsAMember` covers the verdict).
- **A member with a changed app can show a just-added person a wrong group photo:** a phone
  with no word about the photo takes the first repeat any member sends (it cannot check which
  change a repeat repeats). The others are not affected, and the next change ends it. Closing
  it needs the change itself to travel, signed, to people added later.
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
