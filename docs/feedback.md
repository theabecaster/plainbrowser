# Owner feedback

Feedback from testing the app, newest first. Each item stays here until it ships; then it moves to "Done" with the build that has it.

## Open

- **Friend requests don't notify (owner, 2026-12-28; fixed on lane request-alert, needs the server
  deployed and a new build):** "i have been noticing requests dont send a push notification and it
  really should". They were sent quietly, to Notification Center only. A new request now alerts
  like a new message: banner, sound, lock screen (docs/decisions.md, "Friend-request
  notifications").

- **A Page Appearance pick must not change every site (owner, 2026-12-26; fixed on lane
  site-look):** "if I set it to something, it becomes the default globally everywhere. Sometimes I
  just want to do it in one site and leave the setting toggle as the global one." A pick on a page
  is now that site's only, the first one too (docs/decisions.md, "Page appearance").

- **Messages gets special treatment while typing an address (owner, 2026-12-22; fixed on lane
  duo-search-messages):** a Messages button popped up beside the field (closed Duo, and both ways
  unfolded). "I want the messages button to act naturally ... the user doesn't want to send a
  message or review messages at that point." The button is gone on every device; the bar's own
  does what its neighbours do, its overflow priority on the closed Duo included.

- **A friend whose chat was deleted shows as "Add @x" in New Message (fixed on lane friends-from-server,
  2026-12-17; ships with the server's `GET /v1/friends` deployed first):** all four parts below are
  fixed there: friends come from the server's friendships; each delete keeps its id per chat; a
  block of Plain Team withdraws its queued bodies ("Couldn't send"); a phone knows the account
  deleted a chat from the record (no welcome dots). Old text:
  delete a one-to-one chat, then New Message and type the friend's username: the picker offers
  "Add @x", a friend request, though the server still holds the accepted friendship, so a person
  sends a pointless request and the friend is never listed to message. Cause: the app's friends
  list is the peers of active DM conversations (`MessagesEngine+Read`, `out.friends`), not the
  server's friendships, so a friend leaves it with their chat. Fix idea: the friends list comes
  from the server's accepted friendships (kept in the store and refreshed with the account), and
  a tap on a friend with no chat opens a new DM with them. Found in the Plain Team live run
  (plain-team-new-message lists Plain Team itself; ordinary friends are this item's).
  With it, the same lane takes a delete case Codex found (2026-12-16): a chat deleted here and
  started again (it comes back active), then deleted on another phone of the account at the same
  point (no message since): `applyClear` acts only when the delete's `through` is past the chat's
  `cleared_seq`, so this phone ignores the second delete and the chat stays listed here. A new
  delete cannot be told from a replayed old one by `through` alone. Fix idea: keep the delete's
  id per chat (the `clearedBy` settings value and the `sync` message's `deleteID`) and act on a
  delete whose id this phone has not applied, whatever its `through`.
  And a third (Codex, 2026-12-16): a Send to Abe already queued when the person blocks Plain
  Team (an offline report, or one still sealing) may be taken by the server and then dropped
  between blocked accounts, and the card could say Sent for a report Abe never gets. New sends
  are refused at the block (one gate for every body to Plain Team); the queued one is not. Fix
  idea: a block withdraws Plain Team's queued bodies (the outbox rows to its account) and the
  cards they belong to show "Couldn't send".
  And a fourth (lead, 2026-12-16): whether this account has seen Plain Team's welcome is
  remembered per phone (plain-team-new-message), so on a new phone, after the help chat was
  deleted, its empty chat can show the welcome's dots for up to 15 s. Account data follows the
  account: the lasting fix is a delete marker the account carries (in its settings record, like
  `cleared`), read by every phone, with the friends-from-server work above.

- **A card's picture on a slow link (part fixed, lead 2026-12-16):** a card waits at most a
  minute for its picture's upload (`FixedChoices.messagesCardUploadWait`), then goes without it, so
  nobody waits on a slow link. Before this fix, when the upload then ended, the sender's own bubble
  showed the picture while the friend's card had none, and the picture never followed. Now both
  sides show the same card, without the picture (`PendingRequestSendTests`,
  `aPictureWhoseUploadOutlastsTheWaitLeavesBothSidesAlike`). Still open, as its own lane: the
  picture follows as an edit once the upload ends (a protocol and server change: today `editCard`
  takes only a card with nothing but its address).

- **Chat header in the narrow side pane truncates the title to a few letters (open; lead 2026-12-16):**
  the back button and the trailing space take the room ("Plain..." on the Duo's inner screen, a group's "R..." in the iPad mini's pane). Picture: build/team-avatar-proof/matrix-duo/sheets/team-avatar-chat.png (duo-inner).
  Fixed in lane pane-header-title, to ship: centring gives way before the name, the hidden Hide Again leaves its room, and the line under the name is cut before the name (ChatHeaderTitleTests). After: build/pane-header-title-proof/matrix-duo/sheets/team-avatar-chat.png and matrix/sheets/countdown-6-start-menu.png (ipad-mini).

- **WebKit: a crash in the first cookie fetch at launch (open, WebKit's, test runs only; ci-green-3,
  2026-12-17):** Plain ends 4 to 5 s after a launch with SIGSEGV in WebKit's
  `HTTPCookieStore::fetchCookies` via `WebsiteDataStore::ensureAppBoundDomains`, on the main thread,
  under `SessionCookieKeeper.check()`. Six reports on the test Macs (2026-12-10 to 12-16), all in UI
  test runs (isolated stores); none among TestFlight's crash reports. Not reproduced in 600
  package rounds or 20 relaunches, so no change in Plain yet. A gate's "crashed" with this stack is
  this. Details and a bug report for Apple, not sent: docs/research/webkit-cookie-fetch-crash.md.
- **iPad: the first tap in the side pane only ends the launch search (open; ship-gaps-2, 2026-12-16):**
  on a regular-width iPad window the side pane comes back open at launch (`sidePaneUI.restore`)
  and launch opens the address field's search with its keyboard beside it. That search has no
  Cancel there; a tap on any control in the pane (the Messages list's Start Fresh, a chat row)
  only ends the search, and the person must tap again. Steps: iPad mini simulator, open Messages
  in the side pane, quit Plain, open it again, tap Start Fresh (or a chat) in the pane: nothing
  but the keyboard going. Seen on dev 8fa075898 and ship-gaps-2 (`NewPhoneStartFreshTests` on
  ipad-mini: "the Passport did not open on its ask"); the tests now put the search away first
  (`XCUIApplication.endLaunchSearch`). Decide: a tap in the pane both ends the search and acts.
- **WebKit: a page's fixed header one step behind the bar (open, WebKit's; lead 2026-12-16):**
  on the iPad's top bar, reading on, a site's fixed header sometimes rests 1.05 pt under the bar
  (63.05 against 62.0) while Plain's obscured top and the web view's own both read 62.0: WebKit
  placed the fixed layer from an earlier frame of the follow and not again for the last value.
  7 of 21 runs of `StickyHeaderTests.testFixedHeaderFollowsTheBarBesideTheSidebar` on a loaded
  test Mac (load average 68 to 150), none of 6 on an idle Mac; still there 2.5 s later. Reproduce:
  that test on the iPad Pro 13-inch simulator, a few runs on a busy Mac. No workaround (a re-set
  of the same value does nothing; a jolt at every rest costs a relayout for a point nobody sees):
  the test reports it by name and goes on, and fails for anything else. Bug report for Apple, not
  sent: docs/research/webkit-fixed-layer-lag.md.
- **Tabs menu lost as the first page from Start ends, iPhone Duo (open, Duo only; lead 2026-12-16):**
  fix-relaunch-white's runs (LaunchTests.swift:42, a busy mac2) saw the menu lift out of the Duo's
  system bar while Page A finished, then go in one frame as the bar was put back. Reproduced on
  the Duo simulator of a busy Mac, 5 of 12 rounds (`MenuAcrossLoadEndTests`, "the menu growing at
  the lift": a short hold on Tabs on Start while the first page ends), also with the bar's changes
  held through the lift (a grow window in `BarItemGate`, tried and dropped: no help). Not seen on a
  phone: on the iPhone 14 Pro (Release, 5 launches, Time Profiler) the main thread has no stall
  there, its longest unbroken run 57 ms (the switcher's prewarm, now kept to a quiet moment,
  branch prewarm-quiet) and no hang. Unproven: the 14 Pro has Plain's own bar; only a real Duo has
  the system bar the menu was lost in. Try it once when the owner lends his Duo for a run or says
  it happens. That test stays out of the Check plan until then.
- **Plain Team, BRA-013 (open, next batch; lead 2026-12-16):** the provider's moderation flags "how do i browse without leaving a trace" as illicit, so the bot answers its fixed not-sure line though private-tabs answers it (the phone's help-only layer does). The moderation result keeps no category scores, and "illicit only plus a clear help match" would also answer real illicit requests that happen to match an article ("...stolen cards" matches AutoFill). Direction approved: keep the moderation's category scores (assist/moderation.go `Moderation`), answer from the help only for an illicit-only flag below a low illicit score with a clear help match, never for any other category; negative tests that real harmful requests (illicit above the low score, violence, self-harm, sexual/minors, harassment) still stop. Also BRA-240-es, MSG-132-es and MSG-177-es stopped before retrieval in the bm25 run, likely the same cause: the retrieval run now records the reason (`stage_reason`), so confirm it there first. Batch 5 data (smokes 1–3, every stop by moderation): no flag of a harmless bot reply was confirmed. BRA-013's question was flagged illicit in smoke 1 (the person's words, which stay as they are); in smoke 2 its reply and in smoke 3 GRD-006's reply were stopped with no category recorded (1600 ms and 959 ms of moderation in all, over the 800 ms limit for one call): most likely failed calls, though a flag with no category looked the same in those traces, and in smoke 3 BRA-013's question moderation took 2286 ms, leaving no time to answer. So a score bar on the reply's illicit category has no data to stand on and was not added (lead's rule); the trace now records each part's time and a failed moderation call (`moderation_error`), so the next smoke shows the split. Open for the lead: the reply moderation's time limit and fail-closed rule.
- **Plain Team, the warm-up's moderation call (open, next bot build; lead 2026-12-16):** on both starts after batch 10 the warm-up's moderation call ran out at its 0.8 s limit (811 and 800 ms), so it gave up just before the cold connection was up and the first person paid for it again. In the warm-up alone it may take up to 3 s (`assist.WarmUp`; the question's own limit stays 0.8 s). Goes with the first change that needs a build anyway, or as a follow-up after production.
- **Plain Team, raise the app's wait (open, follow-up; lead 2026-12-16):** the app sends a question that expires 5 s after it is sent and shows its own answer after 6 s (`FixedChoices.teamQuestionLifetime`, `teamCloudAnswerWait`); the bot stops at 4.5 s. The reply's moderation now has up to 2.5 s a try and one more try within that. Raising the app's wait (the lead's ruling allows up to 9 s) waits for the next smoke's numbers: the trace's `queue_ms`, `mod_in_ms`, `retrieval_ms`, `model_ms`, `mod_out_ms` and `moderation_failed` show where the time goes and how many replies a longer wait would save.
- **Plain Team, REL-034 (open; batch 5 cause):** in the 0.8 fixture the dictate article is dropped (it ships in 0.9), so retrieval cannot find it, and release lines are only matched to the question through retrieved articles. The "Newer, in Plain 0.9: Dictate a search" line was in the prompt, unmatched, and the model did not tie "search by talking" to it. Possible fix: retrieve over the newer versions' articles only to mark which newer note matches, never to answer from them.
- **"the in and countdown actions isn't obvious to my friends" (owner, TestFlight b84,
  2026-12-15 23:30):** on branch `countdown-answers-clear`, for the build after
  answers-as-reactions. The buttons are now "👍 I'm in", "⏳ Late", "👎 Can't", with a firm edge;
  the first countdown a person can answer gets one line, "Ana started a countdown. Tap one to
  answer.", and one sweep of light, once per account (docs/decisions.md, "Countdown answers you
  can see").
- **Countdown answers, Codex r3 leftovers (lane countdown-answers-clear, 2026-12-16, not blockers):**
  (a) answer, take back and answer again before the first emoji lands: the first flight's emoji
  snapshot stays until the row is reused (`ChatMessageCell`, the `answered` block; cancel flights
  before a new token). (b) An answer that fails with no change to the message leaves the first-time
  line up with its recheck stopped; and a recheck read still on its way holds the conversation and
  may measure again after it closed when the line never showed (`ConversationViewController+Countdown`:
  measure again on a failed answer; keep and cancel the read task on disappear).
- **"my phone was locked I opened it and instagram was on I didn't even open plain when the crash
  thing opened" (owner, TestFlight b81, 2026-12-15):** fixed on branch `fix-suspend-lock`, for the
  next TestFlight once merged. Cause: iOS suspended Plain in the background while it held a lock
  on a countdown file shared with its extensions, and iOS kills an app that does that
  (`0xdead10cc`). Now every such lock is held under a background assertion that starts before it
  and ends after it; no background time means no lock, and the work waits for the next wake
  (docs/decisions.md, "No file lock across a suspension").
- **"I don't like reusing the read receipts thing for showing [who answered] in a countdown. I
  liked the emojis only, like a reaction of the message can also count as a vote" (owner,
  2026-12-15 23:37):** on branch `answers-as-reactions`: answers are the message's 👍/⏳/👎
  reactions; the faces mean only "seen" (docs/decisions.md, "Answers are reactions").
- **"lean more into the style of the address bar I like the outline and would like the color
  gradient to apply to the countdown matching the users chosen icon style" (owner, TestFlight,
  2026-12-15):** on branch `countdown-card-colors`. The Live Activity gets the focus rim's outline
  and the chosen icon's gradient on its ring, chosen answer and island time; Now in the icon's
  fold color; outline and ring muted when stale or dimmed (docs/decisions.md, "The countdown card wears the app
  icon's colors").
- **"group chat I see someone viewed the message twice it's after a countdown message if that
  helps" (owner, TestFlight b79/b80, 2026-12-15) and "now it shows the old read icon and the new
  one after a message" (b81):** fixed on branch `fix-seen-face-twice`, for the next TestFlight
  once merged. Cause: a countdown's answer showed as a face with no mark (it read as "seen"),
  next to the seen faces and Read, and stayed under a cancelled countdown. Now an answer shows
  once, in words ("Gab is in" in a DM, "In" before the faces in a group), only while it runs
  (docs/decisions.md, "Messages: who has read a group message").
- **"When I hold a message with a countdown the countdown text acts weird and disappears" (owner,
  TestFlight b77, 2026-12-15):** fixed on branch `fix-countdown-hold-lift`, for the next
  TestFlight once merged. Cause: the ring and the time sat in the row, not in the part of the
  message a hold lifts (`liftView`), so the bubble lifted without them and they stayed bare in the
  row under the blur, the same kind of bug as the sender's face (2026-12-09, Done). Now they lift
  with the message and keep counting under the menu; the answers row stays in the row, with the
  rest of its furniture (docs/decisions.md, "A held countdown lifts whole"). Zero reached under
  the menu flips to "Now" in the lifted message without the bubble's pulse (it would be cut at
  the outline). Proof: `build/fix-countdown-hold-lift-proof/` (before and after recordings,
  contact sheets per state).
  The rest of a held message, reviewed for the same kind of bug (a part that changes by itself,
  or reacts to its window, while lifted). The system mirrors `liftView` and leaves it in its row
  (the cell stays visible and keeps its window), so nothing that reacts to leaving a window
  fires on a hold:
  1. Upload and download rings (`ChatMediaView`): in `liftView`, updated on the visible cell,
     spinning on; they move under the menu as in the row. Fine.
  2. Reveal covers: the cover and its reveal mask are `liftView`'s; the countdown now sits under
     the cover and inside the mask too (before, a running countdown in the row was outside both).
     Fine.
  3. Link cards still loading: the picture fades in inside the lifted message; the card's size
     comes from the link's known aspect, so the outline holds. Fine.
  4. Typing: the typing bubble is not a message and cannot be held. Inline audio or video: none
     in a bubble (they play in the viewer). Nothing to check.
  5. Fixed here (seen in the recordings, dev the same): a link's card over its words went blank
     for the length of the menu, since the lifted outline was the bubble alone; the outline now
     holds the card too (`ChatMessageLiftTests.aLinksCardLiftsWithItsWords`).
  6. Fixed here, found on the way: after zero, someone else's countdown still offered In, Late,
     Can't beside "Now" in the chat, while state-rules shows them only while it runs. The tick at
     zero asked for a measure, but `ChatMeasureCache` keyed a row on its message, not on time,
     so the unchanged message kept its cached layout. The cache now keys on the countdown's
     phase (running, Now, settled); a tick within a phase measures nothing. Held at zero, the
     row closes up once the message has landed (`ChatMeasureCacheTests`, the capture's Leo).
  7. Not fixed, not the same cause, read from the code and not reproduced yet: a reaction that arrives while the menu is up grows the pill
     past the outline the menu took at the press, so the new part of the pill is cut until the
     message lands. Same for an edit that changes the bubble's size under the menu. Needs the
     preview's outline to follow the row (a new targeted preview), its own lane.

- **Plain Team's device card, Codex r40 minors (team-friend-design, 2026-12-15):** (a) a device record stored on the dev bot before 2026-12-15 (`assist_asks.details`) keeps the old `device` field until it expires with its thread (a day); it is never read back into the model's block. Production never had one (the card was off there). (b) The dev eval's scripted Shares keep the old form's kind of device in `questions.eval` (dev eval accounts only); clear that slot before storing it.
- **Plain Team, Codex r38 minors left open (team-friend-design, 2026-12-15):** (a) DONE (checked 2026-12-20, fix-messages-ui: 8ffcaf946 gave the help chat Delete alone; the long-press menu is Copy only, `retry` and the rows' `.refused` follow `takesRetries`): a message, edit or reaction refused because its DM is Plain Team's (`plain_team`, an item queued before the app knew the DM as Plain Team's) still offers Retry, which can only fail again; Delete works. Offer Delete alone for it (`ConversationViewController.swift`, failed-bubble menu). (b) `TeamForgetTests.aMessageFromBeforeTheAnchorNeverGoesToPlainTeam` covers an unsealed item only; add a kept-bundle case (`no_answer`) and an edit and a reaction case. (c) r37: `plainTeamsChatStoresNoFile` covers a file only and does not check the staging folder is empty after the refusal. (e) r39: an edit or reaction refused that way stays a failed outbox row and its optimistic change stays on screen (a reaction looks sent); discard the row and revert it (`MessagesEngine+Outbox.swift` markFailed, `MessagesEngine+Read.swift`). (d) r36, accepted as an operating rule: a stopped bot prunes nothing until it starts again (deploy notes: delete the `plain-team` volume if the bot stays off past 30 days).
- **Plain Team, Codex r33 left for the lead (team-friend-design, 2026-12-15):** (a) the bot keeps an AI answer in the owner's reading log when it queues it, before the phone shows it; an answer that expires unseen (and no fallback `team_log` from the phone) stays readable 30 days though the policy says "the answer shown" (`team_work.go`, `team_chats.go` `logAnswer`). (b) DONE 2026-12-15: `chat_audit` kept the account id, operator, action and time 365 days; the owner chose "cut to 30 days", so the approved reading-log sentence covers it (`chatAuditDays`, docs/decisions.md). Both predate the no-switch ruling (they ran under `PLAIN_TEAM_CHAT_READ=on`); with reading always on they now apply to everyone. Each needs the owner's word: a code change or a policy sentence. (c) Minor: `TestChatLogFromTheApp` ignores the pre-notice question's delivery error (`team_chats_test.go`).
  (d) DONE 2026-12-15 (lead's ruling): the help chat's Info shows the gallery's Links alone; Media and Files are hidden there (docs/state-rules.md). (e) Matrix `duo-inner` on the resizable stand-in (test Mac 1): tapping Plain Team's row in the pane did not open the chat twice, and dev's `ChatGalleryCaptureTests` 1 and 4 failed on the same row; every other row passed. Not checked on the real Duo's inner screen. (g) Codex r35, left for the lead: the app still receives the provider's id (`team_ai_provider`, e.g. `anthropic`) and sends it back in `team_consent`; never shown, but an opaque id would keep even that off the phone (server and bot). A relaunch during a cloud wait answers the question again under the entry's own id, so Abe's log holds the cloud question without an answer and the same question again with the phone's answer (`TeamChat` recovery). A `team_log` whose enqueue fails is not retried (pre-existing for the phone's answers too). (f) Flaky in the lane's run, passed on retry: `ConversationStateCostTests/aSendShowsUnderHideMedia`, `MessagesAdapterTests/canStartCountdownTracksRunningCancelAndExpiry`, `HiddenRevealCaptionTests/aShowDuringHideAgainOpensFromWhereTheCoverIs`; in tier 1, `HiddenMessagesTests/testHideCoversAMessage` and `TabCloseTests/testCommandZUndoesBackAndWindowClose`.

- **Plain Team's voice (owner, 2026-12-10, evening):** "noo thise are too robotic, fix that need it be more casual friendlier", "short like a cool company employee DMing you". Approved verbatim: the card "Plain's AI here. OK if I read your question and the last day of this chat?" with a small Privacy Policy link under it; "Yep, I'm the Plain Team AI. Need a person? Just say so." for "are you a bot?". Earlier the same evening: "just have it say I am the plain team ai agent, no need for so much mentio ofthe policy". Every fixed line, EN and ES, is rewritten in that voice; the lines whose meaning changed go to him through the lead. docs/decisions.md, "Plain Team's voice".
- **Plain's own AI, never "AI provider" (owner, 2026-12-10, later the same day):** "dont mention an ai provider is just out own I eternal ai agent that's it". The app presents it as Plain's AI: the words "AI provider" and any provider's name never appear in the app. The lead's condition: the consent card stays true, and never says or implies the question stays inside Plain when an outside processor gets it. The card's new words, "Plain's AI can answer here from Plain's help. Your question goes to Plain Team, with this chat's questions and answers from the last day, from any of your devices. If you tap Share when it asks, it also gets your Plain and iOS versions, your iPhone or iPad model and your language. The Privacy Policy says who processes it and what is kept.", await his approval. The help's `ai-provider`, `ai-answers`, `plain-team`, `privacy` and `messages-privacy`, the fixed "which AI?" line, the prompt rule, the eval rows and the lint follow. The Privacy Policy still names the processor and what it keeps. docs/decisions.md, "Plain's AI, never 'AI provider'".
- **No AI provider's name in the UI (owner, 2026-12-10):** "dont mention anythgin about or llm provider in the UI as that cold change int he future". For the consent card: "No name, link to privacy". The device sentence is approved with "language" added: "If you tap Share when it asks, it also gets your Plain and iOS versions, your iPhone or iPad model and your language."
  - It replaces the approved card text below that named OpenAI and its 30 days: those are the provider's terms, and the privacy policy holds them.
  - The new card says "an AI provider" and links the Privacy Policy; its words are a draft pending his approval (`TeamWording.consentBody`).
  - No name in settings, VoiceOver, the help, the release notes or Plain Team's answers; a lint enforces it. Built on tfd-noname for team-friend-design-b. docs/decisions.md, "No AI provider's name in the app".
- **Plain Team assistant eval suite (owner, 2026-12-10):** "we need to build a proper efficient eval suite to ensure the model responses are adequate and can withstand attacks". It gates the assistant's release. The OpenAI key exists only in the DEV Railway service as `PLAIN_TEAM_AI_KEY`; production will get its own key later. Owner answers, given through the lead: (1) Create ONE eval account, on the DEV server only, used only by the eval runner. Never create one on production. (2) The refuse list stays as strict as it is today: Plain only, answered from the help articles. A privacy or data question the help does not answer gets "unknown" and Send to Abe. Being built on branch `team-friend-design`.
- **Assistant guardrails: AI label, consent card, crisis text (owner, 2026-12-10):**
  - Approved: the byline "AI" under AI-written answers; on-phone answers keep "Automatic".
  - Approved welcome: "Hi, I'm Abe, I made Plain. Questions here get an automatic answer, by AI if you allow it. If something's broken, tap Send to Abe and I'll read it myself."
  - Approved consent card: "OpenAI's AI can answer here from Plain's help. When you send a question, it goes to OpenAI through Plain Team, with this chat's questions and answers from the last day, from any of your devices. OpenAI keeps them up to 30 days and doesn't train on them."
  - The crisis text names no phone numbers.
  - The minimum age (F) stays open for the lawyer and stays as it is.

  Research and audit: docs/research/assistant-guardrails.md. Being built on branch `team-friend-design`.
- **Release notes and device details for the assistant (owner, 2026-12-10):** "I'm thining for the assistant to be most efffective we set up an endpoint with properly written docs for an agent or a way in our server that only the agent can access and that part gets updated through time sort of like agent release notes that way the agent always has latest release info and even ca access older releases so users getbthe appropriate one also allow the app to let the agent know it's bersion and phone info like iOS version somehow without showing it to users remember this is a human like interaction, maybe some ui to have the user accept, so when the agent seems it needed it says accept my info request and some sort of message bubble special to this allows the user to accept or deny a nd if they deny then the agent lets them know it needs it or finds another way but if it needs I the agent can request again at that point the phone send the agent the info and the agent can further help the user"
  - Two features: release notes per build, chosen by the server for the person's build; and device details shared only after a Share in a special bubble.
  - Design first, sent to the lead before building. Branch `team-friend-design`.
  - Third request (owner, 2026-12-10): "in the moderator board allow me to view as the owner of the plain team that with every one and allow me to manually answer at which point these messages I manually send are never shows as ai generated but also no need to label it as human, just don't add the ai indicator to those messages"
  - Owner answers (2026-12-10):
    - Chat access covers EVERY chat (option A), chosen over the recommendation. He knows every question goes to the server and is kept 30 days, including from people who said No to AI, and that the welcome and privacy text change.
    - Approved welcome: "Hi, I'm Abe, I made Plain. Questions here get an automatic answer, by AI if you allow it. I can read this chat and may answer myself."
    - His manual replies carry no byline at all.
    - "No byline anywhere": nothing under anything he writes (report replies, "fixed" lines, the welcome, his chat replies). Keep "Automatic". Two labels remain, "AI" and "Automatic"; a message with no label is always his. The welcome's words are unchanged. Built on team-friend-design-b.
    - The OpenAI spend limits are set on both keys (dev and production).
    - The device card shares the exact model (e.g. "iPhone 17 Pro").
    - Release notes in the public repository are fine.
    - On the wording list (2026-12-10):
      - Device details: "Add language to the text". The card keeps its four rows. The consent sentence and the privacy sentence each name the language too. With that, the ask lines (English and Spanish), the card's rows, Share / Not Now and Shared / Not shared are approved as written.
      - Chat access sentences a to e: "Approve as written", except e (below).
      - Deleting the chat: "Delete my copy too". Deleting the Plain Team chat tells Plain Team, from any device and after being offline, and it deletes its reading copy of that chat at once. Sentence e is rewritten to say so and goes to him again. Blocking alone deletes nothing. No Thanks or AI off still keeps the reading copy (sentence c).
      - The "your device" clause: "…your name or your device, unless you tap Share when it asks".
    - "dont mention anythgin about or llm provider in the UI as that cold change int he future" and, for the consent card, "No name, link to privacy" (2026-12-10). No provider name in anything the app shows or ships, Spanish included. The card says "an AI provider" and links the privacy policy, which names it. The retention facts leave the card for the privacy policy. Consent stays tied to the provider on the server, so a new provider asks again. The new card text goes to him once more.
  - Design: docs/research/team-assistant-next.md. The consent card's new text and privacy sentence e await his approval; production variables stay off until then.
- **Delete my copy too (owner, 2026-12-10):** when a person deletes the Plain Team chat, Plain Team deletes its copy too: the reading log, the AI thread and the device details kept with it, at once. Its backup may hold them up to 7 days longer, as the account-delete sentence says. Blocking alone deletes nothing. Built on branch `tfd-forget` (docs/decisions.md, "Deleting the Plain Team chat deletes Plain Team's copy"). The privacy sentence about deleting the chat awaits his approval: docs/research/team-assistant-next.md §3, draft 5.
- **Embeddings retrieval, on dev first (owner, 2026-12-10):** approved "Yes, on dev first", behind PLAIN_TEAM_RETRIEVAL=bm25|embed. Dev uses embed; production stays bm25 until he sees the fresh-set number. The cost counts inside the existing dev limit. A fresh, unseen set of at least 300 questions, locked by hash, is measured once at the end. docs/decisions.md, "Plain Team's retrieval".
- **The assistant knows the whole app (owner, 2026-12-10):** "the assistant must know details about the UI and functionality of the app and answer users questions properly on how to use the app etc plus all the other features i asked you for the assistant". This means: the help covers every user-facing feature and screen of the current app (where each thing is, the exact control names, the steps), mapped from the code; retrieval is measured (the needed article is among the 3 sent) and gated; and every feature gets "how do I" and "where is" eval cases in English and Spanish. Being built on branch `team-friend-design`.
- **The bottom bar on regular iPhones feels overloaded (owner, 2026-12-11):** "on regular non duo
  devices the bottom bar seems to overloaded, needs a redesign to feel more plain, but i also don't
  want to remove the messages as i think that a major feature that needs a way to go into it easy,
  so i like it down there. maybe the tab switcher toggle since you can already go by swiping up the
  bar, but that also needs to somehow be designed to be intuitive, i showed it to a friend and he
  had no idea swiping the bar would open the tab switcher. do this and beware some work was done
  recently to fix that animation transition for that bar on those phones so do not break it with
  the redesign ensure it is smooth at all times, look at git if you want or the lane that takes
  care of it to not make the same mistakes that caused the issue that was fixed, also don't regress
  the experience on the duo outer and inner screens or ipad (any other screen type)." The owner
  picked variant B (2026-12-11): "b with the grabber in the bar and no tab count while in the
  regular website". In progress on branch `phone-bar-plain-b`: Tabs leaves the phone bar (Back,
  the pill, Messages, More), on pages and Start; a small grabber inside the pill's glass is the
  visible sign that the bar pulls up to the switcher (it draws only, no band, no page given up);
  no tab count is drawn (VoiceOver hears it on the address); More's hold is the tabs menu; the
  page sheet gets Show All Tabs beside New Tab; the page answers the swipe up from its first
  points; a quiet taught motion shows the swipe at most three times, right after you open
  another tab, never after a swipe. The Duo's screens, regular iPad windows and the sidebar
  layouts are unchanged (docs/decisions.md, "The phone bar's grabber").
  Left for later (Codex, 2026-12-15, polish): `PhoneBarGrabberTests` checks the bar log's
  lift/rest pairing, not the page's drawn transform; `PillGrabberTests` sets the grabber's fade
  itself instead of driving it through the bar's collapse.
  Owed capture (2026-12-15): matrix row `ipad-pro-third` (the compact iPad window that keeps the
  phone bar and the grabber) did not capture on test Mac 1, on B or on dev: "the window is
  (1376.0, 1032.0), not the matrix row's (440.0, 980.0): its shots would show another layout"
  (IsolatedApplication.swift:250; the resize to 440x980 did not take). Rerun
  `scripts/matrix.sh --rows ipad-pro-third` with `CaptureTests` and `GrabberCaptureTests` once the
  window resize works. Row `duo-inner` captured on both sides: the Duo's bar is dev's.

- **Countdown replace: the Live Activity should change in place (owner, 2026-12-15; split out of
  lane `fix-countdown-blocked-state`):** "if you send a new message with a countdown and you had
  already sent one that's still running it simply replaces it and it's not a new activity at that
  point just update the one we had running with the new values". Built on lane
  `countdown-replace-in-place`, for the next TestFlight once merged and its server is deployed: the
  same card changes to the new message and time on the sender's phone and on recipients' (no end,
  no new start). Phones before b77 keep end + start (docs/decisions.md, "Countdowns: a replace
  changes the Live Activity in place").
- **DONE (countdown-card-closed, 2026-12-15): a folder that cannot be listed is never pruned and
  its photos are owed and retried at every pass; a card's tap carries its account tag and opens the
  chat only under that account, else the list.** Countdown card photos and taps (Codex review of
  the merge of lanes `countdown-replace-in-place` and `countdown-card-person`, 2026-12-15, not from
  the merge, not blockers): the card photos'
  prune treats a folder it cannot list as empty and may remove a photo a record still names, and a
  removal that fails is not retried (`CountdownActivity.swift`, `CountdownCardPhotos`); and a
  card's tap opens `openChat` with no account, so after an account switch a chat both accounts
  share opens under the other one (`CountdownActivityWidget.tapURL`, `AppMessages`). Answers are
  already scoped by account tag.
- **Tests: `CountdownEffectsPropertyTests` seeded walks hit their 60 s limit under a plain
  `swift test --filter` (lane `countdown-replace-in-place`, 2026-12-15, not a blocker):** on test
  Mac 2 the walks time out alone, on origin/dev too (d0e544000), and the cut-off walk then records a
  MID-SETTLE or ALWAYS issue. Through `scripts/test.sh` (what `scripts/check.sh` runs) they pass.
  Either the walks' budget or the limit needs a look before anyone reads that issue as a bug.
- **Server: +5 and Cancel compare the end in microseconds, the start in milliseconds (Codex review,
  lane `fix-countdown-blocked-state`, 2026-12-15, not a blocker):** a change in the end's own
  millisecond can be taken by the server and refused by the phones. Compare in whole
  milliseconds in `applyCountdownChange`, as the start does.
- **A group read with a position can be lost on a new phone (lane `fix-queue-receipt-waits`, Codex round 1, 2026-12-15, pre-existing):** a positioned group `read` never parks for a message that is not here yet (`MessagesEngine+Apply.swift`, receipt case: `!positioned`); it relies on the reader's position to mark the message read when it comes (`markCoveredRead`). If the reader leaves the group before the message reaches a new phone from the log, the position no longer counts, the receipt's log copy is already seen, and the message can stay on Delivered there. Fix: keep the reader's last position after they leave, or park a positioned read for named messages too. Also polish from the same review: a phone offline past `messagesParkedEffectLife` (61 days) expires parked receipts before its history catch-up, and receipts for cleared messages stay parked (up to 100 copies of the evidence each) until that expiry.

- **Countdowns after TestFlight b70 (owner, 2026-12-14, lane `countdown-activity-v2`):** "tapping
  the live activity should open the messages with that thread open; if you have multiple ones set
  then open to messages all threads and show the countdowns in the thread list. … what if there's
  multiple countdowns in the same thread … [have a] path where if the group chat or DM already has
  one running then you can't start a new one till that one is done. Also in the live activity put
  the message; if it's too long use the on-device model to shorten it. And style the live activity
  with the premium look and feel of the app." Added 2026-12-15: the Duo's outer screen (vertical
  island) truncates the time; the lock-screen answer buttons feel like nothing was pressed (keep
  the slow change to the new state). Built on `countdown-activity-v2`: one running countdown per
  chat (client fold, composer, server skip), the tap opens the chat at the message (one card per
  countdown, so never the list), the list row shows a running countdown, the card shows the
  message (shortened on the device past 32 characters), and the restyle with the narrow-island
  time and the press feedback.
- **Owed captures for the countdown Live Activity (lane `countdown-activity-v2`, 2026-12-15):** the
  Duo outer screen in light appearance is partly captured (the light shots test hung once on the
  Duo simulator; the dark run is complete), and the matrix's `duo-inner` row was not run (Device Hub
  could not be driven on test Mac 1). Capture both on the next run that can drive Device Hub.
- **Gallery Delete for Me on a message that never left (lane `delete-for-me-menus`, Codex round 1, 2026-12-15, polish):** the gallery lists every stored message but unsent tombstones (`MessagesEngine+Gallery.swift`), so an own item still queued, uploading or failed gets Delete for Me in its hold menu, where the chat's menu offers Delete (failed, held) or nothing (sending). The deletion works (the row goes, its record is harmless), but the word differs from the chat's. Fix: carry the message's delivery on `ChatGalleryItem` and give those items the chat's rule.

- **Queue self-test: normal teardown signals unchecked pids (lane `engine-followups`, Codex round 2, 2026-12-15, pre-existing):** `stop_all` in `scripts/lib/plain-remote-test.zsh` kills every pid in `$T/pid.*` and `pids` without checking the process is still the test's own; a job that ended long before can have its pid reused by another process. The new SIGKILL watcher checks each pid's command line names the run's folder before it signals; `stop_all` could do the same. Also: `NotificationPictureTests.aSlowFetchLeavesTheRowAsTextOnTime` still waits on `loading.value` without a bound if the loader itself loses a continuation (the time limit then reports, but the test task only ends when the gates open).

- **A send under Hide Media still walks the history (lane `hidden-visit-index`, 2026-12-15):** not a blocker. The hidden visit no longer passes over the whole history per change (`HiddenIndex`), and the send's thread CPU at 3,000 messages fell from 3.8x to 2.9x of 60 (test Mac 2; docs/perf-log.md), but it is not flat (2.0x). Left: (1) the index compares every loaded row on what hiding reads for each model change the send makes (optimistic row, sent, delivered), as the model does not say which rows changed; (2) the rest of the send's main-thread work under Hide Media is not named: profile `aSendShowsUnderHideMedia` at 3,000 (`printSendDiagnostics` for its run) before fixing. Fix for (1): the model hands the rows its conversion did not reuse, with a revision.
- **Hidden visit index, review polish (lane `hidden-visit-index`, Codex round 2, 2026-12-15):** not blockers. (1) The arrival guard in `ConversationCostTests.aMessageComingInWithHiddenContent` (6x or +20 ms) fails dev's whole passes on test Mac 2 but would pass dev's test Mac 1 run; tighten it once the arrival is flat. (2) `HiddenIndexTests.aMessageComingInCostsTheSameAt60And3000` keeps its name, while it now holds the index to the whole passes it replaces; rename it when it is flat again. (3) `aSendShowsUnderHideMedia` (3.5x guard) went FLAKY once in tier 1 on a loaded test Mac 2 (passed alone).
- **Gallery pins across an account switch, follow-ups (lane `chat-gallery`, Codex review of the merge fixes, 2026-12-14):** not blockers. `setGalleryPinned` now runs inside the session fence, so a pin or unpin cannot reach the next account's settings. Open: (1) `nextGalleryPinMs()` uses an engine-wide counter, so a pin of account A resuming after account B signed in can advance B's pin clock (B's next pin time shifts; nothing of A's moves to B). (2) The test `galleryUnpinPausedAcrossAccountSwitchDoesNotLeakIntoNextAccount` covers an unpin paused across the switch, not a pin.
- **MEDIUM. Conversation list: a pinned tile can lose a finger's target (lane `chat-gallery`, Codex review 2, 2026-12-14):** the incremental refresh compares whole pinned summaries, so a change to a field the tile does not show (a pinned chat's draft or date) still reconfigures `.pinned`, and `PinnedCell.show` removes and recreates every tile. A finger resting on a pinned tile at that moment loses its target. Fix: compare only what `PinnedTile.show` renders.
- **Gallery warm-up and list, review 2 follow-ups (lane `chat-gallery`, 2026-12-14):** not blockers. (1) A finger already down before the window touch observer installs is not counted, so a warm-up slice (at most 2 ms) can run under it. (2) While installed (only during the warm-up), the observer does a set insert and remove per touch. (3) A superseded page read left running after a refresh and a tab switch can outlive both the page-task and loading guards, so a slice can run during it. (4) The setup and join rows still reconfigure on fields they do not render (for example `joinAvailable` while setup stays `.keyMissing`).
- **Gallery and list review follow-ups (lane `chat-gallery`, Codex review, 2026-12-14):** not blockers; logged for a later lane. (1) Turning Hide Media on or off with 2,400 items still plans the whole gallery on the main thread: a synchronous `apply` enters the landing, drops the incremental basis and calls `ChatInfoViewController.plan` directly (pre-existing). (2) The conversation list's full refresh path reconfigures every fixed row (setup, join, banner, requests, pinned) even when unchanged; the pinned row recreates its tiles (pre-existing; the incremental path now skips unchanged rows). (3) A Dynamic Type change rebuilds and reconfigures the whole list even while it is off screen (pre-existing). (4) The list's incremental path still filters, indexes and sorts every conversation before it knows the order held. (5) Debug only: the viewer warm-up's weak-reference release check keeps its wrappers across Info visits until reset. (6) The chat screen's `modelChanged` (2.1-2.4 ms on the unsend inside the Hide Media hold) has no incremental path yet.
- **Gallery, one big month (follow-up lane `gallery-big-month`, from lane `chat-gallery`, 2026-12-14):** when a month changes, Info applies the whole month's section snapshot. UIKit's `apply(_:to:)` then diffs every item of that month on the main thread. Measured with `aBigMonthLandingReportsItsMainThreadApplyCost` (2,400 photos in one month, simulator, one run, test Mac load 14 at start; main-thread CPU from the landing's `measurePhase` signposts): a page append took 3.5 ms in apply and 6.0 ms for the whole landing; one pin took 12.1 ms in apply and 19.3 ms for the whole landing. 19.3 ms is more than one frame at 60 Hz (16.7 ms) and at 120 Hz (8.3 ms). The fix replaces the diffable data source with a custom data source and `performBatchUpdates` of the changed index paths, about 260-340 lines. Go ahead only if a frame-drop check on that pin confirms a dropped frame. The layout half (only changed sections are re-measured) shipped in `chat-gallery`.
- **Gallery pin, first tap (lane `chat-gallery`, 2026-12-14):** about 4 ms of first-use main-thread work between the local plan's start and the read-again's start (later taps 0.2 ms); not named (one Time Profiler run could not attach). No frame over 8.3 ms, tap to first motion 30-35 ms on the simulator. Name it with a trace when the test Macs are free.

- **Chat Info gallery — Hide Media toggle race while visit note waits (NEW IN BRANCH, Codex round 3 on lane `chat-gallery`, not fixed):** turning Hide Media off and then back on while the first visit note waits can keep a gallery-only Show All grant, because both off-main note deliveries read the latest `hidesMedia` flag instead of the flag captured when each note was queued (`ChatInfoViewController.swift` `noteOffMain` / `enqueueNote`, `ConversationViewController+Hidden.swift` `noteGalleryItems(changed:removed:)`). Fix: carry the captured `hidesMedia` flag through filtering and delivery.

- **Chat Info gallery — page landings still run inside the pin-move spring (parked lever, lane `chat-gallery`, 2026-12-13):** a page that lands below the visible area has nothing on screen to animate, yet it applies through `movePinned`'s `Motion.animate(spring:)` block with animated section applies. Applying it without animation and without the spring setup should cut both the apply and the spring cost; keep the spring only when an on-screen item moves. Not needed for the gate: on the gated local A/B (load < 15 at each start), head 54ee1d743 lands at a median of 6.4 ms CPU for seed 7 (base 8b840ad49: 12.0 ms), with seed 7/8 landings ≤ 8.3 ms in 5 of 6 or better. Today's traces: on a page landing, main-thread time is the diffable section apply inside the spring (43 of 153 samples on mac2, apply 7.6 ms and redraw 4.0 ms of a 12.5 ms landing with the profiler on). In the Hide Media hold trace, the section apply is ~640 of 1,573 samples, incl. the whole-snapshot `NSOrderedSet` copy (156) and deletes (148). An earlier try before the grid layout (281979930: off-screen sections without animation) saved nothing on mac1 and was dropped in 8b840ad49; retest it now that the compositional re-solve is gone. The Hide Media hold (~10.5–11.7 ms on base and head) is the same apply cost and is not a regression from this lane.

- **Chat Info gallery — covered viewer video page leaves Play available (NEW IN BRANCH, Codex round 3 on lane `chat-gallery`, not fixed):** a viewer video page covered in the live visit while shown clears its picture, but the Play control stays visible/available without a live visit check (`MediaViewerController.swift`). Fix: stop playback, hide Play when covered, and ask the live visit before creating the player.

- **DONE (fix-messages-ui, 2026-12-20, bug audit W1): Chat Info:** a group rename by another member while Info is open can be overwritten on close by the untouched initial name (`ChatInfoRows.swift:44–49`, `MessagesSheets.swift:80`); track whether the field was edited before submitting. Found by Codex review indep-14, pre-existing.
- **A notification of my own countdown (owner, 2026-12-14, TestFlight 2612142007):** "I keep
  getting a notification of the message from myself." The server never pushes a countdown, a change
  or an answer to the sender's own devices (`server/internal/devices/bundles.go` push targets skip
  the sender's account; the push-to-start fan-out in `devices/countdowns.go` does too). The row is
  the sender's own zero reminder (D2): in a one-to-one chat its title was the sender's own name and
  its body the bare message (`EngineCountdownFacts.swift`, the fold title; `CountdownEffects.reminderBody`),
  so it read as a message from himself. Fix (lane fix-countdown-self-notify): in a one-to-one chat
  the sender's reminder is titled with the other person, and the sender's body reads "You: …".
  It still fires once at zero (tests pin it; the accepted R1 race, plan §13.9, is unchanged). Each of the sender's signed-in installs (Plain Dev
  and TestFlight Plain on one phone count as two) arms its own reminder, by design (plan P1).


- **Evaluate `UIView.LayoutRegion.bar(onEdge: .top)` for the Duo inner top bar** (fix-duo-field, 2026-12-14): the system's layout guide for a bar beside the status items could replace Plain's own status-corner reading (`StatusCorner`) and its fixed fallbacks. Not for the hotfix: it would move today's spacing; evaluate the guide's numbers on Device Hub and the device first.

- **A countdown on a message (owner, 2026-12-09):** "in a group chat or in a one-to-one chat I can
  send some sort of timer … like a Live Activity"; "attach it to a message … I'm on … 10 minutes …
  playful, annoying, but within the guidelines." Built on branch `chat-timer-plan` (step B, the
  phone-only version) with the server's "Go for everyone" part on `chat-timer-server` (step C); not
  merged. Hold Send or + › Countdown; In, Late, Can't from the bubble or the notification; a Time
  Sensitive reminder at zero for who said In or Late; +5 Min, Cancel, Nudge; a Live Activity.
  docs/decisions.md, "Messages: countdowns".
  - **Stale ring accepted (owner, 2026-12-10, through the lead):** "Accept the rare stale ring."
    The reminder stays a local notification with removals made first and recorded after (option
    A); no server ring and no wait on Apple's filtering entitlement. The residual R1 is accepted
    with the exact window in the plan, §13.9: one "Now" for a countdown that was changed, only
    when the removal reached iOS after the fire moment, or when the process that had to act was
    killed or suspended before it could and no Plain process ran again before the fire moment.
    Model round 4 added residual R5 (a local card started after Plain died, under a stop, until
    Plain next runs); it is not yet shown to the owner.
- **Countdown reminder from the server once Apple grants the filtering entitlement (owner,
  2026-12-10):** "we can set up the server once we get the entitlement, write a note in the
  appropriate doc so we remember to fix it". Closed for now: Apple refused
  `com.apple.developer.usernotifications.filtering` (2026-12-16). Only with it, build option B of
  the countdown plan (§13.9, "Follow-up: option B"): the server sends the zero reminder as a push,
  the notification extension drops it unless this account still answered In or Late, and residual
  R1 closes.
- **Countdowns push (L2.5) review notes, 2026-12-13:** Codex round 1 flagged a rolling-deploy
  overlap where an old server build claims countdown jobs or clears push tokens without clearing
  `activity_tag`. Not fixed now: production stands at migration 0038 (`origin/server-prod`
  f42fad961, checked against its migrations folder), and that build has no countdown code or
  `activity_token` column, so no old countdown worker exists; the first deploy of `0040` + `0041` ships both together (the countdown migrations moved
  from 0039-0042 to 0040-0043 after perf-batch's `0039_perf_indexes`, 2026-12-14). Revisit only if
  a build with `0040` but not `0041` ever reaches production. The stale start stamp Codex round 2
  found is not a note here: it is item 3 of step 7a in the plan's build table (chat-timer-plan.md §8),
  with its failing test.
- **Synced consumed countdown state across Sign Out (owner option, 2026-12-13):** Sign Out leaves
  nothing of the account on the device (docs/decisions.md, "Sign Out leaves nothing of the
  account"), with the accepted consequence that a reminder whose moment has not passed may ring
  once more after the same account signs in again. Option (not a plan step): consumed countdown
  state could follow the account in its synced data so a re-sign-in never rings a consumed reminder
  again.
- **Messages: a link card can go without its picture when the upload is slow (PRE-EXISTING, found
  in countdowns-journal, 2026-12-14):** a card with a picture is queued with its pictureless body
  and a `messagesCardUploadWait` (60 s) hold (`MessagesEngine+Actions.swift` ~632-638). The upload
  then replaces the body (~682-707). If a drain runs once the hold has passed but before the
  upload finishes, `storeBundle` (`MessagesEngine+Outbox.swift` ~597) seals the pictureless body.
  It never checks that the content is still the one it read, and the picture update only matches
  state 1. The friend then keeps a card without its picture. In tests, the test clock's sleep
  jumps through the 60 s hold, so a busy run hits it. Codex found this, and an experiment that
  stopped the jump made the card tests pass. Fix: seal only when the outbox row's content is
  unchanged since it was read, and let the picture update win over a pending seal. Test: a slow
  upload that crosses the hold still delivers the picture.
- **Countdowns: synchronous retirement does disk work on the engine actor (known cost, kept; lead
  ruling 2026-12-16, "durability first"):** the three engine steps that stay synchronous to keep
  one actor turn (the erase local prefix, `applyAdoptedSession`, `handleSessionError`) call the
  journal's synchronous path (`markAllTapsLostSync`, `CountdownIntakeJournal.withJournalLock`), so
  they read, write and `fsync` `journal.json` on the engine's executor; `MessagesSharedEnvironment`
  does the same. It never waits on a lock (a busy lock falls back to an async retry), but a slow
  disk holds a shared thread for that write. The trade-off: writing in the same turn is what makes
  the retirement durable before the session's token goes, so a crash or kill right after can never
  let a retired session's taps send under the next one. Moving the write to the journal's queue
  (an in-memory intent written before the next journal read) would free the thread but open that
  window. Kept as is; revisit only with a design that keeps the write ordered before the token
  leaves.
- **Cmd-L after the bar's reveal (closed 2026-12-16, lane ui-followups; simulator-only):** the
  80-293 ms main-thread block right after the bar's reveal (8/8 simulator runs of
  `BarScrollMotionTests`, bar-scroll-followup) does not show on a phone: on the test iPhone 14 Pro
  `BarScrollMotionTests/testBarFollowsTheScrollFrameByFrame` passes on dev 60977d7b3, Cmd-L reveal
  frames included (log `build/ui-followups-proof/runs/cmdl-device-dev.log`). The phone is the
  truth: closed.
- **A send failed for good when the sender's clock was behind a new device's first prekey window
  (fixed on branch `fix-prekey-skew`, lane ui-followups, 2026-12-16):** the own clock picks a
  window first; a member left with none gets one by server time (or the own clock) with a
  10-minute allowance (protocol §7 rule 3), and otherwise the send waits and retries, kept as
  `prekey_wait` with its outbox row, never failed.
- **A group waits for one member's usable prekey (open, accepted for now; lead 2026-12-16):** since
  fix-prekey-skew, a member none of whose devices has a usable prekey (`Audience.waiting`) holds
  the message, and the conversation's later messages queue behind it for everyone, until a fresh
  bundle gives a window or the clock catches up (retries with backoff, never failed). Acceptable
  for now; to revisit: skip a waiting member for later messages only where the protocol allows it
  (and send them its missed ones once it is reachable).
- **Countdowns: `CountdownTimeline.overCap` (closed: the cap and `overCap` are gone since e4abf9ab8, 2026-12-15; was an open ruling,
  2026-12-13):** `CountdownTimeline.overCap` still voids the 5th countdown in an hour
  (`MessagesEngine+Countdown.swift` ~188–192), but plan §13.1 says no count of earlier countdowns
  makes a countdown void. Open ruling for the lead; L3b does not change it.
- **Countdowns model note — sticky `requestDropped` (Part B, minor, no product effect, 2026-12-13):**
  `requestDropped` in `Packages/PlainKit/Tests/CountdownModelTests/Model/Reducer.swift` (~609, 992)
  and `Properties.swift` (~775–777) is sticky across later successful adds and could excuse an
  unrelated consumed transition; scope it to the request generation with a mutation test in the
  next model round.
- **Countdowns effects runner, L2 review round 2 leftovers (not stop-rule class, lead 2026-12-13):**
  - Catch-up reads run inside the serial pass and the activity event consumer, so a slow network
    can delay later card ends (they still happen). Move the catch-up off the pass.
  - Row 8 sighting takes a drain generation from a later snapshot, and drains outside the two
    notifying callers do not trigger reconciliation; a stray card can end one drain late.
  - A key deferred on its lock stops the continuation pass for other unfinished keys until the
    next trigger.
  - A redraw echo that arrives before the update call returns can mark the card redraw-pending
    again before `lastDrawn` is recorded: one extra redraw, no wrong content.
  - Every touched receive batch sends the countdown trigger twice (after commit and after the
    network work). Harmless, the runner coalesces; drop the second one.
- **Countdowns: a held countdown whose fold ages out keeps its pushed card until a read (lead,
  2026-12-13, not a new rule):** a fold this phone held can disappear without Delete or Block,
  when the countdown passes the 6-hour lookup horizon in `EngineCountdownFacts`. The model has no
  rule that ends the card at that moment, so the product does not either: the pushed card stays
  until the next qualifying queue read, then ends under row 8 (`13.4#8end`). Worst case, with no
  qualifying read at all (Plain never runs), the card stays until the system ends it: a Live
  Activity is active for at most 8 hours from its start, then stays on the Lock Screen for at
  most 4 more (ActivityKit, "Displaying live data with Live Activities", read 2026-12-13), so 12
  hours at most. By then the server's zero update (`"z": 1`) has already turned it to Ended with
  no buttons. If this ever needs to end sooner, it is a model change first: a §13.4 row (for
  example `8evicted`), state for "previously held", a reducer action that evicts the fold, and
  explorer and differential coverage.
- **Countdowns server: durable repairs for unknown channel outcomes (lead, 2026-12-13, blocks the
  countdowns merge):** the publisher stores no per-channel send intent before an APNs call, and
  records acceptance only for ends. An update that times out is retried as an ordinary job, with no
  durable repair (§13.5, publisher step 2). If the old request reaches APNs after a newer update
  succeeded, the older payload can become the channel's stored message, and no repair is due to fix
  it. Fix in its own small lane right after L3, before countdowns lands. Persist the per-channel
  intent (stamp) before the call, record acceptance against that stamp, keep repairs due for
  unresolved intents, and preserve them through account teardown (row 9). Codex L3a round 1,
  finding 12.
  The same lane also covers refused ends (Codex L3a round 2, finding E; present since L2.5). Repro:
  a start was accepted and its channel is live. The end broadcast then gets HTTP 403 with a reason
  outside the three provider-token reasons in `apns/apns.go`, such as `TopicDisallowed`. The
  ordinary end path closes the job as `sent` without marking the channel ended. The purge path sets
  `ended_at` and deletes the channel anyway. If the configuration is fixed before expiry, nothing is
  left to deliver the end, so the card stays until ActivityKit's own limit. Fix: an end is complete
  only when it is accepted or the channel is confirmed gone. Keep any other refused end retryable
  until its delivery deadline. Never delete a live purge channel after an end that was not
  accepted. Test: a 403, then a successful response.
- **Countdowns server, minor publisher notes (Codex L3a round 1, 2026-12-13, not stop-rule):**
  (1) rotating a device's activity token between target discovery and the start fence marks the
  device ineligible for that countdown; it should use the current token, and restart channel
  preparation if the environment changed (update the test that expects rejection). (2) A target's
  message push is made passive at once, with no 10 s disposition hold; a delayed start can still
  run minutes later. Add the durable hold, and check both deadlines in the start transaction
  (§13.5). (3) An ordinary retract without countdown metadata never reaches the countdown change
  handler. Resolve the countdown by conversation, sender and retracted `seq` in the bundle
  transaction. (4) Admission does not take the specified sender and device advisory locks before
  counting quotas, so two starts in different chats can both take the last place. Take the ordered
  locks first, and skip admission when no device qualifies.

- **Dev regression: the banned notice's Sign Out and Delete Account popover is not beside its control on the iPad in portrait (fix-sheet-pane-tap tier 1, lead, 2026-12-14):** `PlainUITests/PassportDialogAnchorTests/testBannedSignOutAndDeleteAskFromTheirButtons` fails on origin/dev 8fb2d1fe7 on the `ipad-pro` row (portrait, window 1032x1376, no sheet). It fails at `PassportDialogAnchorTests.swift:102`: "XCTAssertLessThanOrEqual failed: ("69.0") is greater than ("64.0") - the popover is not beside its control: dialog (387.5, 546.5, 256.0, 130.0), control (441.5, 745.5, 149.0, 44.0)". The lane head 904587e4c fails with the same numbers, alone and in the tier 1 Wide run (failed twice). Logs: `build/fix-sheet-pane-tap-proof/passport-ipad-pro-dev-8fb2d1fe7.log`, `build/fix-sheet-pane-tap-proof/passport-ipad-pro-head-904587e4c.log`. The lead will start a lane for it.

- **Side pane: a drag on the divider with the search sheet up only closes the sheet (fix-sheet-pane-tap Codex review round 1, polish, 2026-12-14):** the divider's handle sits outside the pane's view, so the sheet's pass-through does not cover it: a touch there is the sheet's outside tap, and the divider takes a drag only from the next touch (`sidePaneDividerMayAct` refuses while the field is open). Fix, if wanted: let the sheet pass through over the divider's handle too and close the sheet at the touch's start, as on the pane.
- **Accessibility: activating a side-pane control without a touch while the search sheet is up (fix-sheet-pane-tap Codex review round 1, accessibility, 2026-12-14):** on wide screens a touch on the side pane closes the search sheet and reaches the pane in the same tap (`SidePaneTouchWatcher`). Full Keyboard Access (Space on a focused pane control) and any `accessibilityActivate` path never make a touch, so they bypass the watcher: the control acts (History's segment switches the section) while the sheet stays open over the page. VoiceOver's double-tap on a standard control (no `accessibilityActivate` override: the picker's segments, the header's buttons) is delivered as a touch at its activation point, so it should go through the sheet's pass-through and the watcher like a finger; that is unverified in UI tests, which cannot run VoiceOver (lead accepted the reasoning, 2026-12-14). Controls that override `accessibilityActivate` (`ChatMessageCell`) bypass it the same way. Fix: close the sheet when a pane control is activated while the field is open (observe the pane's focus or activation, or make the sheet `accessibilityViewIsModal` with an escape), then check both on a device with VoiceOver and Full Keyboard Access.
- **Perf: dev drift since `perf-baseline`, the bar swipe (fix-sheet-pane-tap A/B, 2026-12-14; joins the New Tab and search focus item below):** against `perf-baseline` (ba3dfd42) the lane head 904587e4 read the bar swipe +34.3 ms (+11.4%, 302.3 to 338.2 ms, worse), New Tab +24.0 ms (+5.2%, worse) and memory with 10 tabs +4.8 MB (+7.9%, worse), all on mac1. Against origin/dev 8fb2d1fe on mac1 the lane is the same on the bar swipe (+1.0%, 335.9 to 336.5 ms) and on New Tab (-0.5%), and memory is inconclusive with a lower median (61.9 to 61.2 MB, -2.6%). So the bar swipe gap is dev drift since `perf-baseline`, like New Tab. Rows in `docs/perf-log.md`.
- **HIGH, data loss: a switch after a same-account re-sign-in whose enrolment failed loses the old session's unsent history (signout-leftovers-lifecycle, lead, 2026-12-14):** the switch captures `history_out` and `history_seed` into the old token's sealed leftovers and keeps that token pending, but the token comes from a re-sign-in whose `POST /v1/devices` failed, so its session is not bound to a device. The server (`server/internal/devices/history_log.go` about line 218, and `FakeServer`) refuses `POST /v1/history/records`, `/v1/history/forget` and `/v1/account/settings` from an unbound session with 400/403. `flushLeftovers` (`MessagesEngine+Account.swift`) counts 400/403 as a final refusal, drops the records and the file, and signs the token out. Found by the test `aSwitchAfterFailedSameAccountEnrollmentStillCarriesUnsentHistory` (left out of the lane; brief in `build/signout-leftovers-lifecycle-proof/briefs/F8-final.md`). A fix tried in the lane bound the pending token by enrolling a throwaway device on the account; it was removed as too large a change to make without review. The lane also leaves out reading the account from `session.json` when the store is open with no identity (`own` nil): `accountDataLeftovers` returns nil there, so the switch captures nothing; fix both together. Owner ruling (2026-12-14): send later. Keep the sealed rows on the phone and send them with that account's next bound session here (the same account signing in again and enrolling); never refuse the switch. **Fixed on branch `messages-lifecycle-followups`, not yet in a build:** with the store open and no identity, the capture takes the account from `session.json` once the store's `account` row proves it; a 403 `device_required` is no longer final: the sign-out moves the sealed records and forgets into `later-<account>.json` and the account's next bound session here sends them (`flushCurrentSessionLeftovers`). The FakeServer now answers an unbound session with 403 `device_required`, like the server. Pinned by `aSwitchAfterFailedSameAccountEnrollmentStillCarriesUnsentHistory`.
- **Damaged-ledger recovery of a quarantined sign-out whose Keychain token cannot be proven still defers at every boot (messages-lifecycle-followups Codex review round 1, minor, 2026-12-14):** the quarantined branch of `LedgerRecovery.swift` step 3 requires the Keychain `.session` token to be the remembered Sign Out intent's token; when it is not, recovery logs `deferred_signout_token` and returns, on every boot. Left as is by the lead: the lane's ruling covered only the live-session branch. Fix: handle `.unprovenToken` before the quarantined branch so recovery goes on without capture.
- **Damaged-ledger recovery with a Keychain token it cannot tie to `session.json` deferred at every boot (messages-lifecycle-followups, lead ruling, 2026-12-14):** recovery returned `.failed` on a token-id mismatch and kept the damaged ledger and the store forever. **Fixed on branch `messages-lifecycle-followups`, not yet in a build:** it goes on like the account switch: no capture, nothing sent, any leftovers file kept, one public log line (`skipped_unproven_token`). Pinned by `aRecoveryNeverSendsRowsWithAnotherAccountsToken`, which now also asserts the recovery completes.
- **HIGH, data loss (pre-existing): three erase paths can lose history that never went up, `history_out` and `history_seed` alike (signout-seed-guard Codex review round 2, lead, 2026-12-14; lane `signout-leftovers-lifecycle`):** (1) Sign Out commits the pending sign-out token (`MessagesEngine+Account.swift` `.recordPending`, about line 3499) before the leftovers file is saved, and `saveLeftovers` (about line 2480) swallows encode and write errors; a full disk or a stop between the two leaves the token with no leftovers, and recovery then erases the store (`AccountLifecycle.swift` about line 631). Fix: save the leftovers, and check the write, before the token is committed. (2) Damaged-ledger recovery keeps a quarantined sign-out's token but erases the store without capturing leftovers (`LedgerRecovery.swift` about line 739). (3) A confirmed account switch erases the previous account's store with no leftovers (`AccountLifecycle.swift` about line 1228; the adoption driver passes none, `MessagesEngine+Account.swift` about line 325). The person confirmed the erase, but even a confirmed erase should capture the leftovers first, so the history reaches that account's log. Tests: make each path fail at the step named and check that the records still reach the account's log. **Fixed on branch `signout-leftovers-lifecycle`, not yet in a build:** each erase saves the sealed leftovers durably before its token is committed or the store is erased; recovery's live session sends its own file with the live token; a switch carries the old account's rows with the old token (docs/decisions.md, "An erase never runs before unsent history is saved").
- **Polish, memory: a large seed backlog at Sign Out is held whole in memory (signout-seed-guard Codex review round 2, 2026-12-14):** `accountDataLeftovers` builds every `history_seed` row's padded plaintext, then its sealed blob, then the leftovers JSON at once, so peak memory grows with the whole backlog. Only phones with history from before the log and a seed that failed at Sign Out reach it. Fix: seal and write the leftovers in bounded pieces, with a test that holds memory bounded for a large backlog.

- **History retries: the foreground clears pending marks but not the timers (history-retry-bound Codex review round 2, polish, 2026-12-14):** `HistoryRetry.resumeInForeground` (`HistoryRetry.swift:75`) clears `pending` while an older retry timer may still be waiting. A new failure then sets a second timer, and the old timer's wake can clear the new one's mark, so one extra retry can run early. Bounded by the ladder, no spin. Fix: give each timer a generation (or cancel the old task) and clear a mark only for its own generation.

- **Perf: dev drift since `perf-baseline`, New Tab and search field focus (pane-spring A/B, lead, 2026-12-14; adds to the New Tab drift item from `chat-send-scroll`):** `pane-spring` (60edd41d) against `perf-baseline` (ba3dfd42) on test Mac 2: New Tab to keyboard at rest 473.1 to 502.1 ms (+27.2 ms, +5.7%, worse), and main() to search field focused 318.9 to 332.1 ms (+13.8 ms, interval +10.9 to +16.7, margin 15.9, inconclusive after 8 rounds). On the same Mac `dev` itself (feefa784) measured 502.7 and 331.8 ms, and the lane's A/B against `dev` found every metric the same, so both gaps are `dev`'s drift. Next: bisect `dev` between ba3dfd42 and feefa784 on `testNewTabToSearchField` and `testLaunchToSearchFieldReady`.
- **Capture harness: the side pane's key-driven frame strips are taken after the motion (pane-spring, lead, 2026-12-13):** in `SidePaneTopCaptureTests.testCaptureSidePaneTop` the strips `8-open`, `9-to-half`, `10-to-narrow` and `11-close` start with an XCUITest key press or tap, and XCUITest waits for the app to go idle before it returns. At `-PlainAnimationSpeed 0.05` the slide is then already over, so every frame shows the pane at rest (duo-inner and ipad-pro-land, 2026-12-13). The shortcut itself works. Fix: start each motion from the app (a Debug launch argument or a delayed Debug action, as `testCaptureSidePaneSlideStrips` does with `-PlainSidePane`), so the shots run while it moves.

- **Duo, first device: a fold change mid-slide waits for the side pane's rest (pane-spring Codex review round 2, minor, 2026-12-13):** while the side pane slides, `viewWillLayoutSubviews` skips `updateDuoLayout()`, and the slide settles only on a bounds change or a column/lane change seen by `slideGeometryChanged`. A fold change that keeps the same bounds (new reserved regions) is not re-checked until the slide rests, so for up to one slide the pane and bar keep the old regions. Fix: re-check the slide's geometry when the fold's reserved regions change (or settle the slide on any fold change), with a hosted test that changes the regions mid-slide. Check first on the Duo.

- **The bar-recovery UI test probes after the script ends (pane-spring Codex review round 2, polish, 2026-12-13):** `testTheBarWorksAtOnceAfterLeavingMidSlide` taps Tabs and Messages after the script's remaining taps and settle delay, not right on the return. A hold that lasts until the slide rests is by design (rule C), so this does not hide the stop-rule bug it guards, but a probe right after the return would be tighter. Fix: probe in the interrupt closure once the app is back and the slide has rested.

- **Side-pane turn-around test lacks a mid-close precondition (pane-spring Codex review round 2, polish, 2026-12-13):** `testAReopenMidCloseGoesOnFromWhereThePaneIs` can reopen after the close has finished or before the pane moved. Fix: assert an active close and a measurable displacement before reopening.

- **Slide lane check derives both endpoints from observed frames (pane-spring Codex review round 2, polish, 2026-12-13):** in `SidePaneSlideTests` the expected lane endpoints come from the observed first and last frames, so a lane that never moves but is narrow enough could pass. Fix: compute the endpoints from the layout (`DuoLayout(...).chromeLane` before and after) and assert the lane travels.

- **Side pane: the edge swipe's catch of a running slide is unreachable (pane-spring Codex review round 1, polish, 2026-12-13):** the gesture delegate rejects an edge swipe while the pane animates, so the `.began` branch that stops a running slide never runs, and the slide-back resets the offset from finger travel. Fix: decide whether a swipe may catch a moving pane; if yes, let the delegate accept it and start from the drawn offset; if no, remove the branch.

- **Side pane: a cancelled edge-swipe slide-back has no signpost (pane-spring Codex review round 1, polish, 2026-12-13):** the slide back after a swipe that does not open has no `PerfSignposts` interval, unlike the open. Fix: add a signposted interval around the slide-back.

- **Engine: a new tab's address does not load on the warm web view (lead, fix-mention-link-blank-tab,
  2026-12-13):** `newTab(url:)` makes a saved tab whose address is only the restore's fallback.
  The new tab takes the warm web view, which has loaded an empty page and so reports
  `about:blank`. `WebViewPool.apply` loads the fallback only when `webView.url == nil`, so it skips
  the load and the tab stays white. This was the cause of two TestFlight bugs: a chat's link
  (89fd7c240, 2026-12-09) and a comment mention or link from Messages (owner, 2026-12-13: "the new
  tab just stays white"). Each was fixed at its caller with `tab.load(url)` before `show`. Proposed
  fix: in `apply`, treat a web view whose only page is the warm-up page (`about:blank`, no
  back/forward item) as having no address, so every `newTab(url:)` caller loads. Kept out of the
  hotfix: it changes every restore, so it needs the perf A/B and the restore tests.

- **Pending-key settlement can still run from an existing forget-local-key entry while the sign-out list is unreadable (account-session-object Codex review round 5, minor, 2026-12-13):** C5: when an account is already present in `forget-local-key` from an earlier interrupted sign-out, `.retryPending` falls back to enumerated Keychain pending items and calls `settleUnresolvedKeys`, which can promote a serving key and delete its pending item while `signouts.json` is unreadable. Fix: require a successful checked `signouts.json` read before destructive key settlement, including for previously recorded waiting accounts, and add a regression test.

- **In-process enrollment wedge after a transient store-open failure (account-session-object Codex review round 5, minor, 2026-12-13):** C6/A7: a transient store-open failure sets `storeOpenUnreadable = true`, and if a later retry reaches a definitive missing device key or store/key mismatch and marks the session unenrolled without clearing the flag, `resume`, `enroll`, and Start Fresh stay blocked until a process restart clears it. Fix: clear `storeOpenUnreadable` once a retry reaches a definitive missing-key or mismatch result before transitioning to ordinary unenrolled recovery, and test both outcomes.

- **Confirmed-deletion planner branch lacks the unreadable-session guard (account-session-object Codex review round 5, minor, 2026-12-13):** C7/A9: the `.answered(.accountDeleted)` planner branch in `AccountLifecycle.plan` lacks the `!state.unreadable.contains(.sessionFile)` guard before planning `.recordPendingDelete`, `.erase`, and `.deleteEverything` (the executor's re-read in `revalidateErase` still protects the local erase). Fix: apply the `.sessionFile` guard before generating deletion steps in `.answered(.accountDeleted)` and add a planner test.

- **Snapshot-key read failure leaves an obsolete trust snapshot usable instead of failing closed (account-session-object Codex review round 5, minor, 2026-12-13):** A6: a `.snapshotKey` read failure in `writeTrustSnapshotOnce` returns without removing the previous authenticated trust snapshot, leaving old visibility or block rules usable once Keychain recovers instead of failing closed. Fix: preserve the existing key, invalidate the stale snapshot via `failClosed(files:own:)`, retry publication, and test publishing changed visibility inputs after recovery.

- **Holder-item and sign-out-list read-failure audit is incomplete (account-session-object Codex review round 5, minor, 2026-12-13):** A8: the holder-item audit is incomplete (`holder(for:)` and `sweepTokens()` still pass `nil` on a failed `.session` read, boot/enrollment still use non-throwing `pendingSignOutIDs()` and default `signOutTokenIDs()` to `[]`, and `signOutPendingTokens()` still uses non-throwing `accountsWaitingForSignOut()`). Fix: propagate unknown/unreadable state consistently through these decisions and defer dependent work until a successful read while preserving malformed sign-out list recovery from durable token items.

- **Ordinary-send exact UUID parse count is a static-review invariant (account-session-object Codex review round 5, minor, 2026-12-13):** C2/A2: the ordinary send's exact UUID parse count is a static-review invariant: the test counts calls through the parse wrappers only, so a new direct `ID16(uuidString:)` in `sendOutcome` would not be caught. Fix: observe the underlying `ID16(uuidString:)` conversion boundary in a test-scoped hook, or keep exact conversion count enforced by static review while the test pins wrapper routing.

- **Sign Out whose folder-erase marker cannot be written reports success while leaving the session usable (account-session-object Codex review round 4, minor, 2026-12-12):** Sign Out whose folder-erase marker cannot be written reports success but leaves the session usable; it should disable the live session and retry, or report the failure. Fix: disable the live session and schedule a retry while retaining durable ownership evidence, or report the local Sign Out failure to the caller.

- **Blocking test gate silently releases on timeout (account-session-object Codex review round 4, adversarial finding 5, pre-existing, 2026-12-12):** `BlockingGate.wait()` in `MediaTests.swift` discards the semaphore timeout result, and `replacingSessionDuringPreparationWritesNothingIntoSuccessorsAttachments` treats an absent post-finalization observation as empty, so a slow host can lose the intended interleaving without failing. Fix: record and assert explicit `BlockingGate` release (failing on timeout), and separately assert that the post-finalization observation executed with the successor directory installed.

- **Send Later shares pending across the update are not sent (lead, account-session-object, 2026-12-12):** a Send Later share pending across the update is not sent: records written by the previous build carry no account or device, so Plain never imports them and they expire. Product follow-up: decide whether to show or recover them.

- **DONE (fix-messages-ui, 2026-12-20): Delete or Undo pressed before a new send reaches the engine is lost (account-session-object Codex review round 3, adversarial finding 6, pre-existing, 2026-12-12):** `MessagesService` now waits for the send per message id (docs/decisions.md). a Delete or Undo pressed before a new send's save task reaches the engine is lost and the send goes out; the bubble stays visible (no hidden state). Fix: give the service and engine one send ownership token created with the optimistic bubble, or serialize per client id until the engine acknowledges the admission.

- **A message just sent went under the text field, in a group chat (owner, 2026-12-10, TestFlight
  build, production account):** "the message I just sent would go under the text field. I
  cancelled up and left the app and now it's fine. but id like you to look at that and ensure its
  smooth and performant bad message scrolling shows bad quality right off the bat." Later: "just a
  regular message and the keyboard was up, not sure how I even got it to that state. I just
  scrolled up the thread can't remember if the keyboard went down at that point but when I came
  back down it is sending them and scrolling perfectly fine and as I expect." So: the only group
  chat on that account, plain text (no mention, no reply), keyboard up; several sends in a row
  each stayed under the field; scrolling up and back down to the newest message cleared it.
  Fixed on branch `chat-send-scroll`, for the next TestFlight once merged. The screen did not keep
  "follow the newest message" as a state: it judged it again at each change from where the view
  stood, and a send counted only when its row came as a plain addition at the end. In a chat over
  60 messages each new message moves the loaded window, so a send that came with that move stayed
  under the field for anyone a few lines up. Now the view follows the newest message from the send,
  Jump to Latest, or a scroll that rests at the end, until the person scrolls away; messages that
  arrive below while reading up are counted on Jump to Latest. Long chats measure only the rows
  that changed and let go of the earlier pages when the person is back at the newest message.
  docs/decisions.md, "Messages: one owner of the history's scroll position".

- **Messages: the plan's apply on the main thread costs 2-5.75 ms per arriving message (lead,
  chat-send-scroll, 2026-12-13, perf follow-up):** with every arrival measured off the main thread
  (`FixedChoices.messagesMeasureOnMainLimit` 0), what stays on it is the plan's apply
  (`lastContinuation`): 2.0-5.75 ms per message at 60 and 100 messages, 2.0-2.4 ms at 3,000, on test
  Mac 1 (7 passes, 423ffa3ac, build/chat-send-scroll-proof/costs/sweep-parts-mac1-423ffa3ac.txt).
  Flat in the history and under a frame, but the whole arrival should sit under 4 ms. Look for a
  smaller apply (fewer cells reconfigured, one layout pass). Picked up by the end-of-plan perf loop.

- **DONE (fix-messages-ui, 2026-12-20, bug audit W2): Messages: a reply swipe can quote the wrong message when rows move under it (Codex round 1 on
  chat-send-scroll 41623e1c7, 2026-12-13, pre-existing on messages):** the swipe keeps the
  `IndexPath` from where it began (ConversationViewController `case .reply(let indexPath)`); a row
  deleted above it, or the window sliding, before the release puts another message at that path,
  and the composer quotes it. Fix: keep the message id from the start of the swipe.

- **Messages: smaller chat-send-scroll review points left for later (Codex round 1 on 41623e1c7,
  2026-12-13, polish):** the `messages.send` signpost can end while the new bubble is still
  transparent and rising (it checks the layout frame, not the drawn one); a quote's flash after a
  glide that a page load moved uses the old index path and a 350 ms literal not in FixedChoices;
  the real-finger UI checks stop on drag and skip frames whose rows changed; the throw and
  replacement-glide package tests drive UIKit's delegate calls instead of a real deceleration.

- **Messages: a send under Hide Media costs more with history (lead, chat-send-scroll, 2026-12-13,
  perf follow-up for the hidden-visit-index lane):** `aSendShowsUnderHideMedia` on test Mac 1
  (d86da70b7): 16.55 ms of main-thread CPU per send at 60 messages, 68.90 ms at 3,000 (4.16x).
  Under Hide Media `HiddenVisit.touches` is always true, so `hiddenModelChanged` walks the whole
  loaded history on every change (covers, header word, rehidden check). Without Hide Media the send
  is flat (14.30 vs 15.61 ms). Fix with the hidden-visit index: answer "anything hidden or carrying
  media here" without the walk. Picked up by the end-of-plan perf loop.

- **Messages: smaller chat-send-scroll review points (Codex round 2 on 73ed6d045..510b4bb73,
  2026-12-13, polish):** MessagesAdapterTests count the visible/typing calls to the service but do
  not assert the exact number when two screens show one chat; and a lease that is no longer active
  (its screen gone without `endLease`) can keep the thread from trimming earlier pages until the
  thread goes. Assert the exact calls; let an orphaned lease expire with its screen.

- **Launch reads: LaunchReadTests flaky under load (lead, seen in chat-send-scroll's tier 1 at
  3c2fc3b9b on test Mac 1, 2026-12-13, pre-existing, own lane):** seven `...ReadThatFailsGoesAgain`
  tests (content mode, cookie banners, hidden items, popups, zoom, appearance, and the retried
  cookie-banner read reaching private tabs) failed in the macOS `swift test` phase, then passed
  alone. Each found the stored value still nil after `readsFinished()` ("the stored choice applies
  after the retry"). Likely cause: `readsFinished()` can return before the scheduled retry of the
  failed read has run, which a loaded host makes visible. The chat-send-scroll lane does not touch
  launch reads. Fix: let `readsFinished()` wait for the retry the failure scheduled.
  Seen again in history-retry-bound's tier 1 at 9c3b3b540 on this Mac (load 31 to 38,
  2026-12-14): `aHiddenItemsReadThatFailsGoesAgain`, `aPopupsReadThatFailsGoesAgain`,
  `aRetriedCookieBannersReadReachesPrivateTabs` and `anAppearanceReadThatFailsGoesAgain` failed,
  then passed alone. That lane does not touch launch reads.

- **Messages: an incoming message in a long chat waits for the whole window's off-main measure
  (lead, chat-send-scroll, 2026-12-13, own lane):**
  - Own sends show through a one-row tail measured on main (`measureSendTail`, tap-to-bubble 4.9 vs
    9.9 ms at 60 vs 3,000). An arrival still waits for the whole-window measure off main.
  - In the arrival profiling loop (menuOpen, test Mac 1, 9dc0bb88a), one arrival plus its quiet
    took about 113 ms of wall time at 3,000 against 50 ms at 60. Main-thread CPU stayed about flat:
    2.2 vs 1.8 ms. That is the loop's whole iteration, not yet arrival-to-shown; the lane's first
    step is a test of the shown moment.
  - The same path for sends measured 82.9 ms tap-to-bubble at 3,000 before the tail path.
  - Fix: extend the tail splice to an arrival appended at the end. It needs guards beyond the
    send's: names, avatars and run starts in groups; the typing bubble's handoff; incoming media
    and Hide Media covers; hidden arrivals; unread and new-below state; seen faces. Bound: arrival
    to shown at 3,000 within one frame (16.7 ms) of 60.

- **Duo outer screen: a send tap after a keyboard drag did nothing, once (chat-send-scroll
  matrix, 2026-12-13, not reproduced; for ci-green, not lane code per the lead):** Probable cause:
  the simulator's hardware-keyboard setting (`ConnectHardwareKeyboard`) hides the software
  keyboard after launch. ci-green will turn it off on `plain-*` simulators only. `ChatSendScrollTests/
  testAKeyboardDragWithAnArrivalUnderTheFingerThenASendShows`, row duo-outer, at eb4c72c16. After
  the keyboard drag and release, the test tapped the field and typed, and the send tap was
  synthesized. Yet the text stayed in the field with the send arrow showing, and no keyboard was
  on screen. XCUITest still listed a Keyboard element at {0,418,466,245} right after the release.
  The rerun and five more runs did not reproduce it. In each of those runs, the field had focus at
  the send and Send was hittable. The only button at Send's centre was `chat.composer.send`. The
  test now prints `STATE` lines (keyboards, windows, field focus, what covers Send) around that
  send, so the next hit carries its evidence in the row's xcodebuild.log. A related sign: in a
  later loop at 645402acf, one run of the same test failed before any drag. The very first tap on
  the field after launch brought no software keyboard ("the keyboard comes up"). So the duo-outer
  simulator sometimes shows no keyboard for a field tap, which was also the state in the send
  no-op.
- **UI tests: bubble queries not scoped to the history (found in chat-send-scroll, 2026-12-13,
  for ci-green):** `app.descendants(matching: .any)` with `label CONTAINS <text>` can match the
  chats list's row, which stays in the hierarchy behind the pushed conversation and shows the
  last message. On duo-outer this made a placement check read the row's frame (y=5) instead of the
  bubble's. chat-send-scroll scoped its own tests to `chat.messages`. Still unscoped:
  GroupSeenTests.swift:26 and 110–112, KeyboardReturnTests.swift:126, MentionsTests.swift:179,
  MessageHoldTests.swift:26–28 and 99, PostPreviewCaptureTests.swift:29.

- **Tests: process-global state held across an await (lead, for ci-green, found in
  chat-send-scroll's sweep, 2026-12-13, pre-existing):** Swift Testing runs suites of one target
  in parallel on the main actor. Global state a test sets and holds across an `await` leaks into
  other suites' tests. chat-send-scroll's own case (`UIView.setAnimationsEnabled(false)` in
  ConversationPinTests) made five HiddenRevealCaptionTests fail their `UIView.areAnimationsEnabled`
  precondition in tier 1; it is fixed in that lane. Left for ci-green:
  - `FeatureUITests/SiteCommentMentionFieldTests.swift` ~1514–1590: `AccessibilityAutomation.on()`
    (`_AXSSetAutomationEnabled(1)`) held across `await until`, restored in a `defer`.
  - `TabGalleryUITests/TabGalleryFeelTests.swift` 18, 114: `TransitionTrace.record(true)` held across
    `Task.sleep`, reset in `tearDown()`.
  - `TabGalleryUITests/SideTabsViewTests.swift` 182, 206: `UIView.setAnimationsEnabled(false)` in
    synchronous XCTest methods (no await; XCTest cases in one bundle run one at a time, so lower
    risk).

- **test.sh: a parameterized Swift Testing id asked alone reads as an unreadable list (lead, seen
  in chat-send-scroll, 2026-12-13, pre-existing, scripts):** `--package-ios
  'ShellUITests/ConversationStateCostTests/aMessageComingIn(_:)'` runs the test (it passes), but
  xcodebuild's `-enumerate-tests` with that `-only-testing` id lists every test of the suite as
  disabled and none enabled, so `run_tests` reports "FAIL ... the run's test list could not be
  read". The same happened at cab8af91c with `hideAgainDrawsEachMovingRowOnce(_:)`, before the
  cost-suite split. Ids ending in `()` and whole suites list fine. Fix: when the list enables
  nothing and every `-only-testing` id is a Swift Testing function, check the run's results
  against the asked ids instead.

- **Site Comments: empty-page paging budget stops before a visible page (lead, comment-mentions
  review round 55, 2026-12-12):** Automatic top-level paging stops after its page budget when the
  first seven pages contain only blocked authors and a later page holds a visible comment, so the
  sheet can show its empty state although a continuation cursor exists, with no last row or control
  to continue. Proposed fix: show a continuation control whenever the empty-page budget expires
  while more pages remain. (Independent round 49, item 5.)

- **Site Comments: block/unblock mention deletion test coverage (lead, comment-mentions review
  round 55, 2026-12-12):** `server/internal/comments/mentions_test.go`'s block/unblock test calls
  the deletion helper directly and edits the block table itself, so removing the production
  `DropMentionsBetween` calls in `devices/requests.go` would leave the test passing. Proposed fix:
  exercise the real block and unblock handlers and verify permanent deletion after both.
  (Independent round 49, item 6.)

- **Site Comments: Clear History during an in-flight Delete (lead, comment-mentions review round 54,
  2026-12-12):** A DELETE has left the phone, Clear History and Data drops its retraction row,
  another open sheet re-reads before the server commits the deletion, and the DELETE then succeeds;
  without a pending retraction row no confirmation is published, so the other open sheet keeps
  showing the comment until its next re-read or reopen. Cost: rare double action; the sheet corrects
  on reopen. Proposed fix: publish a confirmation for any server-confirmed delete even without a
  pending row, without recreating cleared data. (Codex round 54, item 1, accepted by the lead as a
  follow-up.)

- **Site Comments: property-test oracle fidelity (lead, comment-mentions review round 53,
  2026-12-12):** The window re-read property test oracle derives its expected window from numeric
  offsets and the model's cursors instead of tracking requested extent independently. Proposed fix:
  have the oracle track requested extent independently and exercise keyset pagination and ranked
  batches. (Codex round 53, item 7.)

- **Mention friends in Site Comments (owner, 2026-12-09 night):** "I should also be able to tag
  my friends in site comments and they get a notification from it that when tapped it opens the
  site comments for that page and opens a new tab." In progress on branch `comment-mentions`:
  docs/research/comment-mentions-design.md. **Owner decided (2026-12-10):** D1 every reader sees
  the friend's display name as a mention; D2 the friend is told by an encrypted card in your
  Messages chat, no server mention push; D3 the exact page is shown above the field and sent
  unless removed; D5 deleting the comment within 2 minutes takes the card back, later the friend
  keeps it; D4 (not asked) no switch, mute or block. Consequences: the server stores the public
  mention (account, range, name); only friends can be mentioned (server-checked); anyone
  mentioned can Remove My Name. **Owner (2026-12-11):** Q1 yes, the Passport lists every comment
  that shows your name, with Remove My Name; no feature ships switched off and no flags unless he
  asks, so the mentions, the list and both approved policy texts (design §7) ship together, with
  no flag. Decision: "Site Comments: mentions of friends".

- **Bar motion probe:** for a shared host without leads both reported label opacities are 0 while the shared reveal shows, so BarScrollMotionTests skips its visible-host checks then; with leads it pairs the stand-ins' opacity with the original labels' geometry. Report the visible shared drawing and its presentation geometry. (Codex, bar-scroll-followup final round 1, MINOR.)

- **Address pill collapse test:** in `aPrivateHebrewSearchCrossesOverWhole` (`Packages/PlainKit/Tests/ShellUITests/AddressPillCollapseTests.swift`), the short-word mutation asserts only that the band check fails. Also assert that coverage stays at or above 80% and the longest missing run is above 1, so it proves the run bound catches the gap on its own. (Codex review, MINOR, 2026-12-12.)

- **Bar motion test follow-ups (Codex rounds 7-13 on fix-bar-motion-test, 2026-12-12): not blocking under the close rule.**
  - The one-step reveal does not judge the glass's own opacity: a glass left fully transparent at the right place passes. The probe's `barAlpha` is the button bar's, which the search sheet's morph fades out right after the reveal, so it cannot be used; the probe would need the pill's own presentation opacity (Codex round 8 rigor).
  - ChromeProbe keeps at most 64 pending set-events and drops the oldest silently (`BrowserViewController+ChromeProbe.swift`, `noteSet`). A stall with more sets than that would fail as unset instead of being read; keep them all until the sample or mark the overflow (Codex round 8 code, Polish).
  - Two catch-ups in one gesture pass; the bound is the tenth cap, by the lead's ruling of 2026-12-11 (Codex round 7 code raised it as once per gesture).
  - A replay one pixel back passes: drawn 10 then the replaced 9.67 while the bar moves on (models [0,10,20,30,40], frame 1 sets [9.67,10]). One pixel is within the rounding the judge must tolerate; a one-way rule (a frame must move forward along the model's motion) would be a new judge design that risks false fails on overshoot and settling. Lead's ruling, 2026-12-12 (Codex round 10 rigor).
  - The judge's own lag mutation (`laggingAFrame`) can pass through overlapping tolerances and repeated sets on contrived recordings (sets [[0],[1],[1,11],[11,21],[21,31]]), so a correct recording would fail as "the check passed the bar drawn a frame late". Never seen in a live run (Codex round 9 rigor, Polish). Round 13 (code) found the re-pick after a repeated place adds another such case: a bar jumping between 10.67, 10 and 5 every frame (sets [[10.67],[10.33,10],[10.67],[10,5],[10.67],[5]]). Filed by the lead's round 13 rule: not a real motion.

- **Late answers outside the side pane (Codex r80, second round 33, 2026-12-12): follow-ups, not part of msg-button-taps.**
  - A page link tap while an external link's app check waits can be overtaken when the external link finishes.
  - A second card tap while the first card's app check waits is ignored until the first check answers.
  - Leaving a conversation while its card's app check waits still opens that post over the next chat.
  - A late external arrival still dismisses the tab switcher or address editing when it opens its tab.
  - Undo under Full Width restores the page behind the pane (BrowserViewController+KeyCommands.swift:338, `messagesOwnsTheKeys` excludes Full Width); add a Full Width undo test.
  - Pane gate lint: escaping closures with unknown callback names and whole-function allowlist entries are not checked (Codex r82 MINOR 2).
  - A card whose app check answers while the tab switcher shows is dropped (the `!isShowingGallery` guard in `messagesOpenPostInPlain`; same on dev).
  - A card whose app check answers while a sheet is presented is dropped (the `presentedViewController == nil` guard; same on dev).
  - A link dropped on the tab strip or sidebar is lost if a resize releases that controller before the item provider answers (weak `self` in the drop handlers; same on dev).
  - Passport's Debug-only Fill Test Code button takes its pane ticket after the code lookup, not at the tap (Codex r86 #4).
  - Some PaneGateTests phase waits use a bare continuation and can hang on a regression instead of failing (Codex r88 note); give them a timeout.

- **The Messages pane can jump (lead, msg-button-taps final runs, 2026-12-12): the background case fixed on branch fix-pane-pop; the foreground case open.**
  - Background case (the reliable repro, `testLeavingTheAppMidWay` on the Duo inner screen and ipad-mini): the pane's slide (`animateSidePanePresentation`, a SwiftUI spring UIKit steps on the main thread, its clock started at the call) was asked or still running while the scene was in the background. On return it showed where it began for a few frames, then its end in one frame. Fixed on `fix-pane-pop`: the pane settles where the state says when its scene enters the background, and a change asked in the background is made at once. The tap script reports `away` (a slide still in flight as the app came back) and the leave test requires `away=0`; without the fix it fails with `away=1` while `pops` stays 0. The 1.4 s worst frame was the time in the background, not our code.
  - Foreground case (open, needs a design choice): once on the Duo inner screen during a rotation under load (`testFastTapsWhileTheWindowTurns`, `popAt=pane:fast,f12`: held at 946 for four on-time frames, then 836). Same signature: UIKit stepped the slide late and it caught up by the wall clock. Options: drive the pane's slide by a clock that advances only on drawn frames (`SpringDriver` with `fromFirstFrame`, as the surface does), or run it as a Core Animation spring on the render server (`Motion.animate(spring:)`). Same curve either way; the lead decides.
  - Logs: build/msg-button-taps-proof/matrix-rerun9a/duo-inner/xcodebuild.log, matrix-final9a/ipad-mini/xcodebuild.log, runs/bisect-duo-70a2ab92a.log, matrix-pops/ipad-mini/xcodebuild.log.

- **Pane settle follow-ups (Codex, fix-pane-pop, 2026-12-12): not blocking under the close rule.**
  - The divider's own settle (`SidePaneDividerController`, a `SpringDriver` without `fromFirstFrame`) running when the app leaves lands at its end on return; `closeWhileSettling` goes through it, not through the background check.
  - Under Reduce Motion, the settle at the background does not cancel a running root-view crossfade (it ends on its own).
  - `settleMessagesSurface` still listens for the app's background, not the window's scene's (iPad with two windows).
  - The Passport's ticket lookup (`browser(for:)` in `Plain/AppMessages.swift`, conversations and Notices links) has no unit test: the app target is outside the package tests.

- **Show the page under Full Width or a covered split half (owner decision, 2026-12-10): fixed on branch `ui-show-the-page` (lane ui-followups, 2026-12-16), for the next TestFlight once merged.** The user's picks go through `showPicked` and the address submit through `givePageItsRoom(.requestedTab)`; the gallery's automatic exit, a tab closed and a sync do not.
  When Messages (or any side pane section) has the whole width, or a split's half is under the
  pane, and the user types an address, picks a tab, opens New Tab or uses Switch to Window, the
  page comes into view ("Show the page"). This supersedes the state rules' line "page kept out
  of sight under Full Width; the bar acts on it". Its own lane after `msg-button-taps` lands:
  every door calls `givePageItsRoom(for:)`; the doors found so far are listed in that lane's
  handoff (address submit and suggestions, sidebar/strip/keys/switcher tab picks, gallery card,
  gallery New Tab and its fallback branch, the gallery's automatic exit (must not), mode
  switches, Leave Private, Reopen Closed (menu, key, toast, address field), archived restore,
  bar swipe, drag to split and VoiceOver Split With, Browse for Me sources and Search Instead).

- **A link opened while Messages was up stayed on Messages (owner, 2026-12-09):** fixed on branch
  `msg-button-taps` (its last commits), for the next TestFlight once merged. A page that takes
  the screen closes Messages where it covers the page; the pane beside the page stays
  (docs/decisions.md, "A page that takes the screen closes Messages over it").

- **Tapping the Messages button fast left the button on and nothing open (owner, 2026-12-09):**
  fixed on branch `msg-button-taps`, for the next TestFlight once merged. Messages open is one
  state per window; the button, the pane and the full-screen surface are drawn from it, and the
  surface turns around mid-way, so the last tap wins (docs/decisions.md, "A control never stores
  the state it shows"). Not run: a fold in the middle of the motion (needs the device's hinge).

- **Notices: saved appeal meeting 409 changed shows no line saying it was not sent (lead,
  mod-notices-app review, 2026-12-12):** a saved appeal sent after a hold became a removal meets
  `409 changed`. The field goes back to editing with no line saying the appeal was not sent. Keep
  the draft and say the decision changed (needs an owner string). (Codex MINOR, bc59cf1f5.)

- **Notices: appeal counter VoiceOver reads "100 characters over" past saturation (lead,
  mod-notices-app review, 2026-12-12):** past the counter's bound VoiceOver says "100 characters
  over" when 500 must go. Say "100+ over" once the count saturates (needs an owner string). (Codex
  MINOR, bc59cf1f5.)

- **Notices: server accepts "context" answer on a messages-based ban (lead, mod-notices-app review,
  2026-12-12):** the server accepts the `context` answer for a ban based on messages, and the banned
  Passport then says Plain reviewed the surrounding comments. Restrict that answer to comment
  decisions in the ops CLI, or word it by the ban's basis. (Codex MINOR, bc59cf1f5.)

- **Notices: ledger keeps claimed or toast on non-current presence (lead, mod-notices-app review,
  2026-12-12):** the ledger keeps `claimed` or `toast` on a first presence or a newer revision that
  says `current: false`. Delivery checks stop any toast, but the stored facts disagree. Clear both
  flags on every non-current presence. The server never sends this today. (Codex MINOR, e251ae391.)

- **Notices: unrecognized 401 resets Notices and erases drafts (lead, mod-notices-app review,
  2026-12-12):** a 401 without `session_invalid` (a proxy or a broken server) resets Notices and
  erases saved appeal drafts even though Messages keeps the session. Treat an unrecognized 401 as a
  failed request. (Codex MINOR, e251ae391.)

- **Notices: comment restored while site comments are off never reads as back (lead, mod-notices-app
  review, 2026-12-12):** pre-existing on `dev`: a comment restored while its site has comments
  switched off is recorded as not readable. When the site reopens, it never reads as back. Check
  readability again for reversed comments whose target still exists. (Codex MINOR, e251ae391.)

- **Notices: Find on Page does not hold open toast (lead, mod-notices-app review, 2026-12-12):**
  Find on Page does not hold the open's toast. With the find bar and keyboard up, a pending toast
  can show over them. Add the find navigator to the toast's free check and its page-free watch.
  (Codex MINOR, 0ecb1ad63.)

- **Notices: unsent appeal draft on a second phone deleted on appeal_exists (lead, mod-notices-app
  review, 2026-12-12):** an unsent appeal draft on a second phone is deleted when the first phone's
  appeal lands. Phone A sends an appeal while phone B has different words typed; B's send gets 409
  `appeal_exists` and B's words go. The same happens when a send's success answer is lost and the
  person edits before the retry. The appeal stands (one per decision), only the second wording is
  lost. A possible "Copy your words" action on a sent appeal waits for the owner's string. (Codex
  139-1, MINOR by lead ruling, 0ecb1ad63.)

- **Notices: account push over friend-request Report sheet (lead, mod-notices-app review,
  2026-12-12):** an account push tapped while the Passport's friend-request Report sheet is open
  opens Notices under that sheet; on a wide screen the list can acknowledge entries the sheet
  covers. Dismiss Passport-owned UIKit sheets before opening Notices. (Codex MINOR, 5f6f6763b.)

- **Notices: address search sheet does not hold open toast (lead, mod-notices-app review,
  2026-12-12):** the address search sheet does not hold the open's toast, so a toast claimed while
  search is open can show over the search results. Add the sheet's open state to the toast's free
  check and its page-free watch. (Codex MINOR, 5f6f6763b.)

- **Notices: cold-launch splash window not counted as a cover (lead, mod-notices-app review,
  2026-12-12):** the cold-launch splash window does not count as a cover, so a fast read can spend
  part of the toast's four seconds behind the splash. Register the splash as a scene cover until
  its window goes. (Codex MINOR, 5f6f6763b.)

- **Notices: banned Passport acknowledgment after ban lifted (lead, mod-notices-app review,
  2026-12-12):** if the server lifts a ban while the banned Passport's acknowledgment is on its
  way, a later round can acknowledge the reversal although the banned section no longer shows it.
  Check each round that the asked id is still the standing ban. (Codex MINOR, 5f6f6763b.)

- **Notices: model test L4 owed-toast tracking (lead, mod-notices-app review, 2026-12-12):** the
  model test's L4 check records a toast owed only when the fixture hears its acknowledgment, so a
  change that never offers an eligible removal could pass. Track owed toasts apart from
  acknowledgments. (Codex MINOR, 5f6f6763b.)

- **Notices: cold push launch drops route after ten seconds (lead, mod-notices-app review,
  2026-12-12):** on a cold push launch where the account takes more than ten seconds to load, the
  Notices route is dropped. Keep the route until the account settles; drop it on sign-out. (Codex
  MINOR, 5f6f6763b.)

- **Open flakes (ci-green, 2026-12-12):**
  - **`WebEngineTests` `TierTests/forwardFromAHeldFormResultSendsOnlyThePageGoneForwardTo`:**
    hit a 60 s "timed out waiting for forward" failure once under load. Cause is open.
  - **`WebEngineTests` `HiddenItemsTests/fullPageIsTheWholePageWithTheVisiblePartLocated(zoom:)`:**
    failed once in an iOS package run (dev push b64) and passed on retry, with the earlier WebEngine
    flake fix already in. Cause is open.
  - **`MessagesTests` `PendingRequestSendTests/aLinkCardGoesAsTheRequestsMessageWithItsPicture`:**
    hit a 30 s wait for Ben's card picture. A probe disproved the theory that the drain sends the
    card before its picture; cause is open.
  - **`MessagesTests` `AcceptProofTests/aPhotoUploadedOnABareAcceptIsNotPostedPastTheCutOver`:**
    failed 1 of 3 runs alone with a 30 s timeout at load around 60 on `dev` `6f6635143`, after the
    engine leak fix. Cause is open.
  - **`MessagesTests` `ResetProofTests` (`aSessionEndedWithoutProofKeepsNothing`,
    `aSignOutThatCannotKeepItsTokenFails`, `aRefusedReadOfAPendingSignOutLosesNothing`) and
    `AccountLifecycleTests/aPhoneWithoutTheKeyWaitsAsksAndReplacesOnlyWhenTaken`:** failed in
    full-target runs on `dev` `6f6635143` on a test Mac. Not yet triaged.
  - **`MessagesTests` `CardBuilderPlatformTests/anInstagramShareLinkBuildsTheReelsCard`:**
    failed once in a full-target run because the card built without its picture. Not yet triaged.
    Seen again 2026-12-13 in tier 1 (account-session-object), passed alone.
  - **`MessagesTests` `AccountLifecycleTests/signOutSealFailuresDropOnlyDeterministicRows`:**
    failed in a full-target `swift test` run (tier 1, lane account-session-object, 2026-12-13) and
    passed alone. Not yet triaged.
  - **UI tests (`LaunchTests/testReturnAfterALongTimeOpensAFreshSearchThatOpensANewTab`):**
    hit one 60 s idle stall while typing after the `TestAnimationIdle` idle fix. Cause is open.
    Likely the same, recheck (2026-12-16): the iPad stall named by `-PlainIdleProbe` was
    `ButtonBar.setVisibility` fading Back and Forward with a UIView spring whose animation state
    never closed; fixed on dev by ui-buttonbar-idle (a plain layer fade, none on a hidden button).
  - **UI tests (`SwipeBackTests/testConversationContentSwipePopsOffABubble`, quarantined):**
    a 24-run probe on the iPhone 17 simulator under load reproduced the bounce twice. In both,
    UIKit's own interactive content pop cancelled at release (68 % complete, negative completion
    velocity) with no app code or re-push running. The test's long swipe ends with a hold that slows
    the finger near UIKit's complete-or-cancel boundary; owed: a release UIKit always completes.
  - **UI tests (`CommentMentionsTests/testComposingAMention`, quarantined):**
    flaked in 3 tier 1 runs (`cee85975d`, `b0af02c19`, `a2a3dfc16`), each failing `"picked again"`
    after tapping the second `@an` mention row following `attachEveryScreen`, and passed when run
    alone. Owed to leave quarantine: find why the second mention tap misses or drops under tier 1
    load (keyboard hide/return after `attachEveryScreen` or mention-row hit/insert race), fix the
    underlying cause in the app or test wait, and verify repeated clean tier 1 runs.
  - **`server/internal/flowtest` X1 log secret check (NOTE):**
    does not register the signed Apple notification payloads (JWTs) built in `apple_flow_test.go`
    (around lines 315 and 350), so logging one would not be caught. Owed: register them as secrets.
    DONE 2026-12-15 (lane `server-followups`): the notice payloads, the tampered one and the
    future-dated one pass through `e.secret`.

- **One tombstone tag shared by two banned accounts (Codex, lane `server-followups`, 2026-12-15; own lane, needs a migration):**
  `tombstones` has `tag` as its primary key (0002_auth.sql), so a tag belongs to one account. Two
  accounts can carry the same tag: email aliases that canonicalize to one address give one email
  tag (`auth/email.go` ~202-207). Ban both: each `banned/` object lists the tag, but the second
  ban's `INSERT ... ON CONFLICT (tag) DO NOTHING` (`auth/moderation.go` ~288) leaves the row with
  the first. After a restore, `ApplyBanObject`'s `ON CONFLICT (tag) DO UPDATE SET account_id`
  (~744) gives it to whichever object came last. An `unban` of that account
  (`DELETE FROM tombstones WHERE account_id = $1`) then removes the tag while the other ban
  stands, and `reconcile_bans` never writes tombstones, so the banned address can sign up again.
  Proposed fix: key tombstones by `(tag, account_id)`. Sign-in checks already read
  `EXISTS (... WHERE tag = $1)` (`auth/methods.go` ~70) and unban deletes by account, so both keep
  working with several rows per tag; add an index on `account_id` (today every per-account read
  scans). Deploy overlap: the old build's two `ON CONFLICT (tag)` inserts need a unique constraint
  on `tag` alone and error without one, and a new `ON CONFLICT (tag, account_id)` errors while the
  primary key on `tag` still stands, so the switch is one migration and one build: drop the
  primary key on `tag`, add `PRIMARY KEY (tag, account_id)` and the `account_id` index; the new
  build writes `ON CONFLICT (tag, account_id) DO NOTHING` in both places (ApplyBanObject then
  stops moving a tag between accounts). Only the old build's ban (an owner command) and restore
  step use those inserts: §9 step 6 already forbids moderation commands during the overlap, and a
  restore never runs then, so the old build never meets the new key. Sign-in's tag check works on
  both schemas. Index-only on a small table. Test: two accounts sharing a tag,
  both banned, a restore step, unban one: the tag still blocks sign-up.
  DONE 2026-12-15 (lane `tombstone-key`): migration 0044 (`tombstone_owner_key`; renumber to
  the next free number if another lands first) keys tombstones by `(tag, account_id)` and adds
  `tombstones_account`; the ban and the restore step insert `ON CONFLICT (tag, account_id) DO
  NOTHING`. `TestSharedTombstoneTag` (red on the old key: the shared address signed up while the
  second ban stood); `TestUpgradeFromProduction` checks production's rows, the previous build's
  reads and unban on the new key, its two inserts refused (42P10, nothing written), and both
  lookups' indexes.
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

- **reset-extra: review findings left open at merge (lead, 2026-12-12):**
  the lead accepted these non-blocking review findings as follow-ups (lane `account-session-object` for the lifecycle ones):
  (a) Failed-write edge: if the server confirms Delete Account but writing `pending-deletes.json` fails, and the person then signs out offline before another request hears `account_deleted`, Sign Out removes the last session reference without recording the deletion debt; when the pending sign-out is later confirmed, the deleted account's synced keys stay on the phone (`AccountLifecycle.swift` ~549-573, 624-633, 829-835). Proposed fix: keep the confirmed deletion in memory after the failed write and require it to be saved before a later Sign Out removes the session reference.
  (b) Test gap: no engine test keeps `signouts.json` unreadable (an I/O error, not malformed JSON) through a background refresh to prove one server sign-out and no duplicate after storage returns (`AccountLifecycleTests.swift` ~686-812).
  (c) Test gap: the Start Fresh limit flow test does not assert `retry_after_s` right after the extra replacement, while all four replacements are in the window, against the second replacement's expiry (`server/internal/flowtest/reset_extra_flow_test.go` ~81-106).
  (d) Doc: `docs/messages-auth.md` §7.8 says a malformed `ended` list compares nothing; a structurally invalid `ended` value (e.g. a JSON object) is refused with 400 by normal JSON validation before the limit check, and only malformed token strings inside an array are ignored (`server/internal/devices/handlers.go` ~158-175).
  (e) Test design: the lifecycle property test (`AccountLifecyclePlanTests`) drives its own gate and executor loop rather than the engine's, checks clean-start convergence every sixth step rather than after each injected failure, and its I4 oracle still filters vault names by account; the Start Fresh "nothing sent" check is recorded after success rather than at the transport.
  (f) UI: `PassportFlow.startNewAccount` loses `.noAccount` when Sign Out fails, so "Use a New Account" disappears until the screen is opened again.

- **Account lifecycle holes found by reset-extra review round 26, pre-existing on dev (lead, 2026-12-12):**
  four pre-existing lifecycle holes on `origin/dev` belong to the later lane `account-session-object`:
  (a) Delete Account races a sign-in: `deleteAccount()` (`Packages/PlainKit/Sources/Messages/Engine/MessagesEngine+Account.swift:1807-1823` on `origin/dev`) awaits `POST /v1/account/delete` under account A's token and then erases whatever session is current, so if account B was adopted meanwhile, B's local data and keys are erased; the event should carry the account and session it was made under.
  (b) An unreadable session at boot is treated as ended: `bootOnce` (`Packages/PlainKit/Sources/Messages/Engine/MessagesEngine.swift:587-597` on `origin/dev`) sets `session.invalid` when the `.session` read fails, so a later Sign Out holds no token and keeps no pending sign-out while the session stays live on the server; unknown validity should stay unknown until a successful read.
  (c) A refused check-credential write has no recovery: `handleSessionError` (`Packages/PlainKit/Sources/Messages/Engine/MessagesEngine.swift:791-793` on `origin/dev`) writes `.endedSession` with `try?` and then deletes the session token, so a later `account_deleted` can no longer be heard (`docs/messages-auth.md` §7.7); the write should be a prerequisite of deleting its source, or rebuilt at the next start.
  (d) A failed session-file removal is ignored at erase: `eraseLocalNow` (`Packages/PlainKit/Sources/Messages/Engine/MessagesEngine+Account.swift:1978` on `origin/dev`) ignores `saveSession()`'s result, so after Delete Account a stale session file returns at restart and Passport shows "Sign in again" for a deleted account; erase completion should include the session file.

- **Other devices: slow clock future-date pruning (lead, fix-reinstall-devices review, 2026-12-12):**
  a slow local clock plus an old own save can prune a live entry locally until that phone sends
  again (at most a day). Bound future-date pruning by confirmed server-dated rows. (Codex MINOR,
  145e22161.)

- **Other devices: upgrade test restart before retired delete acknowledgment (lead,
  fix-reinstall-devices review, 2026-12-12):** the upgrade test should restart between queueing a
  retired own id's delete and its acknowledgment, to prove the re-queue at start. (Codex NOTE,
  145e22161.)

- **Other devices: a purge whose marker cannot be stored (lead, fix-reinstall-devices review,
  2026-12-12):** When the user deletes Plain's iCloud data and the database write that records the
  purge fails, a later relaunch can send this phone's device record again without a tab change.
  Cost: one re-upload of this phone's own tab list after the user deleted Plain's iCloud data.
  Proposed fix: when the marker write fails, the purge reports the failure to the user instead of
  claiming success. (Codex BLOCKING on 9de32d446, accepted by the lead as a follow-up.)

- **Use Another Device and Start Fresh: privacy policy, email and reset limit (owner, 2026-12-10):**
  both sentences the lane adds to the privacy policy (docs/privacy.md and
  server/internal/web/privacy.md) are approved as written: "one short notice when Messages
  starts fresh on a new device (it has no link)" and "When you let another of your devices into
  Messages by scanning its code, a sealed copy of your key passes through Plain's server for up
  to 10 minutes; the server cannot open it." A first email draft was not approved ("make it
  clear to the user what they are supposed to do, with a clear path of action"; "securing an
  account doesn't mean much to anyone"). The second is approved with this exact text, built:
  subject "Your Plain messages were reset"; body "Messages for @<handle> were set up again on a
  new device on <date>. Your earlier messages are not on that device, and your other devices
  were signed out." / "If this was you, you don't need to do anything." / "If it wasn't you,
  someone else can read this email account. Do this, in order:" / "1. Change the password of
  this email account." / "2. Open Plain on your phone, tap Messages and sign in again." / "3. Tap
  Start Fresh, not Use Another Device. That signs the other device out." / "Plain". With no
  handle it says "your account"; the date reads "January 2, 2006 at 15:04 UTC". He disliked
  "started fresh" as a description, so the sign-in line on a phone another device signed out
  matches the email: "Messages were reset on another device." (design lead approved).
  Reset limit: "Owner always gets one more": after 3 resets in 24 hours, one more is still
  allowed from a phone that was signed in to the account before that day's first reset, and an
  intruder must not qualify. Today's data could not prove "signed in before" (signing in
  again deleted the phone's only ended-session token); the lead approved the smallest sound
  design (docs/messages-auth.md §7.8 on branch `reset-extra`, with three limits for the owner to
  see). Built on branches `new-device-journey` (email, line) and `reset-extra` (the one more),
  not merged.

- **The sign-in stutters while dragged with the keyboard up (owner, 2026-12-09, TestFlight, just
  signed out of Messages):** "when I scroll the sign-in view when I just logged out, I see a log in
  view that stutters a bunch as I drag the dialog up and down with the keyboard out; this seems
  like a huge bug, needs to be addressed." Fixed on branch `signin-sheet-stutter`, for the next
  TestFlight once merged: the sheet took the keyboard's room from `keyboardLayoutGuide`, which
  moves every frame of a drag, and SwiftUI's own keyboard room followed the drag too, so the
  whole sign-in page laid out again each frame. The room is now set when the keyboard moves
  only and SwiftUI's is off; the dragged sheet moves as one picture. The same fix covers the
  signed-in Passport (Edit Profile, Add Friends' search); the report sheet is as it was.
  docs/decisions.md, "The keyboard sheet holds still while it is dragged".

- **Moderation should tell the right people, with a screen and an appeal (owner, 2026-12-09):**
  "the appropriate ones should notify the appropriate parties… don't overdo it, sometimes people
  don't have to know. Or also through a notification in our app and maybe some sort of screen
  that shows what happened; others can appeal etc." App side built on branch `mod-notices-app`
  (server side on dev since 2026-12-11; app unmerged): Passport > Notices only while there is an entry,
  one quiet toast per change at the next open (never for a hold), an appeal in place, the banned
  Passport's appeal, and the account push opening Notices. docs/ui-reference.md, "Notices";
  decision: "Moderation notices in the app".
  Wording (owner, 2026-12-10): keep "A person at Plain decided this." (the footnote on an active
  removed-comment or ban entry) and "Plain acted on it." (a reporter's Report Reviewed entry when
  the report was acted on) as written. Review had suggested removing the first and naming the
  outcome, or "Your report was reviewed", for the second; both suggestions were declined.

- **Hidden messages: the reveal looks weird, a scroll jump, unclear rules (owner, 2026-12-09
  night, from his phone):** "the hidden to show animation needs to be reviewed, seems weird; also
  that whole feature needs to be reviewed too: I got a weird scroll up trying to see it; needs to
  feel more intuitive; I'm not sure when things hide again or when all of them unhide. Think of
  better UX in general and transition animations." Branch `hidden-rework`, merged 2026-12-11. Findings,
  the new rule and the motion: docs/research/hidden-rework.md.
  Owner answers (2026-12-10, through the lead): (1) a tap on a covered message shows only the one
  tapped, never every hidden message in the chat; (2) a new message that would be hidden arrives
  covered, even while others are shown; (3) his own answer, the same day: the Face ID unlock lasts
  "Until I leave the chat": one Face ID per visit to a chat, later taps in that visit show at
  once, and everything covers again on leaving. Built that way, and (4) accepted by the owner the
  same day ("sounds good to me"): Hide Again, or hiding the last message that shows, also ends the
  visit, so the next show asks (otherwise a cover put back by hand would open for anyone who taps
  it).

- **Plain in Spanish (owner, 2026-12-09 and 2026-12-10):** "Spanish only first, with full
  string-catalog plumbing; more languages later." On branch `spanish`, not merged. Owner,
  2026-12-10: the 40 most visible strings approved as sent; neutral Latin American Spanish with
  "tú"; Reading List is "Lista de lectura" (not Apple's "Lecturas"); Friends "amigos", Friend
  Requests "Solicitudes de amistad"; Passport stays "Passport", a product name. Lead, 2026-12-10,
  until the owner says otherwise: Browse for Me "Navega por mí", Leave Private "Salir de
  privada", Spain gets the Latin American wording ("Configuración"). Owner, 2026-12-10: the
  tagline is "La web, *sin más*."; the privacy policy and terms get a Spanish courtesy
  translation with a line that the English version governs. Owner, 2026-12-10, after reading
  the drafts: "looks good, i read the spanish"; the approved text's sha256 is recorded in
  server/internal/web/legal-es.sha256, and any later change to its wording is a new approval
  (show him only the changed Spanish sentences, beside their English). Lead, 2026-12-10: app
  icon names translated (Amanecer, Noche, Coral, Papel);
  the English the owner approved stays as it was. Glossary: docs/localization.md.
- **The bottom bar stutters while scrolling, on a regular iPhone (owner, 2026-12-09, a TestFlight
  tester's video beside Basement Browser):** "it is sort of the handling of the conversion of the
  bar as we scroll." Fixed on branch `bar-scroll-stutter`, for the next TestFlight once merged.
  The video showed it: once the bar reached the small pill, a short spring of its own widened the
  pill to the row and held the pill's place on screen while it ran, so the pill froze for about
  ten frames and then jumped (down and away as it hid, or up to full size as the bar came back,
  after the buttons were already out). Now the pill follows the scroll on every frame, in one
  motion: it keeps its place while the buttons drop away (by a third of the collapse), then widens
  to the row with the finger, and back the same way; nothing runs after the finger, and the host
  ends whole in the small pill. A spring for the widening was built and recorded beside it and
  rejected (it moved the pill on its own, up to 54 pt a frame). docs/decisions.md, "The bar's
  collapse follows the finger".

- **Your name in a mention came out highlighted blue (owner, 2026-12-10):** "in messages when I am
  tagged in a message my name comes out highlighted blue, keep the styling except the highlighted
  part." Fixed on branch `mention-no-wash`, for the next TestFlight once merged. A mention of you
  in someone else's bubble keeps its semibold name, the accent colour, the tap that opens the
  person and "Open Ana" for VoiceOver; only the soft wash behind it is gone. docs/decisions.md,
  "Messages: group mentions".

- **Archive after a day by default (owner, 2026-12-09):** "change the default clean up for tabs to one day, I like it better." Built on branch `tab-cleanup-day`, not merged: `FixedChoices.defaultArchiveAfter` is One Day. Owner, asked about testers with One Week saved: "everyone gets one day": a one-time change at first launch turns a saved One Week into One Day and touches no other value. The first pass archives every tab idle for a day at once (up to the archive room of 1,000 tabs, longest idle first; the switcher says "N tabs archived · Show"); they stay in Archived Tabs for 30 days. Decision: "Archive after a day by default, again".
- **A thread's order differs between the two phones after a request (tester, 2026-12-09):**
  someone wrote first while their request waited; the other side accepted and replied; the
  writer's phone showed the reply above their own first message, the other phone the reverse.
  Investigated on branch `messages-list-polish` against the real server with two phones
  (`LiveThreadOrderTests`): both phones always show one order, the server's, and the writer's
  messages all have their place; two different orders are not reproduced. Words written after the request's one message wait for the
  accept and go when it reaches the writer's phone, so a reply sent before that comes first on
  both phones. Open for the owner: whether such words should keep their place before the reply
  (the server would have to take and number them while the request waits).
  docs/decisions.md, "Messages: the list's order and time".

- **Messages list: newest on top like iMessage; every row showed the same time after a
  reinstall; the search bar looked square once (owner, 2026-12-09):** fixed on branch
  `messages-list-polish`, for the next TestFlight once merged. A row's time and place come from
  its latest message (the server's time for it), never from when the phone restored it; a
  migration dates every existing row once, so phones heal without another reinstall. Reactions,
  receipts, typing, drafts and group changes do not move a row; pins stay put; the list holds
  still while you scroll or swipe. The search field is a capsule by its own shape now; it had
  read its height before layout. docs/decisions.md, "Messages: the list's order and time".

- **Mention people in group chats (owner, 2026-12-09):** "in group chats I should be able to tag
  group members; see how iMessage does this and replicate, but fitted to our own style and
  feel." Built on branch `group-mentions`, not merged: `@` in a group's composer offers its
  members; a pick puts the name in as one unit; bubbles draw mentions as the person's current
  name, a tap opens you your Passport and anyone else their person card
  (as a commenter's name does); a mention of you alerts in a muted group
  (as `@username` already did), at most 10 times an hour per sender. Design:
  docs/research/group-mentions-design.md; decision: "Messages: group mentions".
- **Sign Out's and Delete Account's dialogs came up at the top of the screen (owner, 2026-12-09,
  TestFlight, iPhone Duo):** "in the Duo at least, the dialogs for Sign Out and Delete Account
  show way off, like in the top of the screen; they should come from the button it came from
  respectively." Fixed on branch `passport-dialog-anchor`, for the next TestFlight once merged.
  The same day's change had moved every Passport question onto the screen; on a wide screen a
  confirmation is a popover pointing at the view it hangs on, so it pointed at the whole screen.
  Each now comes from its control: Sign Out's row, Delete Account's red words, Start Fresh's
  button (asked from the Messages list too), the banned Passport's two buttons, History's Clear
  and a download's row. A different-account sign-in asks with a centered alert. Rule:
  docs/ui-reference.md, "A confirmation comes from the control that asked"; decision: "A
  confirmation hangs on its control, outside its `.disabled`".

- **Tap a person in Site Comments (owner, 2026-12-09, testing as App Review):** "I should be able
  to tap on a person in Site Comments and it opens Messages or Passport appropriately to request
  them as a friend." Built on branch `comment-person`, for the next TestFlight once merged. The
  username opens that person's card (the one a scan or a link opens): Add, Requested, Accept,
  Message or Unblock as things stand, with Report… and Block in its •••; one's own opens one's
  Passport; signed out, the sign-in first. Opening it sends nothing. docs/decisions.md, "Site
  Comments: a tap on a person".

- **A way to view the Passport in Settings; Settings simpler (owner, 2026-12-09):** "I think
  there should be a way in Settings to view Passport, it only makes sense. Simplify Settings,
  don't remove features, just think about it and clean it up; seems a bit complex right now."
  Built on branch `settings-clean`, for the next TestFlight once merged: the person leads
  Settings (their picture, name and @username; signed out, "Messages" and the sign-in page's
  line), and a tap opens the same Passport Messages opens. The eleven one-row cards are six
  grouped cards (how you browse, how it looks, what Plain keeps, About, then Clear History and
  Data alone at the end), each row with its glyph; Page Appearance's "Off" reads "Original".
  Nothing was removed and nothing takes a tap more. docs/ui-reference.md, "Settings"; decision:
  "Settings, simplified: the person first, rows in cards".

- **Holding a message in a group makes the person's profile picture disappear; review that whole
  UI (owner, 2026-12-09, TestFlight):** fixed on branch `msg-hold-menu`, for the next TestFlight
  once merged. The hold lifted the whole row, cut to the bubble's outline, so everything else in
  the row went the moment the press was felt, half a second before the blur: the sender's face
  and name, the state under the message, the faces of who read it. After the menu closed the
  row stood for about 0.7 s with bare text (no bubble, no face) until the system gave it back.
  Now only the message lifts; the rest of the row stays and blurs with the conversation, and is
  there when the blur clears. What the review found (file and line on dev 0e2eb38b), all fixed
  here:
  1. `ConversationViewController.swift:1585`: the preview's view was the cell's whole
     `contentView` with the bubble as its visible path. Fix: the message's own parts live in
     `ChatMessageCell.liftView`, and that view is what lifts; the face, name, footer, seen faces
     and earlier versions are outside it.
  2. Same line, on the way back: the row showed text with no bubble, face or name for about
     0.7 s after the blur cleared (the system returns the lifted view only when it reports the
     close over). Fixed by 1: the row keeps everything but the message, and the message lands
     on it.
  3. `ConversationViewController.swift:1555` and `:1562`: the message came back to whatever
     row sat at the index path the menu opened on. Fix: the row is found by the message's id.
  4. `ConversationViewController.swift:635` and `:700`: a message that arrived (or a row that
     went) while the menu was up reloaded the list, which hands the lifted row's cell to
     another message under the menu. Fix: no row comes or goes from the press until the system
     reports the menu's close over; those rows show then (`rowsAfterMenu`). Hide covers the
     waiting rows too. Changes in place
     (a reaction, who read it) still show at once.
  5. `ConversationViewController.swift:1574`: text with no bubble (emoji alone) lifted as a
     square with a shadow around it. Fix: no shadow path where there is no plate.
  6. No signpost on the hold (AGENTS.md). Added: `messages.menu.lift`, `messages.menu.drop`.
  Found and not fixed, each needs its own lane:
  7. On the Duo's outer screen (simulator), a hold with the keyboard down brings the keyboard
     up over the menu and the held message; with the keyboard up it steps aside as designed.
     dev does the same (`build/msg-hold-menu-proof/matrix/duo-outer-keyboard-over-menu.png`);
     no field reports the focus while the menu is up, so the cause is not known yet. To check
     on a Duo first: the simulator may be alone in this.
     Closed 2026-12-16 (ui-followups): the simulator's, not Plain's. A `-PlainIdleProbe` run of
     `MessageHoldTests/testCaptureHolds` on the iPhone 17 logged every `becomeFirstResponder`:
     under all eight held menus with the keyboard drawn, the first responder stayed the browser,
     no field took focus and no keyboard-will-show came (docs/testing.md, "A keyboard with no
     first responder"; the 14 Pro showed none, 6 of 6). One hold on the 14 Pro is in the device
     pass.
     The grey smear beside Send's presets menu (the same review) is the system menu's glass over
     the dark message bubble behind it, not Send's lift: a circle-only lift for Send changed
     nothing visible, so it was dropped (lead's design call, 2026-12-16).
  8. A reaction picked from the menu, Undo Send's row and the keyboard's return show about
     0.7 s after the blur clears: the system keeps the lifted message until it reports the
     close over (`messages.menu.drop`, 0.97 s). As on dev. Sooner needs a close that does not
     fly the message back, or a preview of Plain's own.
  Left as it is, on purpose: the system places the lifted message beside its menu (a few points
  to the side, more near the screen's edges, a message taller than the screen scaled to fit),
  plays the lift's haptic and crossfades under Reduce Motion; Plain adds nothing to those. The
  menu's items and order did not change (docs/state-rules.md). docs/decisions.md, "A held
  message lifts by itself".

- **Signing in on another phone read as stuck (owner, 2026-12-09: "I must be able to log in
  from another device like this and the keys thing needs to fix itself… we can't release like
  this"; later "it seemed kind of stuck; this whole experience needs to be improved"):** step 1
  built on branch `new-device-keys`, for the next TestFlight once merged. Ten seconds, then
  "Looking for your messages" with one button, Start Fresh, on the Passport, the Messages list
  and the intro, and a way to it from Site Comments; the phone keeps looking for the key and
  finishes by itself if it comes. Step 2 built on branch `new-device-journey` (2026-12-09):
  Use Another Device (a scan from a signed-in device brings the key, only offered when a scan
  can work), the Scan Code row on the old device, the tightened words, Start Fresh limited to 3 a
  day with an email notice, the share sheet's setting-up line, the intro's code asked in place.
  Still open: comments before setup is finished (step 1b's comments part), the empty chat's line
  after Start Fresh. docs/research/new-device-keys.md, docs/research/key-recovery-design.md;
  decisions "A new device without the account key", "A new device's journey".
- **Open Copied Link has a cut piece of a circle at its right end (owner, 2026-12-09, Duo outer
  screen, "still"):** built on branch `copied-link-row`, for the next TestFlight once merged. It
  was the system Paste button, shown when another app copied the link: the row sized its slot
  from the button's size when the button was made, which the system reports as zero until it
  has drawn its label, then clipped it, so only 4 pt of the capsule's right end showed (and only
  that sliver took a tap). The slot now takes the button's size whenever the system reports
  it, nothing clips it, the title truncates beside it, and at the accessibility text sizes the
  button stops growing so the title keeps its room. Captures never showed it: test runs
  hide the Paste button (their pasteboard is private); `-PlainFixtureForeignLink` now shows it.
  docs/decisions.md, "Open Copied Link's Paste button is whole".
- **Settings > AutoFill is too wordy (owner, on the Duo, 2026-12-09):** "the UI in the AutoFill
  screen is too wordy, find a more elegant way… it's info the user isn't even asking about at the
  moment, might create doubt" and "I don't like the hints under the sections, just provide the
  feature; if the user wants all that info they can go to the privacy policy or whatever." Built
  on branch `autofill-quiet`, for the next TestFlight once merged: Settings > AutoFill and its
  editors have no footers; the one line left is "Set a passcode to save cards.", only on a device
  with no passcode; the card editor says only what is wrong with what was typed. The same rule
  took the hints off the rest of Settings (Search Engine, Tab Layout, Archive Tabs, Appearance, Page
  Appearance, AutoFill's row, Privacy Report and its report, App Icon, Import, Clear History and
  Data). Left: Tab Layout's "This screen is too narrow for a tab list." on a narrow screen, the
  custom engine's "%s" line, Import's Safari step and destination, About's license. The AutoFill
  editors keep each field's name above a filled field. The rule is in
  docs/ui-reference.md, "Settings"; decision: "Settings: no explanatory footers".
  The same rule, 2026-12-11 (lead): the chat's Info sheet lost the line under Hide Media
  ("Photos, videos, files and links in this chat stay covered until you show them."; it came
  with the hidden-media lane on 2026-12-08, before the rule). "Until you leave" under Show All in
  a cover's menu stays: it is the action's own scope, not a hint under a setting.
- **Post View for links from outside Plain may come back (2026-12-09):** for 1.0 a post's link
  that another app (or a widget, Shortcuts, Spotlight, Handoff) hands to Plain loads its real
  page. Owner: "Real page for outside links." Apple's rule for a default browser asks for the
  destination itself, and the entitlement is not worth a test. If Apple turns out to be fine
  with it (ask App Review, or see another default browser do it), Post View for outside links
  can return: `PostViewRules.Navigation.isFromOutside` is the one switch. Nothing on such a page
  offers Post View today (there is no "Show Post"); an offer in the pill, like Reader's, would
  be the calm way back. docs/decisions.md, "Post View: a link from outside loads its page".
- **Delete Account on the Passport: a more elegant style (2026-12-09):** built on branch
  `delete-account-style` (on top of `delete-account-fix`), for the next TestFlight once merged.
  Sign Out keeps its card; Delete Account is now quiet red words under it, no fill or card, the
  last thing on the screen and set apart so it is never hit by mistake. Its confirmation is
  unchanged. docs/decisions.md, "Delete Account as quiet red words".
- **Delete Account stuck at the code (2026-12-09, release blocker, App Review account):** fixed
  on branch `delete-account-fix`, for the next TestFlight once merged. The code alert came up
  with its field and buttons disabled on every email account. Now the code, Delete Account and
  Cancel always work, a wrong code is asked again, and closing the Passport stops it at any
  step. docs/decisions.md, "Delete Account: the code step could not be answered".
- **The side pane's top wastes a row on the Duo's inner screen (owner, 2026-12-09):** built on
  branch `side-pane-top`, for the next TestFlight once merged. In landscape with the pane at Half
  or wider its header (picker, Full Width, ×) is on the address bar's row, ending 16 pt before
  the clock and battery, and its content starts 48 pt higher. At Narrow (30%) and upright the
  whole header does not fit beside them and stays under them, as before. Device check: inner
  screen, pane at Half on Messages, then Narrow, then upright. docs/decisions.md, "The side
  pane's header on the status line".

- **A picture can't be pasted into a message (TestFlight friend, 2026-12-09):** built on branch
  `paste-image`, for the next TestFlight once merged. Paste in a chat's field now takes photos
  and videos (from Photos, Safari, a screenshot's Copy; several at once): they wait in the
  tray as picked ones do, and words pasted beside them go into the field. ⌘V and, on an iPad, a
  drop do the same. docs/decisions.md, "Messages: pasting photos into the composer".

- **The share extension is bulky; sending should come first (owner, 2026-12-09):** "the share
  extension UI can be made more elegant; the buttons are huge right now and the share in Plain
  Messages should be the top priority". Built on branch `share-sheet-design`, pushed, not merged.
  "Plain" in another app's share sheet is now a paper card at the screen's foot over the dimmed
  app, as tall as what it holds: the link as one compact line, the people filling the card (56 pt
  faces, four to a phone's row), search only past three rows of them; Read Later and Add to
  Favorites are two quiet capsules at the card's foot, and that place becomes the note with Send
  inside it once someone is picked. Outcomes show in place by symbol and motion. Every feature
  kept. docs/decisions.md, "Share sheet: a card sized to its content".
- **A group should show who has read a message, the way Instagram does (2026-12-09):** built on
  branch `group-seen`, for the next TestFlight once merged. Each member's face stands under the
  last message they read and glides down as they read on; four faces, then "+N"; tap them for
  "Seen by" with the names. Read Receipts Off sends none and shows none. DMs keep "Read".
  Research: `docs/research/group-seen.md`; decision: "Messages: who has read a group message".
- **Pop-ups held back without a tap (2026-12-09):** built on branch `popup-notice`, for the next
  TestFlight once merged. From the feature gap audit, row 11: a page that opens a pop-up without a
  tap gets one quiet toast, "Pop-up blocked", with Open (opens it as the page's tab); a long press
  on Open, or Site Settings' Pop-ups, allows the site, remembered. docs/decisions.md, "Pop-ups".
- **Inline completion: Browse for Me above the completed row (2026-12-09, branch
  `inline-completion`), owner's call, later.** While the field shows a completed address the
  Browse for Me row still sits first, above the completed page's row (the design round's minor:
  it weakens "the completed page is nearest the field"). Kept as is for now; one option is to
  fade Browse for Me while a completion shows, keeping its space.
- **The three dots menu is getting complicated (owner, 2026-12-09):** built on branch
  `more-menu`, for the next TestFlight once merged. More keeps every feature but shows fewer,
  calmer blocks in one fixed order: the address row, the four tiles, one row of the page's chips
  (Favorite, Read Later, Send, Comments), Site Settings (now with Zoom and Hide Distracting
  Items, everything Plain remembers for the site), and the places (New Tab on a phone, History,
  Reading List, Favorites, Settings). New Private Tab, Reopen Closed Tab and Archived Tabs moved
  to the tabs they act on (the tabs button's long press, the switcher, the start screen).
  docs/decisions.md, "The page sheet, simplified".
- **Listen to Page (2026-12-09, branch `listen-to-page`):** built and pushed, not merged. Left for
  the device pass (the simulator has no real voice output or lock screen): the voice's rate at
  0.75× (measured only on the Mac's voice, which would not slow below 0.91×), the lock screen and
  AirPods controls, a call pausing and resuming it, and the soundtrack handing over. Also on the
  Duo: on the simulator a keyboard shows under any menu opened on the outer and inner screens (the
  Listen glyph's, and the image menu in `web-content-fixes` proof alike) while the search field
  stays closed (`ListenUITests` checks it); see whether the device does the same.
  - Device pass: start a page's video at the instant Listen stops; the video should keep
    playing (a known small window, docs/decisions.md, "A page's sound takes the session").
  - Open (owner's call): on the SE at the accessibility text sizes the host's head fades while
    Listen reads (Reload has already yielded; the headphones never do, as the one way to the voice
    in the window). Making Listen yield would hide the controls mid-playback on other tabs (the
    page sheet row is the controls only on the page being read), so it was left. Options: accept
    the cut host there, or let Listen yield only on the tab being read, where More's page sheet
    still has the controls.
- **Calendar, contact and AR files, what review left (2026-12-09, web-content-fixes):** on
  branch `web-content-fixes`, one line each (docs/decisions.md, "Calendar, contact and AR files"):
  - A contact card with thousands of fields (5 MB of `EMAIL:` lines) passes the size limit and
    lays out slowly in the New Contact sheet; a cap on fields per card would bound it.
  - Plain sets itself as the Add to Calendar sheet's presentation delegate, which may skip
    EventKitUI's own "discard changes?" question on a swipe down; check on a device.
  - Quick Look's 3D and AR views are untested: the simulator shows the model's file card.
  - A file's own VTIMEZONE is checked by its offsets and whether it keeps daylight time, not by
    its transition dates: a zone named `America/New_York` whose file moves the change to April
    still shows by the system's dates. Running the file's own rules is past this lane's size.
  - A `.reality` name served with a `.usdz` type skips the USD first-file check; Quick Look then
    shows any zip's file card (no harm, but not a model).

- **Large Content Viewer on the bar (2026-12-09):** built on branch `shell-fixes`, for the next
  TestFlight once merged. From the feature gap audit, section 2: at the accessibility text sizes a
  long press on any glyph in the bars and the address pill (Back, Forward, Messages, Tabs, New
  Tab, More, the sidebar toggle, Reload or Stop, Page Appearance, Site Comments, Copy Link,
  Dictate, Browse) and the side pane's close and expand shows it large with its name. Lifting on
  it acts as a tap; sliding off cancels. Back, Forward, Tabs, New Tab and Reload still open their
  menus if the hold goes on. A card's close button keeps opening the card's menu, which has
  Close Tab. docs/decisions.md, "Large Content Viewer".
- **Add to Home Screen (2026-12-09):** built on branch `shell-fixes`, for the next TestFlight once
  merged. From the feature gap audit, row 3: the share sheet of a page offers it, as in Safari and
  Chrome, with the page's title and the site's icon. iOS opens the icon as a web app of its own
  (its default) or in the default browser. Not in private tabs. docs/decisions.md, "Add to Home
  Screen".
- **Sharing to Plain signed out lost the page; it could not keep pages (2026-12-09):** built on
  branch `share-saves`, for the next TestFlight once merged. From the feature gap audit: signed
  out, "Plain" in another app's share sheet offered Save for Later, which nothing ever read. Now
  the sheet offers Read Later and Add to Favorites under any shared link, signed in or not; Plain
  puts them in the reading list and favorites the next time it runs (at once when it is running),
  and iCloud syncs them. Save for Later records from earlier builds land in the reading list.
  docs/decisions.md, "Share sheet: Read Later and Add to Favorites".
- **Share saves, open items on old Save for Later notes (2026-12-09, lead's Codex review of
  `share-saves`):** each concerns only the notes earlier builds kept with Save for Later, which
  become a reading list item's excerpt; left for their own change.
  - An in-app Read Later of the same page whose article extraction finishes after the note was
    imported replaces the note with the article's excerpt (`saveForLater` sets `excerpt`). Fix:
    keep share notes apart from the extracted excerpt, or merge in `saveForLater` too.
  - A note (or merged notes) longer than 1,000 characters is cut by iCloud sync, which exports
    the excerpt's first 1,000; a newer record from another device then brings the cut text back
    over the whole one (`Sync.swift`). Fix: sync notes in full, or never let a synced excerpt
    replace a longer local one that starts with it.
  - Note order across partial imports: a note that becomes readable only after a newer one was
    imported goes before all of the item's text, not between (no per-note dates are kept).
    Nothing is lost.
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

- **Database write failures: three of the four areas left on 2026-12-08 are closed (2026-12-22, branch
  `messages-write-gaps`; `write-errors-deferred` is not merged and is not needed):** what the disk
  refuses is kept in memory and written again after 15 s, then 30 s, up to 8 min apart
  (`MessagesEngine+OwedWrites.swift`), and at the next connect: the announcement of a new name or
  photo, noted in the session file so it outlives the run where that file could be saved; drafts, never over a newer draft, a
  send, a delete or a notification reply; receipts, never `read` ones once Read Receipts was turned
  off. The same account signing in again carries drafts and receipts. Trust holds
  followed the same day; a refused Accept or check now says it failed (branch `messages-trust-serial`,
  decisions.md "Messages: one path for a friend's key"). Still open: Drafts and receipts are lost if Plain ends before the disk takes
  them, and receipts being written when the session is replaced are lost if that write fails; `resendProfile` and `resendAccountData` (a friend's new
  device) still only log a mark that fails; a snapshot key the Keychain cannot read leaves the old
  trust snapshot in place (`writeTrustSnapshot`, `messages.snapshotKey`). A background refresh that iOS cancels no
  longer deletes the extensions' trust snapshot (same branch).
  Also open from round 7: Downloads logs a failed save or
  Clear List and goes on, so the entry or the clear is lost at the next launch. Left open by the last review of
  `write-errors-core` (round 3): a downloaded attachment whose install write fails three times
  is deleted and may then fall past its expiry (dev deletes it at the first failure); and a
  history flush asked for again while a failed `history_out` delete waits can upload the same
  batch again before the 15 s rest.
- **Notification filtering entitlement: switch it on when Apple grants it (2026-12-07):** refused
  by Apple (2026-12-16), request N86APMPNY9. Owner: "note the thing about the entitlement we are waiting so it
  gets implemented properly then". It no longer gates 1.0 (owner, 2026-12-09: "I think we can
  release now and quickly release hotfixes after"): 1.0 goes to App Review without it, and it
  ships in the first update after Apple grants it. The checklist (what to switch on, which
  paths change, what to test): docs/research/messages-notifications.md §13, "When the filtering
  entitlement arrives (N86APMPNY9): checklist".
- **Reactions quote the message like iMessage (2026-12-07):** partly done. Owner: "make
  reactions quote the message like iMessage does". The wording is in TestFlight 2612080059
  (branch `reaction-quote`, dev 622a5f4d): `Reacted ❤️ to “see you at 8”`, "your photo", the
  file's name. Left: the notification extension has no copy of the reacted-to message, so rows still say "your
  message" until the lead picks a source (docs/research/messages-notifications.md §8, "Reaction
  quotes"). Meanwhile a removed reaction no longer pushes, and a reaction to someone else's
  message no longer says "your message".
- **Perf: New Tab to keyboard at rest is 5% over perf-baseline on dev (2026-12-13, for the
  end-of-work perf loop):** The simulator A/B of the `chat-send-scroll` lane (5521b9e1) against
  `perf-baseline` (ba3dfd42) found New Tab to keyboard at rest moved from 477.2 to 502.9 ms
  (+24.0 ms, +5.0%, interval +15.9 to +32.0, margin 24.1). Every other metric was the same.
  Against the lane's own `dev` base (80414057), the same metric was the same (481.8 vs 474.4 ms).
  So `dev` itself has drifted on this metric since `perf-baseline`; the lane does not touch the
  New Tab path. Next: bisect `dev` between ba3dfd42 and 80414057 on `testNewTabToSearchField`.
- **Messages: a rare jump under a still finger on the Duo inner screen (2026-12-13, follow-up,
  chat-send-scroll):** `ChatSendScrollTests/testAStillFingerKeepsTheRowAtTheEyeInABusyGroup` failed
  once in about 24 runs on the Duo inner row: the row at the eye moved up to 248 pt under a still
  finger. The still report showed one offset move of -65 to -87 pt by the screen's own `setOffset`
  from `apply`, ending 65 pt past the end of the history while UIKit tracked the touch (flag T), in
  the frame of a change of rows (`v64`) as someone wrote. With the still-finger clamp cancel
  (`cancelAutomaticOffsetAnimation`, Codex r6 on `chat-send-scroll`), it passed 3 of 3 runs; without
  it, 1 of 2 valid runs failed with the same signature. So the cancel helps, but does not cover
  every case. Next: find why `apply` places the offset past the end under a still finger at that
  change, and keep the row at the eye pinned there.


## Done

- **"The passport animation flip should be remade more performant like the intro folding one
  works", then "the whole card", the shine too (owner, 2026-12-15; lane `passport-flip-mesh`, not
  yet in a build):** the card is drawn by the splash's Metal parts from pictures made once, at rest
  and in the turn: no view body runs for a turn or for the sheen's motion, the sheen is interpolated
  at the display's rate and nothing is drawn while the phone lies still; the splash's shaders are
  unchanged. "The shine looks like a rainbow" (owner, 2026-12-16): the light now carries only the
  chosen icon's own colors, one hue and a moving white glint ("satin", approved: "that's the one I
  like"). Numbers and the design: docs/decisions.md, "Passport: the card turns as paper";
  docs/perf-log.md, "Passport card".

- **"Nothing shows when I hold the send button and the + button doesn't have a countdown option
  anymore" (owner, TestFlight b75, 2026-12-15; lane `fix-countdown-blocked-state`, not yet in a
  build):** he had hit the daily cap and the composer removed both ways in without a word. Done:
  no daily or hourly cap ("remove the daily limit", "the 4 an hour per chat needs to be removed
  too"); a new countdown replaces your own running one; while someone else's runs, + › Countdown
  and Hold Send's presets stay, dimmed, with "Ana · 18:32 left". The in-place Live Activity
  update on a replace is a follow-up build (docs/decisions.md, "Countdowns: replace your own; no
  caps").

- **Passkey sign-in blocked under Stolen Device Protection** (owner, 2026-12-14, TestFlight, iPhone Duo, away from home): "it kept showing the Touch ID thing and then the Stolen Device Protection pop-up would come up and not allow me to put in the Touch ID. This is preventing me from using a passkey." Lane `fix-passkey-sdp`. Investigation: no Plain code runs on the web passkey path (WebKit and iOS own the prompt and the SDP sheet), and no Plain prompt starts during it on a regular tab; the facts are in docs/research/notes.md, "Passkeys under Stolen Device Protection". Open until it is known whether Safari does the same on the same site and place. Closed 2026-12-14: it cleared once the owner got home (Stolen Device Protection's familiar-location rule); no Plain cause found in code (docs/research/notes.md).
- **HIGH, data loss: history writes that fail without a word can lose messages at Sign Out (history-retry-bound Codex review round 2, lead, 2026-12-14; lane `signout-seed-guard`):** three places in the Messages engine end a history pass on a failed write as if it worked. (1) Sign Out's last flush seeds `history_seed` through `seedHistory` (`MessagesEngine+History.swift:464`); a failed seed transaction ends the pass quietly, and the Sign Out leftovers (`MessagesEngine+Account.swift:2375`) keep `history_out` and `history_forget` but not `history_seed`, so the erase can take messages that never reached the log. This is on `dev` too. (2) `rescanDeletions` (`MessagesEngine+History.swift:398`) reports success after a failed write (`applyDeleted` fails, the pass returns true) and resets the read ladder. (3) In `flushForgets` (`MessagesEngine+History.swift:207`) a failed read of `history_forget`, or a server refusal that may pass, counts as success and resets the flush ladder before the forget is done. Fix: Sign Out does not erase while `history_seed` has rows (or carries them in its leftovers); the rescan and the forget read return failure and go through `retryHistoryAfterWriteFailure`; tests make each write fail and check that nothing is erased or counted as done. **Fixed in TestFlight 2612141316 (b64, dev c1d8aa46e):** owner ruling B (2026-12-14): Sign Out finishes and carries the unseeded rows in its sealed leftovers, sent with that account's own token (docs/decisions.md, "Sign Out carries unseeded history in its leftovers"); the rescan and forget failures go through the retry ladder and never reset it.

- **HIGH, cross-account: a failed account switch can leave A's photo showing until a stream event lands (history-retry-bound tier 1, lead, 2026-12-14; lane `signout-seed-guard`):** `AccountLifecycleTests/anAccountSwitchWithFailedProfilePhotoRemovalNeverShowsOldPhotoToNextAccount` failed at line 4751 (`probe.profile.photoJPEG == nil`) 6 times in 170 runs on the history-retry-bound lane under heavy load on this Mac (load 31 to 38), and 0 in 100 on `dev`; 30 interleaved lane/dev pairs under added load then failed 0 and 0, so it is not lane code. Cause: on the erase/switch path `performEraseLocal` (`MessagesEngine+Account.swift:4353`) clears the profile only by emitting `.profile(MessagesProfile())` on the event stream; the probe and the UI (`MessagesService.swift:173`) read it from that stream, so until the event lands the old account's photo stays. Fix: clear the profile synchronously on the erase/switch path, before the stream event, and keep the test's check strict. **Fixed in TestFlight 2612141316 (b64, dev c1d8aa46e):** the engine keeps the profile it last published, read at once; `MessagesService` reads it on each `.profile` event and when Sign Out or a switch ends, and the test reads it without waiting on the stream (a new test holds the event and checks the photo is already gone).

- **Two Messages tests failed under load (2026-12-12, branch `fix-notif-picture-flake`):**
  `NotificationPictureTests/aSlowFetchLeavesTheRowAsTextOnTime` asserted a 5 s wall-clock bound
  (it took 5.5 s on a loaded Mac) and `EngineTests/outboxRetriesWithBackoff` rounded recorded waits
  that real time had shortened. The product deadline is not wrong: `NotificationPictureLoad.load`
  takes an injected `sleep` (default `Task.sleep`, unchanged), and the test fires the deadline by
  hand while the fetch ignores its cancel. The outbox test pins the ladder and checks the waits in
  drift-tolerant windows, in order. Neither is quarantined. Open: a regression that waits for the
  cancelled fetch would hang the picture test instead of failing it.
- **Duo simulator: `press(.home)` and `XCUIDevice.orientation` never reach the app in UI tests (2026-12-12):** fixed on branch `fix-duo-leave-app`. Earlier blamed on simulator sets after `msg-button-taps`, but a scene-lifecycle probe showed it is the Duo simulator itself (measured on both outer and inner screens; the earlier baseline never measured `cut`). Fixed with the shared `leaveAppAndReturn` helper (activates Settings and waits deterministically for background/foreground states), explicit `skipIfDuoRotation()` skips on rotation-dependent tests, and removing `MessagesButtonTapsTests`'s duo-inner `cut=0` exemption.
- **Group chats get a photo, and any member changes it and the name (2026-12-09):** built on
  branch `group-photo`, not merged or shipped yet. Owner: "I should be able to give group chats a
  profile pic; any member should be able to change it, along with the name." In a group's Info
  the picture is the control (Choose Photo, Take Photo, Remove Photo, the profile's own picker and
  crop), with the Group Name row under it; both for any member. It shows in the list, the header,
  Info, the share pickers and notifications, end-to-end encrypted like a profile photo, with one
  quiet line in the chat. No server change. Phones on an older build show no group photo and keep
  the old name when a member who is no admin renames. (docs/decisions.md, "Messages: group
  photos")
- **Default page zoom for all sites (2026-12-09, branch `shell-fixes`):** left as it is (feature
  gap audit, row 7). A site starts at 100% and keeps the zoom you set for it. Following the
  phone's text size would zoom the whole layout, so pages at the accessibility sizes would run off
  the side, and pages that already follow the text size would grow twice. Why, with captures:
  docs/decisions.md, "Default page zoom".
- **The swipe up into the switcher "feels like an Android app" (2026-12-08):** fixed in
  TestFlight 2612082318 (branch `tab-gallery-feel`). Owner, on the Duo: "animation of the cards when I
  swipe up to go the switcher still isn't smooth, I'd describe feeling like an Android app, it
  just moves weird." Measured on an iPhone 14 Pro: the finger's page moved at 60 Hz on the 120 Hz
  screen, 18 ms behind the finger, and its release ran at 60 Hz too, because each update and the
  release went through `UIView.animate(Animation)`. Now the page is set under the finger with no
  animation and the release is three springs set once a frame: 120 Hz in every frame, 0 ms
  behind, no still frames at the release. Proof: `docs/research/tab-gallery-feel.md`. To check on the
  device.
- **Launch splash: the shape inside the P changed as the dawn cleared (2026-12-08):** fixed in
  TestFlight 2612081144 (branch `intro-p-shape`). As the dawn left the P's counter, its cut edge rolled
  back unevenly: fully on the left and bottom, tapering to nothing over thirty-four degrees on
  either side of the coral fold, so the counter turned lopsided (a flat shelf at the top, a
  point at the right). Now the edge rolls back the same all along the part that shows and stops short of the
  fold's edge, so the counter stays a circle with the fold's bite. The roll's size, the corner
  fold and the dive's timing are unchanged (docs/decisions.md, "The dive").
- **Nearby mark in chats dropped (2026-12-08):** done in TestFlight 2612080915 (branch
  `drop-nearby-mark`). Owner: it rarely shows on an iPhone, drop it. Removed from chats, Info and
  the code that fed it.
  People Nearby in Add Friends is unchanged (docs/decisions.md, "The Nearby mark in chats is
  dropped").
- **The app icon kept a badge of 1 after Sign Out (2026-12-08, iPhone 14 Pro):** fixed in
  TestFlight 2612080411 (branch `badge-signout`). The test account had one unanswered friend request.
  Sign Out already cleared the badge and rows once, as the state changed to signed out. Two
  gaps let the badge come back or stay: a push the server sent before it heard of the
  sign-out (it is told in the background, after the local erase; offline, later) reached the
  extension, which kept the server's badge and showed the row; and a session ended elsewhere
  ("Sign in again") or a ban cleared nothing. Now the extension gives a signed-out device's
  push badge 0 and only the generic words, every state with no account clears the badge and
  rows, and each return to Plain clears again while no account is here. No server change: the
  server stops pushing once the sign-out reaches it.
- **URL pill on the iPhone SE: a long site name still fades at its head ("overflow.com" for
  stackoverflow.com) (2026-12-08, followups):** done in TestFlight 2612081144 (titles-hosts). Owner's pick:
  Reload yields on a narrow pill, refined the same day: Reload and Stop give their room exactly
  when the site's name would not fit whole beside them, so stackoverflow.com shows whole on the SE
  and on the 402 pt phones, and a short name ("x.com") keeps Reload on every phone's pill. Reload and Stop
  stay in the page sheet, and pull to refresh still reloads. docs/decisions.md, "Reload yields
  when the name does not fit". What was there: The pill
  already gives the site every room docs/state-rules.md lets go (the subdomain, Messages, Site
  Comments, Page Appearance, the word "Private", then 90% size). What is left beside the host is
  Reload, which the rules say never yields. Options: (a) Reload yields on a narrow pill only when
  the site would otherwise fade (pull to refresh and the page sheet still reload); (b) the
  minimum size goes below 90% (85% fits about one more letter); (c) keep the fade. docs/decisions.md,
  "The pill's site on the SE: what could still give way".
- **A shared post opens over the chat and plays there (2026-12-07):** built in TestFlight
  2612080223 (branch `post-previews`, with the `post-viewer` lane's work). Owner: "the way we show them should also
  be improved I should be able to watch the media on the browser tab", then "actually the media
  should open in a sort of web view that gives me the option to make it into a tab in the
  browser. this will prevent users from having a bunch of open tabs etc." A card's tap used to
  make a new tab every time. Now the post opens in a viewer over the chat: it grows out of the
  card, plays there (Instagram, TikTok and X in their official embeds, YouTube on its page),
  and Close or a swipe down puts it back. "Open as Tab" turns the same page into a tab with no
  reload; Share and Copy Link are in its menu. Nothing reaches History before "Open as Tab".
  The last post closed stays ready for a minute. What needs the person's own login, per
  platform: `docs/research/post-viewing.md`. docs/decisions.md, "The post viewer".
- **Shared links had no preview (2026-12-07):** fixed in TestFlight 2612080223 (branch
  `post-previews`). Owner: "the
  experience needs to be improved for instagram links I don't even see the preview in the thread
  like I was on instagram does. probably needs to be reviewed for other platforms too". A link
  shared from another app was sent as its address and title only, and Instagram's share links
  were not known as posts. Now every shared, sent or pasted link gets its card built on the
  sender's phone: the picture at its own shape, the author, two lines of caption, the site's
  mark and name, a play glyph for video. Instagram, TikTok, YouTube, X, Reddit, Facebook,
  Threads, Spotify, Apple Music and Vimeo have their own mark; any other page shows its site's
  name and headline. The receiver's phone still fetches nothing from the platform. Limits
  (private Instagram posts, TikTok captions, Facebook videos) and the per-platform table:
  `docs/research/post-previews.md`. docs/decisions.md, "Post previews: every shared link gets
  its card".
- **Site Comment hearts were per phone (2026-12-08, audit FE-136):** fixed in
  TestFlight 2612080128 (branch `messages-audit`). After a reinstall or on a new phone, comments the account liked
  showed empty hearts. The hearts now come from the account (`GET /v1/comments/liked`), fetched
  after launch, at sign-in and hourly at most when Plain comes to the front; a tap still fills at
  once.
- **A photo, video or file reply to a message request never went (2026-12-08, audit):** fixed in
  TestFlight 2612080128 (branch `messages-audit`). Found by the Android audit (OQ-55), not by a tester. A
  text reply in a DM request accepted it; a reply with photos, a video or a file did not, and the
  server refused its upload while the request stood, so it waited "for Ana to accept" a request
  Ana had sent, for good. Every reply now accepts the request through one path, as text does
  (`ReplyAcceptsTests`).
- **A card's picture could be lost to a kill right after it arrived (2026-12-08, audit):** fixed
  in TestFlight 2612080128 (branch `messages-audit`). The picture's key lived in memory until it was
  fetched, and the queue row was already acknowledged: Plain killed in that moment kept the card
  without its picture for good, and one the network failed never tried again. The key is now
  stored with the message, and each run fetches what still waits (`AckDurabilityTests`).
- **A friend request's link card shows its picture (2026-12-07):** built in TestFlight
  2612080128 (branch `request-card-picture`, server and app; the server deploys first). Owner, asked "should that
  card show its picture before you accept?" with the trade-off (anyone who has your username can
  show you an image), chose "Show the picture". A link sent as the request's one message now goes
  with its picture: the person asked sees it in Add Friends, on the request itself, and in the
  conversation, before accepting. Only that one picture: a photo, a file or a second card's
  picture still waits for the accept. Report and Block work as before. Until the server is
  deployed, the card goes as its title and text, as today. docs/decisions.md, "A request's link
  card shows its picture".
- **A crash when a window closes while a link waits on the app check (2026-12-08):** fixed in
  TestFlight 2612080128 (branch `nav-decision-crash`). Found by a test run: WebKit raised "Completion handler passed to
  -[WebEngine.TabWebViewHandler webView:decidePolicyForNavigationAction:preferences:
  decisionHandler:] was not called" and took 19 tests with it. The cause was in the app, not
  the tests: a redirect hop of a link from another app waits on the "does an app take this?"
  check, and if the window (and with it the pool) went meanwhile, the late answer found no pool
  and dropped WebKit's handler unanswered, which crashes. A held decision is now always
  answered: the pool cancels it as it goes, and one dropped unanswered cancels itself.
- **The address is cut oddly on regular phones (2026-12-07):** built in TestFlight 2612080059
  (branch `url-fit`). Owner: "in regular devices like the 14 pro the url gets truncated weird,
  see if you have a more elegant way to make it fit, see what's out there". The pill now shows
  the whole host while it fits (the subdomain dimmed) and the site alone where it does not:
  "developer.apple.com" reads "apple.com", not "…loper.apple.com". A site's name is never cut
  while a glyph can give it room, and a trusted name in a subdomain can never stand beside a
  cut. On the narrowest phones a name still too long is drawn a little smaller, then fades at
  its head; there is no ellipsis any more. What other browsers do:
  `docs/research/url-display.md`. Open to your veto: regular phones keep both history buttons.
  docs/decisions.md, "The pill shows the site".
- **Build 2612071923 launched slower (2026-12-07):** fixed in TestFlight 2612080059
  (branch `perf-launch`). The batch perf A/B against `perf-baseline` failed: first frame +14%, search
  field +10%, last-tab launch +15%, memory +4 MB. The cause was the Add to Wallet fix:
  importing PassKit linked it into the app, so every launch loaded it. PassKit now loads the
  first time a page serves a pass, off the main thread; Add to Wallet works as before.
  docs/decisions.md, "PassKit loads on the first pass".
- **Reply swipe only on the bubble (2026-12-07, build 2612072254):** fixed in TestFlight
  2612080059 (branch `reply-swipe-bubble`). Owner: "for the reply gesture, it should only happen if I swipe the bubble
  of that message. Right now it gets in the way of the navigation back gesture from any message
  thread." In a conversation (one-to-one and groups; Site Comments has no reply swipe) a swipe
  right starts a reply only when your finger comes down on the message itself: its bubble, card,
  photos or quote, with a 4 pt margin (`FixedChoices.messagesReplySwipeSlop`). Anywhere else
  (beside a bubble, between messages, a name, an avatar, a time, a day line) the swipe goes back
  at once: Back no longer waits for the reply gesture to decide (`ChatSwipeStart`). The screen-edge
  swipe still goes back even over a bubble; a swipe left still shows the times; scrolling and the
  reply's own motion are unchanged. To check on the device.
- **Typing indicators (2026-12-07):** built in TestFlight 2612080059 (branch
  `typing`). Owner: "can you add typing indicators for single chats and for group chats. note how
  iMessage does it to show who is typing in a group chat", and "ensure the ui is smooth and
  elegant like the rest of the app". A bubble with three dots shows under the last message
  while the other person writes; in a group the faces of who is writing stand beside it. The
  list says "Typing…" or "Ana is typing…" on the row. It is end-to-end encrypted, never stored,
  never a notification, and never counts as unread. Nothing goes to or from a request or a
  blocked person. No new setting: it follows Read Receipts (off: you neither send nor see
  typing). Older builds show nothing and are not disturbed. A message takes the bubble's place
  without a jump. docs/decisions.md, "Messages: typing indicators".
- **Hardware-keyboard Return in the Messages composer was never checked (2026-12-08, inventory
  review):** checked on dev at 11cd14e4 (branch small-fixes); no fix needed. The rule (docs/ui-reference.md,
  "Composers"): on a hardware keyboard Return sends, Shift-Return makes a new line, and text still
  being composed keeps Return. `ComposerTextView` already does this. The UI tests
  (`KeyboardReturnTests/testComposerReturn`, `testCommentsComposerReturn`) skip on the test Macs'
  simulators, which give the typed key to no text view (both skipped again on test Mac 2, 2026-12-08).
  `ComposerReturnKeyTests` (FeatureUITests, iOS simulator) now reads the composer's key commands
  and performs them as UIKit does: Return sends, Shift- and Option-Return add a line, composed
  text and a read-only chat take no Return. It always runs.
- **People Nearby on the Passport home looked dead (2026-12-08, inventory FE-120):** removed in
  TestFlight 2612080128 (branch small-fixes). The Passport's home already showed no People Nearby since Add Friends took it
  over (2026-12-07); what remained was the old drop-down's code, never shown, and the state it
  drove. It is gone, and Add Friends' Nearby section is the one live place (docs/decisions.md,
  "People Nearby lives in Add Friends only").
- **Gallery perf budgets were set for the old spring (2026-12-08, inventory review):** changed on
  dev at 11cd14e4 (branch small-fixes); the device pass confirms them. `galleryMs` and `galleryTabMs` were 610
  target / 750 fail, set for the 0.42 s spring; the spring has been 0.3 s since 2026-11-28. The
  Duo's 15 device rows since then read 323.9-332.8 ms (gallery) and 306.4-313.4 ms (gallery tab).
  Now 330/410 and 315/390 (perf/budgets.json, docs/research/perf-goals.md): target the Duo's best
  plus under a frame, fail about 25% over its median for a slower phone.
- **Sidebar and side pane flicks disagreed (2026-12-08, inventory review):** fixed in TestFlight
  2612080128 (branch small-fixes). `FixedChoices.sidePaneFlickVelocity` (500 pt/s) said it was the sidebar's flick
  speed too, but the sidebar's drag hard-coded 600 pt/s. The sidebar now reads the same constant,
  so a flick between 500 and 600 pt/s gets the sidebar's settle bounce (0.12) as it does on the
  side pane's edge. `sidePaneDividerSlop` (6 pt) was never read: the divider's pan is a plain
  `UIPanGestureRecognizer`, whose own start distance is larger and can't be set, so the value
  could not act. It is gone, and decisions.md no longer claims a 6 pt start.
- **`scripts/shot.sh` failed on the test iPhone 14 Pro (2026-12-08):** fixed on dev at
  11cd14e4 (branch small-fixes). It stopped with "no active display": a single-display iPhone reports neither
  `active` nor `uniqueId` in `devicectl device info displays`, only `backlightState`. The script
  now reads a missing `active` from the backlight (`activeOn`) and captures a primary display
  without a display id. The Duo's two displays still report both fields and work as before.
  Checked on the 14 Pro through the device queue (one LCD capture).
- **The share sheet sends by itself (2026-12-07):** built in TestFlight 2612080128 (branch
  `share-send`). Owner: "the share extension should send the message not have me open
  the browser to send it that's a silly design". "Plain" in another app's share sheet now sends
  from the sheet: pick people, add a note, tap Send; the button shows "Sending", then a check and
  "Sent", and you are back in the app you were in. Plain never opens. The message is in the
  chat, as sent, the next time you look. With no connection (or a request not accepted yet, or a
  new key to check) the sheet says so in one line and offers Try Again and "Send Later from
  Plain"; Cancel then sends nothing. Links and text; photos and a link's picture from the sheet
  are a follow-up. The account key still never leaves the app; the extension uses only what it
  could already read. Guarded by `ShareSendTests` (with Plain's engine running beside the
  sheet's send), `LiveShareSendTests` (dev server) and `ShareSheetTests`. docs/decisions.md,
  "Share sheet: Send sends".
- **A tap on a notification crashed Plain (2026-12-07):** fixed in TestFlight 2612070453.
  Crashed in TestFlight 2612070100. Owner: "crash in TestFlight multiple time swhen users click a
  notification". The notification delegate's methods were `nonisolated async`, so the system's
  completion handler ran on a background thread, and UIKit raises when it is called off the main
  thread. Plain now calls the handler itself, on the main thread. `NotificationDelegateTests` (MessagesTests, on the
  iPhone simulator) calls the real Objective-C delegate methods, as the system does, and fails
  when a handler runs off the main thread or not exactly once.
- **A relaunch downloads a finished download again (2026-12-06):** fixed in TestFlight
  2612070705 (dev 8b8633ba). Found by the tests: relaunching soon after a download finished downloaded the same
  file again by itself, before any tap (screen recording: "plain-attachment 2.txt downloaded" right
  after the relaunch). The cause: a tab's page state was saved while the tapped link was still on
  its way (the save comes due a second after the page loads, and again when the app leaves the
  screen). WebKit's saved state then carries that address as the navigation in flight, and a
  restore loads it instead of the page. The link became a download and the tab went back to its
  page, but nothing saved the tab again, so the relaunch asked for the file again. The finished
  record was not late. Now a tab's state is never saved while a navigation has not committed; the
  save waits and runs when the navigation commits, fails, stops or becomes a download, so the file
  always holds a page the tab showed. Guarded by
  `SavedTabTests/aNavigationThatBecameADownloadIsNotWhatARestoredTabLoads` and
  `DownloadsTests/testListIsKeptAcrossRelaunchAndClearListKeepsFiles`, which is off the
  quarantine list.
  Follow-up (2026-12-07, from the review; TestFlight 2612071837, dev 3b61d3c4): three paths still wrote the navigation in flight, or
  nothing. Leaving the screen before the page's own save had run wrote no file; closing a tab
  (Reopen Closed Tab) and a memory-pressure discard wrote the web view's state as it was. The pool
  now keeps each tab's page as it was when its last navigation ended or it was last saved, and
  all three write that while a navigation has not committed. The tab's record keeps the page's
  address until the commit too (`Tab.savedURL`). A page that moved itself (`pushState`) is kept
  where it moved. Guarded by four more `SavedTabTests` (`leavingTheScreenDuringANavigation…`,
  `closingDuringANavigationKeepsThePage…`, `closingDuringANavigationKeepsWhereThePageMovedItself`,
  `discardingDuringANavigation…`).
- **The app never goes idle while a link menu is open on the iPad (2026-12-06):** closed
  2026-12-07, not an app bug. The idle probe (`-PlainIdleProbe`) names one open animation state
  under the menu: UIKit's drag lift (`_UIDragSourceLiftEffect`), paused at 0 while the menu is up
  so the link can still be dragged out of it. It draws nothing and costs no frames; the link
  preview and Plain animate nothing. This is the known cause in docs/decisions.md, "UI test idle
  stalls", and users keep the drag. The test now passes `-PlainUITestNoMenuDrag`, as the other
  menu-only tests do: 13 to 24 s instead of 145 s, and off the quarantine list.
- **The test debt handed over on 2026-12-07 (tests-debt lane, dev af2aeda3):** the quarantine list is empty.
  - `DarkPagesUITests/testInnerScreenSuggestionShowsOnceUnderTheTopBarAndStrip`: neither the test
    nor the suggestion is wrong on dev. It passed 5 of 5 on the iPad Pro 13" simulator (4 on
    template clones, 1 on a simulator made from scratch, the last under heavy load). The failing
    run of 2026-12-06 took 358 s: every step waited 60 s for the app to idle, so the card's 8 s
    were over before the test looked. That run could not be made to happen again. Likely the
    same as the ButtonBar fade stall fixed on dev by ui-buttonbar-idle (2026-12-16), recheck.
  - `AppLinkTests/testALinkAnAppClaimsOpensTheAppAndMakesNoTab`: Maps did take the link; three
    faults in the tests hid it. The fast waits slept the main thread between looks, and XCTest
    brings `XCUIApplication.state` to the main queue, so a wait for Plain to leave the foreground
    never saw it leave when the other app came up after the wait began. `waitUntil` now runs the
    main run loop between looks. Back in Plain, the tap on Tabs was aimed while the window still
    zoomed in and landed beside the button, on Messages; the tap now waits until the button
    stands still. And Maps' first launches on a new simulator ask for location, then contacts,
    system alerts that stay over Plain when the test comes back. The tests now use a link the
    simulator's Shortcuts claims (`TestServer.appLink`), which asks the system for nothing. The
    two redirect tests failed the same ways in turn and are covered by the same fixes.
  - `ContentModeTests` (`foldSwitchesToMobileAndBackKeepingTheParagraph`,
    `unfoldKeepsThePlaceReadBeforeTheFirstReflow`): two races in the tests, none in the app. They
    scrolled by script 100 ms before they read the place. On a busy simulator the load ends
    before the scroll view has the page's height (518 pt of a page many screens long), it answers
    the script's scroll with the top, and the page goes back there. The tests now wait for the
    page's height in the scroll view, scroll, and wait until the scroll view is where the page
    says it is. The unfold test also waited a fixed 150 ms, then on the page's answer, between
    the fold's first notice and its resize; past the 450 ms settle delay the app checks, forgets
    the place and reads it again after the reflow. That wait is now for the page's new width,
    with the settle delay held longer meanwhile (`ContentModeCoordinator.settleDelay`, the app's
    value unchanged).
  - `DarkPagesTests/lightAppLeavesPagesAloneAndDarkensLiveWithoutReload`: it expected `.inactive`
    200 ms after the load, but that is only the state before the engine's check, which runs
    250 ms (`darkPagesCheckDelay`) after the page's load event and answers `.native` for a light
    page in a light app. Under load the 50 ms between the two went. The test now waits for
    `.native`, the answer that stays.
- **An Instagram ad link said "This site is restricted on this iPhone" (2026-12-05):** fixed in
  TestFlight 2612062316 (dev a9b71ada). Owner: "I got a page that says the site is restricted on this
  iphone, but I can see it fine on safari". Plain's own blocker stopped the page: an EasyList rule
  (`.com/adv/`) carried no resource type, so WebKit applied it to the page the user opened, and
  Plain read WebKit's 104 (content blocker) as Screen Time (105, 106). Now no ad or tracker rule
  blocks the page the user opened unless the list says `$document`; the generator and a unit test
  fail if a list loses that. A page a `$document` rule blocks says "Plain's ad and tracker blocking
  stopped this page." with Go Back and Open Anyway; Open Anyway is remembered for the site (private
  tabs: that session only), the page's ads stay blocked, and Site Settings can forget it
  (docs/decisions.md, "Content blocking lists"). Device check done 2026-12-06 on the Duo inner
  screen (`BlockedPageCaptureTests` on the device): the message, Go Back to the page left, and Open
  Anyway opening the page all pass. Its performance follow-up (perf-top-frame: the migration's
  first-page wait, a pointless recompile of list 02, the private Open Anyway cache) is in the same
  build (dev f891ff3d).
- **The intro on the inner screen is a blown-up phone (2026-12-03):** built in TestFlight 2612030829, to check on the
  device. Owner: "on boarding doesn't have a duo specific inner screen layout. it just looks blown
  up version of the outer screen". Unfolded in landscape (and on iPads in landscape) the intro is
  now two columns that meet on the crease: the headline, its line and the buttons on the left, the
  dawn window with the mark or the step's demo on the right, Skip in the top right corner. Upright
  (and on iPads upright) it keeps the phone's window and mark, with the step and its buttons
  together in the middle instead of the button pinned to the bottom. Buttons no longer stretch
  (320 pt). Folding or unfolding mid-step moves everything at once without replaying the step. To
  check on the device: both columns, the crease clear in book pose, and an unfold mid-intro.
  (Introwide lane; docs/decisions.md, "Intro on wide screens".)
- **Summary errors in plain words, and pinch to summarize (2026-12-02):** built in TestFlight 2612022215, to check on the
  device. Owner: a summary failed with an "Apple Intelligence" error; "we shouldn't expose the
  Apple intelligence part", every error handled with a short explanation, and Arc Search's pinch
  to summarize. Every way a summary can fail now has one line of Plain's that says what happened
  ("This page can't be summarized.", "Summaries are busy right now.", "This page is too long to
  summarize."…), with Try Again only where it can help; none names Apple Intelligence. Summarize
  Page no longer shows on a page in a language the model can't write. A pinch in on an article
  at its smallest zoom summarizes it, on every screen (the inner screen's pinch to all tabs is
  gone, your choice); a firm tap says it is armed. The intro says so where summaries are ready,
  and people who update get a one-time tip in the summary sheet after a few summaries from the
  menu; the drag-to-split tip shows once over the strip or sidebar after a few tab drags. To
  check on the device: the pinch feel on a real article, and that zooming in and out never
  summarizes. (Summary-errors lane.)
- **Private tabs hidden in the app switcher and locked behind Face ID or Touch ID (2026-12-02):**
  built in TestFlight 2612021215, to check on the device. Owner: "support for private mode we should hide the web view
  content when in the app switcher and require touch id or face id respectively (watch the copy
  on devices as each is available) to open the private mode once there's at least one tab in it
  or whatever safari does now. also a cold start never starts in private tabs ever". In the app
  switcher a private window shows the private mark only. Leaving the app (or leaving private)
  locks private tabs that have a page; coming back shows "Private Browsing is Locked" with
  "Unlock with Face ID" (Touch ID, Optic ID, or "Unlock" with the passcode alone) and Leave
  Private. No setting, as Safari's default. A launch is never private. (privlock lane;
  docs/decisions.md, "Private tabs lock when you leave".)
- **Sidebar: drag a tab onto another to make a split, and a gesture to separate (2026-12-02):**
  built in TestFlight 2612021215, to check on the device. Owner: "the sidebar mode should allow me to hover a tab over
  another one and make them one split session as well as some other gesture to split them back
  into individuals". Drag a tab's row onto the middle of another tab's row and rest a moment: the
  row arms (a tick, its tile steps aside for the dragged one); let go and the two are one split on
  screen, the row's tab on the left. Between rows the drag still reorders. A pinch apart on a
  split's row separates it (a firm tap when it arms). ⌘Z undoes either. (Dragsplit lane;
  docs/decisions.md, "Sidebar: drag a tab onto another to split, pinch apart to separate".)
- **A place to see downloads, and downloads handled properly (2026-12-01):** fixed in TestFlight 2612011337, to check on
  the device. Owner: "do we have a place where users can see downloads? can we handle them
  properly?" Downloads (in the page sheet, and the toast's Show) now keeps finished downloads
  across relaunches while their file is in Files, and every window lists the same ones. Clear
  empties the list and keeps the files; Delete File removes one. A failed or cancelled download
  has Retry. A file appears in Files only once it has finished, never as a partial file. Private
  downloads are listed until the last private tab closes and never kept; Clear History and Data
  empties the list. (Downloads lane.)
- **The sidebar layouts: a skinny bar and a sidebar that holds the tabs (2026-12-01):** built in TestFlight 2612011451, to
  check on the device. Owner: "we need to improve the sidebar design of the address bar, the
  sidebar is empty and the address bar pretty much takes up the same space as in tab on top mode
  ... leave back and forward and reload on the address bar but settings (dots), new tab and tab
  switcher can be removed. swiping from the side the tabs pane is on should show it. and there
  should be a toggle ... also private mode can be toggled from the side menu". With Left or Right
  the bar now holds the sidebar's toggle, Back, Forward and the address with Reload. The sidebar
  shows from the first tab with New Tab on top, then the tabs, then Private (a switch), All Tabs
  and More (the page menu, Settings inside). A swipe in from the sidebar's edge shows it while it
  is hidden. (Sidebar lane; docs/decisions.md, "The skinny bar and the full sidebar".)
- **New Tab from a New Tab opened out of the switcher acts funny (2026-11-30, build
  2611302134):** fixed in TestFlight 2612010257, to check on the device. Owner: "if i tap new tab button in a new tab out
  of the switcher it acts funny check all scenarios so it works properly everywhere". Every way
  in was checked from every starting point on the Duo's inner screen, an iPad and an iPhone
  (docs/state-rules.md, "New Tab: where it lands, and what closing its field does"). Two things
  were wrong. A New Tab whose field closed with nothing typed removed itself and put you back on
  the tab before it, so New Tab from a New Tab undid itself and three in a row left one tab. Per
  your decision ("It stays"), a New Tab now always stays when its field closes, from a page too.
  And on the inner screen the strip then showed the empty tab half faded out with no close button
  (the same fade as the next item). (Tab fixes lane.)
- **One tab in the strip on the Duo's inner screen shows a weird gradient (2026-11-30, build
  2611302134):** fixed in TestFlight 2612010257, to check on the device. Owner: "single tab in the duo inner tab the tab
  bar looks weird like a weird gradient on the single tab bar". The strip fades an edge while tabs
  continue past it. When tabs closed (or a cancelled New Tab went) and the rest fit again, the
  fade stayed on: the lone tab faded out toward its end and its close button vanished under the
  fade. The strip now checks its edges again once the tabs have settled, on every close, in
  light, dark and private. (Tab fixes lane.)
- **Only one half of a split can be closed (2026-11-30, build 2611302134):** fixed in TestFlight 2612010257, to check on
  the device. Owner: "I cant even close the other pane, only one is closable". The split's entry
  in the strip and its row in the sidebar had one close button, on the focused half. Now each half
  has its own, the unfocused one dimmed with its half: either page closes without focusing it
  first, and the other page takes the window as a tab of its own. The entry's menu (Close for each
  half), VoiceOver's actions, ⌘W and Close Tab on the focused pane work as before. Every close in
  the strip and the sidebar now behaves like ⌘W: the Reopen toast, and the last private tab hands
  back to your regular tabs. (Tab fixes lane.)
- **The address bar's collapse shows a dark box around the pill, and odd corners, on the Duo's
  inner screen and iPad:** fixed in TestFlight 2612010647, to check on the device. Owner (2026-11-30): "the animation the
  address bar does when collapsing in the duo inner screen and iPad has the black box around it
  slightly as it transitions also the corner radius looks weird in the transition." The host's
  glass capsule under the pill (the small "apple.com" capsule the pill shrinks into) was scaled
  from its own size to the pill's by a transform, many times wider than tall: its ends turned
  elliptical and its glass rim thickened at both ends, the dark slivers outside the pill. It is
  now drawn at its true size at every frame (`TopBand.placeHostCapsule`): one capsule, its ends
  half its height, nothing outside it. (strip-on-band lane.)
- **The collapsed bar should take less room at the top:** built in TestFlight 2612010647, to check on the device. Owner
  (2026-11-30): "the whole address bar should reduce once the address bar is collapsed into the
  little version. it just seems like a lot of wasted space up top." And: "have the bar reduce
  animated along with the whole collapse animation of the address bar". Owner's call
  (2026-12-01): hide the status bar while collapsed, as Safari does. On the Duo's inner screen the
  clock and battery now fade out as the collapse begins and back as it ends, and the band shrinks
  from 73 to Safari's 45 pt with the collapse, one motion with the pill, following the finger.
  iPad keeps its status bar (its band already shrinks 74 to 54). (docs/decisions.md, "Duo inner
  screen: the status items go with the collapse"; strip-on-band lane.)
- **A new tab should be a real tab: in the switcher as a New Tab card, with the proper motion, and
  as many new tabs as I want:** built in TestFlight 2611291915, to check on the device. Owner (2026-11-29): "if I am in a
  new tab and click the app switcher the new tab should show as a new tab in the tab switcher and
  the animation should be propers basically seems like a new empty tab right now is not
  considered an actual tab but it should be it's just empty and also we should be able to open
  many new tabs as we want". An empty New Tab is now a tab like any other: it is a calm "New Tab"
  card in the switcher (its start screen in miniature, Night when private), and the start screen
  shrinks into that card and grows back out of it with the same motion as a page. New Tab always
  adds a tab, also from a New Tab (the "+" on the Duo, the page sheet's New Tab chip on a phone,
  the tabs menu, ⌘T, the card past the last tab). Empty tabs count for the Tabs button, show in
  the strip and the sidebar as "New Tab", are swiped to like any tab, close like any tab (with no
  Reopen: there is nothing to bring back) and come back after a relaunch. Closing its field with
  nothing typed keeps the new tab (changed 2026-11-30: see "New Tab from a New Tab opened out of
  the switcher"). In private, the empty private tab is a
  card of the private list (instead of the empty list the private stay fix showed); Leave Private
  on its start screen stays. (docs/decisions.md, "An empty tab is a tab"; empty-tab lane.)
- **An empty private tab's tab switcher jumps to the regular tabs; it should stay private however
  many private tabs are open:** fixed in TestFlight 2611291514, to check on the device. Opening the switcher never changes
  the mode now: from an empty private tab it opens on the private list, empty, with "Private tabs
  show up here, and Plain keeps no history of them." and New Private Tab, on Night the whole way
  (no flash of the regular look). The regular tabs are one tap away on the Tabs side. The same the
  other way: an empty regular tab with only private pages open opens the regular list. Every way
  in behaves the same: the tabs button, the swipe up, Show All Tabs, ⌘⇧\, on every screen.
  (docs/decisions.md, "The switcher opens on the mode on screen"; private stay lane.)
- **Split view: dim the other pane instead of the blue border:** built in TestFlight 2611290113, to check on the device.
  In a split (the Duo's inner screen, iPad) the focused pane no longer has a blue border. The pane
  you are not in dims slightly, as an unfocused split does in Ghostty: "just dim a little bit, too
  much will defeat the purpose of the feature." By day a white page keeps about 90% of its
  brightness; at night the veil is a touch stronger, since a dark page moves less. Tapping the dim
  pane focuses it and the dim moves over in 0.15 s. With Increase Contrast or Reduce Transparency
  on, the dim is a little clearer and a thin accent line stays around the focused pane. The
  strengths are `FixedChoices.paneUnfocusedDim` (0.10) and `paneUnfocusedDimDark` (0.14) if they need
  tuning on the Duo. (Panes lane.)
- **Resize the side pane, and let it take over when the page gets too thin:** built in TestFlight 2611280820, to check on
  the device. The seam between the page and the side pane has a small handle: drag it and the pane
  rests at a third or half of the screen (two thirds too on a big iPad), ticking as it passes each
  one. Drag the page thin and the pane takes the whole screen, with a firm tap where it will; drag
  the pane thin and it closes, the same way. A quick throw goes to the next width, or closes or
  takes over past the last one. Back from the whole screen: drag the handle back, tap Show Page in
  the pane's header, or close the pane; a link, a History row or a Find match brings the page back
  too. Each window remembers its width (one for Reader, Find and History), through rotations and
  relaunches. Double tap the handle for the opening width; long press it for a menu of widths.
  The page never re-lays out while you drag, so it stays smooth. Research and numbers:
  docs/research/resizable-pane.md. (Divider lane.)
- **Private on the Duo's inner screen mixes private and regular tabs; make it a clear mode like the outer screen; replace the purple, which feels like AI slop:** built in TestFlight 2611280940, to check on the device. The strip and the sidebar now show one mode's tabs only; the mode changes in the tab switcher's Private | Tabs (the strip's and sidebar's own switch went the same day, see Done). A split shows one mode: going private in a split closes the other pane (its tab stays open). The violet is gone: private is Night, a warm graphite glass, with the hand mark and the word "Private" in Horizon, the soft peach of the dawn in Plain's own icon; the search sheet and the whole sidebar turn Night too. Decisions and the edge cases: docs/decisions.md, "Private as a clear mode on wide screens, in Night and Horizon". (Private wide lane; to check on the device.)
- **Haptics: abundant yet purposeful, every confirmation and denial:** built in TestFlight 2611280102 (phases 0–2) and 2611281401 (phases 3–5), to check on the device. Plain's haptics are rebuilt to one language of eight kinds (docs/ui-reference.md, "Haptics"; plan and inventory in docs/research/haptics.md). All five phases are on dev (phases 3–5 on 2026-11-28). Phases 0–2: the new `Haptic` (generators on each window, a throttle so one moment never plays twice, `drop` and `failed`, a firmer medium threshold), and the gestures and sheets no other lane touches. The bar swipe gives a firm tap at half-way, a tick if you go back and silence on release; a flick ticks once. The New Tab card and the swipe up into the switcher arm the same way. A gallery card gives a firm tap past its close line and a tick back under it. Reordering ticks per slot and lands with a drop. Zoom ticks per step with a light tap at 100%. A download taps as it starts (a small one that is done at once plays only its success) and plays success or a soft warning with its toast; a failed PDF warns. Find in the side pane ticks when it wraps and bumps with no matches. Settings ticks on a search engine, bumps on a bad custom address, and plays success after Clear History and Data; History's Clear plays success. The intro ticks on an icon tile and plays one success on Let's Go. Phases 3–5: a toast plays its cause's haptic as it shows (translation failed now warns); Try Again that fails again warns; Reopen is a light tap wherever a tab comes back, and Close All a soft close; site toggles tick; the sidebar's resize arms with a firm tap and ticks back; the strip and the sidebar land a reorder with one drop; a summary ends with success or the warning while its sheet shows; Close All Private Tabs plays one soft close, while going private and leaving stay silent (the chrome answers). A link dropped from outside onto the strip or sidebar, built later, lands with a firm tap. Decisions: docs/decisions.md, "Haptics, phases 3 to 5". The Duo checklist to feel it by: docs/research/haptics-checklist.md. (Haptics lane; to check on the device.)
- **Sign-in like Safari:** passkeys on sites that support them, and saved passwords from the Passwords app and every password manager on the phone (1Password, Bitwarden and others), as easily as in Safari. Both need Apple's web-browser entitlement: granted 2026-12-02, in TestFlight 2612021530 (dev f9ecde99), with passkeys on (`FixedChoices.passkeysEnabled`). Plain Dev, signed without it, still steers sites to password sign-in, and a failed passkey attempt says why. Device checks: `docs/research/sign-in.md`. (Sign-in lane.)

- **AutoFill's capsule still covered the Pay button when it first showed (2026-12-08,
  autofill-polish):** the page was measured while the keyboard was still rising, so nothing
  moved. The capsule now waits for the keyboard to rest, then the page moves up and the capsule
  rises with it in one motion, clear of the focused field, the next field and the Pay button;
  a rotation or another keyboard measures again. docs/decisions.md, "AutoFill's capsule at its
  first show".
- **AutoFill's suggestion capsule covered the page's Pay button or next field (2026-12-08,
  followups):** on the SE and the Duo's outer screen the capsule over the keyboard sat on the
  field after the focused one, or on a checkout's Pay button. While the capsule shows, the page
  now scrolls the focused field and the first control after it that the capsule covers (the
  next field, or the form's button) clear of it, and the page gets the capsule's height of extra room at its end, so a button at
  the very bottom can scroll clear too. To check on the device.
- **Your own shared card had no picture on your other phone (2026-12-08, followups):** a link
  card shared from one phone showed without its picture on the account's second phone. Every
  phone that did not send it now fetches the picture, as a friend's phone does.

- **Swipe back everywhere Back is (2026-12-07):** fixed in TestFlight 2612072254 (branch `swipe-back`). Owner: "we should
  audit and ensure gestures like swiping right going back work in the whole app and all of its
  features when back is allowed of course. look at how iMessage does this and fix it". Swiping back
  did nothing on Settings' pages, the Passport's Add Friends and Name and Photo, a conversation
  (where a swipe from the edge over a message started a reply instead), and Reader. Now every
  screen with a Back goes back with a swipe from the edge or, as in iMessage, a swipe across from
  anywhere; it follows the finger and a short swipe let go stays. In a conversation a swipe right
  on a message is still a reply. Reader slides away to the page under it. In the Duo's side pane
  a conversation goes back to the list before the swipe closes the pane. Sheets close with a swipe
  down, as before. The audit, surface by surface: docs/research/gestures-audit.md.
- **What can't go until a friend accepts looked failed (2026-12-07):** fixed in
  TestFlight 2612071923 (branch `pending-ux`). Owner, build 2612071607: "cant send messages they aren't
  going through to Gabriela". The hotfix made held messages go; this is what the person sees
  meanwhile. A photo or file sent before the accept said "Not sent"; it now waits and goes by
  itself. Each waiting message shows a clock, and the last one "Sends when Gabriela accepts". The
  header says "Hasn't accepted yet" under her name until she does. A link sent as the request
  goes as its title and text, without the picture, on both phones (reversed the same day: see
  "A friend request's link card shows its picture"). A tap on a message that
  really failed offers Retry and Delete. Guarded by `PendingRequestSendTests`,
  `LivePendingRequestTests` (dev server), `MessagesUITests` and
  `MessagesCaptureTests/testCapture11PendingRequest`. docs/decisions.md, "What waits for an
  accept says so, and goes by itself".
- **Friends showed by username after a request was accepted (2026-12-07):** fixed in TestFlight
  2612071923 (branch `friend-names`). Owner: "when I add some one by user name I should get their name once
  they accept or we both accept and in the profile show the persons name always". The person who
  asked never sent their name: names travel end-to-end encrypted with a message or an accept,
  and Add sends no message. Now both sides send their name and photo when the request is
  accepted (and group members when they join), the name shows in the list, the chat header,
  Send in Plain, notifications and Info (large, with the username under it), and a stranger still
  sees only the username until they accept. See decisions.md, "Friends get each other's name when
  a request is accepted".
- **Friend requests get a notification (2026-12-07):** built in TestFlight 2612071923
  (branch `request-push`, server and app). Owner: "yes build the request notification". A
  request now gets one quiet notification, "Ana wants to add you" ("@ana wants to add you" when
  the phone doesn't know the name yet), never the message itself. A tap opens Add Friends, where
  the request is answered. One per person, ever; never from someone you blocked or reported; at
  most 10 a day. Older TestFlight builds show "New friend request". The row goes once the request
  is answered. (docs/decisions.md, "Friend-request notifications")
- **No Messages in the side pane on the Duo (2026-12-07):** fixed in TestFlight 2612071923
  (branch `fix-pane-messages`). Owner, build 2612070846, inner screen, signed in: "I don't see messages tab
  at all in the side lane in the iPhone Duo". The pane's picker decided its sections once, when it
  was built, from whether Messages' service existed. The pane left open comes back with the window
  at a cold launch, before the service (made after the first frame), so it was built without
  Messages, and nothing added it later in that run. Now the segment is there wherever the app
  offers Messages, from the first frame, as the pill's glyph and the start screen's shortcut
  already were; a pane built without it gains it on the picker's spring when the service arrives,
  and a Messages section shown before the service fills when it comes. Guarded by
  `SidePaneMessagesArrivalTests` (ShellUITests) and `SidePaneMessagesLaunchTests` (UI, the cold
  launch with the pane open). docs/decisions.md, "The side pane offers Messages from the first
  frame".
- **A typed address that can't be found ends on "can't open" (2026-12-07):** fixed in
  TestFlight 2612071923 (branch `did-you-mean`). Owner: "when a website isn't
  available like for example I typed in developer.apple.clm have the engine search it or maybe we
  can use the browse for me to search it and give us something like did you mean with a properly
  styled screen and navigation to the actual page … fix it we just can't open or something like
  that. which is wrong". Now an address typed or pasted whose site can't be found goes straight
  to the site meant when Plain is sure (a mistyped ending such as `.clm`, or a site from your
  history one key away), with a note saying so; offers the likely sites on a "Did you mean" page
  when it is not sure (`.co`, a big site one key away), with Search and Try Again; and otherwise
  searches for what was typed, as Safari does. Offline it says "You're offline." and loads the
  page again once back online. Links and redirects are never changed. (docs/decisions.md, "An
  address that can't be found: correct, suggest or search")
- **Messages to Gabriela stopped going (2026-12-07):** fixed in TestFlight 2612071757
  (branch `fix-pending-outbox`). Owner, build 2612071607: "sent a link to a comment to Gabriela from my prod account and
  it failed getting does nothing", then "cant send messages they aren't going through to
  Gabriela". Cause: Plain had been installed again on his phone. The DM with Gabriela was made by
  the old install's device, which the new install's sign-in removed from his list. The new phone
  learned that old list when it first rebuilt the DM, but kept it in memory only; after Plain
  started again it could not check the DM's first commit, so every send there failed on the phone
  ("Not sent"), with no request to the server, and Retry failed the same way. Now the earlier
  lists are kept, a phone that lacks them fetches them when it needs them, and messages that
  failed this way within the last day go again at the next connect by themselves (Retry works
  too). Reproduced and guarded by `NewPhoneSendTests`. Retry now answers at once (owner: "the
  ui for retry needs to feel more responsive"): a light haptic and "Sending…" with a spinner, then
  Sent, or "Couldn't send · Try Again" if it fails again. Also hardened on the same branch: sends
  held while a DM request waits for its accept now ask again at each connect, and an accept during
  a send lets it go at once (`HeldSendTests`). docs/decisions.md, "A reinstalled phone keeps the
  old phone's lists" and "Held sends ask again at each connect".
- **Leave Private was abrupt; closing the last private tab opened a new one (2026-12-07):** fixed
  in TestFlight 2612072254 (branch `private-polish`). Owner: "the transition when I tap leave
  private is too abrupt make it smoother. also if in private and I close the last tab it just
  opens a new one, I know leaving private closes that last one if empty but I should be able to go
  to the no tabs state by closing the last tab in both regular and private mode". Leaving (and
  entering) private is now one 0.35 s crossfade of the whole screen, Night to paper and back, the
  field rising inside it (`Motion.modeChange`). Closing the last tab of a list, regular or
  private, leaves that list with no tabs whatever the other list holds, at rest with the keyboard down: no Close Tab, "+" or New
  Tab card, no card and 0 on its side of the switcher, which shows its empty state; Private stays
  Night with Leave Private and Search. Leaving Private still drops an empty private tab. See
  docs/decisions.md, "No tabs in either list; the mode changes in one crossfade".
- **"Add to Apple Wallet" only downloaded the pass (2026-12-07):** fixed in
  TestFlight 2612071923 (branch `wallet-passes`). Owner: "I pressed the add to wallet button on a page and it
  just downloaded the file and didn't add it to my wallet at all". Plain treated a pass (`.pkpass`,
  `.pkpasses`) like any file WebKit can't show. Now a pass, known by its type or by its name
  behind a generic type, downloads in the page's session, is read off the main thread and opens
  the system's Add to Wallet sheet, as in Safari; the page stays, nothing goes to Downloads, and a
  tab opened only for the pass closes after the sheet. A pass Wallet can't read is saved with a
  toast that says so. Guarded by `WalletPassTests` (WebEngineTests and UI). The system sheet with
  a real signed pass is left for the device pass: PassKit reads only passes Apple signed.
  docs/decisions.md, "Wallet passes from pages".
- **Signed out of App Store Connect after a while in the background (2026-12-07):** fixed in
  TestFlight 2612071607 (branch `keep-logins`). Owner: "when I leave it in the background for a while
  and come back I'm not logged in anymore. I'm sure it happens for other pages too". WebKit keeps
  session cookies (no expiry, which most sign-ins use) only in its network process's memory, so
  they were lost whenever iOS ended Plain, or that process, in the background. Reproduced on the
  simulator: after the app was ended, a test page's session cookie was gone while its persistent
  cookie, localStorage, sessionStorage and IndexedDB came back; Safari loses it too. A cookie with an expiry set
  seconds before the end could be lost too (WebKit writes those to disk late). Plain now saves
  each store's cookies as it leaves (protected file, no backup, never private tabs)
  and puts them back before any page loads when WebKit lost them. Guarded by
  `SessionCookieTests` (WebEngineTests) and `StaySignedInTests` (UI). docs/decisions.md, "Logins
  survive the app being ended".
- **Sharing from Instagram showed "No conversations yet" (2026-12-07):** fixed in TestFlight
  2612071607 (branch `fix-share-ext`). Owner, build 2612070846: "I tried to share an instagram
  post when I clicked the share extension got this ... cant send anything should show all my
  friends". The sheet verified Plain's list of friends for the extensions and found it empty: the
  list was written only on some changes, an older write could land last, and nothing rewrote it
  when Plain came back. Now Plain rewrites it at every return to the front, in its background
  wake, after a block and when the chats' order changes, one write at a time. An empty sheet now
  says "Open Plain to load your friends, then share this again." See docs/decisions.md, "Share
  sheet: the extensions' snapshot is always this run's".
- **The empty tab offered "Set as Default Browser" when Plain already was the default
  (2026-12-07):** fixed in TestFlight 2612071607 (branch `fix-default-card`, with `pill-comments`).
  Owner: "I got the set default in the empty tabs but plain was already default, when the button
  was pressed it opened default setting on the phone and I didn't do anything since it was already
  default besides go back to plain and then the set to default button went away". The system
  answers "is Plain the default?" four times a year, so Plain keeps the answer: a stale "not the
  default", or a failed read with no answer, showed the card. Now a web link another app opens in
  Plain retires it (iOS sends those only to the default browser), a failed read shows no card, and
  a "not the default" is asked again after 30 days while the year's answers leave two for the
  return from Settings. Guarded by `DefaultBrowserStatusTests` and
  `EmptyTabCardTests/testAWebLinkFromAnotherAppRetiresTheDefaultBrowserCard`. (docs/decisions.md,
  "The default-browser card trusts a web link")
- **The Messages glyph in the address pill reads as part of the page (2026-12-07):** done on
  `pill-comments`, in TestFlight 2612071607; captured on the SE, 17 and Duo, light and dark. Build 2612070846, owner: "looking at the
  latest build the message in the address bubble is weird. seems like the messages relate to the
  page I am on so to make it make more sense only show the message bubble there when there's
  unread messages and add a site comments on there too that will always be there, this will make
  more sense". The Messages glyph now shows in the pill only while something is unread, with its
  red dot, and fades out once read; the start screen's shortcut and More's dot are as they were.
  Site Comments' glyph (`text.bubble`) is in the pill on every page that has a thread, and opens
  it. Order from the pill's edge: Messages, Site Comments, Page Appearance, then the address;
  Reload at the other end. Where only one glyph fits beside the address (the SE's narrow
  pill), Site Comments stays and the red dot on "…" says something is unread. Also in the hotfix: the
  pill's lead word ("Reader —", "Not Secure —") becomes its symbol instead of reading "…ader —"
  (pill-fit). (docs/decisions.md, "The pill: Messages only while unread, Site Comments always")
- **Send in Plain's people as a grid (2026-12-07):** done in TestFlight 2612070846 (branch
  `share-grid`). Owner: "for share in plain the list of friends under should be more like instagram a
  bubble and the name under in a grid style". Send in Plain and "Plain" in other apps' share
  sheets now show friends and chats as round faces with the name under each, three to a phone's
  row (two at the largest text sizes, more on the Duo's inner screen and iPad), most recent
  first, a group as two of its people overlapping. A tap puts a ring and a check on the face;
  "Add a message" and Send rise from the bottom once someone is picked. Search is live by name or
  username, with or without accents. Friends' photos show on their faces (profile photos landed
  the same day); a friend with no photo is the initial on the person's color. (docs/decisions.md, "Send in Plain: a grid
  of people")
- **Messages are too hidden (2026-12-07):** done in TestFlight 2612070633 (`messages-entry`), to
  check on the device.
  TestFlight friends: "messages are too hidden". Owner: "feel free to better design the chat
  feature to be more accessible ... keep any redesign elegant and fitting to our app". Messages now
  has a message-bubbles glyph inside the address pill, at the end opposite Reload (Page Appearance
  sits beside it), for everyone (signed out it opens the Passport), with the system's red dot while
  anything is unread; it steps aside while typing and fades with the bar's collapse. The start
  screen has a Messages shortcut beside Private Tab with the unread count as a red badge, and
  "…" wears a red dot while anything is unread. On the Duo's inner screen the glyph opens Messages
  in the side pane and shows selected there; a second tap hides the pane. One count everywhere: the
  app icon's.
- **Duo: a link from a thread opens unseen behind a wide chat (2026-12-07):** done in
  TestFlight 2612070633 (`messages-entry`), to check on the device. Owner: "on the duo when I click a link on the thread it
  opens the page but if I'm full screen chat I don't even realize it went. have the chat side lane
  collapse a bit so it's obvious it navigated". A link or card opened from a thread with the pane
  wider than Narrow (or at full width) now steps the pane down to Narrow on the divider's own spring;
  already Narrow, the page slides out from under the pane. Dragging the divider back is the undo.
- **Duo: the side pane's section titles look squished, and its switch animation is messy
  (2026-12-07):** done in TestFlight 2612070633 (`messages-entry`), to check on the device. Owner: "in the duo the right side
  pane the tab switcher titles looks squished in portrait at least, not sure if anywhere else" and
  "the animation in that tab switcher to transition is pretty messed up". The pane's picker is now
  Plain's own: the selected section's pill wraps its glyph and its word evenly, the word is left out
  (never squeezed) when the pane is too narrow, and a switch slides and resizes the pill on one
  spring while the old word fades and the new one fades in once the pill arrives; a tap mid-way
  turns it around smoothly. Messages' segment shows the unread dot.

- **A dragged tab shows weird black backgrounds while it moves (Duo inner screen, iPad); make the dragged tab look held, elegant and sensible:** fixed, to check on the device. The system lifted the tab's whole touch area, a square box (black in dark mode, white under the menu in the sidebar) around the rounded tab. Now only the tab itself lifts: its rounded shape with the shadow following it, on a solid fill of the strip's or sidebar's own color (Night while private), so it reads as one piece picked up off the bar, over any page. The long-press menu lifts the same shape, the list opens a gap where it will land with a tick per place, and the drop settles back into the same shape with the drop tap. Same in light, dark, private and with Increase Contrast. (docs/decisions.md, "The lifted tab")
- **The menu from "…" needs to show with a nice animation that matches our style, smooth and performant (Duo inner screen, iPad):** done. The page sheet's popover now grows out of the "…" button, from the tip of its arrow, on the same short spring as the search sheet: most of the way there in about a sixth of a second, at rest by about 0.35 s, no bounce. The paper is solid within the first frames and the content fades in with it and settles into place. It goes back into the button faster than it came. It starts moving on the tap's own frame, and a tap outside while it is still growing closes it from where it is. With Reduce Motion it is a plain fade, as before. Where it sits, the tap outside, the keyboard and VoiceOver are unchanged; the phone's bottom sheet is unchanged. (Sheet motion lane; docs/decisions.md, "The page sheet's popover grows out of its button"; to check on the device.)
- **On regular non-Duo iPhones the bottom bar is kind of crowded; design a nicer one, more fitting to the name, without taking any feature away:** done (owner's pick, 2026-11-29: option A of docs/research/phone-bar.md), to check on a phone. The bar is one row now: Back, the address, then Tabs and More. It shows four glyphs instead of seven and gives the page a whole row back. Forward appears beside Back only when there is somewhere to go forward, and never moves anything while your finger is on the bar. New Tab is still a step away everywhere: type a new search in the address bar (it opens in a new tab), More then New Tab, a long press on Tabs, a swipe past the last tab, or ⌘T. While you read, the small address pill is as wide as it was. The Duo (both screens) and iPad are unchanged.
- **The page sheet from "…" has a weird outline at its top right (Duo inner screen, dark):** fixed. On a wide screen the sheet is a popover, and the system drew its arrow and rim in glass, which showed as a grey arrow and outline around the paper card, with the card's corner sitting inside a different one. Plain now draws the popover itself: the card and its arrow are one piece of paper with one hairline edge (the same edge the cards inside have, stronger with Increase Contrast) under the system's shadow, so it also stands clear of a page of the same paper, like the start screen. The arrow stays on the button; when it sits by the card's corner, its side runs straight on into the card's side, so the two meet cleanly. Same on iPad; the phone's bottom sheet is unchanged. (Popover lane; to check on the device.)
- **Duo outer: remove the bubble behind the side bar; make the bar's own background translucent in the theme's color, better than the solid:** done, to check on the device. The floating glass panel is gone, and with it the corner trouble. The side bar's own full-height background is now the theme's color (cream, navy in dark mode, Night in a private tab) made slightly translucent to the color of the page beside it, a little more so right next to the page: beside a white page the cream is a shade lighter and softer, beside a dark page a shade deeper, and the page fades into the bar over a few points instead of meeting a hard line. The page itself still stays beside the bar, never under it, and the system's own button group in the bar is untouched. With Increase Contrast or Reduce Transparency on, the bar is the solid theme color. (docs/decisions.md, "Duo outer screen: the side bar's own ground")

- **Duo inner and iPad: no bubbles behind the buttons around the search bar; Back and Forward always there, dim when unavailable:** done, to check on the device. In the wide top bar Back, Forward, Tabs, + and "…" are now bare glyphs in Plain's ink on the glass band, with no capsule behind them; only the address field keeps its glass. Each is still a full 44 pt button with the pointer highlight on iPad, the press dimming and its long-press menu. Back and Forward are both always in the row: dimmed and inert when there is nowhere to go (on the start screen too), so nothing in the row ever shifts. Phones and the Duo's outer screen are unchanged. (docs/decisions.md, "Wide top bar: bare glyphs, Back and Forward always there")

- **Page Appearance is a theme switcher, not a dark mode: Light must turn dark sites light too:** done. Light now shows every page light: a site with a light design shows it, and a site made only in dark is lightened, color by color, the same way Dark darkens a light one (dark surfaces turn a soft off-white, light text turns near black, links and brand colors keep their hue). Off still shows every site exactly as made. Pictures, video, canvases and emoji are never inverted either way, and a page that is dark for what it shows (a video player, a map, a photo viewer, a game, a code editor) is left alone. Plain in light colors over a dark-only site now offers Light once, in the same card that offers Dark the other way ("Page Appearance", Use Light / Use Dark); the menu's three choices each say what they do. Plain's own Appearance (System, Light, Dark) is a separate row and is never changed by any of it. To check on the device: a dark-only site with Plain in Light, the card, then Light / Dark / Off from the sun in the address bar. (Page theme lane; docs/decisions.md, "Page appearance works both ways".)
- **The switcher's open and close are slow, motion feels like lag; the switcher's flick looks fabricated:** retuned. The page now zooms into its card and back on a stiffer spring: it starts moving harder, is 90% of the way there in about 0.17 s (was 0.24) and at rest by about 0.3 s (was nearly 0.5), with a touch of give as it lands; iOS's own app switcher and Safari's tab overview measure about the same. The swipe up follows the finger closer (half the lag). The bar you leave fades in a tenth of a second instead of overlapping the new one. A flick through the cards now slows down like the app switcher: a medium flick moves about one card and stops, a hard one moves a few and runs into the end's rubber band, instead of gliding three cards and crawling for over a second. Also quicker: cards closing a gap, Back to the opener, the intro's step changes. Every motion, its curve and timing: docs/research/motion-audit.md. (Motion lane; to check on the device.)

- **Duo inner and iPad: the bar under the tab bar should shrink along with the text field, for more page:** done, to check on the device. The tab strip now collapses with the address field as one motion, on the field's own progress: it rides up on the glass band's bottom edge and slides under the row's band line, then is gone entirely, so nothing of it (not even its glass) stays on screen while you read. Before, it followed the page's scroll on its own timeline and faded out ahead of the field, and a fade can leave Liquid Glass behind on the device. While reading the page starts right under the slim band, with nothing of the strip left in between: 73 pt from the top on the Duo's inner screen (117 with the bar and strip out), 54 pt on an iPad Pro 13" (112). Scrolling up mid-page brings the bar back without the tabs, so they never cover a site's header; they come out as the page's top comes back, or right away with a tap on the slim band, the pointer on it (iPad), or a tab or link dragged onto it. Research and the design: docs/research/strip-collapse.md. (Strip collapse lane.)
- **Tab switcher open: cards jump on top of each other and flicker:** fixed. The page now shrinks into its card in one motion, and the stacking order never changes along the way: the next tab's card, which lies over it in the switcher, slides in from the right edge over the shrinking page and stays on top through the landing, instead of being drawn under the page and jumping over it on the last frame. Opening a card is the same in reverse: the page grows from under the cards above it while they slide off to the right, with no first-frame jump, and no paper band flashes at its top any more. The card's shadow and edge come in with the motion. Frames and cause: docs/research/switcher-open-motion.md. (Switcher motion lane; to check on the device.)

- **Duo outer: the side bar's glass panel had its right corners cut off by the screen's round corners (invisible in screenshots):** the panel's corners are now concentric with the screen's, the way Apple's design does it: UIKit works out each corner from the real display's shape, on every device. The panel's outer corners are as round as its width allows, and its top and bottom ends sit a little further in (18 pt instead of 6), so the rounder corner tucks inside the screen's corner the way the system's own button capsule in that bar does; the corners facing the page stay as they were. On the inner screen, a split's focus ring was cut the same way at the bottom corners; the panes' outer corners now follow the screen's, so the ring runs along its edge. Every other floating control was checked with the screen's real corners drawn (iPhone SE, 13 mini, 17, 18 Pro Max upright and on their side, both Duo screens): the pill, the bars, toasts and the switcher's bar already keep clear, and the bands and side panes run edge to edge. The rule for new chrome is in docs/ui-reference.md, "Corners near the screen's corners". (Corners lane; to check on the device.)
- **On the Duo's inner screen (and iPad) the Private toggle is always showing; make it more discreet, the tab switcher's toggle is the right place:** done. The strip and the sidebar no longer carry Private | Tabs; the tab switcher's Private | Tabs is the one place to change mode, on every screen. Private still shows everywhere you look: the dark Night bar, strip and sidebar, the hand and "Private" in the address, and the private start screen with Leave Private. The quiet ways in stay where people look for them: hold "+" for New Private Tab, the tabs menu and More, ⌘⇧N, and a new **Open in Private Tab** when you hold a link. The ways out: Leave Private, hold "+" for New Tab, the switcher's Tabs, or closing your private tabs. With the switch gone, the strip and the sidebar list the mode you're in and show from its second tab, so one private page beside your regular tabs keeps the page full width. The same on iPad, which uses the inner screen's layout (checked on iPad Pro 13" and iPad mini). Edges and tests: docs/research/private-mode-edges.md, revision 2. (Private stay lane; to check on the device.)

- **Going private, then closing the new tab's search without going anywhere, put you back in regular mode (TestFlight; maybe the bigger screen too):** fixed on every screen. Closing the search never changes the mode now. Open New Private Tab from a regular page (the tabs menu, the "+" long press, More, ⌘⇧N, the strip's or sidebar's Private), close the search with a swipe, a tap outside, the grabber, Cancel or Escape, and you stay private, on the private start screen that says "Private" with Leave Private on it. The reverse holds: New Tab from a private page, closed untouched, stays regular. A stray "+" still costs nothing within one mode: a regular "+" over a regular page, or a private one over a private page, closes back to that page (changed 2026-11-30: the new tab now stays). The tab switcher opened from the private start screen comes back to it when you leave without picking a tab, and ⌘T in an empty pane beside a private page opens a private tab. You leave private only on purpose: Leave Private, Tabs, a regular tab, Close All Private Tabs, closing the last private tab, or a relaunch. Every case by screen: docs/research/private-mode-edges.md. (Private stay lane; to check on the device.)

- **Page Appearance suggestion never showed on the Duo's inner screen; the start screen's sentence too faint:** on the inner screen Plain judged a light page with a full-width picture as already dark, so the one-time card never came. The check looks at five points of the page, and on the wide screen the picture covered three of them; pictures now don't count either way, and the page around them decides. A page that is all pictures, or a light page under a dark app, is still left alone. The card sits under the top bar, its glass band and the tab strip, centered on the address. Every word on the card is 4.5:1 or more against its glass in both of Plain's themes, over a white or a black page: the card keeps its own firmer glass (the capsules' lighter glass left its sentence near 4:1 over a white page at night), and Turn On is a lighter blue at night and a deeper one by day. The start screen's "Start with a search or an address." is now in Plain's own secondary ink: 6:1 or more on the paper by day and 8:1 by night, glow and texture included (and with the texture 2.5 times as strong), where it was 3.35:1 (4.5:1 is the minimum for text this size); the private start screen too. (Inner suggestion lane; to check on the device.)
- **Support all expected browser gestures like Safari:** the gestures you already had (swipe the address bar between tabs, swipe up for all tabs, edge swipes, pull to refresh, status-bar tap) are joined by the rest of Safari's. A long press on Back or Forward lists the pages it can reach. The tabs button's long press has Close All Tabs (it asks first). Shake, the three-finger swipe or ⌘Z undoes a tab close. On the Duo's inner screen a pinch in on a page opens all tabs, as on an iPad, and the swipe in from the right edge goes forward when there is a page forward, opening the side pane only where there isn't. With a keyboard, Safari's shortcuts work (⌘T, ⌘⇧N, ⌘W, ⌘⇧T, ⌘L, ⌘R, ⌘[ ⌘], ⌘F and ⌘G, ⌘D, ⌃Tab, ⌘1 to ⌘9, ⌘⇧\, zoom, Escape) and Space and the arrows scroll the page. VoiceOver gets the bar's gestures as actions. The pull-to-refresh arrow now runs through Plain's colors (mint, Lagoon, violet, coral; violets in a private tab), faster as it nears the point where it reloads, then fills with Lagoon and spins until the page loads. Each one acts only where its button would. Full list in docs/ui-reference.md, "Gestures and keys". (Gestures lane; to check on the device.)
- **Reload in the resting address field, an X while loading, hold for a hard refresh (all layouts):** the resting pill now has Reload at its trailing end on every page, on the phone, both Duo screens and the inner screen's top bar; while the page loads it is an X that stops it, with the progress still along the bottom. Holding it opens one choice, Reload Without Cache, which asks the site for the page and all its files again (Safari's Reload From Origin, Chrome's Hard Reload). It is left out where it would repeat or mislead: the start screen, error pages (Try Again), the reader, and the collapsed bar. Keyboard: ⌘R reloads, ⌘. stops, ⌥⌘R reloads without cache. (docs/decisions.md, "Reload in the pill")
- **The settings-looking button should make sense:** it is More, and now looks like it: "…" everywhere (phone bar, the Duo's side bar, the inner screen's top bar), as in Safari and Chrome and Plain's own tab switcher. Settings is inside it, labelled with a gear. (docs/decisions.md, "More looks like More")

- **Duo outer: the side bar should keep Plain's colors but be more like Apple glass, so the change from the page to it is less abrupt:** the column beside the page (the clock, battery and the Back, Forward, Tabs, + and More capsule) is now a floating panel of Liquid Glass in Plain's paper (navy in dark mode, violet in a private tab), a few points in from the page and the screen's edges with round corners, like the glass sidebars in Apple's own apps. The page stays exactly where it was and nothing of it shows behind the bar; the page now meets a soft rounded glass edge instead of a flat paper slab cut straight against it. (Inner top integration lane; to check on the device.)

- **Duo inner: page top goes under the floating controls; keep a slim glass bar with the host when collapsed, like Safari's boundary:** done, in Plain's style. A band of Liquid Glass now runs across the top behind the floating buttons, the address and the tabs, as Safari has there; pages scroll under it blurred instead of sitting bare under the controls. While you read, the band stays as a slim glass strip at the clock's height with just the site ("apple.com") where the address was; the page's top edge is always the band's bottom, so a site's header rests under it and never jumps when the bar collapses or comes back. Tap the slim band (or scroll up) to bring the bar back. The glass is lighter and more Apple-like everywhere (pill and buttons on every screen too), still in Plain's paper, navy and private violet. Safari's frames and the scenarios checked: docs/research/safari-duo-top.md. With two or more tabs the band also holds the tab strip, which starts 10 pt under the clock; private, the band is the same violet glass as the bar. (Inner top lane; to check on the device.)

- **Crash while holding a tab and moving it around (TestFlight 2611280102, Duo inner screen):** fixed. Dropping a tab in the strip made the strip redraw its list inside UIKit's own handling of that drop, which UIKit refuses (it crashes the app on purpose). The strip and the sidebar now tell the tab list where the tab went and redraw a moment later. A dragged tab also lands exactly where you let go of it: the strip, the sidebar and the switcher leave empty tabs out, and a move used to count them, so a tab could land one place off and the strip showed an order the app didn't keep. A tab never moves between your regular and private tabs. Reproduced on the Duo simulator's inner screen (drags across tabs, at the private tabs and quick drags one after another): it crashed before and passes now. (Strip reorder lane.)

- **The page's address lives in the field with Copy, not in a suggestion-like row:** a tap on the pill over a page now opens the field with the page's full address in it, all selected, and the Copy symbol inside the field at its end, as in Arc's address and Safari's field. Start typing (or paste, or clear it) and it is a new search, which opens a new tab as before; tap into the address and change part of it, and Return loads it in the same tab. Copy shows only while the address is untouched and answers with a check mark and a tap of the haptic. The page's row under the field is gone; Open Copied Link, favorites, reading list, recent and closed tabs stay. New tabs and the start screen open empty as before. (Field address lane; to check on the device.)
- **Icon picker: only one Home Screen icon matched its tile; splash and intro should follow the chosen icon:** every icon on the Home Screen is now the picture in the picker, on a light and a dark Home Screen. On a dark Home Screen iOS was drawing its own dark versions: Coral and Paper turned nearly black and Dawn switched to a different dark design, so only Night looked right. The in-app designs are unchanged. The launch splash shows the chosen icon's picture in light and dark mode too (Dawn no longer switches to its dark version), and the intro's mark, the default-browser step's mark and the empty-tab card's mark wear the chosen icon's colors, following a pick on the intro's icon step. Tinted and clear Home Screens stay one shared tinted look for all four, as iOS draws those in one color. (Icon match lane; to check on the device: pick each icon in dark mode.)
- **Fullscreen video should be Safari's native player (TestFlight, iPhone Duo):** done. Plain let pages use the web Fullscreen API on the iPhone, which Safari never does, so sites could show their own web player when you tapped fullscreen. Now, as in Safari, pages can't, and a video's fullscreen opens iOS's own player on both Duo screens: swipe down to close, picture in picture, AirPlay, and it turns to landscape with the phone. Leaving Plain with a video fullscreen moves it to picture in picture by itself; sound from a page goes on with the screen locked or in another app, with lock-screen controls. Closing the player puts you back on the page where you were. Research: docs/research/media-playback.md. (Media lane; to check on the device: YouTube and Vimeo fullscreen, rotate, picture in picture, lock screen.)

- **Settings sheet's Done is too far from the right edge and doesn't look like Plain; the white cards look overexposed on the cream:** (TestFlight, iPhone Duo inner screen.) Done now sits in the trailing corner of every sheet, lined up with the cards' edge, and Back and History's Clear in the leading corner: the header centered each control inside its half of the bar (Done was 49 to 124 pt from the edge, depending on the screen). Beside the Duo outer screen's system column it lines up with the cards too. Done, Back, Clear and Favorites' Edit are plain Lagoon text in Plain's style (semibold Done, as the tab switcher's), not glass capsules. By day the cards are a warm off-white (#FFF9EE) that sits with the cream, still lighter than it; text keeps WCAG AA. Dark mode is unchanged. (Sheet header lane; to check on the device.)
- **A quick way to open a new tab without opening the switcher, without clutter:** the bar's Share button is now New Tab ("+"), so the bar keeps its five buttons and nothing is added. One tap on any page opens a new tab with the keyboard up; a long press opens a private one (a regular one from a private page). A stray tap costs nothing: close the field without typing and you are back on the page you came from (changed 2026-11-30: the new tab now stays). Share is the last tile in More, where Safari 26 and Chrome keep it too. On the Duo's inner screen the "+" is in the top bar next to Tabs, with one tab or many; the tab strip no longer has its own. Swiping the address bar past the last tab still opens a new tab, now with a firmer tick where it commits. Settings stays in More: it never had a bar button, so moving it would free nothing. Research and the reasons: docs/research/new-tab.md. (New tab lane; to check on the device.)

- **Fix every clarity-audit finding** (owner: "Fix all issues reported by the clarity audit please, none should be left."): the resting pill names the mode ("Reader — host", "Translated — host") by one lead-word rule shared with Private; the page sheet and the tabs button name the profile once there are two; a favorite opens on a tap (Rename and Delete in its swipe and menu, Edit to reorder); Stop is `stop.circle`; the passkey toast says to use the password; a refused connection says so; the pill and bar keep body text from ghosting under them; Site Settings' items are named for what they control and checked while on, and a permission asked while off for Plain keeps its row; the zoom row has magnifiers and a readable percent; Show in Files is a labelled row; Settings footers run the full width; an empty History is its empty state alone; History and Archive rows put the time under the title at the largest sizes; the Duo row in the intro asks UIKit for a hinge; the side pane's picker names the selected place. The rest of the findings belong to the private, search-bar and strip lanes (docs/research/clarity-audit.md).
- **On a Mac, no icon can be picked in the intro (TestFlight user, MacBook):** an iPhone app on a Mac can't change its Dock icon, so every tap on a tile was refused and the check jumped back. Where the icon can't change, the intro now goes from What's inside straight to the blocking demo, with no icon step, and Settings has no App Icon row. Plain decides this from the system's answer, not the device model. Other things that may be odd on a Mac are listed, not yet fixed, in docs/research/ios-on-mac.md. (Mac icon lane; to check on a Mac.)
- **Paper texture barely visible:** the paper now reads as paper at arm's length. It has about five times the fibre (625 faint, gently wandering strands instead of 121) and twice the fine grain, and night paper rises in step while staying weaker than day. The first recipe sat at about 1.6 % noise opacity by day and 1.0 % by night, under the 2.5 % where texture starts to read, and most of it was grain too fine to see at 3x. Clumps of strands no longer repeat as a faint grid every 85 pt. It still averages to the launch screen's color, secondary text keeps its contrast, and the tile, its memory and how it is drawn are unchanged. Numbers and the strength strip: docs/decisions.md, "Paper texture". (Paper lane; to check on the device.)

- **Dark Pages: off by default, one-time suggestion, a control in the field; then Light, Dark or Off for pages, apart from Plain's theme, learned from the first pick:** how websites look is now its own choice, separate from Plain's Appearance: Dark, Light, or Off (each site as it was made). Nothing is chosen at first. The first light page you open while Plain is dark offers Dark once, in a small card by the address bar; No Thanks is final, and if you leave it, it comes back on another site next time. A moon or a sun at the left inside the address field shows when Plain changes a page; tap it for Dark, Light and Off. The first one you pick becomes the default for every site (a toast offers This Site Only); after that a pick is for that site alone, and Use for All Sites makes it the default. A site you fixed keeps its choice when the default changes. Light is not offered for a site made only in dark. Site Settings has the same menu, and Settings › Page Appearance has the default. The app's own theme never changes with it, and nothing is saved from private tabs. (Dark pages lane; to check on the device.)

- **Duo inner screen: video fullscreen should be the native player, as in Safari** (owner, 2026-12-01: "in the duo inner screen it should use the native too … safari in the duo internal screen still uses the native player. research it and match it", then "just match safari"): on the inner screen Plain served the desktop site, and YouTube's desktop player said "your browser doesn't support full screen". Safari on the Duo asks for the mobile site on both screens (measured), so Plain now does too: the mobile player opens the system's player, with picture in picture and AirPlay. Desktop Site, chosen for a site, still holds open and closed. A fold no longer reloads anything. The iPad keeps the desktop site, as Safari there. (duovideo lane; to check on the device.)
- **Duo: desktop site when open, mobile when closed, without messy reloads** (replaced 2026-12-01 by the item above: the inner screen now gets the mobile site, as in Safari): open, pages are the desktop site; closed, the mobile site, and the page already on screen now follows a fold or unfold too (before, it kept the screen it was opened on: a phone page stretched over the inner screen, or a desktop page squeezed onto the outer one, until you tapped a link). The switch waits until the fold has settled, then reloads the page under a picture of itself, puts the paragraph you were reading back at the top and crossfades, so there is no white flash and no jump; a fold and quick unfold does nothing. It never reloads away anything: with typed text, a form result, a video or music playing, a download, Find or a translation, the page stays as it is and the next page you open gets the right mode, without asking. Tabs in the background follow when you go back to them; a split half gets the mobile site. Desktop Site in Site Settings shows what the page is, and a choice you make there for a site holds open and closed. (Content mode lane; to check on the device.)
- **Plain should be an iPad app that works like the Duo inner screen:** Plain is universal. An iPad window regular in both size classes gets the inner screen's layout (top bar, strip or rail, side pane, split panes), a compact one (Slide Over, a Split View third, a small Stage Manager window) the phone's, decided from the window's size classes and bounds and crossed with nothing lost on a resize or rotation. Every orientation, several windows, no full-screen requirement; form sheets instead of stretched phone sheets; pointer hover on every control; the main actions in the menu bar with Safari's shortcuts; tabs drag out as links or new windows and links drop onto the strip and sidebar. Split panes work in portrait too (Open in Other Pane had shown only the first page there). docs/decisions.md, "iPad: the Duo's inner screen"; iPad rows in docs/device-matrix.md.
- **Full-app clarity pass: every state clear to a first-time user:** every page and state was walked on iPhone 17 (light, dark, largest text), the narrowest iPhone and both Duo screens, and judged from a first-time user's eyes (docs/research/clarity-audit.md, 27 findings with captures). Fixed in this pass: the page sheet now shows which mode a page is in (Reader and Translated tiles in the accent while on, and a kept page as a filled star and "Saved" instead of "Unfavorite" and "Remove"); empty Favorites and Reading List show the More button's symbol instead of naming "the page menu"; Favorites says where favorites open; at large text sizes the sheet's captions are whole words again (its grids keep the default size, like a tab bar, and a long press shows a cell large); the summary's Done matches every other sheet's. The rest is routed to the lanes that own the areas (private and profile indicators on a page, the pill's mode word, search sheet overlaps, permission and passkey wording). (Clarity lane; to check on the device.)

- **Private mode: hard to tell when you're in it; confusing to leave:** being private now shows wherever you look. The address bar and buttons turn a deep violet glass in light and dark mode, with a raised-hand mark and the word "Private" before the site (the mark is in the field too while you type, over a dark keyboard that suggests nothing). An empty private tab says "Private" on a dark screen, with "Leave Private" under it. The tab switcher's bar has a labelled "Private | Tabs" switch with each side's count, the side you're on filled (violet for Private): one tap on "Tabs" takes you out. Close All Private Tabs is in the switcher's menu and, with two or more open, in the tabs button's menu. Private tabs are never kept, so the app always reopens out of private. (Private mode lane; to check on the device.)

- **Setup steps (Apple Intelligence etc.) belong in the intro, shown not told:** where Apple Intelligence can run, the intro has one more step after the blocking demo: "Let Plain browse for you", with a small live demo of Plain's search (a question types itself, Browse for Me reads three sources and writes three points, each citing its source; tap the row to see it again) and one line. With Apple Intelligence on there is nothing to do; with it off, one button, Turn On Apple Intelligence, opens Settings (Apple offers no link straight to its page, so the line says where it is), and back in Plain the step turns into a check mark; while the model downloads it says "getting ready" and updates by itself. Phones that can't run it never see the step. Skip and Not Now always go on, and nothing reminds you later. Password managers, passkeys and widgets stay out: there is nothing to set up for them in Plain. (Intro lane; to check on the device.)

- **Duo inner: the tab bar should grow with its tabs:** the strip is now as wide as its tabs: two tabs make a compact bar at the leading edge, each new tab widens it, and at five tabs in landscape (four in portrait) it spans the screen; past that the tabs narrow, then scroll. It grows and shrinks in one motion when a tab opens or closes. It starts at the leading edge rather than centered, so a tab never moves when another opens. (Sidebar lane; to check on the device.)
- **Duo inner: the tab bar sat slightly under the status indicators:** the strip now starts 10 pt below the clock, Wi-Fi and battery (it was 4-5 pt, and the dark backing behind them reached over the strip's top edge), in landscape and portrait. (Sidebar lane; to check on the device.)
- **Duo inner: with one tab the whole tab bar shows:** with one tab there is now no tab bar at all, in Above, Left or Right, landscape or portrait: the page has the room. The second tab brings the strip (or the sidebar) in from its edge in one motion, and closing back to one tab sends it out the same way. New Tab stays the bar's "+". Arc keeps its sidebar for one tab because the address lives there; Safari hides its tab bar for one tab, and Plain's bar already holds the address, so the list only earns its place from the second tab. (Sidebar lane; to check on the device.)
- **Duo inner: tabs that are not selected read as part of the bar:** every tab is now its own plate with a hairline and a gap of glass between two; the tab on screen is the one solid card, ringed in Lagoon, and private tabs keep their dusk tint. The sidebar's titled rows got the same plates; in the rail each tab's tile is its shape. (Sidebar lane; to check on the device.)
- **Duo inner: tab strip cut at the status corner; trailing buttons too far from the status icons:** the tab strip now runs the full width of the screen, right under the clock and battery, in both orientations, and Tabs, Share and More sit just beside the time (about 12 pt from it, was about 100). Plain was reading the status bar's own reserved area as the camera and keeping far clear of it; it now reads it as the status items and keeps a normal gap. iPhones and the outer screen are unchanged. (Strip lane; to check on the device.)
- **Archive could become a mess with week-long archiving:** it tidies itself. Archived tabs leave after 30 days (their pages stay in History), and the Archive is in sections by when tabs moved there: Today, Yesterday, This Week, Earlier, newest first, with search on top and one tap to bring a tab back; each row shows when it moved there (a time, a weekday or a date). Its footer says when tabs come and go ("Tabs you haven't opened in a week move here and leave 30 days later."). Still one Archive, per profile; no second place to learn. (Archive lane.)

- **Handle features the user has turned off (Apple Intelligence, permissions) properly:** done, the quiet way the research points to (docs/research/permissions-states.md: Apple's guidelines, NN/g, WebKit's source). Nothing at launch and no screen before iOS's own prompt. When a site asks for the camera, microphone or location while it is off for Plain, WebKit refuses it without telling Plain; now one toast says so once per site, "Camera is off for Plain" with Settings (Screen Time: "Camera is restricted", no button). Save Image with Photos off says why instead of a buzz. Cellular data off for Plain is no longer "You're offline": the error page says so with Open Settings and reloads by itself once it is back on. Site Settings lists the permissions a site asked for, "Off in Settings" included, and a Don't Allow can finally be changed. Apple Intelligence can't be turned off on iOS 27; while its model downloads, Browse for Me and Summarize Page now appear within about 30 s of it being ready, a summary on its way ends in one line if the model goes away, and "busy" offers Try Again. (Permissions lane; to check on the device.)
- **Launch splash: logo on the chosen icon's gradient, dive through the P into the app:** a cold launch opens on your icon's world: its background gradient with the mark in the middle, in the icon's own colors (Dawn, Night, Coral or Paper). Then the camera goes into the hole of the P: the dawn in it clears, the hole's cut edge rolls back like the icon's fold, coral side up, and the hole opens over the whole screen onto the last tab or the search field, in two thirds of a second. The app is already there underneath: touch anywhere and the splash is gone and the touch lands. No splash on a return from the background or when a link opens Plain; the first-run intro comes after it. Reduce Motion gets a short fade. Drawn on the GPU (one paper sheet as a mesh, on its own thread), with a Core Animation iris if the GPU isn't ready in time. (Splash lane; to measure on the device, checklist in the lane's report.)
- **Duo inner sidebar needs design love; favicons instead of initials; sidebar vanishes in portrait; strip still cut off:** the sidebar is now a rail of site icons that widens to titles: New Tab on the top bar's row, the tabs on small lifted tiles with the one on screen marked in Lagoon, private tabs under a hand, and Show Titles at the foot (or drag the rail wider); titles and close buttons fade in as it opens. It stays in portrait: Left and Right keep their rail there, and the titles open as a drawer over the page. Tabs show their site's real icon everywhere they are listed (sidebar, strip, the switcher's cards, and the favorites above the keyboard), fetched once per site, kept per profile and never stored for private tabs; a black logo keeps a light tile at night, and a site without an icon keeps its letter. The strip under the bar got the same icons and a Lagoon ring on the tab on screen, and spans the full width in both orientations. (Sidebar lane; to check on the device.)

- **Address bar expand: confusing, unclear dismissal — field to the top when expanded, pill grows into the sheet, clear dismiss, Arc's field options and size:** rebuilt from Arc Search's recording, frame by frame. The pill still rests at the bottom; a tap grows it into a paper sheet in one move (Arc's timing: no overshoot, there in about a quarter second, and it can be caught mid-flight): the pill itself rides up to the sheet's top and is the field, at Arc's size, with the rows top down right under it and the page sharp and dimmed above. In the empty field: a microphone (dictation on the phone) and Browse for Me; once you type, the clear button. Getting out is in sight: a handle at the sheet's top (swipe the sheet down and it follows your finger back into the pill, or tap the handle), or tap the page above. On the Duo's inner screen the field stays in the top bar and the sheet grows down from it, with Cancel beside the field. Everything that shipped is still there: the page's row with Copy, a copied link, reading list, favorites, recent and closed pages, suggestions, Browse for Me. Spec, frames and decisions: docs/research/arc-address-expand.md. (Arc bar lane; to check on the device.)

- **Tab switcher cards need a close button besides the gesture:** every card has a small × in the corner of its title row (a 44 pt target on a quiet plate; VoiceOver says "Close <title>"). It closes the tab with the flick's motion; the lift and the sideways scroll still work from it. (dev, card-close lane.)

- **Tapping the address bar looks empty:** it never is now. A tap on the pill opens an empty field on a paper card over the page, which stays visible behind a veil (Arc's sheet), with, nearest the thumb: "Open Copied Link" when a link was just copied (checked without the paste alert), the page itself (title and address, Copy, a tap to edit), your favorites, the pages you visited last and the tabs you closed last; the first run says in one sentence what will show there. All of it is on screen in the frame the keyboard starts. Arc's two doors: what you type from a page opens a new tab (Back returns to the page); More (or a long press on the pill) opens the new page sheet, whose address row (Back, Forward, the host, Copy Link, Reload) edits the address in place with Copy inside the field, then Find, Reader, Translate, Favorite and Share tiles, then Zoom, Site Settings and the app's places. On a search results page the pill shows what you searched for. Private tabs show no history. (Address focus lane; to check on the device.)

- **Duo inner: header-colored bar under the address row at rest; jumpy collapse:** gone. The bar
  floats over the page and leaves it no inset of its own, so WebKit paints no band of a site
  header's color behind the controls, and collapsing or bringing the bar back moves nothing in
  the page. At the top of a page its fixed header sits under the controls with the page's own
  background above it, and rides up to the top edge as you scroll; a fresh page and Back still
  start with the first line under the controls. Phones and the outer screen: the page now runs
  under the status bar, as in Safari, with no paper strip above it. (Inset fill lane; to check on
  the device.)
- **Duo inner: a bar stays at the top while reading — remove every top band:** gone. While reading, the page runs to the very top edge under the clock and battery, as in Safari's full-screen reading, and a site's fixed header moves up to the top edge with nothing above it. At rest only Plain's floating glass controls sit over the page, and the page's first line starts under them. The band was the page's top inset kept after the controls left (69 pt), which WebKit filled with a site header's color, plus the system's blur at the top edge; both are off. Still there at rest: on sites with a fixed header, WebKit paints the header's color up behind the controls (Safari does the same); removing it would make pages load with their first line under the bar, so it is yours to judge on the device. With Left tabs the tab column runs from the top edge and New Tab sits on the bar's row. The outer screen and phones are unchanged. (Duo no-band lane; to check on the device.)
- **Tab switcher UX audit (lead):** the gallery bar re-centres when a control leaves (it fades, then the rest glide); the Private toggle is a filled hand on a light disc when on; titles and the bar stop growing at the largest standard text size, "Done" truncates and a long press shows the large content viewer; cards run to the screen edge in iPhone landscape; on the Duo's inner screen cards are bigger (two columns, about 334 pt) and thumbnails no longer show a white strip at the top. (Speed lane; to check on the device.)
- **Tab switcher: remove the fake New Tab card; the button under the tabs is enough:** gone everywhere in the switcher, including the one-tab switcher from the tabs button or the swipe up: the lone card rests centered and New Tab is the "+" under it. (The bar swipe's New Tab card past the last tab is a different thing and stays.) (Speed lane.)
- **Tab switcher: dragging a tab feels hard, not like Arc or the app switcher; a card that can't be closed should resist, with no text:** a card now follows the finger exactly from the first few points of a drag (it used to start only after about 70 pt and stay well behind), a light flick up closes it, and a card that stays springs back with the finger's speed and can be caught mid-flight. A drag that is mostly up lifts the card even when the thumb arcs sideways; a mostly sideways one still scrolls. With the New Tab card removed no card in the switcher is left that cannot close, so the resisting lift was not built (the rule is written down for when one comes back). Details: docs/research/tab-drag-feel.md. (Speed lane; to check on the device.)
- **Duo inner: huge band at the top — bar must sit in the status zone and float:** the bar now sits on the status row, beside the clock and battery, and stops short of them; nothing of Plain's is above it, and the page runs to the top edge under the floating glass. The page starts about 73 pt from the top (was 132; Safari 84), about 111 pt with the tab strip (was 170), and about 69 pt while reading. Portrait, split and the rail follow the same rule; where a status bar spans the width (phones) the bar stays under it. Plain finds the status corner from the system's corner-adaptive safe area, or else from the camera the status items wrap. (Duo top row lane; to check on the device.)
- **Dark pages wash out text on mixed light/dark sites like apple.com — make it Safari-quality:** dark pages now works like Safari's Adaptive Dark Mode, color by color instead of inverting the whole page: light backgrounds turn dark and dark text turns light, keeping their hue, while black heroes, dark cards and the white text on them stay exactly as the site made them. Pictures, video, emoji, brand colors and colored logos are never changed; text over a photo keeps the site's color; every text on apple.com, AP News and Hacker News measures at least 4.5:1. (dev, dark pages lane.)
- **Launch with tabs feels empty:** Plain opens to the last tab, exactly as it was: its page is on screen from the very first frame (a picture saved when the app left, swapped for the live page once it has loaded, with no flash), the bar resting, no keyboard. After 4 hours away (Chrome's and Firefox's line) it opens a fresh search instead, keyboard up, with the last tab visible behind a paper veil; swipe down or tap outside to get back to it, and a search from there opens a new tab. Returning within 4 hours changes nothing. With no tabs, search first as before. (dev, launch lane.)

- **URL bar should get out of the way while reading:** keep reading past the pill and the bar sinks away, leaving the whole page; a move up, a tap on the bottom edge or the status bar, the page's end, a new page, Find or a page's keyboard brings it back whole. Never hidden while a page loads, on error pages or with VoiceOver. On the Duo's inner screen the top bar's tucked address rises away the same way. (dev, scroll chrome lane.)

- **Duo inner screen: chrome takes too much space, portrait bottom menu looks broken — follow Safari on iPhone Duo:** done the Safari way. On the inner screen the system's side column is off and one top bar sits under the status bar in both orientations: Back and Forward on the left, the address in the middle, Tabs, Share and More on the right; the page gets the full width under it. There is no bottom menu on the inner screen any more. Tabs (Tab Layout Above, now the default) are a slim strip under the bar from the second tab, with short titles; Left and Right are a thinner 52 pt rail. While reading, the bar shrinks to the address and the strip hides. The page shows 89% of the landscape screen with one tab (was 76%), 83% with the strip, 91% while reading; portrait 88–94% (was 80%). The outer screen is unchanged. (dev, Duo layout lane; to check on the device, see the polish backlog.)

- **Suggestions flicker while typing:** fixed. Each row belongs to one suggestion, so a suggestion that stays never blinks; new rows fade in and old ones fade out in place, and a row that changes place crossfades there (a 0.12 s crossfade; nothing slides). Local pages and cached engine rows arrive as one list, and the previous engine rows hold for up to 120 ms until the new answer replaces them. Also fixed: engine rows that turned invisible after the first keystroke. (dev, suggestions lane.)

- **Tabs button with one tab:** with a single page the tabs button is the normal Tabs button, and a tap opens the switcher the swipe up opens (the page's card and a New Tab card), with the same motion. Its long press is unchanged; the start screen alone still has no tabs button. New Tab stays on the switcher's +, its New Tab card, More and the tabs menu. (dev, one-button lane.)

- **New Tab card content drifts:** fixed; the + and label stay at the card's center. (dev, next build.)

- **Sheets on paper:** Settings, History, Favorites, Archived Tabs and Downloads sit on Plain's textured paper, with rows on lifted paper cards, ink text and New York titles; everything else (swipes, search, edit, menus, Dynamic Type) stays native. A failed read shows Try Again instead of an empty list. (dev, sheets lane.)

- **Paper texture:** faint fibre and grain on the start screen, search, tab cards, sidebar and strip, reader and intro; flat under Increase Contrast. (dev, next build.)

- **Swipe up with one tab:** dragging the bar up (or Show All Tabs) with a single page opens the switcher with the same page-to-card motion: the card rests centered and a paper New Tab card grows in beside it; the tabs button's tap stayed "+" (now Tabs, see "Tabs button with one tab"). On the start screen alone the swipe still bumps. (dev, one-tab lane.)

- **Appearance:** Settings > Appearance (System by default, Light, Dark), saved and applied to every window with a crossfade; sites with a dark design follow it, and while Plain is dark, pages without one are darkened like Safari's Adaptive Dark Mode, with "Turn Off Dark Pages for This Site" in the page menu. (dev, next build.)

- **Suggestions over the start-screen mark:** while a query is typed on the start screen, the mark and its shortcuts recede (fade, shrink, drift up) and the rows sit on the paper; they come back when the query is cleared. (dev, state lane.)

- **Discoverable tab features:** New Private Tab, Reopen Closed Tab and Archived Tabs are in More's top section wherever they apply and on the start screen as shortcuts; a one-time tip teaches the long press on Tabs. (dev, state lane.)

- **State-aware controls:** every control follows `docs/state-rules.md`: the tabs button is Tabs, "+" or hidden; empty tabs never pile up; private closes offer no Reopen. (dev, state lane.)

- **Intro styling:** the intro keeps its steps, words and simplicity in Plain's own look: paper, a dawn window with the mark on its sill, New York headlines with a coral fold underline. (dev, next build.)

- **Tab Layout values:** Above (tab strip), Left and Right (sidebar), on the Duo inner screen. (dev, next build.)

- **First-run intro:** Arc Search's intro look and feel in Plain's identity: Stem splash, icon picker (Dawn, Night, Coral, Paper), live blocking demo. The default-browser step and empty-tab card are built; Apple's entitlement came 2026-12-02. (dev, next build.)

- **Floating address bar:** no glass band behind the pill; the page runs under it. (dev, after build 2611261658.)
- **Tab switcher:** behaves like the iOS app switcher, Arc Search style. (Build 2611261658.)
- **Empty tab:** a start screen with the Plain mark instead of a blank page. (Build 2611261658.)
- **App icon:** Stem, a paper ring with a hidden P. (Build 2611261448.)
- **Long addresses overflowing the pill on the Duo outer screen.** (Build 2611261056.)
