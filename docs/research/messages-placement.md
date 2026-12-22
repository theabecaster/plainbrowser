# Messages: placement and UX in Plain

Status: research, revision 2, 2026-12-04, branch `messages`. **Built:** Messages shipped to
TestFlight from `dev`; where this note and the code differ, the code and `docs/decisions.md` win.
Section 4 was updated 2026-12-09 to match the shipped share sheet. Companion to
`docs/research/messages.md` (sections 3, 4, 7, 8). Revision 2 answers the Codex review
(`build/reviews/ux-1.md`, 16 blocking findings) and four owner additions:

1. Plain should not intrude.
2. Sign-up belongs in onboarding, and only Messages is gated.
3. Every word must earn its place, and motion shows what words need not.
4. The feature is named only as messaging. No copy explains or promises the niceties, and the
   feature is never hidden.

Owner, on top of that: "I'd like our app to show up in the iOS share menu and allow sending on
our messaging platform from anywhere in iOS."

## Bottom line

**Option A: Messages is a place on the page sheet, like History.**

- **Home:** a "Messages" chip in the page sheet's places row, for everyone, signed in or not.
  On the Duo's inner screen and iPad, Messages is a fourth section of the side pane.
- **Send from a page:** a "Send to" row of up to four recent people on the page sheet. A tap
  opens a small composer addressed to that person, with the page's preview and an explicit Send.
  That is 3 taps. Share → "Send in Plain" always works.
- **Send from anywhere in iOS:** the `PlainShare` extension, named "Plain" in every app's share
  sheet. It takes links, text, photos and videos.
- **Arrivals:** iOS notifications and the app-icon badge while Plain is in the background.
  While Plain is in the foreground, Plain shows no banner and plays no sound. Unread shows
  inside Messages, on the Messages chip as a text caption ("2 new", owner decision 4 in
  `messages.md` §3), and on the app icon. Superseded 2026-12-07 (below, "Revision 3"): a red
  dot now shows on the pill's Messages glyph, on More and on the pane's segment, and a count on
  the start screen's shortcut. Never on the page.
- **Signed out:** the chip opens the Passport screen, with sign in and sign up on one screen.
  Besides that screen and the optional intro step, nothing in Plain mentions an account.
- **Discovery:** the always-visible chip and the optional intro step. Updaters see that step
  once, alone, as the first owner-ordered update intro (`update-intro.md`,
  `messages-update-intro.md`, owner 2026-12-04). No tip.
- **Prompts:** notifications are asked for once, after a send while that conversation is on
  screen. The camera is asked for only on Scan a Code. Plain never asks for contacts or the local
  network.

## Revision 3: easy to find (owner, 2026-12-07)

TestFlight friends found Messages "too hidden". The owner: "feel free to better design the chat
feature to be more accessible ... but keep any redesign elegant and fitting to our app". He picked
three entry points on top of the chip and the pane's segment:

1. **The pill's glyph:** `bubble.left.and.bubble.right` inside the resting pill, at the end opposite
   Reload, for everyone (signed out it opens the Passport); Page Appearance sits beside it. Red dot
   while anything is unread. Gone with the open field, faded with the collapse (as Reload),
   selected while Messages is the side pane's section (a tap there hides the pane).
2. **A start screen shortcut,** "Messages", second under the mark, with the unread count as a red
   badge.
3. **A red dot on More** while anything is unread.

The count everywhere is the app icon's (`MessagesService.unreadCount`: muted conversations don't
raise it), read through Observation once per change (`MessagesUnreadWatch`). A link or card
opened from a thread beside the page narrows the pane to Narrow, or, already Narrow, brings the
page out from under it. Rules: `docs/state-rules.md` ("Every bar control", the start screen's
shortcuts, "Messages: the interface"); `docs/decisions.md`, "Messages, easy to find".

## 1. The real UI (iPhone 17 and Duo simulators, `messages` at e4469b7)

Captured with `CaptureTests`, `NewTabCaptureTests` and `-PlainSidePane history`. The captures
were not committed.

- **Page sheet:** the address row, then tiles (Find, Reader, Summarize, Share), then the keep row
  (Favorite, Read Later, Hide Items, Site Settings), then Zoom. Then the tabs row (New Tab,
  Private Tab, Archive) and the places row (History, Reading List, Favorites, Settings).
- **Start screen:** the mark, one sentence and Search, then two captioned shortcuts (Private Tab,
  Import).
- **Switcher bar:** "… Private | Tabs 4 + Done". Its counts are text.
- **Duo inner screen:** the side pane's header has Reader, Find and History segments, Expand and
  ×.

