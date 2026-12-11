# Plain Messages: review report

**Status (2026-12-09): historical.** The verdict below was true on 2026-12-05. The fix lanes of
2026-12-05 and 12-06 (`docs/decisions.md`) worked through it, round 2
(`messages-review-2026-12-06.md`) re-checked it, and the owner approved the Messages TestFlight
release on 2026-12-06. For any single finding, check `docs/decisions.md`.

## 1. Verdict

Messages is not ready for TestFlight. The encryption core and the server code are carefully built and passed review. Three things fail around them:
- **No production server.** TestFlight builds point to a production server that does not exist yet, so Messages cannot connect at all.
- **Setup and identity changes break.** A phone without the account key (master key synced through iCloud) can never finish setup. When a friend accepts someone's key change, that friend is cut off again without warning after their next relaunch.
- **Data stays on one phone.** Most account data lives only on the phone, so signing out, reinstalling or adding a second phone loses it.

After removing duplicates across the seven audits there are 4 blockers, 35 majors and about 40 minors. Work packages 1 to 3 below are the minimum before TestFlight. Package 4 is also needed for App Store review.

## 2. Blockers and majors

Paths that start with a module name (`Messages/`, `MessagesCore/`, `FeatureUI/`, `ShellUI/`, `BrowserCore/`) are under `Packages/PlainKit/Sources/`. Paths that start with `internal/` are under `server/`.

### Blockers

