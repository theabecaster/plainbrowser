# Site Comments: the design

Status: designed, 2026-12-04 (branch `comments-design`, on `messages`). A Debug-only prototype
in Plain's own components, on fake data. The spec is `site-comments.md` (section 8 carries the
exact sizes, colors and motion this design settled); this file says how to see the design, what
it chose and where every capture is.

## See it

Plain Dev (a Debug build), with a launch argument. Nothing of it is compiled into Release.

| Argument | Shows |
|---|---|
| `-PlainDesign comments` | The list of states. Three fingers held anywhere bring it back. Every page's page sheet has the "Site Comments" row, which opens the loaded thread |
| `-PlainDesign comments:<state>` | That state at launch |
| `-PlainDesign card` | The comment card as a Messages chat shows it |
| `-PlainDesign row` | Only the page sheet's row |
| `-PlainDesignHost <host>` | The host the row and the sheet name (default: the page's) |
| `-PlainDesignPlay <motion>` | Runs one motion on the open thread (`-PlainDesignPlayAfter <s>`): `like`, `like-own`, `expand`, `collapse`, `post`, `reply`, `delete`, `delete-parent`, `off`, `report` |

States (`SiteCommentsDesignScenario`): `loaded`, `expanded`, `more-replies`, `loading`, `empty`,
`empty-signed-out`, `signed-out`, `offline`, `failed`, `host-off`, `opted-out`, `global-off`,
`read-only`, `banned`, `replying`, `counter`, `over-limit`, `pending`, `post-offline`,
`post-refused`, `post-limit`, `toast`, `shared`, `shared-reply`, `shared-gone`, `report`.
Signed out, a tap on Reply, the heart, Report or "Sign In to Comment" opens a stand-in for the
Passport screen; Sign In brings the sheet back as it was and does the action once.

## Code

| File | What |
|---|---|
| `FeatureUI/SiteComments/SiteComment.swift` | The types, `SiteCommentsChoices` (moves to `FixedChoices`), `SiteCommentsMotion` (every value from `Motion`), `SiteCommentsWording` (every string) |
| `SiteCommentsModel.swift` | The sheet's `@Observable` model, `SiteCommentsClient` (the protocol phase 1b's network client conforms to), the action predicates |
| `SiteCommentsView.swift` | The sheet: header, the thread, the states, the toast |
| `SiteCommentRow.swift` | A comment: who and when, the text, the action line, the menu |
| `SiteCommentsComposer.swift` | The field, Post, the reply capsule, the counter, the failure line; Sign In; the paused and banned lines |
| `SiteCommentReportView.swift` | The report sheet |
| `SiteCommentCard.swift` | The card in Messages |
| `SiteCommentText.swift` | Links shown as host and path (a stand-in for the shared parser) |
| `SiteCommentsDesign.swift` | The states, the fake thread, the scripted client |
| `ShellUI/Design/BrowserViewController+Design.swift` | `-PlainDesign`, the list, the page sheet's row, presenting the sheet |
| `PlainUITests/SiteCommentsDesignCaptureTests.swift` | The captures (with `PLAIN_CAPTURE=1`) and the VoiceOver labels |