### Five places chips: measured

The chips use the footnote style, capped at the Large text size (`PageSheet.swift:586`,
`gridLimit = .large`), which is 13 pt SF. The code's own note confirms the metric: "Site
Settings" measures 77 pt (`PageSheet.swift:496`), and this measurement gives 76.9.

| Caption | Width at 13 pt |
|---|---|
| Messages | 61.0 |
| History | 43.4 |
| Reading List | 74.4 |
| Favorites | 54.7 |
| Settings | 50.1 |
| **Total** | **283.6** |

- **Today's equal cells (`.fillEqually`, `PageSheet.swift:398`) do not fit.** Each cell must hold
  74.4 pt, so the row needs 372 pt. The row has only 354 pt on an iPhone 17 and 327 pt on a
  375 pt phone (screen width less 24 pt each side, measured on the capture). The popover has 328.
- **Fix: cells sized to their caption, sharing the rest equally.** The row needs 283.6 pt plus
  4 × 8 pt of gaps, 315.6 pt in all. That fits 327 (375 pt phones), 328 (popover) and 354
  (iPhone 17). The narrowest cell, History, is 51 pt wide, so every target stays above 44 pt.
- **Narrower than 316 pt** (Display Zoom on a mini, 272 pt): the places wrap to two rows,
  Messages · History · Reading List, then Favorites · Settings.
- **Zoom stays.** Nothing moves behind a gesture.
- **Height.** The wrap, the "2 new" caption (one caption2 line, about 16 pt, reserved on the
  chip row whenever the chip shows, so the row never jumps) and the Send row can outgrow the
  sheet. They yield in this order:
  1. The Send row is left out. Send in Plain is still reachable through Share.
  2. The existing tight spacing closes the gaps (`PageSheet.swift:223-238`,
     `FixedChoices.pageSheetTightSpacing`).
  3. The sheet scrolls; it already sits in a scroll view (`PageSheet.swift:65`).
  No control is ever removed or moved behind a gesture. Zoom and every place stay.
- **Validate** with `scripts/matrix.sh --quick --rows se,17,max,duo-outer,duo-inner,ipad-mini`,
  plus `--rows mini,se-ax3,17-xxxl,ipad-pro-third` (full-tier rows). Each row is run signed in
  with unread and the Send row, and signed out. Display Zoom on a mini has no matrix row; check
  it once by hand on a simulator set to Display Zoom.

## 2. Prior art

