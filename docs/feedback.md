# Feedback and open bugs

What testers and reviews found and is still open. Small polish and the device pass are in `docs/polish-backlog.md`,
Messages' known gaps in `docs/messages-followups.md`. Remove an item when its fix lands; what was decided goes to
`docs/decisions.md`, and git keeps the rest.

Files and symbols are the ones named when an item was written: find them again before you fix it.

## Open: the browser

- **WebKit: a page's fixed header one step behind the bar.** On the iPad's top bar a site's fixed header sometimes rests
  1.05 pt under the bar, while Plain's obscured top and the web view's own agree: WebKit placed the fixed layer from an
  earlier frame. Seen on loaded test Macs only (`StickyHeaderTests.testFixedHeaderFollowsTheBarBesideTheSidebar`, which
  reports it by name and goes on). No workaround: setting the same value again does nothing, and a jolt costs a relayout.
- **WebKit: a crash in the first cookie fetch at launch,** in UI test runs only: SIGSEGV in
  `HTTPCookieStore::fetchCookies` via `ensureAppBoundDomains`, under `SessionCookieKeeper.check()`, 4 to 5 s after the
  start. None in TestFlight's reports, and never reproduced on purpose. A gate's "crashed" with this stack is this.
- **iPad: the first tap in the side pane only ends the launch search.** The pane comes back open at launch beside the
  address search, and a tap on one of its controls ends the search and does nothing else. Decide: the tap should do both.
- **The tabs menu lost as the first page from Start ends, iPhone Duo.** The menu can go in one frame as the system's bar is
  put back (`MenuAcrossLoadEndTests`, on a busy Mac). Not seen on a phone with Plain's own bar. Try it once on a real
  Duo; the test stays out of the Check plan until then.
- **A new tab's address does not load on the warm web view.** `WebViewPool` loads a tab's fallback address only when
  `webView.url == nil`, and the warm view reports `about:blank`. Callers use `tab.load(url)` before `show`. A fix in the
  pool changes every restore, so it needs the perf A/B and the restore tests.
- **A link that answers late, outside the side pane:** a page link tapped while another app's check waits can be overtaken;
  a second card tap is ignored until the first check answers; a card is dropped when its check answers while the switcher
  or a sheet shows; a link dropped on the strip is lost if a resize releases that controller first; Undo under Full Width
  restores the page behind the pane.
- **iPad with two windows:** `settleMessagesSurface` listens for the app going to the background, not for its window's scene.
- **The side pane's edge swipe** cannot catch a pane that is still sliding (the delegate refuses it), and the slide back
  after a cancelled swipe has no signpost.
- **Duo: a fold change in the middle of the side pane's slide** that keeps the same bounds is laid out only once the slide
  rests.
- **Other devices:** a slow clock can prune a live entry until that phone sends again (at most a day). If the database
  refuses to record that the user deleted Plain's iCloud data, a later launch can send this phone's own tab list once more.
- **Calendar, contact and AR files:** a contact card with thousands of fields lays out slowly; a file's own time zone rules
  are judged by offsets, not by transition dates; Quick Look's 3D and AR views, and the "discard changes?" question on Add
  to Calendar, are unchecked on a device.
- **Old Save for Later notes:** a Read Later whose extraction ends after the note's import replaces the note with the
  article's excerpt.
- **Listen to Page:** on the SE at the accessibility sizes the site's name fades while Listen reads. Either accept it, or let
  Listen yield on the tab being read, whose page sheet has the controls too.
