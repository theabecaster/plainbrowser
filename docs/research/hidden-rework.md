# Hidden messages, reworked: one rule, a reveal that stays put (2026-12-09, hidden-rework lane)

Owner, 2026-12-09 night, from his phone: "the hidden to show animation needs to be reviewed, seems
weird; also that whole feature needs to be reviewed too: I got a weird scroll up trying to see
it; needs to feel more intuitive; I'm not sure when things hide again or when all of them unhide."

## 1. What was wrong (measured on dev a68094b2)

Method: `-PlainHiddenTrace` (Debug, isolated runs) records every frame of a cover's motion from
the presentation layers: the history's offset, where the tapped message and the row under the
eye are drawn, the cover's frame and opacity. Strips at 12% speed (`-PlainHiddenWalk reveal`).
Numbers and strips: `build/hidden-rework-proof/before/`.

- **The scroll up.** At the end of the history (within 60 pt), a change kept the newest message
  pinned, so a cover opening above it grew upward: tapping a cover at y 151 moved the offset 0 to
  129 pt and the tapped message's top from 151 to 22. Everything slid up under the finger.
- **The weird reveal.** Three stages, ~700 ms before the message could be read: the glyph faded
  (150 ms), a blank bubble-colored cover grew to the message's size (~570 ms, the message at
  alpha 0 under it), then the cover faded off (~120 ms). The footer, time and picture jumped to
  their new places on frame 0 (strip `before/strips/17-reveal-one.png`, frames 9 to 11: a blank
  shape, then the photo). The move ran through the SwiftUI-animation bridge, which UIKit
  steps on the main thread (60 Hz on a 120 Hz phone).
- **Show All** ran the history to its end (offset 0 to 1337 pt over 750 ms, after a 128 ms
  stall while every opened row was laid out): the message the user was on left the screen.
- **Hide Again** had no motion at all: offset 1337 to 0 in one frame, every cover up at once.
- **The rules** (`before/current-rules.txt`): a tap showed one message; showing all was only in
  a cover's long-press menu; a shown message looked like any other; only the header's "Hide
  Again" said more taps would show without Face ID; "until you leave" was written only in that
  menu. Hiding the one message you had shown left the chat open, so the next tap skipped Face ID.

## 2. The model a first-time user gets

**Covered things stay covered. Tap one to see it. Everything you saw covers again when you leave
the chat.**

- **What shows: what you ask for.** A tap on a cover shows that message. "Show All", in the
  header while the chat is covered, shows them all (a cover's menu keeps Show All too). The first
  show while the chat is covered asks for Face ID (Touch ID, the passcode); while anything hidden
  shows, nothing asks; once nothing hidden shows, the next show asks again.
- **When it covers again: when you leave.** Back, another chat, closing Messages, going to the
  Home Screen or another app, locking the phone. Or at once with the header's "Hide Again". Never
  on a timer, never on scroll. On the Duo each window is its own look: leaving one window covers
  that window's chat.
- **The state at a glance.** The header's one trailing word is the state's way out: "Show All"
  while something is covered and nothing hidden shows; "Hide Again" while anything hidden shows.
  The covers themselves are the rest of the state. No footer, no tip, no badge on shown messages.

Why: the old rule was right in its parts and wrong in what it showed. Show All lived only in a
long press, so "all of them unhide" was something the owner never saw how to do; after one tap
the visit was silently open (more taps showed without Face ID) and nothing said when it would
close. Two words in one place answer both questions with the control itself.

| Question | Decision | Why |
|---|---|---|
| A tap on a cover | Shows that one, in place | Pointing at one thing asks for that thing; someone may be looking. Show All is in the header while the chat is covered, and in every cover's menu |
| A deliberate "show all" | The header's Show All (and a cover's menu, as before) | It was only in a long press: the owner never found how "all of them unhide" |
| Face ID | Once each time the chat goes from covered to open: the first show while nothing hidden shows. Open, nothing asks. An answer that opens nothing (the message went during the ask) leaves the chat covered. Unhide and Hide Media off always ask (they last, on every device). A device with no passcode at all shows on a tap; any other reason Face ID is unavailable asks anyway and keeps the covers when it fails | One ask per look; a chat with nothing showing is covered, so it never stays silently open. While it is open, Hide Again in the header says so |
| Cancel or failure | The cover stays; a failure buzzes (`failed`). Nothing is said: the cover still there is the answer | No message for an outcome the screen already shows |
| When it covers again | Leaving the chat, the app going to the background, the lock, Hide Again. Also when nothing hidden is left showing | The moment to cover is when the person stops looking, not a clock |
| Scroll | Nothing changes: a shown message stays shown off screen and back | Scrolling is reading, not leaving |
| New hidden messages while open | Arrive covered; a tap shows them with no ask | Never show what nobody has looked at yet; the ask is already answered |
| Your own photo sent in a Hide Media chat | Stays shown here (you just chose it); Hide Again covers it with the rest. It opens nothing else: the next tap on a cover still asks | Sending is not proof of the owner |
| The app switcher | A plain cover over the window while anything may show (as before), the window's only VoiceOver element while it is up | Its snapshot never shows a shown hidden message |
| Screenshots, screen recording | Nothing changes | The user took them; Plain cannot stop a screenshot, and covering while recording would hide the user's own chat from a share they started |
| Reduce Motion | Show: one crossfade of the history; Hide: covers in one frame, and a crossfade still drawing the picture from before stops at once; nothing slides | ui-motion §1.5; no frame of a shown message outlives its cover |
| VoiceOver | A cover says who and when, never what; after a double tap VoiceOver stays where the user acted and reads it anew. Section 5 | The same words as the screen |
| Large text | The cover grows with the text size (one body line high); the header's word caps at accessibility Medium as the header's other controls | Fits the header at AX3 |

