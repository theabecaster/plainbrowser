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
- **When granted:**
  1. Add `com.apple.developer.usernotifications.filtering` to `PlainNotifications`' entitlements
     for the prod build only (Plain Dev keeps signing without it; check the App ID shows it).
  2. In the extension, return empty content for the cases the request named: unsend (and remove
     the earlier row), edit or reaction to a shown message, blocked sender, muted conversation,
     read on another device (clear the read rows). See
     `docs/research/messages-notifications.md` §1 ("Suppressing a push") and §4.
  3. Server: the pushes for those cases must be `alert` type with `mutable-content: 1`.
  4. Device proof on the Duo: unsend from a second account removes the row; mute hides the next
     push; reading on one device clears the other.
  5. Delete this entry.

## 2. Smaller known limits

- **Email code wrong guesses:** five wrong guesses from anyone end the code the owner holds; they
  must ask for a new one. Closing it needs a per-start secret sent back by the app (fix-prod-server
  report).
- **Profile photo to friends:** stored with the account but not sent; the picker is hidden
  (`FixedChoices.profilePhotoToFriends`) until it is built (M26).
- **Card pictures past 30 days:** link card images aren't kept past the server's 30-day
  attachment life (messages-account-data.md §5).
- **Pin limit:** reaching the pin limit says nothing.
- **"Removed" vs "left":** when several membership changes apply at once, a read-only chat can say
  "removed" when you left (fix-delivery report).
- **Second bubble for copies:** a message resent to someone after they accepted shows as a second
  bubble on the sender's other devices, and reactions or replies to the copy don't link back.

## 4. Keyboard and Return key: left from fix-keyboard-layouts (2026-12-06)

- **Hardware keyboard Return** in the chat and Site Comments composers (Return sends, Shift-Return
  makes a new line) is unverified: the simulator never delivers a hardware key to a text view. Check
  it on an iPad or the Duo with a keyboard in the device pass.
- **Report note on iPhone mini:** the fix is unconfirmed there; the test's search keyboard stayed up
  over the report.
- **Not Now on small phones, AX3 and landscape code steps** is one scroll away, sometimes peeking
  over the keys. Accepted by the design round.
- **Duo inner landscape, code step with an error:** "Messages" is cut at the top of the words
  column. The heading step-aside isn't wired into the two-column layout yet.
