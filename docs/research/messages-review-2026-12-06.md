# Plain Messages: review report, round 2

**Status (2026-12-09): historical.** The verdict below was true on 2026-12-06. Package 1 (B1)
was built that day (`docs/decisions.md`, "Messages: promoting the server to production"), and
the owner approved the Messages TestFlight release the same day ("Messages' intro steps ship in
TestFlight"). Messages has shipped in TestFlight builds since. For any single finding, check
`docs/decisions.md`.

## 1. Verdict

Messages is not ready for TestFlight yet, and one thing blocks it: production runs an older server. Production deploys the `server-prod` branch at `e7990a79`, so the history, settings, read-receipt and session-reason code is not live. On a TestFlight build, Read Receipts never send, pins and deletions never sync, and a new phone gets no history. Promote the server using package 1 below. After that the build is fit for a small group of testers. Land packages 2 and 3 before inviting anyone beyond close friends, because they fix replies, unsends and history that are lost without notice.

## 2. Round 1 versus round 2

| | Round 1 (12-05) | Round 2 (12-06) |
|---|---|---|
| Blockers | 4 | 1 (B1 again: the server code is not deployed) |
| Round-1 blockers fully closed | | 2 of 4 (B2, B4). B3 is closed in the engine but not in the interface. |
| Majors | 34 | 20 after removing duplicates: 11 reopen a round-1 item, 9 are new |
| Round-1 majors fully closed | | 18 of 34 (M1, M3, M4, M6, M8, M9, M10, M13, M16, M19, M23, M24, M27, M28, M30, M31, M32, M34). 16 are partly closed. |
| Minors | about 40 | 48 |

Round-1 items that are not fully closed:
- **B1:** The infrastructure is live, and `/healthz`, `/startz`, `/readyz` and the apex pages answer 200. Production still runs `server-prod` = `e7990a79`, so `/v1/account/settings` and `/v1/history/records` return 404. This is the blocker.
- **B3:** The engine now waits, asks, and replaces the key only after the server accepts. The interface shows the setup rows only on the Passport home (N4).
- **M2:** The queue path is closed. The 409 path (the server's "out of date" answer) and the gap-fill path still accept a revoked device's key (N14).
- **M5 / M22:** Fixed for notifications that carry a conversation id. A tap or reply on a generic "New message" row is still lost on a cold launch (N3).
- **M7:** Fixed in the chat composer. Send in Plain and the share extension still cut long text, and the link with it (minor). **Closed (r2-new-phone-ui, 2026-12-06).**
- **M11:** The history log is built. History can stall for good (N8), records can be lost (N7), and three minors remain: `ingest_seq`, list history read from one page, and an offline sign-out that drops unsynced changes.
- **M12:** A reinstall leaves ghost device entries that can block setup for about 35 days (minor).
- **M14:** A phone that shows "Sign in again" is never erased when the account is deleted (N15).
- **M15:** Sign Out waits on the network before it erases anything, and a 426 answer drops the pending sign-out token (minors).
- **M17:** Repeat DM requests are capped. Group invites can still be resent without limit (minor).
- **M18:** Closed in code. It is broken in production until B1 is fixed. A failed write is not retried on reconnect, and the settings row shows "On" before the restore (minors).
- **M20:** The 200-account cap is fixed. The 50-a-day creation limit can be used up from 10 addresses (N19).
- **M21:** The limits exist. One source can still use up the daily email budget (N18).
- **M25:** DM names are closed. Groups get false "named the group" lines, and the last record applied wins over the newest (minors).
- **M26:** The photo picker is hidden, but the screen is still titled "Name and Photo" (minor). **Closed (r2-new-phone-ui, 2026-12-06).**
- **M29:** The read-only reasons exist. A saved draft hides them and turns Send on (N11).
- **M33:** `/startz` is in place. A deploy that fails after migrating leaves a trap (N1).
- **Account minor "late error deletes new token":** This was fixed, then broken again by the fix-history and fix-delivery lanes (minor).
- **Account-data minor "deleted chat stays":** The chat can still show as an empty row (N10).
- **Account-data minor "re-block":** Still open.
- **Interface minor "member list stale":** Partly closed. The list still goes stale when the member count does not change. **Closed (r2-new-phone-ui, 2026-12-06).**
- **Sending minor "muted badge":** The fix goes too far: a mention in a muted group is dropped from the badge (minor).

## 3. New blockers and majors

Paths that start with a module name (`Messages/`, `MessagesCore/`, `FeatureUI/`, `ShellUI/`, `BrowserCore/`) are under `Packages/PlainKit/Sources/`. Paths that start with `internal/` are under `server/`. "Engine" means `Messages/Engine/MessagesEngine`. The list is ranked by user impact.

| # | What breaks | Where | Fix |
|---|---|---|---|
| **B1** | TestFlight talks to an old production server. Read Receipts never send, settings and deletions never sync, and history never reaches a new phone. | Railway prod deploys `server-prod` = `e7990a79`; migrations 0016 and 0017 and `history_log.go` are missing | Do package 1: validate the keys, fast-forward `server-prod`, and let migrations 0016 and 0017 run. **Server side ready (r2-prod-promote, 2026-12-06); closes when the lead promotes (`messages-prod-deploy.md` §9).** |
| N1 | A deploy that fails after its migrations leaves the old build serving. Its next restart crash-loops, and Messages, sign-in and the apex pages go down. On 12-06 at 02:26, production logged "apple: key is not PEM" 6 times. | `internal/app/app.go:133-145,405-408,449-458`; `internal/db/migrate.go:127-131` | Parse the `.p8` keys in `config.Load` before `Migrate`. Document "fix forward, never restart the old deployment". **Closed (r2-prod-promote, 2026-12-06).** |
| N2 | A message read while the chat is open never sends Read. The sender stays on Delivered. | Engine`+Apply.swift:229-236,467`; `+Actions.swift:503,512` | Queue a `read` receipt in the visible-chat branch of `applyBody`, batched per sender. **Closed 2026-12-06 (r2-not-lost).** |
| N3 | On a cold launch, tapping a generic "New message" row does nothing, and an inline reply typed there is lost. | `Messages/Notifications/MessagesNotifications.swift:254-255,278-283`; `NotificationPresenter.swift:31-41` | Resolve the thread ref after boot and the list load. Wait for the engine before a reply. Keep the text as a draft if it still fails. **Closed 2026-12-06 (r2-not-lost).** |
| N4 | A new phone waiting for its account key shows only Continue and Not Now. The Messages list is then empty and says nothing, so the user gets no history and no explanation. | `FeatureUI/Passport/PassportFlow.swift:266-273`; `PassportSignInForm.swift:99-124`; `PassportView.swift:162-170` | Show the setup rows in the intro, the Passport sheet and a Messages-list banner while `.settingUp`. Gate Add a Friend on the setup step. | **Closed (r2-new-phone-ui, 2026-12-06).**
| N5 | An unsend on a send that got no answer is dropped. The recipient keeps the message. | Engine`+Outbox.swift:339-341,391-397`; `+Actions.swift:386-393,450-456` | Never delete on `no_answer`. Keep the sealed bundle so the resend gets its position number and the unsend follows. **Closed 2026-12-06 (r2-not-lost).** |
| N6 | A pending key-change card can fall outside the loaded messages. Accept is nowhere on screen, and messages stay held. | Engine`+Read.swift:236-237`; `FeatureUI/Messages/ConversationViewController.swift:250` | Always load unaccepted key notices and pin them in view, or make the "Not delivered to Leo" footer jump to the card. |
| N7 | History records from a sender device this phone has not learned yet are marked seen and lost for good. This covers a phone offline past 30 days, a key change, and a friend with more than 101 device lists. | Engine`+History.swift:392-395,409-425`; `MessagesCore/Trust.swift:412-428` | Refresh the sender's device list and page through its history. Park unknown records, do not mark them seen, and retry after a list change or Accept. **Closed (r2-history, 2026-12-06): `history_wait`, retried when the pin moves.** |
| N8 | History restore stops for good at the first record from a deleted account whose keys the server purged after 90 days. Nothing after it arrives, in any chat. | Engine`+History.swift:296-303,409-413`; `internal/devices/history.go:95-160` | Treat 404 and "deleted" as final: skip the record and keep reading. Wait only when the outcome is unknown. **Closed (r2-history, 2026-12-06).** |
| N6 | A pending key-change card can fall outside the loaded messages. Accept is nowhere on screen, and messages stay held. | Engine`+Read.swift:236-237`; `FeatureUI/Messages/ConversationViewController.swift:250` | Always load unaccepted key notices and pin them in view, or make the "Not delivered to Leo" footer jump to the card. | **Closed (r2-new-phone-ui, 2026-12-06).**
| N7 | History records from a sender device this phone has not learned yet are marked seen and lost for good. This covers a phone offline past 30 days, a key change, and a friend with more than 101 device lists. | Engine`+History.swift:392-395,409-425`; `MessagesCore/Trust.swift:412-428` | Refresh the sender's device list and page through its history. Park unknown records, do not mark them seen, and retry after a list change or Accept. |
| N8 | History restore stops for good at the first record from a deleted account whose keys the server purged after 90 days. Nothing after it arrives, in any chat. | Engine`+History.swift:296-303,409-413`; `internal/devices/history.go:95-160` | Treat 404 and "deleted" as final: skip the record and keep reading. Wait only when the outcome is unknown. |
| N9 | A rename on one phone never reaches the user's other phone, and that phone keeps sending the old name to friends. | Engine`.swift:376`; `+Apply.swift:408-409`; `+Settings.swift:386-403`; `+Actions.swift:696-697` | Read the profile again on every activation. Send a `profile` stream event on PUT. Treat your own profile body as a cue to read again. | **Closed (r2-account-data, 2026-12-06): every activation and reconnect, the server's `profile` event, and an own `profile` body as the cue.**
| N10 | A chat deleted on one phone stays as an empty row on the other phone or after a reinstall. | Engine`+Apply.swift:442-449`; `+Settings.swift:302-305` | Use one deletion rule for both paths: set state 3 whenever `last_seq <= cleared_seq`. | **Closed (fix-trust-flake + r2-account-data, 2026-12-06): one clear step (`applyClear`, `hideCleared`) for both; a reinstall keeps it gone.**
| N11 | A saved draft in a chat that became read-only comes back. It hides the reason and turns Send on. | `FeatureUI/Messages/ConversationViewController.swift:169-177,199-203`; `ChatComposerView.swift:262-273` | Delete the draft when a chat becomes read-only. Guard `send()` on `isReadOnly`. |
| N12 | A group change held more than 30 days for Accept kills the group, even after the user taps Accept ("Can't verify this group."). | Engine`+Receive.swift:872-881`; `BrowserCore/FixedChoices+MessagesEngine.swift:117` | Never age out a held change whose actor is waiting on an identity change, or fetch the changes again on Accept. **Closed (r2-trust-policy, 2026-12-06): no age-out while the conversation waits on a `changed` actor; the Accept restarts the clock.** |
| N13 | A new phone or a reinstall silently trusts a contact's changed key. The account's verified or accepted record is ignored. | Engine`+Trust.swift:262-265`; `+Settings.swift:322-336` | On first contact, compare the key with `settings.trust`. On a mismatch, start in the `changed` state and hold until Accept. **Closed (r2-trust-policy, 2026-12-06), with the owner's "hold only verified friends": a verified earlier key holds, an unverified one goes on with the quiet notice; fails closed without the server's chain.** |
| N14 | A hostile server with a revoked device's key can add a reader to a group through the 409 or gap path. | Engine`+Outbox.swift:205-206`; `+Receive.swift:406,701,1003`; `MessagesCore/Trust.swift:465` | Refuse removed or `changed` actors for changes above the receive state. Use historic keys for bootstrap only. Update protocol §5 and §10. **Closed (r2-trust-policy, 2026-12-06): current keys only for 409 and gap commits, never `changed`; protocol §5, §10.** |
| N11 | A saved draft in a chat that became read-only comes back. It hides the reason and turns Send on. | `FeatureUI/Messages/ConversationViewController.swift:169-177,199-203`; `ChatComposerView.swift:262-273` | Delete the draft when a chat becomes read-only. Guard `send()` on `isReadOnly`. | **Closed (r2-new-phone-ui, 2026-12-06).**
| N12 | A group change held more than 30 days for Accept kills the group, even after the user taps Accept ("Can't verify this group."). | Engine`+Receive.swift:872-881`; `BrowserCore/FixedChoices+MessagesEngine.swift:117` | Never age out a held change whose actor is waiting on an identity change, or fetch the changes again on Accept. |
| N13 | A new phone or a reinstall silently trusts a contact's changed key. The account's verified or accepted record is ignored. | Engine`+Trust.swift:262-265`; `+Settings.swift:322-336` | On first contact, compare the key with `settings.trust`. On a mismatch, start in the `changed` state and hold until Accept. |
| N14 | A hostile server with a revoked device's key can add a reader to a group through the 409 or gap path. | Engine`+Outbox.swift:205-206`; `+Receive.swift:406,701,1003`; `MessagesCore/Trust.swift:465` | Refuse removed or `changed` actors for changes above the receive state. Use historic keys for bootstrap only. Update protocol §5 and §10. |
| N15 | Delete Account never reaches a phone that shows "Sign in again". That phone keeps the readable history. | Engine`.swift:396-415`; `+Read.swift:29-30`; `internal/auth/delete.go:154-187` | Keep a deletion-check credential and the account id in `ended_sessions`. Erase everything at activation on `account_deleted`. **Closed (r2-lifecycle, 2026-12-06): migration 0022, the ended token as the check credential.** |
| N16 | After two cancelled or failed re-checks, Delete Account is locked until 00:00 UTC, and the screen says "a few minutes". | `internal/auth/delete.go:41,61`; `internal/auth/limits.go:31`; `PassportHome.swift:280-285` | Count the limit only when a deletion commits. Show the real wait from `retry_after_s`. **Closed (r2-lifecycle, 2026-12-06): counted only past the re-check; "Try again in 11 hours".** |
| N17 | One free account can download about 10 GB of history an hour and reach the $20 Railway cap in about a day. All users then go down. This opens once B1 ships. | `internal/devices/history_log.go:45,220,240-241` | Add a per-account daily byte budget for history reads. **Closed (r2-prod-promote, 2026-12-06): per account and service-wide, with alerts.** |
| N18 (fixed, r2-abuse-privacy) | One source can use up the 90-a-day email budget. Email sign-in, "Sign in again" and email Delete then stop for everyone. | `internal/auth/email.go:248,286-293,312,325` | Reserve per-source allowances atomically. Give re-checks their own reserve. Add a lower per-source daily cap. |
| N19 (fixed, r2-abuse-privacy) | Ten addresses can use up the 50-a-day account limit, which closes sign-up silently with the wrong message. | `internal/auth/limits.go:22`; `create.go:62-67`; `passkey.go:441-475` | Count only accounts that get a handle. Alert at 80%. Show "New accounts are paused for now. Try again tomorrow." |
| N20 (fixed, r2-abuse-privacy) | An abusive edit in a report never verifies, so moderation sees only the harmless original. | `internal/devices/report_items.go:99,139` | Check the class against the body kind (control for edits). Add a flow test that reports an edited message. |

## 4. Minors

**Account and sign-in**
- Late errors from an old session can sign out or erase a new one. Many calls omit `token:` (Engine`+Settings.swift:176,245`; `+History.swift:114,136,282`; `+Delivery.swift:47`; `+Profile.swift:190`; `+Actions.swift:561`). **Closed (r2-account-data).**
- A reinstall leaves ghost device entries for about 35 days, which can block setup with "too many devices" (`Messages/FreshInstallSecrets.swift:52-55`). **Closed (r2-lifecycle): the old session signs out before the new enrollment.**
- Sign Out waits for up to 4 network calls before it erases anything. A crash in that window loses the pending sign-out (Engine`+Account.swift:861-880`). **Closed (r2-lifecycle): kept, erased, then the server in the background; boot finishes a cut-short erase.**
- A 426 answer counts as a confirmed sign-out, so the token is dropped and the phone keeps getting notifications (Engine`+Account.swift:912-926`). **Closed (r2-lifecycle): only 2xx or 401 confirms.**
- An offline sign-out throws away settings and history changes that have not synced (Engine`+Account.swift:861-869`). **Closed (r2-account-data).**
- A returning phone blocks again someone the user unblocked elsewhere (Engine`+Account.swift:635-643`). **Closed (r2-account-data).**
- (Fixed, r2-abuse-privacy.) Plain Dev only: dev sign-in without a launch argument fails, because the default name "Tester" fails the server's lowercase pattern (`PassportFlow.swift:718-722`).

**Sync and history**
- Your own concurrent reactions or edits from two phones can stay different for good (Engine`+Actions.swift:359-362,423-426`). **Closed (r2-account-data).**
- A history replay moves `ingest_seq` forward, so a later reload can drop real queue rows (Engine`+Apply.swift:42-44`). **Closed (r2-history).**
- Friends' names and group titles take the record applied last, not the newest (Engine`+Apply.swift:408-414`). **Closed (r2-account-data).**
- Every add, and every member's new device, posts a false "named the group" line (Engine`+Groups.swift:168-170`; `+Settings.swift:404-407`). **Closed (r2-account-data).**
- Restored messages on a new phone never count as unread (Engine`+History.swift:375,399`). **Closed (r2-history: unread past the account's read position, the same on every device).**
- After a server restore, the history cursor sits ahead of the log head and skips new records (Engine`+History.swift:277-285`). **Closed (r2-history: reset to 0, 35-day reseed on return).**
- A failed settings write or history upload is not retried on reconnect (Engine`+Delivery.swift:11-20`). **Closed (r2-account-data).**
- Parked receipts whose message never arrives stay forever (Engine`+Apply.swift:393-397`). **Closed (r2-history: 61 days after parking).**
- History traffic grows with devices times messages and can hit the shared per-account limits (Engine`+Receive.swift:245`; `history_log.go:44-45,186-189`).

**Sending and notifications**
- A cancelled stream task clears the handle of the stream that replaced it (Engine`+Receive.swift:100,109-110`). **Closed (r2-not-lost).**
- The "visible" signal stops after a return from background, so the other phone buzzes (Engine`.swift:356-359`). **Closed (r2-not-lost).**
- A mention in a muted group is dropped from the app badge (`Messages/MessagesService.swift:76-81`). **Closed (r2-not-lost).**
- A lost acknowledgement of the last batch is not retried on reconnect (Engine`+Receive.swift:176,215-216`). **Closed (r2-not-lost).**
- Stream rows are processed one at a time, so each costs one ack, one republish and one thread reload (Engine`+Receive.swift:124-125,236-249`).
- Send in Plain to 5 or more chats always ends on "Waiting to send" (`ShellUI/Messages/MessagesService+UI.swift:116-123`). **Closed (r2-new-phone-ui, 2026-12-06).**
- A long note silently cuts the http link in the share extension and in Send in Plain (`PlainShare/ShareViewController.swift:280-285`; `MessagesSheets.swift:520-522`; Engine`+Actions.swift:206-208`). **Closed (r2-new-phone-ui, 2026-12-06).**

**Security and privacy**
- A card image is downloaded whole before its size is checked (Engine`+Extras.swift:521-524`). **Closed (r2-trust-policy: read no further than the stated sealed size).**
- The notification extension removes rows by the push's plain `s`, not the decrypted target. This is inactive until the filtering entitlement is granted (`NotificationProcessor.swift:92-96`). **Closed (r2-trust-policy: rows go by the signed `target_seq`).**
- (Fixed, r2-abuse-privacy.) Group invites can be resent without limit after Delete (`internal/devices/delivery.go:67-80`).
- The Read Receipts row shows "On" before the settings restore, while the engine treats it as Off (Engine`+Actions.swift:710-713`). **Closed (r2-account-data).**
- (Fixed, r2-abuse-privacy.) A reported, deleted account's handle is kept as plain text, not as a keyed hash (`internal/devices/devices.go:749-754`).
- (Fixed, r2-abuse-privacy.) `privacy.md` does not mention the encrypted history, settings and profile copies on the server (`docs/privacy.md:7-8`).
- (Fixed, r2-abuse-privacy.) Used invites keep the inviter-invitee link after deletion (`internal/auth/delete.go:188`).
- (Fixed, r2-abuse-privacy: dropped in 0019.) The legacy `email_codes` table keeps plain addresses forever (`migrations/0013_email.sql:15`).

**Server**
- History caps count bytes before removing duplicates, so retries near a cap get 507 and stall (`history_log.go:142,296`). **Closed (r2-history).**
- The history byte cap ignores per-row overhead, so the real disk use is about 5 times higher (`history_log.go:25,33-34`). **Closed (r2-history: 256 bytes a row).**
- `/readyz` can stay green during a database network stall (`internal/health/health.go:57-72`).
- History caps count bytes before removing duplicates, so retries near a cap get 507 and stall (`history_log.go:142,296`).
- The history byte cap ignores per-row overhead, so the real disk use is about 5 times higher (`history_log.go:25,33-34`).
- (Fixed, r2-abuse-privacy.) `/readyz` can stay green during a database network stall (`internal/health/health.go:57-72`).
- During the deploy overlap, the old build's deletion fails on the new foreign keys (`migrations/0017_account_data.sql`). **Closed (r2-prod-promote: 0018 cascades).**
- Every history upload waits on one global lock and a full scan (`history_log.go:135-141`). **Closed (r2-history: sharded running total, 0020).**
- There is no alert when the 8 GiB history total fills (`history_log.go:138-145`; `app.go:142-150`). **Closed (r2-prod-promote: `history_space`).**
- The deploy doc names the wrong production branch and has no promotion steps (`docs/messages-prod-deploy.md:12-14`). **Closed (r2-prod-promote: §9).**

**Interface**
- Site Comments shows "Sign In to Comment" to a signed-in account that is still setting up (`BrowserViewController+SiteComments.swift:258-268`). **Closed (r2-new-phone-ui, 2026-12-06).**
- "Can't verify this group." gives no next step (`MessagesWording.swift:91-101`). **Closed (r2-new-phone-ui, 2026-12-06).**
- A failed group rename shows its error behind the Info sheet, and the same name cannot be retried (`MessagesSheets.swift:76-80,221-227`). **Closed (r2-new-phone-ui, 2026-12-06).**
- A failed group creation throws away the picked people and the name (`MessagesViewController.swift:178-188`). **Closed (r2-new-phone-ui, 2026-12-06).**
- Pinned tiles hide "Not sent" and the key-change mark (`ConversationListViewController.swift:912-923`). **Closed (r2-new-phone-ui, 2026-12-06).**
- Site Comments: a failed next page fails silently (`SiteCommentsModel.swift:436-438`). **Closed (r2-new-phone-ui, 2026-12-06).**
- Site Comments: VoiceOver says "0 characters left" when the text is over the limit (`SiteCommentsComposer.swift:80-87`). **Closed (r2-new-phone-ui, 2026-12-06).**
- The row and screen say "Name and Photo", but no photo can be set (`PassportView.swift:188,900`). **Closed (r2-new-phone-ui, 2026-12-06).**
- "Update Plain to use Messages." has no Update button (`PassportSignInForm.swift:105-111`). **Closed (r2-new-phone-ui, 2026-12-06).**
- The group member list goes stale when the member count does not change (`MessagesService+UI.swift:134-138`). **Closed (r2-new-phone-ui, 2026-12-06).**

## 5. What is solid now

- **Encryption.** Each account-data key has its own label. History records cannot be forged or moved, and the sender's signature is checked. Envelopes are signed, then sealed, with checked padding and bindings. Attachments use a fresh key each time, and every chunk is checked. Push payloads carry no plaintext. The notification extension fails closed.
- **Round-1 trust fixes hold.** B4: an accepted key change survives a relaunch. M1: Accept releases held messages. M2's queue path refuses revoked keys. M3: "Not delivered to …" shows. M6: a network blip no longer drops a new chat.
- **Account lifecycle.** "Sign in again" never creates an account, and switching accounts asks first. Re-checks are single use and tied to the session. Delete works for banned accounts and erases the other signed-in phones. One enrollment runs at a time. Prekeys (keys friends encrypt with) are recorded before upload. Updates are told apart from fresh installs.
- **Account data.** The settings record merges operations and refuses rollbacks. Pins, marks, deletions, trust and Read Receipts follow the account. History is deduplicated, effects resolve by order, and deleted ranges stay gone. Forget covers every copy.
- **Sending and receiving.** The bubble and the outbox commit together, and a retry resends the identical bundle. The queue cursor commits with each effect. Reconnects back off. Drafts reload, and the composer counter works. Taps and replies on notifications that carry a conversation id work. The push token and read positions retry.
- **Safety.** The ban notice has Sign Out and Delete, and the support link follows the build's host. Requests have Report, Block and progress. Reports are device-signed, deduplicated and queued. Account deletion is one transaction. Dev routes cannot reach production, and logs hold no personal data.
- **Server.** Migrations 0016 and 0017 only create new empty tables, so promotion is safe on live data. `/startz` gates traffic. Production refuses to start without its required settings. Jobs never run twice. The apex Worker routes correctly.
- **Interface.** One sign-in page serves the intro and the Passport. VoiceOver actions exist on messages. Read-only reasons are specific. The keyboard stays clear on the Duo and the SE. Messages stays out of Settings.

## 6. Data ownership

| Item | Where it lives | Survives reinstall or new phone | Same on every device |
|---|---|---|---|
| Profile name | Sealed blob on the server, plus the session file | Yes | **No:** an enrolled phone never reads it again (N9) |
| Profile photo | Hidden (`profilePhotoToFriends = false`) | n/a | n/a |
| Friends' names | Local database, from `profile` bodies, plus the history log | Yes | Mostly: the record applied last wins (minor) |
| Group titles | Local database, from `group_meta`, plus the log | Yes | Mostly: same ordering issue (minor) |
| Requests received or sent | Server member state, plus the local database | Yes, rebuilt at bootstrap | Yes |
| Blocks | Server list, plus a local copy | Yes | **No:** a returning phone can block again (minor) |
| Mutes | Server member rows, plus the local database | Yes | Yes |
| Pins, mark unread | Sealed settings record, plus the local database | Yes | Yes |
| Read state | Server read position, plus local `read_seq` | Positions yes. Unread counts for restored messages no. | Positions yes. Restored unread differs (minor). |
| Read Receipts setting | Sealed settings record. Off until restored. | Yes | Yes (production needs B1) |
| Deleted chats | Settings `cleared`, the logged `sync` record, and the local state | Content stays gone | **No:** an empty row can remain (N10) |
| Trust and verified marks | Settings `trust`, plus the local trust record | Only when the key matches | **No:** a new phone trusts a changed key (N13) |
| Key-change rows | Local database only | No (past rows) | A pending Accept syncs. Past rows are per device (cosmetic). |
| Drafts | Local database | No | No (accepted in round 1) |
| Message history | Local database, plus the end-to-end encrypted history log (64 MiB per account) | Yes, while the account key is the same | Order and effects yes. Completeness no (N7, N8). |
| Account key | iCloud Keychain. A pending replacement stays on the phone until the server accepts it. | Yes | Yes |
| Device key, prekeys, session | This-device-only Keychain | No, by design | Per device. A reinstall leaves a ghost entry (minor). |
| Pending sign-out tokens | App-only Keychain, plus `signouts.json` | Yes | A 426 answer drops them (minor) |
| Ban state | Server `banned_at`, plus a cached flag, refreshed at each activation | Yes | Yes |
| Notification-ask counts | UserDefaults, per device | No, by design | Per device |

## 7. Fix plan

1. **Promote production safely** (server and operations, before TestFlight). Validate the `.p8` keys in `config.Load` and confirm the production Apple and APNs keys parse. Add the history-read byte budget, because promotion opens that route. Fast-forward `server-prod` and let migrations 0016 and 0017 run. Fix the deploy doc: the branch, the order (server first, then the client) and fix-forward. Closes **B1, N1, N17**, and the deploy-doc minor.
2. **Nothing lost without notice** (engine and notifications). Send Read for live messages. Resolve generic notification taps and replies after boot. Keep unsends after `no_answer`. Guard the stream handle. Retry the last ack. Restart the "visible" signal after foreground. Closes **N2, N3, N5**, and the stream-handle, ack, "visible" and muted-mention minors.
3. **History completeness** (engine and server). Skip on a final refusal. Park records from unknown devices and page the device-list history. Separate `ingest_seq` from history. Reset the cursor after a restore. Expire parked receipts. Debounce uploads. Count caps after removing duplicates and include per-row overhead. Closes **N7, N8**, and the history minors.
4. **New phone and chat interface** (Passport and chat screens). Show the setup rows in the intro, the list and Add a Friend. Clear drafts on read-only. Always show the key-change card. Fix Site Comments during setup, "Can't verify" wording, rename and create failures, pinned-tile marks, Site Comments paging and VoiceOver, the "Name" label, the Update button, Send in Plain to 5+ chats, the note length that cuts links, and the stale member list. Closes **N4, N6, N11**, the M7 and M26 leftovers, and the interface minors.
5. **Account data stays the same on every device** (engine). Read the profile again plus a server `profile` event. Use one deletion rule. Check trust against settings on first contact. Pass `token:` on every session error. Retry settings and history on reconnect. Flush before an offline sign-out. Make the server's block list the truth. Version names and titles. Stop false rename lines. Fix self-copy edits and reactions, restored unread, and the Read Receipts row. Closes **N9, N10, N13**, and the sync and late-error minors.
6. **Group trust under a hostile server** (encryption engine and protocol doc). Refuse removed or `changed` actors on the 409 and gap paths. Do not age out commits held behind an identity change. Check `target_seq` in the notification extension. Limit card downloads to the stated size. Closes **N12, N14**, and the two security minors.
7. **Account lifecycle edges** (engine and auth server). Let account deletion reach phones that show "Sign in again". Sign out ghost devices on reinstall. Erase first, then sign out in the background. Confirm sign-out only on 2xx or 401. Count the Delete limit only when a deletion commits. Fix the dev name. Closes **N15, N16**, and the account minors.
8. **Abuse limits and privacy text** (server and docs, before App Store). Reserve the email budget atomically, with a re-check reserve. Change the creation-cap counting and add an alert. Verify edit evidence in reports. Cap group invite resends. Add the history-full alert and check deadlines. Add the foreign-key cascade. Use one running total instead of the global lock. Update `privacy.md`. Store the case handle as a keyed hash. Clear invite links. Drop `email_codes`. Closes **N18, N19, N20**, and the privacy and server minors.

TestFlight needs package 1. Packages 2 to 4 should land before testers beyond close friends. App Store review also needs packages 7 and 8.

## 8. Not covered

- No Swift tests, iOS builds, simulators or device runs in any area. Every finding comes from reading the code. Go flow tests that need Postgres were not run. Only the `internal/config`, `health`, `app` and `web` packages ran, and they passed.
- The fake test server answers "exists" to later group changes, has no device-list history, and returns scripted unread counts. So passing tests do not cover group adds, recovery of old signing devices, pending requests or real cross-device unread.
- The per-row republish and history traffic costs were counted from the code, not measured.
- These got only a light look or none: passkeys, invites and Apple revocation. An older account whose only sign-in method is a passkey has no way back in (not filed). Also the share-extension handoff, timing of the notification extension under real APNs, report bodies, safety numbers, and the server's bundle transactions.
- Settings record growth past 64 KiB, and how an account-key replacement interacts with the settings `gen` number.
- Not checked in production: PITR, the bucket, the Apple portal, the APNs production key, Railway billing and its hard limit, the current egress price (it sets N17's timeline), whether the Worker keeps `CF-Connecting-IP`, and whether a TestFlight build from `messages` already points at production.
- Interface: Duo inner landscape, fold continuity, the extensions' own screens, the found-card and scanner flows. Drift in `state-rules.md` was noted but not filed. Hardware-keyboard Return is an accepted follow-up (§4).
- Cleanup: parallel audits overwrote each other's Codex files in the shared scratchpad. The files `codex-out.txt`, `codex-prompt.txt`, `codex_out.txt` and `codex_prompt.txt` are still in `/private/tmp/claude-501/-Users-theabecaster-plainbrowser/98754455-8f3a-4208-af6d-6e628dbf83a5/scratchpad/`. Each affected audit ran Codex again with private files.
- Missing areas: none. All 8 areas reported.