- **Post View for links from outside Plain** may come back if Apple accepts it for a default browser.
  `PostViewRules.Navigation.isFromOutside` is the one switch (`docs/decisions.md`, "Post View: a link from outside loads
  its page").
- **Browse for Me above the completed row** while the field shows a completed address: kept. One option is to fade it while a
  completion shows.
- **The system's layout guide for a top bar** (`UIView.LayoutRegion.bar(onEdge: .top)`) could replace `StatusCorner` and its
  fallbacks on the Duo's inner screen. Compare its numbers on a device first.

## Open: Messages

- **A group waits for one member's usable prekey.** A member none of whose devices has one (`Audience.waiting`) holds the
  message, and the ones behind it, for everyone, until a fresh bundle comes or the clock catches up. Accepted for now;
  revisit sending to the others.
- **A group read with a position can be lost on a new phone** when the reader left before the message arrives there: it can
  stay on Delivered. Fix: keep the reader's last position, or park a positioned read for named messages
  (`MessagesEngine+Apply.swift`, the receipt case).
- **A rare jump under a still finger in a busy group,** Duo's inner screen: `apply` places the offset past the end of the
  history as someone writes. Keep the row at the eye pinned there.
- **An arrival in a long chat waits for the whole window to be measured** off the main thread, where an own send measures
  one row (`measureSendTail`). Extend that to an arrival at the end, with guards for names, avatars, the typing bubble,
  covers and unread state. Goal: within one frame at 3,000 messages of the time at 60.
- **The plan's apply costs 2 to 6 ms of the main thread per arriving message.** Look for a smaller apply.
- **A send under Hide Media costs more with history:** the hidden index still compares every loaded row on each change.
- **Hide Media on or off with a full gallery** plans it on the main thread. A month of thousands of photos is diffed there too.
- **The chats list** reconfigures setup, join and banner rows that did not change, rebuilds for a text size change while off
  screen, and sorts every chat before it knows that the order held.
- **Gallery:** a pin of one account that resumes after a switch can advance the next account's pin clock (nothing else
  moves); Delete for Me is offered on a message that never left; a page that lands below the screen still runs inside the
  pin's spring.
- **After a send:** the `messages.send` signpost checks the layout's frame, not the drawn one, so it can end while the bubble
  still rises; a quote's flash after a page load moved the list uses the old index path.
- **Countdown answers:** answer, take back and answer again before the first emoji lands leaves its picture until the row is
  reused; an answer that fails without a change leaves the first-time line up.
- **Countdowns on the phone:** catch-up reads run inside the serial pass, so a slow network can delay later cards' ends; a
  stray card can end one drain late; every received batch triggers twice (harmless); a held countdown past the six-hour
  lookup keeps its card until the next read; the three engine steps of an erase, an adoption and a session error write
  their journal on the engine's actor (accepted: durability first).
- **Countdowns after Sign Out:** a reminder whose moment has not passed can ring once more after the same account signs in
  again. Option: the consumed state follows the account.
- **Countdowns on the server:** a change in the end's own millisecond can be taken by the server and refused by the phones
  (`applyCountdownChange` should compare whole milliseconds, as the start does). A device whose activity token changes
  between discovery and the start is left out of that countdown. Two starts in different chats can both take the last place
  of a quota. An update that timed out has no durable repair, and an end refused for a reason that is not the token's is
  not tried again: check `server/internal/devices/countdowns.go` before you change the publisher.
- **Reactions:** a notification quotes the message only where the extension has its words. Otherwise it says "your message".

## Open: Notices and Site Comments

- A saved appeal that meets `409 changed` goes back to editing with no line that says it was not sent.
- An unsent appeal on a second phone is deleted when the first phone's appeal lands. A "Copy your words" action would keep it.
- VoiceOver reads "100 characters over" when more than 100 must go.
- The open's toast does not wait for Find on Page, the address search sheet or the cold launch's splash.
- An account push tapped while a friend request's Report sheet is open opens Notices under it.
- On a cold launch from a push, the route to Notices is dropped when the account takes more than ten seconds to load.
- An answer 401 that is not `session_invalid` resets Notices and erases saved appeals. Treat it as a failed request.
- The server takes the answer `context` for a ban based on messages, and the app then speaks of comments.
- A comment restored while its site has comments off never reads as back when the site reopens.
- Clear History during a comment's Delete: another open sheet keeps showing the comment until it reads again.

## Open: Plain Team

- **BRA-013:** the moderation flags "how do i browse without leaving a trace", so the bot gives its not-sure line though an
  article answers it. Approved direction: keep the category scores and answer from the help only for a low illicit-only flag
  with a clear match, never for any other category, with negative tests for real harmful requests.
- **REL-034:** a release line for a newer version is matched only through retrieved articles, so a question about a feature
  that is not in the asker's version can miss it. Possible fix: retrieve over the newer articles only to mark the matching note.
- **A relaunch during a cloud wait** answers the question again under its own id, so the log holds it twice.

