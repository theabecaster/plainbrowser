# Glyphs and motion

The one reference for how Plain's screens draw symbols and how they move. Every lane follows it,
Messages first. It extends `docs/ui-reference.md` ("Visual and motion", "Haptics") and the motion
table in `docs/plan.md` §5; where they disagree, the newer rule here wins and the older doc gets a
pointer.

Owner, 2026-12-07: "it fits our glyphs design, simple yet elegant, and meaningful animation, as
well as well-thought-out transition animations and motion graphics in general. Always
performant." Owner, 2026-12-04: show state with motion and symbols, never unclear; every string
earns its place.

Code: `DesignSystem/Glyph.swift` (`Glyph`, `GlyphSize`), `DesignSystem/Motion.swift` and
`DesignSystem/MotionKinds.swift` (`Motion`), `DesignSystem/Haptic.swift` (`Haptic`).
Tests: `DesignSystemTests/GlyphTests.swift`, `DesignSystemTests/MotionKindsTests.swift`.

## 1. Principles

1. **One symbol, one meaning.** The same action shows the same symbol in a menu, a swipe, a
   button and a row. A symbol Plain already uses for something else is taken.
2. **Motion says what happened.** Things move from where they were to where they now are. A move
   that only decorates is cut. One named exception, capped: the taught swipe up (§4.6), which
   shows what a gesture will do before it happened.
3. **Nothing waits for motion.** Every animation can be interrupted and picked up from where it is
   drawn. Input is never blocked.