No new setting. One constant keeps the owner's choice cheap: `FixedChoices.messagesHiddenTapShowsAll`.

## 3. The motion

- **One move, the row's.** Show, Show All, Hide and Hide Again are one `Motion.contentSpring`
  (0.32 s, no bounce) run as a Core Animation spring, so the render server draws every frame at
  the screen's rate; the old path went through UIKit's stepping of a SwiftUI animation, measured
  at 60 Hz on a 120 Hz phone (docs/research/tab-gallery-feel.md).
- **The message acted on keeps its top.** What is below makes room; one that opens past the bottom
  rises just enough to show whole, never past the top. From the header, the history keeps its
  place as for any change.
- **Show: the message shows through the opening cover.** The cover opens from its own size to the
  message's outline with the row, and the message's parts are cut to that outline as it opens, so
  nothing shows outside it and nothing of two sizes crossfades. The cover's tint lifts off in
  `Motion.suggestionFade` from the first frame. Reactions and earlier versions, outside the
  outline, come in the same fade once the outline has reached them (after the spring's 0.32 s,
  not at the end of its settling tail). A photo's caption opens with the outline as a bubble;
  its words fade in once the spring has carried every edge of the outline past them
  (`Motion.time(of:toReach:)`), so no letter shows cut by the moving edge. That wait is counted
  in the label's layer time (a Core Animation `beginTime`), the spring's own clock: a
  `UIView.animate` delay passes in wall time, so frame strips slowed with `-PlainAnimationSpeed`
  showed the words cut while the phone at full speed did not (`HiddenRevealCaptionTests` samples
  the drawn frames at a tenth of the speed). The name, picture, footer, time and faces ride with
  the row from where they stood. The message is laid out at its new size before the move, so a
  photo never grows from a corner. Rows that come on screen or leave it in the move slide with
  the rest instead of fading where they stand. The history takes its new scroll place before the
  move's one layout pass: laid out at the old place first, a row on screen at the new one lost
  its cell on the way and a second cell slid in for it, so Hide Again at the end of the Duo's
  inner pane drew a message twice (its strip, 2026-12-10; `hideAgainDrawsEachMovingRowOnce`).
- **Hide: the same move reversed.** The cover is opaque at the message's size from the first frame
  (a fade would leave readable frames), its glyph comes in as it closes to its own size.
- **Interruptible.** Every spring starts from what is drawn; each move ends only its own rows, so a
  second tap mid-flight is never cut short by the first's end.
- **The header's word.** Show All and Hide Again change in place: the old word fades out
  (`Motion.stepFadeOut`), the button takes its new width while nothing shows, the new word fades
  in (`Motion.suggestionFade`), so two words never show at once (ui-motion §4.2). The word
  appearing or going is `Motion.quick`'s curve as a Core Animation spring.