| # | What breaks for the user | Where | Fix |
|---|---|---|---|
| B1 | The release build cannot reach Messages at all. The production Railway project is empty, and `api.plainbrowser.com` does not answer. Only Plain Dev works. | Railway `plainbrowser-prod` (0 services); `BrowserCore/FixedChoices+MessagesEngine.swift:18` | Create the production service, Postgres with backups (PITR) and a storage bucket. Set the domains and every production variable with fresh keys. Set Apple's notification URL. |
| B2 | Every page on `plainbrowser.com` except `/` is a 404. That covers invite links, `/get`, `/support`, the passkey file, the logo in sign-in emails and `/@handle`. A friend who taps an invite sees an error page. | live apex; `internal/web/web.go:243-300`; `internal/app/routes.go:117-137` | The Cloudflare Worker keeps only `/` and `/a/*` and passes every other path to Railway, keeping the Host. Add the domain to the production service. |
| B3 | A new or reset phone without the account key never finishes setup. It stays on "setting up" with no error. In the sync-delay case it can also overwrite the real key on the old phone. When the key replacement does succeed, the first phone is signed out without asking and every friend gets "identity changed". | `Messages/Engine/MessagesEngine+Account.swift:338-358`; `internal/devices/devices.go:337-350`; `internal/auth/apple.go:406`, `email.go:455`; `MessagesEngine.swift:266-273` | When the server asks for a fresh sign-in, run it and retry. Write the new key to iCloud only after the server accepts it. First wait for the iCloud key, then ask the user before replacing. Add a live test that does not use the dev route. **Closed (fix-accounts, 2026-12-05).** |
| B4 | After a friend taps Accept on someone's key change, the change reverts on the friend's next relaunch. Messages in both directions are dropped without a notice, and no banner shows. | `Messages/Engine/MessagesEngine+Trust.swift:56-82`; `MessagesCore/Trust.swift:263-274` | Rebuild the trust pin (friend's remembered key) from the saved accepted state, not by replaying history. Add an engine test: replace the key, accept, relaunch, then send and receive. |

B3 feeds B4: every forced key replacement sets up B4 for every friend.

### Majors: messages lost or not delivered, with no notice

| # | What breaks | Where | Fix |
|---|---|---|---|
| M1 | After Accept, messages held during a friend's key change never appear. In active groups they are deleted. | `MessagesEngine+Trust.swift:168-175`; `MessagesEngine+Receive.swift:636-656` | Call `recheckHeld` in `acceptCandidate`, and check each held message at its own stored position. |
| M2 | A group change from a friend's new device is skipped, so later group messages are lost. A hostile server could also use a revoked key to add a reader. | `MessagesEngine+Receive.swift:346-376`; `MessagesCore/Trust.swift:458-465` | Queue rows use only `commitActorKey`. When no key is found, the row waits; it is not consumed. |
| M3 | When a recipient is left out of a send, the sender still sees "Sent". "Not delivered to Ana" never shows. | `MessagesEngine+Outbox.swift:194-215,360-363`; `MessagesEngine+Read.swift:20-26` | Save the left-out recipients with the message, show "Not delivered to <name>", and resend after Accept. |
| M4 | A shared `http://` link reaches nobody. The sender sees Sent. | `PlainShare/SharedInput.swift:14,25`; `FeatureUI/Messages/MessagesSheets.swift:397-401`; `MessagesEngine+Actions.swift:216-220` | Send a non-https link as text, and drop the card for http pages. **Fixed (fix-delivery).** |
| M5 | An inline reply from a notification never sends when Plain was closed. It waits until the next open. | `Plain/AppMessages.swift:51`; `MessagesEngine+Receive.swift:12-21`; `MessagesEngine.swift:266-276` | Start the send queue when a reply arrives, under a background task. **Fixed (fix-delivery).** |
| M6 | A short network blip while loading a new chat or request drops it for good. | `MessagesEngine+Trust.swift:185-188`; `MessagesEngine+Receive.swift:382-402` | Make the row wait and retry; do not drop it. |
| M7 | Text over 4000 characters is cut without a warning. | `MessagesEngine+Actions.swift:196-197`; `FeatureUI/Messages/ChatComposerView.swift:131-133` | Show a counter near the limit and turn off Send past it. **Fixed (fix-delivery).** |
| M8 | On the Duo, folding after an edit puts the old draft back over the new one. | `ShellUI/Messages/BrowserViewController+Messages.swift:275-282`; `ConversationViewController.swift:124,507-511` | Reload the composer from the saved draft when the conversation opens. **Fixed (fix-delivery).** |

### Majors: account and device lifecycle

| # | What breaks | Where | Fix |
|---|---|---|---|
| M9 | Updating from an older Messages build wipes device keys. Testers are signed out, and undelivered messages are lost. | `Messages/FreshInstallSecrets.swift:28-37` | An existing session file or store means this is an update, not a fresh install. Mark it without wiping. **Closed (fix-accounts, 2026-12-05).** |
| M10 | On "Sign in again", choosing the other sign-in method creates a new account and erases the old history without asking. | `FeatureUI/Passport/PassportFlow.swift:221`; `MessagesEngine+Account.swift:33-38,197`; `internal/auth/email.go:440-473` | Offer the original method first and do not create accounts there. Ask before erasing. **Closed (fix-accounts, 2026-12-05).** |
| M11 | Message history belongs to the phone, not the account. Sign out, reinstall or a new phone loses it for good. This is the documented v1 limit. | `MessagesEngine+Account.swift:561-571`; `internal/devices/devices.go:553-583`; `docs/messages-protocol.md:213-217` | Owner decision: build an end-to-end encrypted history backup, or at least warn plainly at Sign Out. |
| M12 | Dead device entries pile up. At the cap, a real second phone can be signed out. | `MessagesEngine+Account.swift:287,321-328,572`; `MessagesCore/Trust.swift:519-527` | Remove dormant entries when a device signs up. Build the "remove this device" step for sign-out. Evict only dormant devices. **Closed (fix-accounts, 2026-12-05).** |
| M13 | A lost response during prekey upload (keys friends encrypt with) breaks key refresh for up to 35 days. It also leaves private keys that are never deleted. | `MessagesEngine+Account.swift:309-313,382-383,498-513`; `internal/devices/devices.go:616-634` | Record the keys as pending before upload, retry the same keys, and remove orphaned keys. **Closed (fix-accounts, 2026-12-05).** |
| M14 | Delete Account leaves decrypted history on the user's other signed-in phone. | `internal/devices/devices.go:779-786`; `MessagesEngine.swift:279-292` | Give a deleted account a distinct server answer, and erase all local data on it. **Closed (fix-accounts, 2026-12-05).** |
| M15 | Signing out while offline leaves the server pushing notifications to that phone for up to 90 days. | `MessagesEngine+Account.swift:537-544` | Keep a "signing out" marker and retry until the server confirms. Remove the push token first. **Closed (fix-accounts, 2026-12-05).** |
### Majors: privacy and safety

| # | What breaks | Where | Fix |
|---|---|---|---|
| M16 | A banned user sees one line, with no Sign Out and no Delete Account. This is an App Store 5.1.1(v) risk. The appeal link is a 404 and always points to the production host. | `PassportFlow.swift:224-225`; `PassportSignInForm.swift:80-86`; `FeatureUI/MessagesSafety/MessagesSafety.swift:18,168`; `BrowserCore/FixedChoices+MessagesSafety.swift:32` | Show the existing ban notice with working Sign Out and Delete Account. Take the support URL from the build's host. **Closed (fix-safety).** |
| M17 | Requests have no Block or Report. A harasser can resend after Delete without limit, and the only block path is to Accept first. Group invites look like private chats. This is an App Store 1.2 risk. | `FeatureUI/Passport/PassportView.swift:597-640`; `internal/devices/delivery.go:96-111` | Add Block and Report to each request without accepting it. Word group invites as "Ana added you to …". **Closed (fix-safety).** |
| M18 | Turning Read Receipts off does not stick: it is back on after a reinstall or on a new phone. "You won't see theirs" is not enforced either. | `Messages/Engine/MessagesSchema.swift:15`; `MessagesEngine+Actions.swift:670-687`; `MessagesEngine+Apply.swift:276,299-300` | Store the setting with the account, and keep it off until restored. Hide others' Read while it is off. Drop receipts already waiting to send. |
| M19 | Deleted accounts' metadata (who talked to whom) is kept forever, because the promised clean-up job does not exist. | `docs/messages-operations.md:53,57,168`; `internal/app/app.go:463-503` | Build the daily `expire_history` job and a test for it. |
| M20 | An attacker can fill the 200-account cap in about 4 days and close sign-up for everyone. | `internal/auth/limits.go:21-22`; `internal/auth/invites.go:104`; `internal/db/migrations/0002_auth.sql:17` | Do not count accounts without a handle, or expire them in hours. Alert near the cap. |
| M21 | Email codes can be abused. Someone can lock a person out, replace a Delete Account code, or flood an inbox. There is no service-wide limit, so Resend's quota can run out and stop email sign-in for everyone. | `internal/auth/email.go:39-42,202-236` | Check the cooldown before counting. Keep sign-in and re-check codes apart. Add daily caps per address and a global send budget. |

### Majors: broken or misleading flows

| # | What breaks | Where | Fix |
|---|---|---|---|
| M22 | Notification taps get lost. On a cold launch the tap opens the Passport, not the chat. While a sheet is open the tap does nothing. | `Messages/Notifications/MessagesNotifications.swift:282-322`; `BrowserViewController+Messages.swift:110-112,196-197` | Hold the open until the account is ready, and close any sheet first. **Fixed (fix-delivery).** |
| M23 | If the push-token upload fails, nothing retries until a cold relaunch, so there are no notifications for days. | `MessagesNotifications.swift:198-206`; `MessagesEngine+Account.swift:520-533` | On failure, clear the "already sent" mark and retry on the next connect. **Fixed (fix-delivery).** |
| M24 | Read state differs between devices and the badge stays wrong. The unread summary is never fetched, and a failed read update is never resent. | `internal/devices/unread.go:66-75`; `MessagesEngine+Receive.swift:40-64,117-118`; `MessagesEngine+Actions.swift:473,500-527`; `MessagesEngine+Apply.swift:403-410` | Fetch `/v1/unread` on connect and on foreground. Resend unsent read positions, and guard the unread counter. **Fixed (fix-delivery).** |
| M25 | Friends' names and group titles never reach a new phone or a new group member. Everyone shows as @handle. | `MessagesEngine+Actions.swift:649,656-667`; `MessagesEngine+Groups.swift:36-46,80-160,172-189` | Send the group name with every add, and resend profiles when a device is added. |
| M26 | The profile photo picker shows, but Save throws the photo away. | `MessagesEngine+Actions.swift:642-647`; `PassportView.swift:672,712` | Build the photo feature, or hide the picker. |
| M27 | Add a Friend and the Requests row open the Passport home, not the screen they name. | `BrowserViewController+Messages.swift:742-745`; `FeatureUI/Passport/PassportHost.swift:255-257` | Add a route to `PassportHost.present` and open the right screen directly. **Closed (fix-safety).** |
| M28 | Accept and Delete on a request show no progress. A failure is only a vibration, and a second tap can race the first. | `FeatureUI/Passport/PassportHome.swift:194-208`; `PassportView.swift:621-633` | Show a spinner, disable both buttons while one runs, and show one line on failure. **Closed (fix-safety).** |
| M29 | Group joins, leaves and renames never show. A chat you cannot write in gives no reason, including "Can't verify this group." | `ChatComposerView.swift:177-186`; `MessagesEngine+Read.swift:119,254-255` | Add notice rows for these events and a specific read-only reason. |
| M30 | The Notifications row says "On" before iOS has asked for permission. | `FeatureUI/MessagesSafety/PassportEntries.swift:51-57,74,117-125` | Hide the row until permission is asked, or show "Not set up" with a button that asks. **Closed (fix-safety).** |
| M31 | VoiceOver users cannot reply, react, unsend, retry, report or open a link on a message. | `FeatureUI/Messages/ChatMessageCell.swift:272-282,328-339`; `ConversationViewController.swift:651-715` | Add an accessibility action for each, and center the tap point on the bubble. **Closed (fix-safety).** |
| M27 | Add a Friend and the Requests row open the Passport home, not the screen they name. | `BrowserViewController+Messages.swift:742-745`; `FeatureUI/Passport/PassportHost.swift:255-257` | Add a route to `PassportHost.present` and open the right screen directly. |
| M28 | Accept and Delete on a request show no progress. A failure is only a vibration, and a second tap can race the first. | `FeatureUI/Passport/PassportHome.swift:194-208`; `PassportView.swift:621-633` | Show a spinner, disable both buttons while one runs, and show one line on failure. |
| M29 | Group joins, leaves and renames never show. A chat you cannot write in gives no reason, including "Can't verify this group." | `ChatComposerView.swift:177-186`; `MessagesEngine+Read.swift:119,254-255` | Add notice rows for these events and a specific read-only reason. **Fixed (fix-delivery).** |
| M30 | The Notifications row says "On" before iOS has asked for permission. | `FeatureUI/MessagesSafety/PassportEntries.swift:51-57,74,117-125` | Hide the row until permission is asked, or show "Not set up" with a button that asks. |
| M31 | VoiceOver users cannot reply, react, unsend, retry, report or open a link on a message. | `FeatureUI/Messages/ChatMessageCell.swift:272-282,328-339`; `ConversationViewController.swift:651-715` | Add an accessibility action for each, and center the tap point on the bubble. |

### Majors: production operations

| # | What breaks | Where | Fix |
|---|---|---|---|
| M32 | The production server can start "healthy" while Apple sign-in, push, email or per-user rate limits are broken. If `PLAIN_ENV` is missing, it runs in dev mode with the dev routes open. | `internal/config/config.go:124,142,196-245`; `internal/devices/push.go:596-597` | In production, require every needed variable at startup. Make `PLAIN_ENV` required. Add an `apns_off` health code. |
| M33 | A bad deploy or a rollback can take Messages down: the health check passes before database updates (migrations) run. | `internal/app/app.go:118-119`; `internal/db/migrate.go:113-117` | Point Railway at a check that passes only after startup completes. Change the runbook to fix forward. |
| M34 | A full disk or broken backups give no warning. The promised disk and archive checks are missing. | `internal/app/app.go:126-138`; `internal/config/config.go:70,169-175` | Add the `disk` and `archive` health checks. |

## 3. Minors

**Account and sign-in**
- A ban that reaches an open connection shows "Sign in again", and an unban is never noticed (`internal/devices/stream.go:141-142,262-266`; `MessagesEngine+Receive.swift:87-90`). **Closed (fix-accounts).**
- Sign Out, Delete or a second resume during setup can undo the sign-out or wipe history on the next launch (`MessagesEngine+Account.swift:282-303,380-436`). **Closed (fix-accounts).**
- "Update required" is overwritten by later events, so the screen flips back and forth (`MessagesEngine.swift:135-145,300-302`). **Closed (fix-accounts).**
- A late error for an old sign-in can delete the token of a new sign-in (`MessagesEngine.swift:338-350`). **Closed (fix-accounts).**
- The Delete Account retry loses its token if the connection closes first (`MessagesEngine+Account.swift:546-556`). **Closed (fix-accounts).**
- Prekeys refresh only while Plain is open. After 35 days unopened, the phone stops receiving (`MessagesEngine+Receive.swift:23-27`). **Closed (fix-accounts).**
- A "+tag" email address gets around an email ban (`internal/auth/email.go:72-75,116-121`).

**Trust and groups**
- A group rename sent after a membership change is refused by every recipient (`MessagesEngine+Groups.swift:173-190`).
- A device removal learned twice is not saved as settled (`MessagesEngine+Trust.swift:124-137`).
- Passport "verified" is not tied to the exact key that was scanned (`MessagesEngine+Extras.swift:104-139`).
- Device-list changes do not refresh the notification extension's key copy (`MessagesEngine+Receive.swift:256-263`).
- After a server restore, a group send can loop and then fail for everyone (`MessagesEngine+Outbox.swift:138-143`).
- An unsigned server message can erase a conversation's history (`MessagesEngine+Receive.swift:274-287`).

**Account data**
- A deleted conversation stays on other devices and comes back after a reinstall (`MessagesEngine+Actions.swift:615-635`; `MessagesEngine+Apply.swift:302-306`).
- On a new phone, a request you sent but nobody accepted shows that person as a friend (`MessagesEngine+Receive.swift:405-409`).
- Mark Unread is lost on relaunch. Pins stay on one device and survive sign-out. The pin limit fails without a message (`ShellUI/Messages/MessagesService+UI.swift:24-31,195-214`; `ConversationListViewController.swift:454-456`).
- A phone left unused for months can re-block someone the user unblocked elsewhere (`MessagesEngine+Account.swift:443-450`).

**Sending and notifications**
- Muted chats still raise the app badge (`MessagesEngine+Apply.swift:154`; `MessagesService.swift:70-72`).
- A message older than 10 minutes becomes "Not Delivered" on its first failure and does not retry when signal returns (`MessagesEngine+Outbox.swift:217-221`).
- A failed save leaves the bubble on "Sending" forever (`MessagesEngine+Actions.swift:184-186`).
- Unsend does not remove the other person's notification; this needs Apple's filtering entitlement (`MessagesEngine+Account.swift:529`).
- Send in Plain offers groups you left and says "Sent" before anything leaves (`MessagesSheets.swift:425-427,544-553`).
- A rate-limited report says it failed but sends later, and "Also block" is dropped (`MessagesEngine+Extras.swift:310-320`; `FeatureUI/MessagesSafety/ReportModel.swift:146-148`). **Closed (fix-safety).**
- A queued report retries only at app start, not on reconnect (`MessagesEngine+Receive.swift:22-27`). **Closed (fix-safety).**
- Muted chats still raise the app badge (`MessagesEngine+Apply.swift:154`; `MessagesService.swift:70-72`). **Fixed (fix-delivery).**
- A message older than 10 minutes becomes "Not Delivered" on its first failure and does not retry when signal returns (`MessagesEngine+Outbox.swift:217-221`). **Fixed (fix-delivery).**
- A failed save leaves the bubble on "Sending" forever (`MessagesEngine+Actions.swift:184-186`). **Fixed (fix-delivery).**
- Unsend does not remove the other person's notification; this needs Apple's filtering entitlement (`MessagesEngine+Account.swift:529`). **Not built: needs the entitlement (docs/decisions.md, fix-delivery).**
- Send in Plain offers groups you left and says "Sent" before anything leaves (`MessagesSheets.swift:425-427,544-553`). **Fixed (fix-delivery).**
- A rate-limited report says it failed but sends later, and "Also block" is dropped (`MessagesEngine+Extras.swift:310-320`; `FeatureUI/MessagesSafety/ReportModel.swift:146-148`).
- A queued report retries only at app start, not on reconnect (`MessagesEngine+Receive.swift:22-27`).

**Interface**
- A failed edit loses the new text, and replying during an edit hides the draft (`ConversationViewController.swift:472-479,515-521`).
- Site Comments hides a person's comments even when the block failed (`FeatureUI/SiteComments/SiteCommentsModel.swift:841-855`). **Closed (fix-safety).**
- Block is missing from a chat's Info screen (`MessagesSheets.swift:107-120`). **Closed (fix-safety).**
- The connection line never says "unreachable" (`MessagesService+UI.swift:69-72`).
- Add People ignores the 32-person group limit (`MessagesSheets.swift:93,135-140`).
- The group member list goes stale (`MessagesService+UI.swift:85-111`).
- Tapping a quote of an older message says "not available" (`ConversationViewController.swift:697-705`).
- The Send button is a 30 pt target, and large text sizes are not applied until rows rebuild (`ChatComposerView.swift:115-117`; `ConversationListViewController.swift:308-310,563`).
- A group rename is lost on swipe-down (`MessagesSheets.swift:71-75`).
- A failed edit loses the new text, and replying during an edit hides the draft (`ConversationViewController.swift:472-479,515-521`). **Fixed (fix-delivery).**
- Site Comments hides a person's comments even when the block failed (`FeatureUI/SiteComments/SiteCommentsModel.swift:841-855`).
- Block is missing from a chat's Info screen (`MessagesSheets.swift:107-120`).
- The connection line never says "unreachable" (`MessagesService+UI.swift:69-72`). **Fixed (fix-delivery).**
- Add People ignores the 32-person group limit (`MessagesSheets.swift:93,135-140`). **Fixed (fix-delivery).**
- The group member list goes stale (`MessagesService+UI.swift:85-111`). **Fixed (fix-delivery).**
- Tapping a quote of an older message says "not available" (`ConversationViewController.swift:697-705`). **Fixed (fix-delivery).**
- The Send button is a 30 pt target, and large text sizes are not applied until rows rebuild (`ChatComposerView.swift:115-117`; `ConversationListViewController.swift:308-310,563`). **Fixed (fix-delivery).**
- A group rename is lost on swipe-down (`MessagesSheets.swift:71-75`). **Fixed (fix-delivery).**

**Server and infrastructure**
- If the apex stays behind Cloudflare's proxy, web visitors share one rate limit (`internal/httpx/middleware.go:248-252`).
- There is no global storage budget, so a few heavy senders can hit the cost cap (`internal/devices/attachments.go:24-26`).
- Shared comment links (`/c`) are a 404 (`internal/web/web.go:243-262`).
- The deletion notice runs inside the delete transaction, and `notified_at` is never set (`internal/devices/devices.go:766-785`).
- `plainbrowser.com` has no DMARC record (an email authentication rule), so sign-in codes may land in spam.

## 4. What is solid

- **Encryption core.** It uses Apple's CryptoKit only. Message sealing, opening checks, padding and attachment encryption match the spec. The server never sees message text, names or group titles. Push notifications carry no plaintext. The notification extension shows a generic row when it cannot decrypt a message. The server's protocol test vectors pass.
- **Keys on the phone.** Each Keychain item is stored with the right protection level. Sign Out keeps the account key, so signing back in does not alert friends.
- **Receiving and sending.** A message is removed from the server queue only after it is saved. Duplicates are refused. Order holds. An unreadable message shows a placeholder and does not vanish. A send is saved with its bubble in one step and retried with the same id.
- **Sign-in security.** Apple token checks are complete. Session tokens are stored only as hashes. A revoked session stops at once. Email codes are rate-limited and checked safely. A stolen session cannot add a device.
- **Server.** Account deletion, blocking and reports are thorough, and reports cannot be forged. Logs hold no personal data. Dev routes cannot reach production. Strict input checks, safe retries, ordered migrations, clean shutdown and timeouts on every outside call are all in place.
- **Restored after reinstall.** Handle, member number, blocks, mutes and chat membership come back after a reinstall or on a new phone.
- **Dev and cost.** The dev environment is live and healthy. Measured cost is about $8 a month for dev plus production, well under the $20 cap.
- **Polling question settled.** The traffic every 1.5 seconds comes from the test-friends bot on test Mac 1, not from the app. The app holds one long connection.
- **Interface.** Chip routing, list states, the Duo wide layout, delete confirmation, the denied-camera case in the scanner and the Site Comments states all behave correctly.

## 5. Data ownership

| Item | Where it lives now | Right home | Status |
|---|---|---|---|
| Profile name | Session file on the phone, plus encrypted messages sent once per chat | Account encrypted record | Known; account-profile work in progress |
| Profile photo | Nowhere: dropped on Save | Encrypted attachment linked from the account record | Wrong: the screen offers it |
| Friends | Server chat membership | Server membership, plus the friend's request state | Mostly OK: a pending request shows as a friend |
| Friends' names | Phone only, from one-time messages | Resend when devices change, or a per-account encrypted record | Wrong: lost on reinstall |
| Requests received | Server request state; preview on the old phone | Server | OK: preview loss accepted |
| Requests sent | Phone flag only | Taken from the server's request state | Wrong |
| Blocks | Server list, plus a copy on the phone | Server | OK: minor re-block race |
| Conversations | Server membership, plus phone rows | Server; deletion should be account state | Mostly OK: deleted chats come back |
| Group titles | Phone only, from a one-time message | Resend on add or device change, or a group encrypted record | Wrong |
| Message history | Phone database and attachments | Encrypted history backup tied to the account key | Wrong against your rule (documented v1 limit) |
| Read state and unread | Server, plus phone copies; read events are not stored | Server, reconciled from the unread summary | Wrong: the summary is never fetched |
| Mutes | Server, plus a copy on the phone | Server | OK |
| Pins | Phone settings, not tied to the account | Phone database plus the account record | Wrong |
| Marked unread | Memory only | Phone database plus the existing sync message | Wrong |
| Drafts | Phone database | Phone | Acceptable |
| Push token | Server device row plus phone Keychain | Per device | Right home; the offline sign-out bug leaves it live |
| Read Receipts setting | Phone database, default On | Account encrypted record | Wrong: privacy setting resets |
| Site Comments identity | Server account; likes on the phone | Server; likes stay on the phone by design | OK |
| Member number | Server | Server | OK |
| Account key | iCloud Keychain | iCloud Keychain | Right home; the setup flow is broken (B3) |
| Device key, prekeys, session | Phone Keychain, this device only | Per device | OK |

## 6. Fix plan

1. **Stand up production** (server and operations). Create the production service with its domains, routing, required variables, deploy health check, missing health checks, `expire_history` job, sign-up cap rules, email abuse limits, storage budget, `/c` page, DMARC and Cloudflare apex setting. Closes B1, B2, M19, M20, M21, M32, M33, M34, the appeal-link part of M16, and the server and infrastructure minors plus the "+tag" ban minor.
2. **Account setup and lifecycle** (client engine with small server changes). Fix the key-replacement flow with re-sign-in, wait and ask. Tell updates from fresh installs. Guard "Sign in again". Run one enrollment at a time. Remove dead devices. Record prekeys before upload. Make Delete reach the other phone. Make offline sign-out retry. Add background prekey refresh. Closes B3, M9, M10, M12, M13, M14, M15, and the account and sign-in minors except the "+tag" ban.
3. **Trust and delivery correctness** (encryption engine). *Done 2026-12-05 on `fix-trust`: B4, M1, M2, M3, M6 and the six trust and groups minors (docs/decisions.md, "Messages trust and delivery").* Rebuild trust pins from saved state. Release held messages after Accept. Use only the strict key check for group changes. Show "Not delivered to …". Make new-chat loading retry. Closes B4, M1, M2, M3, M6, and the trust and groups minors. Its end-to-end test (replace key, accept, relaunch) needs package 2.
4. **Safety and App Store gates** (interface plus engine). Show the ban notice with Sign Out and Delete. Add Block and Report to requests. Route Add a Friend and Requests directly. Show request progress. Fix the Notifications row. Add VoiceOver actions. Fix report retries and add Block to Info. Closes M16, M17, M27, M28, M30, M31, and the report, Block-in-Info and Site Comments block minors.
5. **Sending, notifications and read state** (engine and chat screen). Make inline reply send. Handle notification taps. Retry the push token. Fix http links, the long-text limit and the Duo draft. Fetch the unread summary and resend read positions. Add group notice rows. Closes M4, M5, M7, M8, M22, M23, M24, M29, and the remaining sending and interface minors.
6. **Account data follows the account** (extends the account-profile work). Move Read Receipts, pins, marked unread, deleted chats, friends' names and group titles into account-level encrypted storage. Build or hide the photo picker. Carry out the history decision. Closes M11 (after your decision), M18, M25, M26, and the account data minors.

TestFlight needs packages 1 to 3. App Store review also needs package 4.

## 6A. Status (fix lanes)

- **Package 6, account data (fix-history, 2026-12-05): closed** M11 (history log: backfill and live
  repair, `docs/messages-account-data.md`), M18 (Read Receipts in the account settings record,
  Off until restored, others' Read hidden while Off, queued receipts dropped), M25 (names resent
  to friends' new devices and after an accepted key change; group names sent with every add and by
  admins when a member adds a device), M26 by hiding the photo picker (`profilePhotoToFriends`),
  and the account-data minors: deleted chats, pins, marked unread (all in the settings record),
  a sent request on a new phone. Also: verified marks and accepted key changes follow the account.
  Deferred: card pictures kept past 30 days for history (design §5).
- **Package 1, server code (fix-prod-server, 2026-12-05): closed** M19, M20, M21, M32, M33, M34,
  the server half of M16 (`/support` required in prod), and the server minors: `/c`, the storage
  budget, the deletion notice and `notified_at`, the "+tag" ban, the Cloudflare client address.
  B1 and B2 now need only the lead's steps in `docs/messages-prod-deploy.md` (Railway service,
  Postgres with PITR, bucket, variables, domains, the Worker switch, Apple portal, Resend key and
  DMARC). Decisions: `docs/decisions.md`, "Messages: production server".

## 7. Not covered

- No Swift tests, iOS builds, simulator or device runs. The only test run was the server protocol package. Every other finding comes from reading the code, plus live checks of DNS, HTTP and Railway's dev environment.
- Passkey endpoints and invites got only a light review. The sign-in screens were not walked again, since they were walked route by route at `315e6a94`.
- Share extension handoff, the typing indicator, report internals, and moderation tool checks were not reviewed.
- The account-profile work in progress was not reviewed.
- Several production settings could not be seen:
  - production Railway variables, because the server does not exist yet;
  - whether dev Postgres has backups (PITR) on;
  - Railway's drain time, usage limits and plan, and whether an uptime monitor exists;
  - the Cloudflare Worker's code;
  - Apple Developer portal settings: the production Services ID, the server notification URL, and whether the APNs key is enabled for production.
- Not checked: whether Apple's 7-day "busy" block on re-sign-up during a long outage matters; App Group backup exclusion; attachment lifetime on the server.
- Areas with no result: none. All 7 audits returned results.