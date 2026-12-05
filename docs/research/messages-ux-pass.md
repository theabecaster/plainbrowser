# Messages: design and flow pass (2026-12-05, msg-design-pass)

Scope: the Messages list, conversation, composer, cards and post frame, group creation and Info,
adding a friend from Messages, requests (the list's row), Send in Plain and the side pane. Sign-in
and the Passport's own screens belong to msg-signup-simple; Site Comments, safety, the update
intro, notifications and lobby music to another lane.

Method: captures of every screen on the iPhone 17 (light, dark), an SE at accessibility XL text
and the Duo's outer and inner screens (`MessagesCaptureTests`, `PostFrameCaptureTests`,
`SiteCommentsCaptureTests`, `UpdateIntroTests`, the new `PassportCaptureTests`), read in full,
then one Codex design review over the set. Each flow walked as a first-time, non-technical user.

## Changed

Look (details in docs/decisions.md, "Messages design pass"):
- One title type: a conversation's name is New York like every sheet title.
- One avatar: a New York initial on the person's wash, the same wash in the Passport's requests.
- One main button: Add a Friend (empty list) and the post fallback's Open in <platform>.
- The list's search field is the sheets' flat capsule; two pinned conversations sit together.
- Info's Leave Group and Delete Conversation, and a request's Delete, are red.
- Send has a larger target (it was a 30 pt circle).
- The intro's sample bubbles look like real ones (ink and paper, not Lagoon and white).

Flow and words:
- **New Message starts with Add a Friend.** Before, the only way to message someone new was the
  empty list's button: once you had one conversation, adding a friend meant finding the Passport.
  Now the person you want is one row away in the place you look for them.
- **The group name field says what it is** ("Group Name" over it in Info): a bare "Run club" row
  read as a label, not as the place to rename the group.
- **"Open in Instagram" everywhere**: the message menu said "Open on Instagram" while the frame
  said "Open in Instagram" for the same action.
- **"This message is still on its way."** replaces "Waiting for this message." (it read as if the
  user had to do something).
- **"Not sent" everywhere** for a message that did not leave; the delivery word was "Not
  Delivered" in one place.
- **Title Case labels**: "2 Requests", "Send To".

Counted taps (unchanged, already short): a new conversation is compose, a person, Start (3);
a group adds a second person and Create (4, the name optional); Send in Plain is More, Send in
Plain, a person, Send (4).

## Left, with the reason

- **New Message needs Start after a single pick** (3 taps where 2 would do). A tap on a person
  opening the chat at once would break picking several for a group; worth an owner call.
- **Info's medium sheet opens on the avatar and name** (Codex): the rows start below the fold on
  short screens and the Duo's inner screen. Layout change, not done tonight.
- **Portrait video cards fill a short screen** (Codex): the picture budget is fixed
  (`messagesCardPictureMaxHeight`); a viewport-based budget would change card layout.
- **An X card's platform label is a lone "X"** in the trailing corner, where it can read as a
  close button. Options: the mark only, or "x.com".
- **Send in Plain's people strip at accessibility sizes** cuts names ("Ru…"): rows there, as the
  list's pinned section does.
- **Composer looks differ** between Messages and Site Comments (field fill, radius, action color).
  Site Comments is another lane's.
- **Placeholders are faint** on paper cards in dark mode (Codex): a shared placeholder token.
- **The Pin swipe is Horizon orange**, a second action color (Codex): kept; it tells Pin from
  Mark Unread at a glance.
