# Messages: known gaps and follow-ups

Things Messages ships without on purpose, each with what unblocks it and exactly what to do
then. Read this before every Messages release; remove an entry only when its fix lands.

## 1. Notification filtering entitlement (refused by Apple)

- **Status:** Apple refused `com.apple.developer.usernotifications.filtering` for the notification
  extension of the App Store app. Messages ships without it.
- **The caveat users live with:** a notification already on the other person's phone stays there.
  An unsend doesn't remove it, an edit doesn't change it, a mute doesn't hide what already
  arrived, and reading on one device doesn't clear the others until Plain opens there.
- **To check, without the entitlement (not started):** a later push with the first one's
  `apns-collapse-id` replaces the notification on screen. An edit could then show the new words and
  an unsend "Message unsent", both passive and silent. Check what it tells the server, the
  reading-elsewhere case and the push budget before building it.

### If Apple ever grants it

Switch it on:

1. The App ID of the notification extension shows the entitlement; make its profiles again.
2. Split `PlainNotifications/PlainNotifications.entitlements` into a production and a development
   file, picked by `PLAIN_BUNDLE_SUFFIX` in `project.yml`. Only the production one has the entitlement.
3. `registerPushToken` (`MessagesEngine+Account.swift`) sends `filtering: false` today. Read the grant
   from an Info.plist key of the build, and add it to `pushKey` (`MessagesEngine+Delivery.swift`), so
   devices that updated register again.
4. The server needs nothing: it already sends the kinds `c` and `x` only to devices registered with
   `push_filtering` (`server/internal/devices/push.go`).

What then changes:

- Read elsewhere clears the chat's rows (`NotificationDecision.clear`).
- An unsend removes the row, or builds it again without that message (`NotificationComposer.rebuilt`).
- A push that cannot be opened because its sender is blocked, its chat is gone or the account is
  signed out shows nothing. A failed fetch, locked keys and a timeout keep "New message".
- A removed reaction, and a reaction to somebody else's message, show nothing.
- A push already on its way to a chat that was just muted may show nothing.
- A friend request answered elsewhere can clear its row. That needs a new server job.
- **Countdowns:** the server can send the reminder at zero and the extension can drop it when it is not
  wanted. That closes the double reminder (`docs/research/chat-timer-plan.md`) and costs the ring on a
  phone without network.

Test: a clear removes the rows and fixes the badge; a device with `filtering: false` gets no clear; an
unsend of the latest message, an earlier one and a mention; a push that cannot be opened shows nothing;
a timeout still says "New message". Turn the matching cases round in `NotificationsTests`,
`ReactionNotificationTests` and `push_flow_test.go`, then update the notification rules in the docs.

## 2. Smaller known limits

- **Email code wrong guesses:** five wrong guesses from anyone end the code the owner holds; they
  must ask for a new one. Closing it needs a per-start secret sent back by the app.
- **Sign-up caps:** 500 new accounts a day, 5,000 in total. Email sign-ups stay bounded by the 90 sign-in emails a day (`PLAIN_MAIL_DAILY_BUDGET`,
  Resend's free tier); passkey and Apple sign-ups are not. Budgets sized for 200 accounts that may
  need to rise with the cap: the 8 GiB history cap (1.6 MiB an account at 5,000), the database
  volume (`PLAIN_DB_VOLUME_BYTES`) and the report-storage worst case.
- **Card pictures past 30 days:** link card images aren't kept past the server's 30-day
  attachment life (messages-account-data.md §5).
- **Pin limit:** reaching the pin limit says nothing.
- **Group photos and older builds:** a phone on a build before group photos shows no
  group photo, and keeps the name it had when a member who is no admin renames the group. It
  does not send the photo to people it adds: they get it from whoever changed it last, or by
  asking. When it says the group's name again it sends no `of`, so it can put back a name a
  member had just changed (its own name stands as the newest on every phone).
- **Group photo still on its way:** after 20 s Info says "The photo changes once it's sent." and
  frees the menu, so a second change can be queued behind the first.
- **No group photo or name for up to about three weeks after a restore:** nothing asks for
  them. A phone whose stored ref was gone when it came
  (a restore after the server deleted the copy, a deleted chat that came back) shows no photo,
  and a group name it only ever had from a repeat is not in its history log, until someone
  changes them, adds a member from a phone that holds them, or a member's phone sends its
  fresh copy of the photo (each phone on a day between the 16th and the 23rd after the last
  upload). The account's own other phone sends both at once when it is online.
- **A removed member's change is refused by the membership check, tested at the core only:** the
  engine harness's server refuses a removed member's post before any member sees it, so no
  engine test injects a signed photo or name from a removed member at a later `seq`
  (`SealOpenTests.groupMetaNamesItsOwnCommitAndNeedsAMember` covers the verdict).
- **Group photo and name, known gaps:** (a) a word that won at an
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
  "removed" when you left.
- **Second bubble for copies:** a message resent to someone after they accepted shows as a second
  bubble on the sender's other devices, and reactions or replies to the copy don't link back.

## 3. Keyboard and Return key

- **Hardware keyboard Return** in the Site Comments composer (Return posts, Shift-Return makes a
  new line) is unverified: the simulator never delivers a hardware key to a text view. Check it on
  an iPad or the Duo with a keyboard in the device pass. The chat composer's key commands have unit
  coverage (`FeatureUITests/ComposerReturnKeyTests`, which calls the `UIKeyCommand`
  handlers directly); a real hardware key in the chat composer is still for the device pass too.
- **Report note on iPhone mini:** the fix is unconfirmed there; the test's search keyboard stayed up
  over the report.
- **Not Now on small phones, AX3 and landscape code steps** is one scroll away, sometimes peeking
  over the keys. Accepted.
- **Duo inner landscape, code step with an error:** "Messages" is cut at the top of the words
  column. The heading step-aside isn't wired into the two-column layout yet.