## Open: tests and tools

- **Flaky under load, cause open:** `TierTests/forwardFromAHeldFormResultSendsOnlyThePageGoneForwardTo`,
  `HiddenItemsTests/fullPageIsTheWholePageWithTheVisiblePartLocated`, `PendingRequestSendTests/aLinkCardGoesAsTheRequestsMessageWithItsPicture`,
  `AcceptProofTests/aPhotoUploadedOnABareAcceptIsNotPostedPastTheCutOver`, the `ResetProofTests` and
  `AccountLifecycleTests` that wait for a sign-out, `CardBuilderPlatformTests/anInstagramShareLinkBuildsTheReelsCard`,
  the `LaunchReadTests` "…ReadThatFailsGoesAgain" set, and `ConversationStateCostTests/aSendShowsUnderHideMedia`.
- **`CountdownEffectsPropertyTests`** hits its 60 s limit under a plain `swift test --filter`, and the walk that was cut off
  then records an issue. Through `scripts/test.sh` it passes.
- **`requestDropped` in the countdown model** stays set after later successful adds and could excuse a wrong transition. Tie
  it to one request.
- **`PassportDialogAnchorTests/testBannedSignOutAndDeleteAskFromTheirButtons`** failed on the upright iPad Pro row by 5 pt.
  Check that row before you trust it.
- **`scripts/test.sh` reads a parameterized Swift Testing id, asked for alone, as an unreadable list.**
- **`stop_all` in `scripts/lib/plain-remote-test.zsh`** signals every pid it wrote down without checking that it is still its own.
- **Tests that hold global state across an `await`** leak into others: Swift Testing runs a target's suites in parallel.
- **`BlockingGate.wait()` in `MediaTests.swift`** ignores its timeout, so a slow host can lose the order the test is about.
- **The block test in `mentions_test.go`** calls `DropMentionsBetween` itself, so it would pass without the production calls in
  `devices/requests.go`.
- **Weak tests of motion:** the bar motion judge does not see the glass's own opacity, and its probe keeps 64 events;
  `SidePaneSlideTests` takes its end points from the frames it judges; `testAReopenMidCloseGoesOnFromWhereThePaneIs` does not
  prove that a close was running; `PhoneBarGrabberTests` reads the bar's log, not the page's drawn place;
  `testCaptureSidePaneTop` starts its strips after the motion.
- **Weak tests of accounts and comments:** the notices model's owed toast, the comments window's oracle, and a pin paused across
  an account switch are not checked on their own.

## Open: accounts and moderation records

These are kept as they were written.