4. **No bounce unless something earned it:** a finger's flick, or a celebration (§3.6).
5. **Reduce Motion keeps the meaning.** Every move becomes a 0.2 s crossfade: things take their
   place at once and only opacity animates. Haptics that report something (an outcome, a
   threshold, a touch) stay. Haptics scored to a motion (the splash's fold and dive taps) go
   with it: no fold, no taps (§4.4).
6. **120 Hz or it does not ship.** Transform and opacity only, laid out before the first frame
   (§5).

## 2. Glyphs

### 2.1 Which symbol

Use `Glyph` for any symbol a second screen could need: `UIImage(glyph: .reply, size: .row)`,
`Image(glyph: .reply)`, `Label("Reply", glyph: .reply)`. Its raw value is the SF Symbol's name,
and Swift refuses two cases with one name, so a symbol cannot quietly mean two things. A symbol
only one screen uses may stay a literal; when a second screen needs it, it moves into `Glyph`.

| Meaning | Glyph | Symbol |
|---|---|---|
| Private browsing (action / state / leave) | `privateBrowsing`, `privateMark`, `leavePrivate` | `plain.private`, `plain.private.fill`, `plain.private.leave` (Plain's own: the P with its eye closed; open to leave) |
| Reply / replying (the composer's line) | `reply` | `arrowshape.turn.up.left` (`.fill` on the line) |
| Copy, Copy Link, Share | `copy`, `copyLink`, `share` | `doc.on.doc`, `link`, `square.and.arrow.up` |
| Save, Files | `save`, `files` | `square.and.arrow.down`, `folder` |
| Open in a tab | `open` | `arrow.up.forward.app` |
| Edit, Delete, Unsend | `edit`, `delete`, `unsend` | `pencil`, `trash`, `arrow.uturn.backward.circle` |
| Try again, reload a part | `retry` | `arrow.clockwise` |
| Report, Block, Unblock | `report`, `block`, `unblock` | `flag`, `nosign`, `person.crop.circle.badge.checkmark` |
| Mute (action), Unmute and Notifications | `mute`, `notifications` | `bell.slash`, `bell` |
| Pin, Unpin, Mark Unread, Mark Read | `pin`, `unpin`, `markUnread`, `markRead` | `pin`, `pin.slash`, `message.badge`, `message` |
| Send in Plain (from outside a chat) | `sendInPlain` | `paperplane` |
| Send (composer) | `send` | `arrow.up` on a round plate: ink in Messages (the own bubble's ink), accent in Site Comments (a public post) |
| Go on from a field | `submit` | `arrow.forward.circle.fill`, hierarchical |
| Back, open a screen, open in place | `back`, `disclosure`, `expand` | `chevron.backward`, `chevron.forward`, `chevron.down` |
| Close a sheet or card / end a line above a field | `close`, `dismiss` | `xmark`, `xmark.circle.fill` |
| Hide Controls (frameless) | `frameless` | `viewfinder` |
| New Message, Search | `newMessage`, `search` | `square.and.pencil`, `magnifyingglass` |
| More actions, My Code, Scan a Code | `more`, `myCode`, `scanCode` | `ellipsis`, `qrcode`, `qrcode.viewfinder` |
| Yes (picked, a field that is right, a step done) / not picked | `checked`, `unchecked` | `checkmark.circle.fill`, `circle` |
| Not sent, waiting to send | `notSent`, `waiting` | `exclamationmark.circle.fill` (Coral), `clock` |
| Muted, pinned, key changed, offline | `muted`, `pinned`, `keyChanged`, `offline` | `bell.slash.fill`, `pin.fill`, `person.badge.key.fill`, `wifi.slash` |
| Verified person | `verified` | `checkmark.seal.fill` |
| Messages, Site Comments, Passport | `messages`, `siteComments`, `passport` | `bubble.left.and.bubble.right`, `text.bubble`, `person.crop.circle` |
| Add a Friend, Requests, Group | `addFriend`, `requests`, `group` | `person.badge.plus`, `person.crop.circle.badge.questionmark`, `person.2.fill` |
| People Nearby, looking | `nearby`, `looking` | `person.wave.2`, `dot.radiowaves.left.and.right` |
| Photo, Camera, Play, Back to a stack | `photo`, `camera`, `play`, `stack` | `photo`, `camera`, `play.fill`, `rectangle.stack` |
| Listen to Page (the page sheet's row; the pill's glyph while it reads) | `listen`, `listenPlaying` | `headphones`; while it speaks, `headphones.circle.fill` (state in shape as well as color; not `speaker.wave.2`: the intro's music) |
| Pop-ups (the notice's Allow Pop-ups, Site Settings' Pop-ups) | `popups` | `rectangle.on.rectangle.angled` (a window over the page; `macwindow.on.rectangle` is Other Windows) |
| AutoFill: a saved address, a saved card, Scan Card | `address`, `card`, `scanCard` | `person.text.rectangle`, `creditcard`, `creditcard.viewfinder` |
| Notices (the Passport's row), a decision reversed | `notices`, `reversed` | `envelope.open`, `checkmark.circle` |
| A mention of the user waiting (the list row's mark; a pinned avatar's corner) | `mention`, `mentioned` | `at`; `at.circle.fill` on the corner plate |

Rules:

- **Outline for an action, filled for a state on content.** A menu item, a button or a swipe is
  outline (`bell.slash`). The mark the action leaves on a row or a header is filled
  (`bell.slash.fill`). A thing (a group's avatar, Play on a video) is filled.
- **Directions mirror.** `forward`/`backward`, never `right`/`left` arrows or chevrons, so
  right-to-left languages read the right way.
- **A slash undoes.** `pin.slash`, `bell.slash`: only for the opposite of the same action.
- **In Messages, clock means waiting to send and Coral means did not send.** No other delivery
  or status mark uses them. (History's clock and the progress bar's Coral tip are outside
  Messages and stay.)
- **The P with a closed eye is private browsing** ("Plain isn't looking"). Never Block, never a content
  blocker, never Hide. Plain's own symbols start with `plain.` and are drawn by
  `Brand/tools/gen_private_symbol.swift`; load any symbol kept as a name with `UIImage(symbol:)`.

### 2.2 Sizes and weights

A glyph beside text takes that text's style, so it grows with Dynamic Type and carries the text's
weight. Fixed point sizes only in fixed chrome (the button bar, the pill: Safari's rule) and on
plates.

| Place | `GlyphSize` | Configuration |
|---|---|---|
| Sheet header control (New Message, Back) | `.header` | body, large, semibold |
| Row's leading symbol | `.row` | body, regular, accent |
| Row's status mark (muted, waiting, not sent) | `.status` | footnote, small, secondary ink (Coral for not sent) |
| Inside a line of text | `.inline(style)` | the line's style, small |
| Disclosure chevron | `.disclosure` | footnote, semibold, tertiary |
| Empty screen's symbol | `.empty` | title1, regular, secondary ink |
| On a round plate (Send, Play, a card's ×) | `.plate(diameter:)` | 45% of the diameter, semibold |
| Button bar (fixed chrome) | literal | 19 pt, medium (`ButtonBar`) |

- Weight follows the text. Only header controls, disclosure chevrons and plates go to
  semibold; nothing goes bold except a plate glyph at 12 pt or under (a tab card's ×).
- **Rendering:** monochrome, tinted by role: accent for actions and row symbols, secondary ink
  for status, Coral for failure, Coal's ink for private. Hierarchical only for a filled circle
  button (`submit`, `dismiss`), so the circle reads lighter than its arrow. Palette only for
  `checked` sitting on a picture or an avatar (a white check on accent, as Photos does), so it
  reads on any image. Never multicolor.

### 2.3 Dots, counts and badges

- **A dot says new.** Unread is a 10 pt accent dot in the leading margin of a row
  (`MessagesDesign.unreadDot`); on a pinned avatar, 12 pt with a 2 pt paper ring at its top
  trailing corner.
- **A number only when it matters:** from two on (a row's unread count), or a count the user acts
  on (Requests 2). In the row's trailing meta, secondary ink; a capsule only in the list's count.
- **A corner mark asks for something:** a pinned avatar's lower corner carries Not sent (Coral)
  or Key changed (accent), one at a time, in that order.
- **Outside Messages, unread is the system's red** (`UnreadMark`, `UnreadDot`,
  `UnreadCountBadge`): on the entry points only (the pill's glyph, More, the pane's Messages
  segment, the start screen's shortcut), as iOS badges an app icon, while inside the list it is
  the accent dot, as in Messages. That red means unread and nothing else; failure is Coral and
  never sits on an entry point. One signal per place: where the pill's glyph shows its dot,
  nothing else on the same bar should repeat it (open: More's dot, the owner's pick).

### 2.4 Symbol effects

- `.contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))` when a symbol changes
  state in place (checked, unchecked; Send turning into Done while editing; Mute and Unmute).
- `.symbolEffect(.bounce, value: done)` once, when a step the user waited for is done (Report
  sent), with `done` changing only when Reduce Motion is off. Not on taps whose result shows
  anyway.
- `.symbolEffect(.variableColor.iterative, options: .repeating, isActive: looking && !reduceMotion)`
  only while a wait has no known end (looking for people nearby), and only while on screen.
- Under Reduce Motion the state still shows by the symbol itself. No `.pulse`, `.wiggle` or
  `.rotate` loops.

## 3. Motion tokens

Pick from the table by the kind of change. Each has a `Spring` value (for `SpringDriver` and
tests) and the same spring as an `Animation`. Never write a spring literal in a feature; if no
kind fits, add one here with a reason, and a test in `MotionKindsTests` for the rule it keeps.

| Kind | Token | Value | Why |
|---|---|---|---|
| Small state change: a highlight, an armed mark, a symbol's tint, a line under a field | `Motion.quick` | snappy 0.15 s | Answers in the next frames; too short to watch |
| Selection pill or segment moving | `Motion.selection` | spring 0.32 s, bounce 0 (`content`'s) | A tap, not a flick; the leaving word fades in `selectionLabelOut` (0.06 s), the arriving one from `selectionLabelInDelay` (0.2 s, the pill nearly its width) over `selectionLabelIn` (0.12 s) |
| A transfer's bar (`ProgressBar` with a track, no creep) | `Motion.quickSpring` for each step, `Motion.crossfadeDuration` for its end | the bar fills, then fades as the word fades in | The render server draws it; a step is a transform, never a layout. The same under Reduce Motion |
| An upload's row closing above a newer message | `Motion.contentSpring` | spring 0.32 s, bounce 0 | What is looked at stays still; a crossfade under Reduce Motion |
| A selection mark in a list (the strip's Lagoon ring, a checkmark) | `Motion.quick` + `.replace` | snappy 0.15 s | Nothing slides; the mark fades out on one and in on the other |
| Content changing size or place in a screen: a message arriving, a card folding to a line, a section opening | `Motion.content` | spring 0.32 s, bounce 0 | Nothing threw it; the length Messages already used three times |
| A new message rising from the composer | `Motion.content` + `Motion.rowRise` | 18 pt | Reads as coming from the field |
| A row leaving | `Motion.stepFadeOut`, then `Motion.content` | 0.08 s linear, then the gap closes | Its ink goes first, so the gap never shows a half-row |
| A gallery item pinned or unpinned | `Motion.stepFadeOut`, then `Motion.contentSpring` with the ink back over `Motion.suggestionFade` | 0.08 s linear out; spring; 0.12 s linear in | Its ink goes first; the pin plate shows on the tap frame; the plan is made before the fade, so a held reload never leaves a blank tile |
| A tab closing (strip tab, sidebar row, gallery card, the page on screen) | `Motion.closeScale` with the surface's spring (page cover: `Motion.surfaceLeaveSpring` + `Motion.rowRise`) | 0.9, fading (page cover fades only over the last ~28%) | One close language: the thing shrinks a little and goes; its neighbours close the gap on the same spring (strip: the closing tab's title, × and outline fade within the first ~35% of the move, so it is gone before its neighbour arrives). The page on screen leaves as an opaque card (snapshot on `Palette.surface`, `Radius.large` corners, card shadow) that shrinks to `closeScale` and drifts up `rowRise` on `surfaceLeaveSpring`, fading only over the last ~28% so two pages' text never overlap at mid-alpha |
| A countdown answer being taken (chat buttons; countdown-answer-pending) | `Motion.answerWaitPeriod` (the typing dots' 1.2 s), emoji opacity 1 to `answerWaitRest` (0.35) and back; the others to `answerWaitCalm` (0.45) over `crossfadeDuration`; refused: the edge Coral fading over 2.5 s | until the bubble shows the answer, 8 s at most | A wait with no known end (§2.4), the conversation's one waiting rhythm. Core Animation, opacity only. Reduce Motion: the emoji still at `typingDotStill` |
| A countdown answer being taken (Live Activity; countdown-answer-pending) | none of Plain's: the toggle's "on" look drawn by iOS at the tap, a date-relative `ProgressView(timerInterval:)` along the tapped capsule's foot, filling over 6 s by itself; the system's own transitions on each update | until Plain's next update | A Live Activity runs no animation between updates (docs/research/notes.md, "A countdown answer on a Live Activity"); only timer views move by themselves. Always On draws them still |
| Someone typing: the bubble's dots | `Motion.typingDotPeriod`, `typingDotStagger`, `typingDotActive`, `typingDotLift`, `typingDotRest` | one wave every 1.2 s; each dot 0.16 s after the one before, up 3 pt and to full ink over 0.56 s, at 35% between | A wait with no known end (§2.4), slow enough to read as a person writing. Core Animation, 60 fps at most, only in a window. Reduce Motion: still, at 60% (`typingDotStill`) |
| The typing bubble arriving / a message taking its place / leaving | `Motion.content` (grows from 0.6 at the avatar's corner, the history rises with it) / `Motion.content` crossfade in place, no `rowRise` / `stepFadeOut` with a fold to 0.6, then `Motion.content` | spring 0.32 s | It comes from the person's side; its message is the same thing in the same place; its ink goes first so the gap never shows a half-bubble |
| A group member's seen face moving to the newer message they read / a face arriving or leaving | `Motion.content` (a copy glides from the old place to the new over the history, the real face waits hidden under it) / `Motion.crossfadeDuration` fade in place | spring 0.32 s; 0.2 s | The person moved on, so their face travels; one that comes from off screen or goes has no path to show. Reduce Motion: the history crossfades, nothing glides |
| Reflowing many items (cards, Nearby's list) | `Motion.reflow` | snappy 0.3 s | The existing reflow |
| A part opening in place in a form | `Motion.reveal` | spring 0.36 s, bounce 0 | Field and keyboard arrive together |
| The composer's tray opening with picked items | `Motion.revealSpring` (`animate(spring:)`) | the same curve, drawn by the render server | The keyboard may come up in the same moment; a SwiftUI animation held the composer under it until both ended. The tray fades in with the move, so its places never stand over the last picture |
| "Sent" where the sending bar ran | The bar fills on `quickSpring` and fades over `crossfadeDuration`; the word fades in from the middle of that fade | about 0.25 s, then 0.2 s each | The bar would strike through the word |
| A screen rising over the page (Messages, a page from under the pane) | `Motion.surfaceArrive` | spring 0.38 s, bounce 0 | Covers the whole window: a touch longer than a sheet |
| That screen going | `Motion.surfaceLeave` | spring 0.32 s, bounce 0 | Leaving never keeps the user waiting |
| System sheets and their detents | UIKit's own | system | Never re-timed |
| Popover from a button | `Motion.popoverOpen` / `popoverClose` | 0.28 / 0.18 s | The existing pair |
| Shared element: a bubble into the viewer, a card into its tab, a row into its card | `Motion.zoomSpring` (a tap: Core Animation; a swipe's release: sampled each frame from the finger's pace) | spring 0.3 s, bounce 0.1 | The tab gallery's zoom: every zoom in Plain lands the same way |
| A swipe to dismiss that did not commit | `Motion.zoomReturn` (= `cardReturn`) | spring 0.32 s, bounce 0.12 | The finger's momentum earns the slight give |
| A finger moving something 1:1 | no token: set the values in the gesture's update, with no animation | none | Nothing runs between the finger and the thing. The release then starts its springs at the finger's pace: frame by frame where a finger catches it often (`SpringDriver`, `SwitcherSettle`), else `Motion.even(_:velocity:)` with `Motion.releaseVelocity` (the swipe back to the opener, Reader's, a chat's swipes). An animation per update (the old `Motion.tracking`) trailed the finger by 30-40 ms at an uneven pace (docs/research/tab-gallery-feel.md) |
| The start screen under a finger that pulls the search sheet down | whole and at rest from the first point (`EmptyTabView.stand`), under the paper again once the sheet is back (`cover`): one crossfade each, `Motion.startStandsFade` | 0.12 s | A finger can stop anywhere, and a blank imprint standing still looks like a screen that has not loaded. The crossfade is for the top of the mark, which shows over an open sheet on the Duo's outer screen (2026-12-25) |
| The tab strip coming back on a move up mid-page (top bar) | no token under the finger: the band's bottom set to the page's travel since the join (`TopChromeGeometry.strip(forBandBottom:reading:)`), after 8 pt up (`FixedChoices.stripRevealDragTravel`); on release the bar's snap (`Motion.toolbarSnap`) or the strip's own (`Motion.stripRelease`), pushing the page by the band's growth | none, then the snap | Motion the finger starts follows the finger; the band never runs ahead of the page under it, so no line slides under the bar; the release finishes from where it is drawn (2026-12-18) |
| The swipe up's first points on the phone bar, before the pan begins | no token: the swipe's own pose (`SwitcherPreview`, `SwitcherSwipe.pose`) set as the finger moves, from 3 pt up (`FixedChoices.barPreLiftStart`); back on `cardReturn` if it was not a swipe | none | The page answers the first movement, and the swipe takes it from the same place (2026-12-11) |
| The dip (the push of the address, taught) | a drawn offset of `framelessDip` (12 pt, half the push) toward the address's edge: 0.32 s down on a cosine, back on a critically damped spring, twice (`FramelessDip`) | 1.9 s, 0.35 s after its words | A push let go early, shown by the bar itself. Only the address moves: no neighbour, no page, no inset, no haptic. A touch puts it back in that frame, before the touch is given to anything (`BrowserRootView`). Reduce Motion: the words alone |
| The taught swipe up (§4.6) | the swipe's own transition with no finger: to `switcherHintProgress` (0.16 of the way to the card) over `switcherHintRise` (0.32 s, ease out), back on the swipe's own return | about 0.65 s in all | A finger's pace up, a missed swipe's return down |
| A pinned chat carried (the finger moves off its menu's hold) | the face up `messagesPinCarryScale` on its shadow over `Motion.quickSpring`, then 1:1 under the finger; the others make room on `Motion.cardReflow`; on let-go the same tile springs into its place (or back home) on `cardReflow` | spring 0.15 s, bounce 0.15; spring 0.3 s, bounce 0.1 | The tile itself moves from hold to place; the system drag's picture is clear, so nothing fades and no place is empty at the let-go (fix-pinned-drop-fade, 2026-12-18) |
| A press on something that answers on release | `Motion.pressScale` on `quick` | 0.97 | Feedback, not a bounce |
| A pulse on the thing the screen jumped to | `Motion.pulseScale`, out on `quick`, back on `zoomReturn` | 1.04 | Once, never a loop |
| A photo or video opened with the keyboard up: a tap on a sent one, or on a pick in the tray (`openViewer`) | §4.1's zoom, from where the tile stood as it was tapped; the keyboard slides down under it (upright; on its side and on an open Duo it still goes at once) and comes back, with the text and the cursor, once the picture is in its tile again | `zoomSpring` | The history and the tray move with the keyboard; Reduce Motion: §4.1's crossfade |
| A video that closes while it shows a frame (`VideoFlight`) | §4.1's zoom back with that frame, not the still; its controls leave with the top bar; at home it fades off the tile's own picture and Play | `zoomSpring`, then `crossfadeDuration` | The frame on screen is the one that flies; Reduce Motion: §4.1's crossfade, with the frame in it |
| The keyboard coming up where it leaves the history no room: a phone on its side with a tray (`carryOut`) | A picture of the rows rides up with the composer and goes under the header | the keyboard's own | The list drops its rows in one frame; Reduce Motion: the rows fade |
| A pick in the tray, once read | Its place widens into its picture's shape on `reveal`, the picture fading in over `crossfadeDuration` | the spring 0.36 s; 0.2 s | The shape is not known before; Reduce Motion: a crossfade |
| "Sent" or "Not sent" arriving under a message that had no line (`lineArrives`) | The chat rises by the line on `content`; under a row that is there already (the bar, "Delivered") the words change in place | the spring 0.32 s | It stepped up in one frame; Reduce Motion: there at once, nothing fades. A finger that comes down stops it where it is drawn (`freezeRowPlaces`) |
| A Plain Team report card after Send to the Team (`TeamReportCard`) | Edit and Send out and the "Sending…" capsule in over `crossfadeDuration`; the card and the rows below close up on `content` (`teamFolds`); "Sent" and its check replace "Sending…" in place | 0.2 s; the spring 0.32 s | The device card's fold, so a done card has one look; Reduce Motion: the chat crossfades it all |
| Plain Team's picture in an empty chat | in over `crossfadeDuration`, out on `stepFadeOut` as the first message comes, in place | 0.2 s; 0.08 s | Nothing moved to make it; it marks whose chat this is until the first message |
| A Plain Team device card after Share or Not Now (`TeamDeviceCardView`) | the rows and buttons out on `stepFadeOut`, then the capsule in over `crossfadeDuration`; the bubble and the rows below close up on `content` | 0.08 s, then 0.2 s; the spring 0.32 s | The card folds where it is, nothing slides; Reduce Motion: the chat crossfades it all (`Motion.crossfade`) |
| A place a Plain Team card opened (the arrival mark, `PlaceMark`, `placeMarkRow`) | the target into view on `content`, then the pulse above with `Palette.pressed` in on `quick` and fading on `content`; a target over 60% of the window wide keeps the tint and does not scale; a menu item (UIKit draws menus) takes the accent on its glyph while the menu is open | 1.04; 0.45 s rest first (`FixedChoices.helpPlaceSettle`) | Once, after the screen has settled; Reduce Motion: the tint alone (docs/decisions.md, "Plain Team's places") |
| A moment the user earned: an account made, the Passport printed, the first friend | `Motion.celebrate` | spring 0.5 s, bounce 0.15 | The one bounce no flick drives; at most one per flow |
| A change of mode: into Private and out, the switcher's Private \| Tabs too | `InkFillView` (`FixedChoices.inkPour`, `inkDrain`) over the whole window; the bars and lists under it are the new mode's at once; the clock turns as the surface passes it | in 0.66 s: the surface is at the top after 0.4 s, quick and then a clear ease, the rest is the ink clearing, over a page evenly once the window is full (`inkThins`); out 0.48 s: a hang of a frame or two, then faster and faster | Private is poured in as black ink and drains out of the window's foot. The new mode takes taps from the first frame. A second change turns the same surface round where it stands. Not ready, Reduce Motion, Low Power Mode, a hot phone: `modeChangeDuration`'s crossfade (docs/decisions.md, "Private pours in as ink") |
| The logo's fold: the launch splash, the first run, the intro's mark | `SplashFold`, one shape (`SplashFoldShape`) for the renderer and for Core Animation (`SplashFoldStrips`) | 0.36 s, bezier (0.33, 0, 0.67, 1); 0.46 s in the intro's mark | One sheet: a wide bend that travels to the crease and tightens there. The window never moves, and only the paper that hangs over the ring casts a shadow |
| The first run's opening: the icon's paper, then the dawn | `IntroSheetOpening`, `DawnOpening` | 0.62 s, faster and faster; 0.16 s later the dawn, spring 0.85 s, bounce 0 | Both come out from behind the mark, a circle and an even band round the window. The hole's shadow follows the light; the dawn's sun comes up once the picture is clearly larger than the mark. Reduce Motion: crossfades, one mark at a time |
| Into frameless mode and back | `FrameFoldView` (`FixedChoices.framelessFoldIn`, `framelessFoldBack`) | spring 0.45 s in, 0.35 s back, bounce 0 | The page is a picture in a paper frame: its four sides slide in from the window's edges under the finger, fold outward on hinges there and are gone; on the way back they fold in and slide out. They stay inside the page's margin. The page never moves. The paper is made ahead, while the bar rests, so the first push has it too. One progress drives the paper and the bars, under a finger too; on the closed Duo a picture of the column slides on it, and the page's new lines crossfade in (docs/decisions.md, "Frameless: the frame opens") |
| Frameless's slide in What's New | `FramelessDemo`: `FrameFoldView` itself, `quick` for the finger's mark, `toolbarHide` for its push | about 6 s a round, 2.2 s of it at rest | What the feature does, on a small page. Off screen, in a window that is not in front, in Low Power Mode and under Reduce Motion: the page alone, still |
| Another profile's cards in the switcher | `CardsTurn` (`Motion.paperDuration`) | 0.5 s at most | Two lists on one wheel, by the menu's order; back again turns back from where it is. The bar takes its new row in one step, with nothing fading |
| Those three with Reduce Motion, Low Power Mode or a hot phone | `Motion.modeChange` (`modeChangeDuration`) for the mode, `Motion.crossfade` for a list | 0.35 s ease in and out, a crossfade | The whole screen at once: the page area from its picture, the chrome's material, the tab lists. Another profile's cards fade alone, and the bar takes its new row in one step. A touch over Appearance's 0.3 s, since content changes too; the field opening with it rises inside it (2026-12-07) |
| Crossfading two contents in one place (a photo over an initial, a new text) | `Motion.crossfadeDuration` or `suggestionFade` | 0.2 s / 0.12 s linear | Opacities add to one; nothing dims to empty |
| Reduce Motion, any move | `Motion.animate(_:crossfading:)`, SwiftUI `Motion.orCrossfade(_:)` | 0.2 s crossfade | One fallback everywhere |

`IntroMotion` keeps its own choreography (the dawn, the steps); a headline that changes in place
(the default page, the account page) crossfades with its next words in the same room; its `crossfade` is the same 0.2 s
crossfade and should point at `Motion.crossfadeAnimation`.

## 4. Transition patterns

### 4.1 Matched geometry (zoom)

For a thing that becomes its full view: a photo bubble into the viewer, a post card into its tab
(and back), a row into its card.

1. Lay out the destination at its final frame before the first frame. Hide it.
2. Fly a snapshot or the already-decoded image from the source's frame to the destination's on
   `Motion.zoomSpring` (a Core Animation spring, so it moves on the frame after the tap). Corner
   radius animates from the source's to the destination's on the same spring.
3. Hide the source while the flight owns it (alpha 0), so it is never in two places.
4. The backdrop fades in over the first 60% of the travel. The source's chrome leaves on
   `galleryChromeLeave` (gone in ~80 ms) and the destination's arrives on `galleryChromeArrive`
   (0.12 s later), so two sets of controls never show at once.
   On the way back from a tap the backdrop leaves on its own token, `Motion.galleryBackdropLeave`,
   over the last part of the travel. Set inside the zoom's spring it would fade over the whole way,
   and a half-faded blur shows the page as a second copy beside the moving card (2026-12-23).
5. At rest, swap the snapshot for the live view in the same frame. A sharper image crossfades in
   over `suggestionFade` only if it differs.
6. Back is the same motion reversed. If the source is gone (scrolled away, deleted), the view
   fades and shrinks to 0.9 about its center on `surfaceLeave`.
   The tab switcher opened over something that covers the page (Messages filling the window:
   the side pane at Full Width, or the surface beside the Duo's vertical bar) has no page on
   screen to zoom from: it fades in over it on `Motion.quick` while the bar leaves on
   `galleryChromeLeave`, and leaving without a choice fades it out the same way to what it
   covered, the bar arriving on `galleryChromeArrive`. A card picked still zooms into its page,
   the chat stepping back on the divider's spring underneath (design lead, 2026-12-18).
   A side pane beside the page leaves past its edge with the zoom, and comes back with it: one
   progress from a finger, `Motion.galleryZoomSpring` from a tap, turned around with it. The
   moving page goes under the pane. Reduce Motion: the pane fades in place (2026-12-22).
   A card with no picture zooms with its own face (icon, title, host on paper), never as an empty
   sheet. Over a page that was asleep the face stays until the page has drawn, then fades on
   `Motion.quick` (2026-12-23).
7. Swipe down to dismiss: the view follows the finger 1:1, shrinking to at most 0.8 and fading
   the backdrop with distance. Release past 28% of the height or faster than 500 pt/s down
   commits, flying back into the source with the release velocity (`Motion.zoom`); else
   `zoomReturn`. No haptic: the motion says it.

### 4.2 Crossfade or slide

- **Slide** when the thing has a place it comes from: a screen from the edge that opened it, a
  message from the composer, a row from its neighbours. The direction names where it came from.
- **Crossfade** when the content changes but the place does not: a photo over an initial, a new
  status line, two steps of a form, a mode change. Fade out first (`stepFadeOut`), then in, so
  two texts never show at once.
- **A thing that stays on screen and moves never fades.** Moving and fading together is for
  arriving and leaving only: a part revealed in place (height and opacity, `Motion.reveal`), a
  message rising in, a view going back to a source that is gone.
- **Scale** only for growth from a source (a popover from its button, a zoom) and the press. No
  zoom-in entrances from nowhere.

**On is a circle** (`OnCircle`): how a round icon button that toggles in place turns on: the
search field's microphone and Browse for Me, the bars' Messages, the face at the end of a chat's
reactions row. Tiles, pickers, list rows and check marks keep their own form. Turning on or off
(`optionTurn`, 0.35 s, no bounce) is one circle growing out of the glyph from the finger, or
shrinking back to that point: inside it the glyph is filled and in the accent, outside it the outline
is untouched. At rest it is a 40 pt disc in a 44 pt target. The glyph's ink is about half the disc
across. Messages in a bar takes its whole 44 pt target, and its two wide bubbles shrink to 0.8 with
the circle, to the width of Tabs beside them. Reduce Motion:
the two looks fade. Its haptic is in §4.5.

**The search field's options** (`FieldOptions`: Copy, the microphone, Browse for Me, Clear) turn on
as that circle, and both keep their places. "Ask Browse for Me" takes the old words' turn in the same time: they fade out, then it fades in. Buttons that come and go do it in
order: what leaves fades and shrinks to `closeScale` (`stepFadeOut`, 0.08 s), what stays slides to
its place (`quickSpring`, no bounce), what is new fades in where it belongs (`suggestionFade`,
0.12 s); a listening microphone turns off before it leaves. A change in the middle of another goes
on from what is on screen. Reduce Motion: fades only. The disc is 40 pt at the default text size, 36 in the 44 pt field of a top bar (34
at the smallest), always 4 pt or more inside the field's edge, and the glyphs are 0.41 of it.

**Opening the field, what takes another's place comes once it is gone** (`SearchSheetGeometry`): the
site's name fades out and then the address fades in, and under a top bar the bar's buttons fade out
and then Cancel fades in. Its border runs from the finger to both ends in 0.58 s, its own time
(`FocusRim`, `Motion.fieldBorder`). Closing runs the bar and Cancel backwards, the border fades and is
gone after about 130 ms, and the site's name is back at once. The glass is never scaled: its ends are round at
every step.

### 4.3 Interruptions

- Every move starts from what is on screen (`.beginFromCurrentState`, `SpringDriver`, SwiftUI's
  additive springs). A second tap retargets; it never queues and never snaps.
- A gesture can catch a flight: frame-by-frame moves run on `SpringDriver`, so a finger takes
  them where they are drawn.
- A reverse mid-flight keeps the velocity it had (`UIView.animate(_:changes:)` with a SwiftUI
  spring, or `SpringDriver`), never restarts from rest.
- Completion handlers check state before acting: a finished close never undoes a newer open.
- A completion that does required work on a SwiftUI-bridged animation is `Motion.ensured(<spring>)`:
  the bridge has lost completions (docs/decisions.md, "Bridged completions"). Cosmetic ones are
  marked `// cosmetic completion: <reason>`; `scripts/lib/bridged_completion_lint.py` checks both.

### 4.4 Reduce Motion

- UIKit: `Motion.animate(_:crossfading:changes:)` with the container whose contents move.
  `SpringDriver` moves: `Motion.crossfade(_:changes:)`.
- SwiftUI: `Motion.orCrossfade(_:)` only swaps the curve; an ease still moves what changes
  place. So under Reduce Motion the view also stops moving: positions and sizes take their end
  at once (no offset, scale or frame change inside the animation) and transitions become
  `.opacity`; only opacity rides `Motion.crossfadeAnimation`. Read
  `@Environment(\.accessibilityReduceMotion)` to choose.
- A zoom becomes a 0.2 s crossfade between source and destination; nothing scales.
- What the finger moves still moves with it: the bar's collapse as the page scrolls (the pill's
  place, width and the host's crossover) tracks the finger frame by frame, as the page under it
  does; motion the user drives is not motion shown to them. What runs after the finger lifts (the
  snap, the hide, the reveal) crossfades. docs/decisions.md, "The bar's collapse follows the
  finger".
- Symbol effects off. Loops stop and show their resting state.
- Haptics that report something stay, timed with the crossfade: `success`, `failed`, `close`,
  `nothingThere`, `threshold`, a celebration's outcome. They carry the meaning the motion no
  longer shows.
- Haptics scored to a motion go with the motion. The splash's rise, fold and dive taps are the
  motion's own felt figure, frame by frame (Plain's haptic music, not UI feedback). With no fold
  and no dive there is nothing for them to describe, and a figure felt with nothing seen is
  decoration (§4.5). Someone who turned on Reduce Motion asked for less movement, felt or seen.
  Rule of thumb: if the haptic would still make sense with the screen off, it stays.

### 4.5 Haptics pairing

The rules are `docs/ui-reference.md`, "Haptics". For motion, in short:

| Moment | Haptic |
|---|---|
| A gesture crosses its commit line, and back | `threshold`, then `selection` back (`ThresholdLatch`) |
| A tap whose result is on screen (send, open, back, a sheet) | none |
| A result that is invisible or ends a wait (copied, sent from the share sheet, a report sent, a friend added) | `success`, when it shows |
| Something the user waited for failed | `failed`, with its one line |
| Something went away (a conversation deleted, a tab closed) | `close` |
| Nothing to do (Return refused, a swipe with nowhere to go) | `nothingThere` |
| A held item dragged among others (tab gallery cards, pinned chats) | the system's lift; `selection` per new place; `drop` on landing in a new place, none back home |
| A celebration | the outcome's haptic (`success`; a stamp pressed in is a `tap`), once, on the frame it lands |
| The notice's sticker put on | its own two taps, as its first edge touches and as its last corner sticks (`NoticeStickerHaptics`) |
| The notice's sticker ages, comes off and falls | nothing: nobody did it |
| A round button turned on or off by a tap (`OnCircle`) | `tap` on, `selection` off, as the circle's edge passes the glyph's (`Motion.optionTurnFelt`, 0.09 s) |
| The start screen going into the paper, and coming back | one soft tap as the shortcuts' color goes; one light tap as it breaks through (`HapticFigure` "startIn", "startOut"). None when a finger pulls the sheet. A new tab made of paper: soft as the mark comes up, light as the shortcuts do ("startMade"), none as it goes under the sheet |
| System controls (menus, swipe actions, pickers, toggles) | theirs; never a second |
| Private's ink, in | a soft low tap as it starts to rise, a lighter one as it settles at the top (`InkHaptics`) |
| Private's ink, out | the lighter tap as it lets go of the top, the soft one as the last of it runs out |
| The frame opens, into frameless mode | a full tap as the first side lets go, a crisp one as the last side clears the screen (`FrameFold.figure`) |
| The frame closes | one full tap as the sides lie flat |
| Another profile's cards turn in | `selection`, once, as the turn passes its middle |

Never decorative: no haptic for a crossfade, a scroll, a symbol effect or a list insert.

### 4.6 The taught swipe up (the named exception to principle 2)

The phone bar's swipe up has no button beside it any more (owner, 2026-12-11; docs/state-rules.md,
"The phone bar"), and a friend shown the bar "had no idea swiping the bar would open the tab
switcher". So the first times there is somewhere to switch to, Plain shows the gesture's own first
points once: the page starts toward its card, 0.16 of the way (`switcherHintProgress`, about 56 pt
of finger on an iPhone 17), the bar fading with it as under a finger, and settles back as a swipe
let go early does (`SwitcherHint`). It is the swipe's own transition with no finger
(`TabSwipe.playHint` drives `trackGallery` and `releaseGallery`), so the switcher is built behind
the page and its ground and the cards' edges show as the page lifts: what the lift leads to is
on screen (lead, 2026-12-11: a bare gap teaches nothing). It stays well short of the commit line
(0.3), so it never arms and never plays the threshold haptic. Form and motion only, never words.

- **Cap:** at most `FixedChoices.switcherHintMaxShows` (3) times in all, once per launch, and never
  again once a swipe up has opened the switcher (`SwitcherHintRecord`).
- **When (lead, 2026-12-11: never at a moment the person did not choose):** only right after the
  person's own act, every way they make another tab in this launch: Open in Background, Open in
  New Tab, New Tab (the sheet, the hold menu, the keyboard, the swipe past the last tab) and a link
  their tap opens in a new tab (`target=_blank`). Tabs restored at launch, synced or opened by a
  page by itself never arm it. Its one moment is `switcherHintSettle` (0.3 s) after the act is
  over. A tab put behind: once the act's menu has gone (`switcherHintWindow`, 1.5 s, for it to
  go). A tab brought to the front: once that tab's first page has loaded, however long the load
  takes (a slow network must not cost the lesson; the quiet-screen check protects the person), and
  once a New Tab's sheet has finished closing into the pill (its spring's last frames can run past
  a fast load; the bar's gestures wait for them too, within `switcherHintWindow`); a failed load
  skips it. The arming lasts through a New Tab's field,
  typing and go, and the touches of the act (typing, a suggestion, a favourite) never skip it.
  Leaving that tab, closing it or opening the switcher first skips it. It starts then only
  on a quiet screen (`SwitcherHintMoment`): no finger anywhere on the screen, no scroll or glide,
  no sheet, menu, keyboard or switcher, the bar expanded and still, the page loaded. Otherwise it
  skips, and never waits to start later: the next tab the person opens is the next try. A touch
  between the act and the moment skips it. The act's toast stays on screen over it.
- **Never costs a touch:** a touch while it plays lands the page at rest, takes the switcher away
  and brings the bar back whole in that frame, before UIKit picks the touch's view
  (`BrowserRootView`, `TabSwipe.yieldHint`). The touch is the page's as if nothing had played: a
  hold on a link opens the link's menu, from the motion's first frame to its last.
- **Never:** under Reduce Motion or VoiceOver; in UI tests and perf runs unless `-PlainSwitcherHint`.
- Signposts: `tab.switcherHint` (the run), `tab.switcherHintSkip` (why one did not run); the
  switcher's own `gallery.show` and `gallery.showFirstFrame` (source `hint`) measure the hitch of
  building it behind the page.

### 4.7 The lost page (the error page's game)

The one place a display link drives motion for as long as someone plays: 120 Hz is asked for only while the
plane is in the air, and at rest nothing is drawn. The sentence leaves with the ground (gone after 120 pt) and
fades back in over 0.2 s, there as the 0.4 s rest after a loss ends (a button blends its old title into the new
one by itself: that is over before it shows). Nothing lies between the flight's rule and the picture: a
kick shows in the next frame, and the plane takes off by the same rule from where it lies. Under Reduce Motion the
sentence fades instead of moving, nothing moves until Play Instead, and the hill stands still.

## 5. Performance

Motion is checked at the end of each release batch (Animation Hitches trace, 120 Hz on the Duo).
Design so it passes:

1. **Transform and opacity only.** Lay out the final state once, before the first frame, then
   animate `transform` and `alpha`. A height change is one layout pass inside the animation
   block, never a layout per frame.
2. **No offscreen rendering while scrolling or flying.** No `mask` layers, no shadows without a
   `shadowPath`, no `shouldRasterize` on moving content, no blur on cells. Round with the layer's
   own `cornerRadius` and `cornerCurve = .continuous`.
3. **Decode before the move.** Images are decoded and sized off the main thread
   (`byPreparingThumbnail`, `prepareForDisplay`) before the flight starts. Snapshots use
   `snapshotView(afterScreenUpdates: false)`.
4. **Core Animation for taps, `SpringDriver` for fingers.** A tap's move runs in the render server
   from its commit. A frame-by-frame driver asks for `CAFrameRateRange(80, 120, 120)`.
   Where UIKit steps the spring itself (`Motion.animate(_:)`), anything that crosses the screen
   takes `Motion.even(<spring>)`: a plain `Animation.spring` moves in uneven steps on a 120 Hz
   phone, the same curve as an interpolating spring does not (iPhone 14 Pro, 2026-12-21;
   docs/perf-log.md, "Motion audit").
   A move a finger may also hold (the search sheet) has both: `SpringDriver` keeps the clock and
   `RenderedMotion` plays the same spring in the render server, which the keyboard's
   start, several frames of held main thread, cannot stop.
5. **The first frame is the tap's.** The work in the tap's turn fits one 120 Hz frame (8 ms);
   anything heavier starts after the first frame.
6. **Loops only on screen.** A repeating effect stops when its view leaves the window or the
   wait ends. At rest nothing asks for frames. What moves for minutes (a countdown's ring) runs
   at a clock's rate, `CAFrameRateRange(8, 15, 0)`: nobody can see it move, and the screen may
   rest (heat, battery).
7. **Signpost every user-visible transition**: an interval from the input to rest
   (`Signposts.signposter.beginInterval` / `endInterval` in the completion), an event for an
   instant change. Name it in the screen's signpost file and its state-rules row.

## 6. Audit (2026-12-07, `messages` at 9a75697d)

From the code and the phone captures (`final-batch/run1-phone/17`, 2026-12-06). Each line is a
fix for the lane that owns the file; the lead routes them.

**Status (2026-12-07, glyph-sweep):** fixed in code no lane owns: Block and Unblock
(`nosign`, `person.crop.circle.badge.checkmark`) in the safety menus, the Blocked list and the
Passport's Blocked row; the closed account's screen (a crossed-out person, not the hand); Open
Blocked Pages (`shield.slash`); X's mark (`quote.bubble`); the message menu's Open; the email
step's Submit; the page sheet's chevron; Report's "not picked" and its chevron; the card's Play
as a plate; the conversation's, the key change's, the print's and the notifications card's
springs; Reduce Motion in the Blocked list, Report and People Nearby (a crossfade, nothing slides); Accept's
`success`, which now plays when the engine settles the row (`KeyChangeAccepts`). Items in files
that add-friends-ux, media-send, share-grid, messages-entry and profile-photo are rewriting went
to the lead per lane. Jump to Latest keeps its 15 pt glyph and 13 pt count: it is fixed chrome (a
44 pt glass control), like the button bar.

### 6.1 One symbol meaning two things

| Symbol | Meanings | Fix |
|---|---|---|
| `hand.raised` | Private browsing (shell, 15 places); Block (`MessagesSafety.swift:67`, `SafetyViews.swift:27,31,209`, `PassportEntries.swift:36`, `PassportView.swift:799`) | Block → `Glyph.block` (`nosign`) |
| `hand.raised.slash` | Leave Private (`BrowserViewController+Gallery.swift:813`, `+Tabs.swift:127`); Open Blocked Pages (`+Tab.swift:1064`); Unblock (`MessagesSafety.swift:60`) | Unblock → `Glyph.unblock`. Open Blocked Pages needs its own (shell; `shield.slash`) |
| `text.bubble` | Site Comments; the X platform mark (`FramedPost.swift:151`) | X → `quote.bubble` |
| `checkmark.circle.fill` vs `checkmark.seal.fill` | fine: checked vs verified; keep them apart | — |

### 6.2 Two symbols for one thing

| Meaning | Symbols | Fix |
|---|---|---|
| Block | `hand.raised` (Messages, Passport); `nosign` (`SiteCommentRow.swift:225`) | `Glyph.block` everywhere |
| Requests | `person.crop.circle.badge.questionmark` (list, `ConversationListViewController.swift:282`); `tray` (Passport, `PassportView.swift`) | `Glyph.requests` in both |
| Open in a tab | `arrow.up.forward.app` (History, Archive, Reading List, Favorites); `arrow.up.forward.square` (message menu, `ConversationViewController.swift:789`) | `Glyph.open` |
| Group | `person.2.fill` (avatar); `person.3` (New Group, `MessagesSheets.swift:451`) | `Glyph.group` |
| Go on from a field | `arrow.right.circle.fill` (`PassportSignInForm.swift:470`, does not mirror); `arrow.forward.circle.fill` (`PassportView.swift:625`) | `Glyph.submit` |
| Send | ink plate with `arrow.up` (Messages composer); accent `arrow.up.circle.fill` (`SiteCommentsComposer.swift:95`) | Kept (design call, 2026-12-07): one shape, an up arrow in a circle; the color says where it goes, ink for a private message (the bubble it becomes), accent for a public post. Only the arrow's weight should match when Site Comments' composer is next touched |
| Not picked | `circle` (New Message, New Group); `plus.circle` (`ReportView.swift:317`) | `Glyph.unchecked` |
| Disclosure | `chevron.forward` (Messages, Passport); `chevron.right` (`PageSheet.swift:491`, does not mirror) | `Glyph.disclosure` |

### 6.3 Mixed sizes and weights

- Disclosure chevrons: footnote small regular (`ConversationListViewController.swift:790`) vs
  footnote semibold tertiary (`PassportView.swift:232`). → `.disclosure`.
- Fixed point sizes beside text, which do not grow with Dynamic Type: the pinned avatar's marks
  19 pt and 11 pt (`ConversationListViewController.swift:959,963`: two sizes in one slot), the
  reply swipe's 22 pt (`ChatMessageCell.swift:267`), Jump to Latest's 15 pt
  (`ConversationViewController.swift:1188`), the Passport tile's 28 pt (`PassportView.swift:688`).
  → the marks one size, scaled to the avatar (`.plate(diameter:)` of the mark's plate); the
  others `.inline`/`.row`.
- Plates: Send 15 bold on 30 (`ChatComposerView.swift:85`), Play 17 semibold on 44
  (`MessageCardView.swift:148`), the group avatar 36% (`ChatMessageCell.swift:65`). →
  `.plate(diameter:)` (45%, semibold).
- `dismiss` (×) draws full ink in the composer and the notifications line, heavier than the
  content it closes. → secondary ink, hierarchical.

### 6.4 Motion written as literals

| Where | Now | Token |
|---|---|---|
| `ConversationViewController.swift:367`, `ChatKeyChangeCell.swift:277` | spring 0.32, bounce 0 | `Motion.content` |
| `ConversationViewController.swift:402-404` | 18 pt, spring 0.32, bounce 0.05 | `Motion.rowRise`, `Motion.content` (no bounce: nothing threw it) |
| `ConversationViewController.swift:1038` (swipe release) | spring 0.32, bounce 0.1 | `Motion.zoomReturn` |
| `BrowserViewController+Messages.swift:267, 289` | 0.38 / 0.32, bounce 0 | `surfaceArrive` / `surfaceLeave` |
| `ChatMessageCell.swift:419-422` (flash) | `UIView.animate` 0.18 then 0.3, ease | `pulseScale` on `quick`, back on `zoomReturn` |
| `MessagesSheets.swift:448, 490` | crossfade or snappy 0.25 | `Motion.orCrossfade(Motion.reflow)` |
| `MessagesSheets.swift:794` | snappy 0.2 | `Motion.quick` |
| `SafetyViews.swift:46`, `ReportView.swift:74`, `NearbySection.swift:46-48` (removed 2026-12-08) | `reduceMotion ? .easeInOut(0.2) : …` (rows still slide under Reduce Motion) | `Motion.crossfadeAnimation` with `.opacity` transitions (§4.4) |
| `PassportSignUpView.swift:182, 332` (print, stamp) | spring `passportPrintRise`/0.1, 0.32/0.12 | `Motion.celebrate` for the landing |
| `PassportNotificationsCard.swift:65` | spring 0.5, bounce 0.22 | `Motion.celebrate` (imitates a banner; 0.22 wobbles) |
| `SiteCommentRow.swift:254` (press) | easeOut 0.15 | `pressScale` on `quick` |
| `IntroModel.swift:351` | `.easeInOut(0.2)` | `= Motion.crossfadeAnimation` |

### 6.5 Haptics to check

- `ChatKeyChangeCell.swift:410`: `success` on Accept, before the result. The card folding shows
  it; play `success` only when the engine confirms (the result is a wait), else nothing.
- Everything else in Messages follows the rules (failed with its line, close on delete,
  nothingThere on refusals, success on copy and report).

## 7. Review checklist (for each lane's captures and strips)

- Every symbol is the `Glyph` for its meaning; new meanings added to `Glyph` first.
- Glyph sizes follow text; plates 45%; no bold except small plates.
- Each state change has a motion from §3 and a Reduce Motion form; no literals.
- Slides come from somewhere; crossfades keep their place; nothing both.
- Shared elements: source hidden in flight, chrome after 90%, reversible, catchable.
- Haptics: one per outcome, none on visible taps, none decorative.
- 30 fps strips show no pop, no blank frame, no two sets of controls at once.
- Transform and opacity only; images decoded before; a signpost per transition.