| Product | Placement | Intuitive | Annoying |
|---|---|---|---|
| Opera ([features](https://www.opera.com/features/integrated-messengers), [PCWorld](https://www.pcworld.com/article/3195775/software/opera-45-goes-social-with-sidebars-for-facebook-messenger-whatsapp-and-telegram.html)) | A sidebar column of web messengers | Chat beside the page | A standing column with unread dots on every page |
| Arc ([TechCrunch](https://techcrunch.com/2023/10/27/startup-browser-maker-arc-now-lets-you-share-spaces-folders-and-split-views-with-non-arc-users/), [Inverse](https://www.inverse.com/input/design/the-browser-company-arc-design-interview)) | Links to Spaces; a membership card | The card felt like belonging | Required accounts ([Deceptive Patterns](https://www.deceptive.design/articles/arc-browsers-pushy-account-requirements)) |
| Samsung Internet ([guide](https://www.techbone.net/samsung/galaxy/share-website)) | Menu → Share → system sheet | Familiar | Nothing of its own |
| Edge Drop ([XDA](https://www.xda-developers.com/microsoft-edge-drop-share-files-notes/)) | A sidebar panel for sending things to yourself | Sits with the other panels | Permanent and rarely used; retirement reported, unverified |
| Safari shared Tab Groups ([Apple](https://support.apple.com/guide/safari/ibrw7f189b02)) | Started from Share, carried in Messages | Uses existing threads | Hard to find |
| Chrome shared tab groups ([Android Authority](https://androidauthority.com/chrome-tab-group-sharing-preview-3477341)) | A share item in the tab group's own menu | The option sits on the object it acts on | No conversation |
| Telegram ([blog](https://telegram.org/blog/w3-browser-mini-app-store)) | The inverse: a messenger that collapses pages into a bar | Back to the chat in one swipe | Browsing is second-class |
| Instagram ([Engadget](https://www.engadget.com/social-media/instagram-tests-new-layout-that-puts-the-spotlight-on-reels-and-dms-215407062.html), [PiunikaWeb](https://piunikaweb.com/2025/12/17/instagram-new-layout-dms-button-backlash/)) | A paper plane top-right, moved to the tab bar's centre in 2025; a send sheet with a grid of recent people | Recent people are one tap away | The move broke muscle memory |
| Threads ([Meta](https://about.fb.com/news/2025/07/introducing-messaging-highlighted-perspectives-threads/)) | DMs limited to people you follow, with a Requests folder | Strangers wait in Requests | Arrived late |
| WhatsApp ([WABetaInfo](https://wabetainfo.com/whatsapp-is-rolling-out-a-minimal-design-for-the-tab-bar-on-ios/)) | Chats is one of five tabs | Chat is the product | Tabs reshuffle |

**Lesson:** a place you go to, plus Send on the thing you look at, with recent people near.
Never a standing column or dots on the browsing surface.

## 3. Options

| | A: page sheet (recommended) | B: start screen | C: switcher side |
|---|---|---|---|
| Home | Places chip; side pane on wide screens | A shortcut beside Private Tab | "Private \| Tabs \| Messages" |
| Send from a page | Send row: More, person, Send = **3** | More, Share, Send in Plain, person, Send = 5 | Swipe up, hold the card, Send to…, person, Send = 5 |
| Send via Share (every option) | More, Share, Send in Plain, person, Send = 5 | same | same |
| Read from a page | More, Messages = **2** | More, New Tab, Messages = 3 | Swipe up, Messages = 2 |
| From another app | Share, Plain, person, Send = **4**; with iOS's people row, Share, person, Send = 3 | same | same |
| Cost | One more sheet row, and a five-chip places row (measured, §1) | Every read adds an empty tab to the switcher (an empty tab is a tab, `state-rules.md:53`). The shortcut shows on every new tab | A place inside the private/regular mode control (`state-rules.md` Gallery, "Private \| Tabs switch"); the bar is full on the outer screen |

All three show Messages to everyone (owner: "not hidden").

```
A · iPhone page sheet                     A · Duo inner, side pane
┌──────────────────────────────┐          ┌───────────────────┬───────────────────┐
│ ‹  instagram.com   🔗  ↻     │          │ ‹ › [ host  ↻ ] ⧉+…│[▤][⌕][◷][✉ Messages]×│
│ [Find][Reader][Summ.][Share] │          │                   │ Ana          2m   │
│ (Ana) (Leo) (Run club) (Mia) │ Send to  │      page         │ Leo          1h   │
│ [★][Read Later][Hide][⚙ Site]│          │                   │ Run club          │
│ [−        100%         +]    │          │                   │ ───────────────── │
│ [+ New Tab][✋ Private][Arch]│          │                   │ (bubbles)         │
│ [✉Messages][◷][oo][★][⚙]     │          │                   │ [Message…      ➤] │
│   2 new                      │          └───────────────────┴───────────────────┘
└──────────────────────────────┘
Composer (after a tap on Ana)             Signed out: chip → Passport screen
┌──────────────────────────────┐          ┌──────────────────────────────┐
│ Cancel        Ana       Send │          │ Cancel                       │
│ ┌──────────────────────────┐ │          │           (mark)             │
│ │ ◎ instagram.com/p/…  ▢img │ │          │         Messages             │
│ └──────────────────────────┘ │          │  For friends who use Plain.  │
│ [Add a message…            ] │          │  [  Continue with Apple   ]  │
└──────────────────────────────┘          │  [  Use a Passkey         ]  │
                                          └──────────────────────────────┘
```

### Option A rules

| Control | Shows when | Notes |
|---|---|---|
| Messages chip | Always, in every mode (a place, not a page) | Caption "Messages" never changes. A second line, "2 new", counts unread messages (owner decision 4, as the badge); VoiceOver reads "Messages, 2 new". The Downloads row's subtitle is the precedent (`state-rules.md` §4) |
| Send row | Signed in, with at least 1 conversation, on a regular page that can be shared, and only when the sheet still fits without scrolling | Left out in private tabs and on the Duo's outer screen when space is short. Never at Zoom's expense. Cells are captioned avatars with the grid's cap; a long press shows the large content viewer, as every grid cell does (`ui-reference.md:280`) |
| Composer | A tap on a person | Paper sheet with a pinned header: Cancel, the name, Send (`ui-reference.md:282`). The preview, then a field that grows to 5 lines. Send is enabled as soon as there is a recipient and content. The card preview never gates or starts a send; a card that is not ready when Send is tapped follows as an edit of the sent message (`messages.md` §6) |
| Side pane section | Wide screens | Fourth segment, `bubble.left.and.bubble.right` |

## 4. Share from anywhere in iOS (`PlainShare`)

| Item | Spec |
|---|---|
| Name in the sheet | "Plain", with the app icon |
| Accepts | 1 link or text (`PlainShare/Info.plist`, `NSExtensionActivationRule`). Photos and video were planned and are not accepted (`docs/decisions.md`, "Messages: extensions") |
| People row | Conversations are donated with `INSendMessageIntent` after each send. iOS may show them in its people row; that is not guaranteed |
| UI | A paper card at the screen's foot over the dimmed host app, as tall as its content (2026-12-09, share-sheet-design: the extension is presented over the full screen and draws its own card, since a share extension's sheet has only the large detent). A pinned header (grabber, Cancel) that never scrolls away; the link as one compact line; the people grid (owner, 2026-12-07; denser 2026-12-09): 56 pt faces with two-line names, four to a phone's row, most recent first; a search field only past three rows of faces. The card's foot holds Read Later and Add to Favorites while nobody is picked, then "Add a message…" with Send inside it, above the keyboard. The body scrolls, so at large text and with the keyboard up Cancel and Send stay reachable. docs/state-rules.md, "The share sheet" |
| Picking several | Each pick shows the accent ring and a check on its face. Send names the outcome: "Send to Ana", or "Send to 2" with VoiceOver "Send separately to Ana and Leo". Several picks send separate one-to-one messages and never create a group |
| Card | Built in the extension: Open Graph or the site's oEmbed over `URLSession`, no WebKit, no cookies. It starts while the person picks; Send waits for it at most `FixedChoices.messagesShareCardWait` (4 s), then sends with what it has (the sharing app's title and picture fill in) |
| Sending | Writes one handoff record per recipient first (App Group), then seals and posts to Plain's server itself (`messages.md` §8, "The app"; `docs/decisions.md`, "Share sheet: Send sends") |
| What it reports | Only what it knows before it closes: a check when every recipient's send was acknowledged. What did not go says why in one line, with Try Again (when another try can work) and Send Later from Plain. Send Later from Plain closes with "Saved. Open Plain to send it." It never promises a delivery time |
| Sent later | iOS gives extensions no background time, so records left by Send Later from Plain are sent by Plain **the next time Plain runs**. Plain must be opened for them to go. In Plain the Messages list shows one row, "1 waiting to send", until each record resolves. Each conversation shows its own outcome: sent, or "Not sent" with Retry and Delete. Partial sends resolve per recipient |
| Memory | Share extensions are killed near 120 MB (reported: [React Native docs](https://reactnative.dev/docs/0.77/app-extensions), [Apple forums](https://developer.apple.com/forums/thread/115259)). Budget: 60 MB peak. Images are downscaled with `CGImageSourceCreateThumbnailAtIndex` to 2048 px; a video is passed as a file and never decoded. Checked on the device with Instruments |
| Signed out | "Open Plain and sign in to Messages to send this." with **Save for Later** and Cancel. Save for Later durably writes what was shared (a link or text) as a handoff record in the App Group and closes with "Saved for later". Planned: the next time the user opens Plain and signs in, Plain offers it once in the recipient picker and composer, with Discard. **Not built yet (known gap, 2026-12-09):** the app never reads these records (`HandoffStore.saved(nowMs:)` has no caller; `docs/research/feature-gap-audit.md`, section 2). Records expire after 7 days. Share extensions cannot open their app. Sign-in inside the extension waits on the device proof below |
| In-app share sheet | Plain's own activity is "Send in Plain", never "Messages", which is Apple's app beside it |

## 5. Flows

Every flow passes the **intrusion check**: nothing appears over a page that the user did not ask
for.

| Flow | Steps | Reuses |
|---|---|---|
| Discovery, new user | The intro step (§7) | The intro's setup step pattern |
| Discovery, updaters | The intro's Messages step once, alone, at a calm startup: the update intro `messages-2026-12` (`update-intro.md`, `messages-update-intro.md`) | The intro's step |
| Discovery, everyone else | The Messages chip, always visible. No tip | — |
| Sign in or sign up | Chip → Passport screen → Apple or passkey (system sheet). An existing account goes straight to its conversations; a new one goes to the handle step, then the print | Paper sheet, pinned header |
| Pending intent | A page to send, an invite or a shared item is kept in memory through sign-in and restored after it | — |
| Sign-in edge cases | Cancel: back where the user was, nothing lost. No credential: "Couldn't sign in." with Try Again. Handle check offline: "You're offline." under the field. Account with no handle yet: the next sign-in resumes the handle step. Browsing is never blocked | `LoadFailure` wording |
| Sign out | Passport → Sign Out → a confirmation that names the loss: "Messages on this iPhone are deleted. 2 unsent messages are deleted." → Sign Out (destructive). Drafts, the outbox, delivered notifications and the badge are cleared; the device is unregistered. Post tabs stay as ordinary tabs and lose their way back. The chip remains | Confirmations rule (`ui-reference.md:44`) |
| Delete account | Passport → Delete Account → "Your Passport, handle and messages are deleted. Friends keep their copies." → Delete Account. Then the same steps as Sign Out (Apple 5.1.1(v)) | Same |
| Add a friend | Passport → Share My Link, Scan a Code, or handle search (exact match) | `messages.md` §7 |
| Invite link | Plain's page for the invite (avatar, @handle or group name), then sign in if needed, then an explicit **Add** or **Join**. Expired: "This invite has expired." Blocked: "You blocked @ana." with Unblock. Full: "This group is full." | — |
| Send the page | More → person → composer → Send. Toast "Sent to Ana", or "Waiting to send · Show" when offline. Show opens the conversation | Toast pattern (`state-rules.md` Toasts) |
| Pending items | The outbox lasts across relaunch. In the list, the row shows a clock and "Waiting to send". A bubble's menu offers Delete (cancel). Causes are named: "You're offline.", "Cellular data is off for Plain.", "Messages can't be reached right now." | `permissions-states.md` Network |
| Receive | In the background: iOS notification and badge. In the foreground: nothing over the page. Inside Messages the list updates live, and the conversation on screen scrolls or shows "3 new" | — |
| Read and reply | Chip → list → conversation. On a phone Messages is a full-screen paper surface with Done; conversations push with an edge-swipe back (`messages.md` §4). On wide screens it is the side pane | — |
| Open a post and return | The card opens a child tab with the post frame; Back on its first page returns to the message (§9) | Child-tab rule |
| New conversation or group | The list header's compose button (`square.and.pencil`) → a picker (handles, recents) → a tap on one person opens the conversation at once; New Group (the first row) picks several and makes a group with an optional name (owner, 2026-12-06). Failure: the sheet stays with the picks and the name, and says it did not go through | — |
| Group info | Members, Add People, Mute, Leave Group (confirmed). The creator can also remove a member | Sheet with detents |
| Requests | One row on top, "2 requests" → a preview with no read receipts → Accept, Delete, Block, Report. Never a notification | Threads' model |
| Report | Long press → Report… → a preview of the messages that will go to Plain: "These messages are sent to Plain." → Report. Report and Block (`messages.md` §10; Apple 1.2) | — |
| Block | Person info → Block → confirmation. Blocked people's messages and invites stop. Unblock from Passport → Blocked | — |
| Empty list | ✉, "Messages from friends show up here.", Add a Friend | `PaperEmptyState` |

### Encryption states (inline, each with its real next action)

| State | Shown | Action | Retry |
|---|---|---|---|
| Identity changed | A row in the conversation where it happened: "Ana's identity changed." and why ("Usually a new phone or a reinstall. Accept, and waiting messages go through."). A DM's composer reads "Waiting for you to accept Ana's new key"; the list row shows a key mark. Once accepted, on any of the account's devices: "You accepted Ana's new key." | Accept, or Check Code (the scanner; a match accepts as verified) | Never automatic across an unaccepted change |
| New device | Row: "Ana added a device." | None | — |
| Message can't be opened | Bubble: "Waiting for this message." Plain asks Ana's phone to send it again | Automatic re-request | Bounded; after 7 days, "This message couldn't be opened." |
| History not on this phone | Top of the conversation: "Earlier messages aren't on this iPhone." | None | — |
| This device revoked or signed out elsewhere | Top of the list: "Sign in again to get messages." | Sign In | — |

### Fold, unfold, iPad resize, windows

| Event | Rule |
|---|---|
| Unfold with Messages open | It moves into the side pane's Messages section. The draft, reply target, scroll position and focus are kept; the keyboard returns if the field had focus. A post open over the chat stays open, in the page area beside the pane (where one opened there shows); during the card's zoom it moves there as the zoom lands |
| Fold with Messages in the pane | The pane hides (`state-rules.md:376`), and Messages comes up full screen with the same state. Only if Messages was the pane's section. Under a sheet or the switcher Messages cannot come up over the window, so it closes, and a post open beside the chat closes with it |
| iPad compact ↔ regular | Same as fold and unfold |
| Private lock | Messages is not private; the lock covers private tabs only. Posts opened in a private window are private tabs and lock with them |
| Notification tap, several windows | Opens in the most recently active foreground window (`targetContentIdentifier`). A window already showing the conversation takes focus |
| Mid-transition fold | The transition finishes at once (cut to the end state), then lays out again |

### Accessibility

| Area | Rule |
|---|---|
| Targets | 44 pt minimum: avatars, chips, bubbles' menu |
| Grids | Send row and chips keep the grid's cap; a long press shows them large |
| Large text | Composer and list grow. The pinned avatars become rows from the first accessibility size. The composer preview shrinks to one line |
| VoiceOver | Actions named: "Send to Ana", "Reply", "React", "Report". Focus returns to the control that opened a sheet. Status read as words ("Delivered", "Read", "Waiting to send") |
| Validate | Matrix rows: SE, mini, Display Zoom, accessibility XL, iPad compact window, Duo outer and inner |

## 6. Signed out

**Rule:** only Messages is gated. Nothing else mentions an account. The only invitations are the
intro step and, for updaters, the same step once on its own (the update intro,
`messages-update-intro.md`).

| Entry point | Signed out sees | One tap |
|---|---|---|
| Messages chip | "Messages" | The Passport screen (sign in or sign up) |
| Send row | Not shown | — |
| "Send in Plain" (share sheet) | Shown | The Passport screen, then the composer with the page |
| `PlainShare` | Shown as "Plain" | §4, Signed out |
| Duo side pane | The Messages segment | The Passport screen inside the pane |
| Notifications | None | — |
| Friend's link or QR code | The invite page | Sign in, then Add |
| Group invite | The invite page | Sign in, then Join |

## 7. Sign-up in onboarding

| Item | Decision |
|---|---|
| Place | The intro's last page, after the default-browser page (2026-12-21, decisions, "The intro ends in setup"; it was before it) |
| Look | The dawn window. Headline "Your Plain *account*". Body: "Message friends and comment on any site." (2026-12-05: the same as the sign-in sheet; the lock line "Only you and your friends can read them." was removed the same night, owner: "not needed") A still picture of a short conversation (no post card, no frame) |
| Buttons | "Continue with Apple" and "Use a Passkey" (sign in or sign up), then **Not Now**: all full width and the same height. No Skip on the setup pages (2026-12-21) |
| After auth | The handle step (new accounts only), then the print. Next is available at once; a tap finishes the print at its end state |
| Skippers | Nothing changes. The chip stays |
| Updaters | Superseded by the owner, 2026-12-04: this step once, alone, at a calm startup, then the chip, as the first update intro (`update-intro.md`, `messages-update-intro.md`). Still no tip. "No what's-new sheet" (`decisions.md:6577`) now reads "only owner-ordered update intros" |

**Rule change.** Old, `docs/ui-reference.md:268`: "It asks no permissions and sets nothing up by
itself: the one setup it offers (Apple Intelligence, when off) is a button beside Not Now, shown
once, never a reminder later". New: "It asks no permissions and sets nothing up by itself. It
offers two setups, each once, each beside a Not Now of equal size, never a reminder later: Apple
Intelligence (when off) and Messages (sign in or create a Passport; never required, and nothing
outside Messages changes without it, App Store Guideline 5.1.1(v))." `docs/decisions.md`
"Setup steps in the intro" (line 686) gains: "Messages: in. Optional, named only as messaging,
the only account Plain has."

## 8. Permissions

Plain's rules: never ask at launch; nothing more right after a no; later, explain once, in
context, with Settings (`permissions-states.md:57-66`; `SystemAccess.swift:86`;
`BrowserViewController+SystemAccess.swift:64`).

| Permission | Trigger | Pre-prompt | Denied | Recovery |
|---|---|---|---|---|
| Notifications | Superseded 2026-12-06 (`notification-permission.md`): a Turn On card once per device right after sign-up or sign-in, then one quiet line in a conversation after a send as the second chance. iOS's question only on a Turn On | The Turn On card | Nothing on screen. Passport shows a "Notifications" row valued "Off" (denied) or "Delivered Quietly" (allowed, alerts off) | The row opens Plain's notification page in Settings |
| Provisional | Not used | — | — | — |
| Communication notifications | `INSendMessageIntent` donations (avatars, Focus for allowed people) | None | — | — |
| Camera | A tap on Scan a Code | None | "Camera is off for Plain" toast with Settings | Existing notice |
| Photos, attach | PHPicker | None needed | — | — |
| Photos, save | Save Image | Add-only, as today | "Saving to Photos is off for Plain" | Existing |
| Microphone | First hold to record a voice note (tier 2) | None | Existing toast | Existing |
| Contacts, local network | Never | — | — | — |
| Apple, passkey | The user's tap | System sheet | Cancel returns silently | — |

## 9. Show, don't tell

**Research.**
- Apple's HIG on [writing](https://developer.apple.com/design/human-interface-guidelines/writing):
  short and specific.
- Apple's HIG on [motion](https://developer.apple.com/design/human-interface-guidelines/motion):
  motion should carry meaning and never be the only cue.
- WWDC23 [Animate symbols](https://developer.apple.com/videos/play/wwdc2023/10258/): bounce,
  pulse and replace show state.
- WWDC23 [Animate with springs](https://developer.apple.com/videos/play/wwdc2023/10158/) and
  WWDC18 [Designing Fluid Interfaces](https://developer.apple.com/videos/play/wwdc2018/803/):
  motion that says where things come from.
- [`numericText`](https://developer.apple.com/documentation/swiftui/contenttransition/numerictext(countsdown:))
  for counts.
- NN/g: [icons need labels](https://www.nngroup.com/articles/icon-usability/), and
  [concise, front-loaded text](https://www.nngroup.com/articles/ux-writing-study-guide/).
- iOS examples: AirDrop's ring, Apple Pay's check, Wallet's card drop, the Dynamic Island
  growing from its source, and iMessage's send lift with "Delivered" fading in.

**Clarity rule.** Motion and symbols come first. Add words when:
- a symbol could be read two ways;
- the action is irreversible;
- privacy is involved;
- the user must act;
- an unfamiliar symbol appears for the first time.

Every state has a word for VoiceOver. Plain's vocabulary only: `snappy(0.15–0.3)`,
`spring(0.32–0.42, bounce 0–0.12)`, crossfade `easeInOut(0.2)` under Reduce Motion
(`ui-reference.md:290`), the eight haptics (`ui-reference.md:291`), paper sheets, and glass only
on floating controls.

### String inventory

| Text | Where | Need | Symbol or motion helps? | Final |
|---|---|---|---|---|
| Messages | chip, pane, intro headline | Name the place | `bubble.left.and.bubble.right` with the word | "Messages" |
| 2 new | chip, second line | Conversations waiting | numericText on change | "2 new" |
| For friends who use Plain. | intro, Passport screen | Who it reaches | — | as written |
| End-to-end encrypted. | intro, Passport | Privacy | No | as written |
| Continue with Apple / Use a Passkey / Not Now | intro, Passport | Choice | — | as written |
| Handle unavailable | handle field | Fix it | red ring and a `nothingThere` haptic | "Handle unavailable" |
| Send in Plain | share sheet | Which messenger | — | as written |
| Send to Ana / Send to 2 | extension Send | Who gets it, and that the sends are separate | named chips | as written; VoiceOver "Send separately to Ana and Leo" |
| Sent / Saved. Open Plain to send it. | extension, before it closes | What it knows | check or clock glyph | a check on Send / "Saved. Open Plain to send it." (after Send Later from Plain) |
| Open Plain and sign in to Messages to send this. | extension, signed out | Why it can't send, and what to do | — | as written · "Save for Later" · "Cancel" |
| 1 waiting to send | Messages list | Queued items exist | clock glyph | as written |
| Not Delivered | conversation, per recipient | Act | ! glyph | "Not Delivered" · "Retry" · "Cancel" |
| Sent to Ana | toast | It left | ring fill | "Sent to Ana" |
| Waiting to send | toast, row, bubble | Not sent yet | clock glyph | "Waiting to send" · "Show" |
| Delivered / Read | under the last own bubble | State | ✓ → ✓✓ replace | "Delivered" / "Read" |
| Not sent | failed bubble | Act | ! glyph, `failed` haptic | "Not sent · Retry" |
| Offline causes | list top, toast | Why | — | "You're offline." / "Cellular data is off for Plain." / "Messages can't be reached right now." |
| Encryption rows | conversation | §5 table | — | as in §5 |
| 2 requests | list row | People wait | — | as written |
| Typing | conversation | Presence | three-dot pulse | none |
| New below | conversation | Unseen messages | arrow capsule with numericText | "3" |
| Empty list | list | What goes here | ✉ | "Messages from friends show up here." · "Add a Friend" |
| Notification | lock screen | Who and what | the avatar, from the intent | name as title; text, or "Sent a link" |
| Card fallback | bubble | What it is | the platform mark | "Instagram post" |
| Confirmations | Sign Out, Delete, Leave, Block, Report | Irreversible | No | as in §5 |
| **Cut** | — | No need answered | — | "Welcome to Messages", "Connecting…", "Message sent!", "Tap to open", the updater tip |
| **Cut (telling)** | — | Promises a feeling | — | "Send posts to friends", "Send Links as Cards", "Friends on Plain see posts, not links.", "native", "seamless", "no login walls", "like the real app", the reason Messages exists |

### Motion inventory

| State | Shown by | Spring | Haptic | Reduce Motion |
|---|---|---|---|---|
| Sent | Text morphs into its bubble; "Delivered" fades in | `spring(0.32, 0.05)` | none | crossfade |
| Delivered → Read | ✓ → ✓✓ replace, word swaps | `snappy(0.15)` | none | no motion |
| Failed | ! fades in, bubble dims | `snappy(0.15)` | `failed` | the same |
| Card loading → ready | the card's frame is final on frame 1; the image fades in | `snappy(0.3)` | none | crossfade |
| New while scrolled up | capsule rises, count ticks | `snappy(0.3)` | none | fade |
| Typing | dots pulse | symbol pulse | none | static |
| Friend added (after the server confirms) | avatar settles into the pinned row | `spring(0.38, 0.1)` | `success` (a finished wait) | crossfade |
| Request accepted | the row moves into the list | `snappy(0.3)` | none (visible, instant) | crossfade |
| Passport print | slide, type, stamp; a tap ends it | intro springs | `tap` on the stamp | crossfade |
| Post open, Back | card ↔ tab zoom | `Motion.galleryZoom` 0.3 / 0.1 | none | crossfade |
| Sent from the page | composer drops, toast rises | `snappy(0.3)` | `success` (after the server's acknowledgement) | toast only |

### Felt, not told

No copy explains the post experience or why Messages exists. These moments carry it:

| Moment | What makes it right | Verified by |
|---|---|---|
| First card arrives | A stable first frame with whatever exists: the mark and address at minimum, the image when ready. No reflow, no spinner | Device recording, frame by frame, Codex design review |
| Tap into a post | Navigation is accepted at once. The card's image, if any, becomes the frame's poster through the zoom; the embed fades in over it. After 10 s without paint, "Open on Instagram". Never wait for artwork before moving | `postOpenMs` ≤ 200; recording |
| Back to the conversation | Typed destination: the conversation and message. Message deleted: the conversation at its end. Conversation deleted: the Messages list. After a relaunch, the tab keeps its destination. A cancelled edge swipe springs back with no change. Card scrolled away or gone: a fade | Signposts; recording; a matrix test that cancels the swipe mid-way |
| Passport print | Slide, type, stamp, once, interruptible, with Next live | Recording; haptics checklist |

## 10. Things we will not do

- No dot or count on the pill, the bar, More, tabs or the switcher.
- No foreground banners or sounds while browsing, and no in-app banners.
- No sign-up nag or modal. The chip and the intro are the only doors.
- No copy about cards, posts or niceties. The feature is "Messages".
- No sending without an explicit Send.
- No contacts, local-network or provisional-notification prompts, and no pre-prompt screens.
- No standing denial lines.
- No standing chat column.
- No Messages switch in Settings.
- No tip for Messages: the chip is the discovery. "No what's-new sheet" now reads "only
  owner-ordered update intros" (owner, 2026-12-04); Messages' is the first
  (`update-intro.md`, `messages-update-intro.md`).

## 11. Changes to `messages.md` §4 this plan implies

- The Share action is "Send in Plain", not "Send in Messages".
- Add the Send row with a composer.
- The chip shows for everyone, and signed out it opens the Passport screen. This replaces "While
  signed out, Messages does nothing at all" for the chip only; no network work happens before
  sign-in.
- The phone presentation is a full-screen paper surface (as §4's "Conversation"), and the side
  pane on wide screens.
- Foreground notifications are suppressed.

## 12. Open items (device proofs)

- **ASAuthorization in a Share extension:** whether Sign in with Apple and passkey requests
  present and complete inside `PlainShare`. Until it is proven, the extension uses Save for
  Later (§4). Add it to `messages.md` §14.
- **Display Zoom on a mini:** the places wrap to two rows (§1), checked by hand.
- **Extension memory:** a 60 MB peak with 10 photos and 1 video, measured in Instruments on the
  device.