- **Signposts:** `messages.hidden.revealMove`, `messages.hidden.coverMove` (layout to rest).

## 4. Owner questions

1. **A tap on a cover: show just that one, or everything hidden in the chat?** Answered (owner,
   2026-12-10): only the one tapped. Show All is in the header and a cover's menu.
   `FixedChoices.messagesHiddenTapShowsAll` is false.
2. **New hidden messages while the chat is open: arrive covered, or shown?** Answered (owner,
   2026-12-10): covered, even while others are shown; a tap shows them without asking.
   Face ID (owner, 2026-12-10, his own answer): the unlock lasts "Until I leave the chat": one
   Face ID per visit, later taps in that visit show at once; everything covers again on leaving.
   Built so, and Hide Again or hiding the last shown message also ends the visit, so the next
   show asks: a cover put back by hand stays shut. The owner accepted that early end
   (2026-12-10).
3. **Say "until you leave" anywhere while the chat is open: no (recommended), or under the header
   word?** Built: no line under the header; a cover's menu says it on Show All ("Until you
   leave"), and VoiceOver reads it with that action. The covers coming back on leaving, and Hide
   Again, are the answer. The design review asked for the words; docs/ui-reference.md
   ("No explanatory footers") says no hints.

## 5. What VoiceOver hears

Checked by `HiddenVoiceOverTests` (package: labels, hints, traits, custom actions, and what is
posted after each double tap) and `HiddenMessagesTests.testVoiceOverHearsEachState` (the app:
labels, element types and order). Names are Ivy's chat on the made-up data.

- **Order.** Back, the chat's name, the header's word, then the history top to bottom. While a modal card shows over the conversation (the quick reactions, the reactions' card), it is the only element; its escape gesture closes it and the order above is back (reaction-who, 2026-12-16).
- **A covered message.** "Hidden message, Ivy Tran, <time>" and its footer and who has seen it, if
  any; a button; hint "Double-tap to show." No words, caption, file name, link or picture of it.
  Actions: "Show All, Until you leave"; on a text marked hidden, "Unhide, On all your devices";
  "Retry" on a failed send. Nothing that opens or loads it.
- **Double tap on a cover.** The visit's first show asks (Face ID or the passcode). Then VoiceOver
  stays on that row, which now reads the message: "Ivy Tran, Send me the group shot?, <time>"; a
  layout change is posted to it. The header's word is now "Hide Again", not announced: the user
  is on the message. A cancelled or failed ask leaves the cover as it was (a failure buzzes).
- **A shown message.** Who, then what it holds, then when, as any message; its actions are the
  message's own, with "Unhide, On all your devices" on a text marked hidden.
- **Show All** (the header's word, double tap). VoiceOver stays on the word, which is read again
  as "Hide Again, button"; every message reads in full. From a cover's actions instead, VoiceOver
  stays on that row, which reads its message.
- **Hide Again** (double tap). VoiceOver stays on the word, read again as "Show All, button";
  every hidden message reads "Hidden message, …" again.
- **Hide** (a shown message's action). That row is read again: "Hidden message, …".
- **The app switcher.** The curtain is the window's only element and says nothing.

## 6. Frame rate

Nothing in the motion counts frames or waits on a timer; every part is timed by Core Animation,
so on a 120 Hz screen it is drawn at 120 Hz.

- The move (Show, Show All, Hide, Hide Again: rows, cover, the outline the message shows
  through, the parts that ride with the row) is one `UIView.animate(springDuration:bounce:)`,
  which the render server draws at the screen's rate.
- The cover's tint, the parts that wait, and the header's word are `UIView.animate` fades with
  fixed durations. The word's appearing and going ran on UIKit's stepping of a SwiftUI
  animation (60 Hz on a 120 Hz phone); it is a Core Animation spring now, same curve.
- Reduce Motion: one `UIView.transition` crossfade (0.2 s), or nothing at all for a Hide.
- `CADisableMinimumFrameDurationOnPhone` is set (Plain/Info.plist). The one display link is
  `HiddenTrace`, Debug only, which samples and times by timestamps.
- Not proven: the simulator draws at 60 Hz. The device check is in
  build/hidden-rework-proof/HANDOFF.md ("120 Hz check"), with `HiddenMessagesFeelTests`.