- **Damaged-ledger recovery of a quarantined sign-out whose Keychain token cannot be proven still defers at every boot (messages-lifecycle-followups Codex review round 1, minor, 2026-12-14):** the quarantined branch of `LedgerRecovery.swift` step 3 requires the Keychain `.session` token to be the remembered Sign Out intent's token; when it is not, recovery logs `deferred_signout_token` and returns, on every boot. Left as is by the lead: the lane's ruling covered only the live-session branch. Fix: handle `.unprovenToken` before the quarantined branch so recovery goes on without capture.
- **Pending-key settlement can still run from an existing forget-local-key entry while the sign-out list is unreadable (account-session-object Codex review round 5, minor, 2026-12-13):** C5: when an account is already present in `forget-local-key` from an earlier interrupted sign-out, `.retryPending` falls back to enumerated Keychain pending items and calls `settleUnresolvedKeys`, which can promote a serving key and delete its pending item while `signouts.json` is unreadable. Fix: require a successful checked `signouts.json` read before destructive key settlement, including for previously recorded waiting accounts, and add a regression test.
- **In-process enrollment wedge after a transient store-open failure (account-session-object Codex review round 5, minor, 2026-12-13):** C6/A7: a transient store-open failure sets `storeOpenUnreadable = true`, and if a later retry reaches a definitive missing device key or store/key mismatch and marks the session unenrolled without clearing the flag, `resume`, `enroll`, and Start Fresh stay blocked until a process restart clears it. Fix: clear `storeOpenUnreadable` once a retry reaches a definitive missing-key or mismatch result before transitioning to ordinary unenrolled recovery, and test both outcomes.
- **Confirmed-deletion planner branch lacks the unreadable-session guard (account-session-object Codex review round 5, minor, 2026-12-13):** C7/A9: the `.answered(.accountDeleted)` planner branch in `AccountLifecycle.plan` lacks the `!state.unreadable.contains(.sessionFile)` guard before planning `.recordPendingDelete`, `.erase`, and `.deleteEverything` (the executor's re-read in `revalidateErase` still protects the local erase). Fix: apply the `.sessionFile` guard before generating deletion steps in `.answered(.accountDeleted)` and add a planner test.
- **Holder-item and sign-out-list read-failure audit is incomplete (account-session-object Codex review round 5, minor, 2026-12-13):** A8: the holder-item audit is incomplete (`holder(for:)` and `sweepTokens()` still pass `nil` on a failed `.session` read, boot/enrollment still use non-throwing `pendingSignOutIDs()` and default `signOutTokenIDs()` to `[]`, and `signOutPendingTokens()` still uses non-throwing `accountsWaitingForSignOut()`). Fix: propagate unknown/unreadable state consistently through these decisions and defer dependent work until a successful read while preserving malformed sign-out list recovery from durable token items.
- **Sign Out whose folder-erase marker cannot be written reports success while leaving the session usable (account-session-object Codex review round 4, minor, 2026-12-12):** Sign Out whose folder-erase marker cannot be written reports success but leaves the session usable; it should disable the live session and retry, or report the failure. Fix: disable the live session and schedule a retry while retaining durable ownership evidence, or report the local Sign Out failure to the caller.
- **reset-extra: review findings left open at merge (lead, 2026-12-12):**
  the lead accepted these non-blocking review findings as follow-ups (lane `account-session-object` for the lifecycle ones):
  (a) Failed-write edge: if the server confirms Delete Account but writing `pending-deletes.json` fails, and the person then signs out offline before another request hears `account_deleted`, Sign Out removes the last session reference without recording the deletion debt; when the pending sign-out is later confirmed, the deleted account's synced keys stay on the phone (`AccountLifecycle.swift` ~549-573, 624-633, 829-835). Proposed fix: keep the confirmed deletion in memory after the failed write and require it to be saved before a later Sign Out removes the session reference.
  (b) Test gap: no engine test keeps `signouts.json` unreadable (an I/O error, not malformed JSON) through a background refresh to prove one server sign-out and no duplicate after storage returns (`AccountLifecycleTests.swift` ~686-812).
  (c) Test gap: the Start Fresh limit flow test does not assert `retry_after_s` right after the extra replacement, while all four replacements are in the window, against the second replacement's expiry (`server/internal/flowtest/reset_extra_flow_test.go` ~81-106).
  (d) Doc: `docs/messages-auth.md` §7.8 says a malformed `ended` list compares nothing; a structurally invalid `ended` value (e.g. a JSON object) is refused with 400 by normal JSON validation before the limit check, and only malformed token strings inside an array are ignored (`server/internal/devices/handlers.go` ~158-175).
  (e) Test design: the lifecycle property test (`AccountLifecyclePlanTests`) drives its own gate and executor loop rather than the engine's, checks clean-start convergence every sixth step rather than after each injected failure, and its I4 oracle still filters vault names by account; the Start Fresh "nothing sent" check is recorded after success rather than at the transport.
  (f) UI: `PassportFlow.startNewAccount` loses `.noAccount` when Sign Out fails, so "Use a New Account" disappears until the screen is opened again.
- **Shared-tag rows production lost before 0044 (Codex r1, lane `tombstone-key`, 2026-12-15):**
  0044 cannot bring back a second ban's row of a shared tag that the tag-only key dropped (the tags
  are HMACs under `TOMBSTONE_KEY`, out of SQL's reach), and before this lane no path wrote it again
  for a standing ban. DONE the same day for live bans: `reconcile_bans` writes a banned account's
  missing rows (its methods' tags), never removing one, so the first hourly run after the
  promotion repairs them. OPEN for deleted ones: a deleted banned account that lost its row of a
  shared tag before 0044 gets it back only at a restore (its `banned/` object holds it); the job
  does not write it from the object, which may be a stale one of an earlier ban (Codex r2). Only
  reachable when two accounts with one canonical address were both banned before 0044 and the
  second was then deleted. `plain-server status` lists each such ban ("deleted ban's object holds
  n tags its tombstones lack"); the owner decides (a restore would write the object's tags).
- **`reconcile_bans`: the job's own bucket write can stall (Codex, lane `server-followups`, 2026-12-15):**
  the job decides under the ban's locks, but its DELETE or PUT of `banned/<id>.json` can stall past
  its 3 s timeout and land after the transaction let go of the locks, after a later `ban` or `unban`
  wrote the object. The next hourly run repairs it from the database, so the exposure is a restore
  run inside that hour (the restore then follows the stale object). The same race already exists
  for `ban`, `unban` and `appeals reverse` (moderation-cli "Known residual"). Owed: conditional
  writes (If-Match on the object's ETag read under the locks), which `bucket.Store` does not offer.
- **Plain Team, Codex r33 left for the lead (team-friend-design, 2026-12-15):** (a) the bot keeps an AI answer in the owner's reading log when it queues it, before the phone shows it; an answer that expires unseen (and no fallback `team_log` from the phone) stays readable 30 days though the policy says "the answer shown" (`team_work.go`, `team_chats.go` `logAnswer`). (b) DONE 2026-12-15: `chat_audit` kept the account id, operator, action and time 365 days; the owner chose "cut to 30 days", so the approved reading-log sentence covers it (`chatAuditDays`, docs/decisions.md). Both predate the no-switch ruling (they ran under `PLAIN_TEAM_CHAT_READ=on`); with reading always on they now apply to everyone. Each needs the owner's word: a code change or a policy sentence. (c) Minor: `TestChatLogFromTheApp` ignores the pre-notice question's delivery error (`team_chats_test.go`).
  (d) DONE 2026-12-15 (lead's ruling): the help chat's Info shows the gallery's Links alone; Media and Files are hidden there (docs/state-rules.md). (e) Matrix `duo-inner` on the resizable stand-in (test Mac 1): tapping Plain Team's row in the pane did not open the chat twice, and dev's `ChatGalleryCaptureTests` 1 and 4 failed on the same row; every other row passed. Not checked on the real Duo's inner screen. (g) Codex r35, left for the lead: the app still receives the provider's id (`team_ai_provider`, e.g. `anthropic`) and sends it back in `team_consent`; never shown, but an opaque id would keep even that off the phone (server and bot). A relaunch during a cloud wait answers the question again under the entry's own id, so Abe's log holds the cloud question without an answer and the same question again with the phone's answer (`TeamChat` recovery). A `team_log` whose enqueue fails is not retried (pre-existing for the phone's answers too). (f) Flaky in the lane's run, passed on retry: `ConversationStateCostTests/aSendShowsUnderHideMedia`, `MessagesAdapterTests/canStartCountdownTracksRunningCancelAndExpiry`, `HiddenRevealCaptionTests/aShowDuringHideAgainOpensFromWhereTheCoverIs`; in tier 1, `HiddenMessagesTests/testHideCoversAMessage` and `TabCloseTests/testCommandZUndoesBackAndWindowClose`.
- **Hidden messages, open items from the last review (2026-12-08, branch `hidden-media`):**
  - The Share sheet says signed out while the trust snapshot is gone (Plain removes it when it
    cannot write a new one, so notifications fail closed), and an open sheet does not load again
    when the file comes back. Fix: tell "no snapshot yet" from "signed out" in
    `ShareSession.state()` and reload on the engine's trust notification. Not a few lines in
    `ShareViewController`, so left for its own change. Rare: needs a failed snapshot write.
  - A disk that fails both the snapshot's write and its removal, while reads still work, leaves
    the old snapshot for the notification extension: pushes and its sweeps judge by the hiding
    from before (Codex code round 11, finding 1). Fix: on a failed removal, take the snapshot
    key out of the shared Keychain so the old file no longer verifies, and check that it went.
  - A snapshot key that fails to read and then fails to save is signed with anyway: the file is
    written and counted as written, but the extension cannot verify it once the Keychain
    recovers, so it removes message rows and shows "New message" until the next change or
    forced write (round 11, finding 2). Fix: tell a missing key from a failed read, publish only
    with a saved key, and leave `snapshotInputs` unset otherwise.