All under `#if DEBUG`. Phase 1b drops the condition from the `FeatureUI` files, replaces the
scripted client, and adds what the prototype stands in for (docs/decisions.md, "Site Comments:
the design").

## What the design chose

1. **The entry** is one more row of the page sheet, after Zoom: `text.bubble`, "Site Comments",
   the host under it in footnote, ink secondary (the page sheet's own row).
2. **The sheet:** medium and large detents with a grabber in a compact window, large at once
   under 700 pt (the Duo's outer screen); the centered form sheet in a regular window (the Duo's
   inner screen, iPad). The sheets' pinned header, with the host as a second line.
3. **The thread is flat on paper:** one text column, hairlines between top-level comments,
   replies indented 16 pt. No cards, avatars, badges or counts in the header.
4. **One action line per comment,** 44 pt: the sub-thread's button leads ("2 Replies", "Hide
   Replies"); Reply, the heart and the menu end it. Quiet (ink secondary) until they say
   something: the heart and its count take the accent once liked.
5. **The composer** is part of the sheet (paper, a hairline), not glass. What its place holds
   follows the account: the field; "Sign In to Comment" in the field's shape; one quiet line
   when paused or banned.
   A failed post keeps the draft with one line under the field; a limit dims Post until its
   wait has passed. A like or delete that failed says so in a paper capsule over the list's
   foot.
6. **A thread that can't show** is one centered symbol and sentence, as every sheet's empty
   state; Try Again only for a failed read. Off states have no button, no composer.
7. **Motion** uses values `Motion` already has (the table in `site-comments.md` section 8).
   Haptics: `selection` on a like, `success` when a post or a report is accepted and on Copy
   Text, `failed` when a post fails, `close` on delete; none for opening, expanding or links.
8. **The card in Messages** is the post card's paper, corner and insets: the host's letter on
   the site tile and the host, "Site Comments" as its kind (beside the host, or under it when
   both do not fit; the host wraps to two lines), the author, three lines of text.

## Accessibility

- Text follows Dynamic Type everywhere. From the first accessibility size the handle and age
  stack and the sub-thread's button takes its own line; the header's title stops growing at the
  first accessibility size, as every sheet's.
- Every control is a 44 pt target (Reply, the heart, the menu, the sub-thread's button, Post,
  the reply capsule's ×, Try Again).
- VoiceOver (asserted by `testVoiceOverLabels`): a comment is one element, "@ana, 4 hours ago,
  <text>, 12 likes, 2 replies", with the menu's items and "Open <host>" for each link as its
  actions; a link reads "Link, nytimes.com"; the heart is "Like", value "12", selected once
  liked; the sub-thread's button is "2 Replies", value "collapsed" or "expanded"; a pending
  comment reads "Sending"; the counter "30 characters left"; the header "Site Comments,
  nytimes.com" as a heading; the card "Site Comments, <host>, @handle, <text>", a button.
- Reduce Motion: nothing moves. A change that would move rows applies at once inside one 0.2 s
  crossfade of the sheet; the heart does not pop; Post and the toast only fade.
- Reduce Transparency and Increase Contrast: the paper is flat (`Paper`); nothing in the sheet
  is translucent (the toast is a paper capsule, not glass).
- At the accessibility sizes the comment menu is the system's and scrolls; Try Again sits under
  a post's failure sentence.

## Captures

Simulators (the physical Duo was not available), iOS 27.2, 2026-12-04. Kept for the lead under
`<scratch>` =
`/private/tmp/claude-501/-Users-theabecaster-plainbrowser/98754455-8f3a-4208-af6d-6e628dbf83a5/scratchpad/comments-design/final`.

- **Contact sheets, one per screen:** `<scratch>/sheets/<name>.png`: that screen on iPhone 17,
  the Duo's outer screen, the Duo's inner screen and iPad mini.
- **Variants:** `<scratch>/sheets/<name>-variants.png`: the same on iPhone 17 dark, the Duo's
  inner screen dark, iPhone SE at Accessibility Extra Large, iPhone 17 at XXXL, iPhone 17 with
  Reduce Motion, iPhone 17 with Reduce Transparency.
- **Single shots:** `<scratch>/<row>/<name>.png`, rows `17`, `duo-outer`, `duo-inner`,
  `ipad-mini`, `17-dark`, `duo-inner-dark`, `se-ax3`, `17-xxxl`, `17-motion`,
  `17-transparency`.
- **Motion, 30 fps frame strips** (33 ms a frame, stamped from the first moving frame):
  `<scratch>/strips/<motion>.png` and, under Reduce Motion, `<scratch>/strips-reduce/<motion>.png`.

| `<name>` | Screen |
|---|---|
| `entry-row` | The page sheet with the Site Comments row |
| `entry-opened` | The sheet as the row opens it |
| `loaded` | The thread, signed in |
| `expanded` | A sub-thread open |
| `more-replies` | A long sub-thread's first 20 replies and More Replies |
| `menu`, `menu-own` | A comment's menu: someone else's, one's own |
| `loading` | Loading, after 0.5 s |
| `empty`, `empty-signed-out` | No comments yet |
| `signed-out` | The thread, signed out: Sign In to Comment |
| `offline`, `failed` | The read failed |
| `host-off`, `opted-out`, `global-off` | Off for the host, by the site's owner, everywhere |
| `read-only` | Commenting is paused |
| `banned` | The account was ended |
| `replying` | Replying, the keyboard up |
| `counter`, `over-limit` | 30 characters left; past 500 |
| `pending` | A comment posting |
| `post-offline`, `post-refused`, `post-limit` | A post that failed, was refused, hit a limit |
| `toast` | A like that failed |
| `shared`, `shared-reply`, `shared-gone` | Opened from a card: at a comment, at a reply, at a comment that is gone |
| `report` | The report sheet |
| `card` | The comment card in a Messages chat |

| `<motion>` | Moment |
|---|---|
| `open` | The sheet opening over a page |
| `expand`, `collapse` | A sub-thread opening and closing |
| `like`, `unlike` | The heart |
| `post`, `reply` | A comment and a reply: the pending row, then accepted |
| `delete` | One's own comment going |
| `delete-parent` | One's own comment with replies becoming "Deleted comment" |
| `off` | An open thread turning into the opted-out state |
| `report` | A reported comment leaving |

## Reviews


Codex, 2026-12-04. Findings fixed in this branch unless marked.

- **Code, one round:** 12 blocking, 8 polish. Fixed: a failed delete rolls back only its own
  comment; like taps that race; tasks that outlived the sheet; a report's token; Try Again
  keeps the comment's id; the reply cursor and the replies posted here; one request per
  sub-thread; sign-in resumes the action; each link as a VoiceOver action; the entry's stand-in
  predicate; More Comments; the test file under `#if DEBUG`. Left for phase 1b (they need the
  real client and shell): the shared link-opening entry point with Back, `ControlRules`,
  the shared link parser and the link menu, signposts and the `commentsSheetMs` budget,
  VoiceOver focus after a delete, the haptics inventory's rows.
- **Design, round 1** (stills): 6 blocking. The browser's keyboard stayed up behind the sheet
  and its menus; the card lost its kind and cut the host at accessibility sizes; Try Again's
  white label on the pale night accent; Post still lit during a limit; Reduce Motion still
  moved rows. One was not a defect: the menu at accessibility sizes is the system's and scrolls.
- **Design, round 2** (stills and strips): 4 blocking. Three were captures that did not show
  their motion (the opening, a parent's delete, a reply); recaptured. A long comment opened
  from a card started above the header at accessibility sizes; it now starts under it.
  Polish left as specified: Post stays lit beside Try Again after a network failure (both send
  the same comment).
- **Design, round 3** (stills and strips, the last allowed): 3 blocking, all changed after it
  and read by the lane, not sent to Codex a fourth time. A shared reply was under the composer
  at accessibility sizes (the list now goes to the reply itself there, to its parent
  elsewhere); the rows rising over a deleted row crossed its words for three frames (a row
  that goes now lets go of its ink in `Motion.stepFadeOut`, and each row moves as one piece);
  the expand strip did not show the expansion (recaptured).

Release: `xcodebuild -configuration Release` for the simulator builds; the app's binaries hold
no `SiteComment`, `PlainDesign` or `DesignPrototypes` symbol and none of the prototype's strings.

**Owner design picks (2026-12-05):** "Public. Not affiliated with this site." scrolls away with the list. Reply stays quiet on the action line. Both are as built.
