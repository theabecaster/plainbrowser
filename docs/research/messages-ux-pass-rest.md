# Messages UX pass: the rest (2026-12-05, lane msg-ux-rest)

The owner, after the Duo test: "this whole flow needs to be thought about to be user friendly to
all users, that was the point, not to stick to rules that in the end make it all confusing."
This pass walked Site Comments, report and block, the update intro and onboarding's Messages
step, the notification text and the Share sheet as a first-time, non-technical user. The sign-in
buttons belong to lane msg-signup-simple, and Settings > Music to lane ringer-fade. The lobby
music was removed in this lane on the owner's call (`lobby-music.md`, withdrawn).

Captures: `MessagesUXCaptureTests` and `SiteCommentsCaptureTests` on se, 17, se-ax3, ipad-mini,
duo-outer, duo-inner and duo-inner-portrait. The Share sheet is captured by `ShareSheetTests`.
One Codex review read the "before" captures as a first-time user (25 findings). One Codex code
round followed (6 findings: 5 fixed, the Share localization left, below).

## Changed

| Where | Before | Now | Why |
|---|---|---|---|
| Ban notice, Site Comments' ban line | "Your account was ended for breaking rule 3." | "Your account was closed" and "Reason: Harassment."; "Think it's a mistake? Ask for a Review". In Site Comments: "…closed for breaking a rule: Harassment." | A rule's number means nothing to the reader. A bare URL is not a next step. |
| Report (Messages) | Categories first, with no question. Send dimmed with no reason. "Includes 10 Messages Around It". "These messages are sent to Plain." | "What Plain gets" first: the message, "Show Nearby Messages", and a footer that counts what goes ("Plain gets this message and 10 messages near it, so it can see what happened."). Then "Why are you reporting this?" | People see what leaves their private chat before they choose. The question says why Send is dimmed. |
| Report outcome | "Sent to Plain." / "Report will send when you're online." | "Report sent. Thank you." / "The report sends when you're back online." | It says what happened. |
| Report (Site Comments) | No question, the comment cut at 3 lines; success closed the sheet and the comment vanished in silence | "Why are you reporting this?", the comment in full, then a toast: "Report sent. Thank you." (or "This comment is no longer here." when it was gone and nothing was reported) | A comment that vanishes looks deleted or lost. |
| Block confirmation | "Their messages and invites stop. They aren't told." | "They can't message you or add you to groups. They aren't told." | The same words as the Blocked list. |
| Read Receipts footer | "When off, you don't send or see read receipts." | "Others see when you've read their messages. Turn it off to hide yours; then you won't see theirs either." | It no longer explains the term with the term. |
| Site Comments header line | "Public. Not affiliated with this site." | "Public comments from people who use Plain. Not run by nytimes.com." | It says whose words these are and names the site. |
| Site Comments field | "Add a comment", in the faint system placeholder | The same words, in secondary ink ("Add a public comment" was tried and cut to "Add a public co…" at accessibility sizes; the line above already says it is public) | A faint empty field reads as disabled. |
| Post refusals | "Links can be posted after your first week." "Only 2 links fit in a comment." "This link can't be posted." "This comment can't be posted." | Each says how to post after all: "…Remove the link to post now.", "A comment can have 2 links. Remove the others to post.", "…Remove it to post.", "…Change it and try again." | The draft is kept, so the line says what to change. |
| VoiceOver, Site Comments | A failed post line and the toasts were not announced | Announced once, where they show | They were silent before. |
| Messages step and update intro | "For friends who use Plain. End-to-end encrypted." | msg-signup-simple's "Message friends who use Plain. Only you and your friends can read them." is kept on merge: it matches the sign-in sheet (this lane had "Not even Plain can read your chats.") | The promise in plain words. |
| Messages step at accessibility sizes | The words ran under the buttons in a scroll view with no bar | The scroll bar flashes on appear | It shows that the words go on. |
| Share sheet | "Sends when you open Plain", 1.6 s. "Sign in to Messages in Plain first." "No conversations yet. Start one in Plain." "Send to Family" for the group "Family Holiday" | "It sends the next time you open Plain.", 2.2 s (4.5 s under VoiceOver). "Open Plain and sign in to Messages to send this." "…then share this again." A group by its whole name; VoiceOver hears the full name | Each line says what to do next. A group's first word names something else. |

Notification text was read and kept: "New message", "Reacted 👍 to your message", "Sent a
link", "Photo", "4 new". They are short and plain already.

## Left, with a reason

- **Wide intro layout** (iPad, Duo inner landscape): the heading sits apart from the
  conversation picture. That is the intro's two-column design for every step, not Messages'
  own. It needs the owner.
- **"Use a Pass…" truncation at accessibility sizes, and Skip beside Not Now:** these are
  msg-signup-simple's buttons. Passport still says "End-to-end encrypted.". It should use the
  intro's new line, so the two say the same thing.
- **Share sheet errors:** every failed send reads as signed out, a failed Save for Later says
  nothing, and a send to several conversations can stop partway. This is a behavior change in
  `ShareSession` (protocol §14), logged for msg-core.
- **Share search with no match:** the list goes blank, with no line saying so.
- **The post limit's wait** ("in 4 min") does not count down. An absolute time ("at 12:45")
  needs the failure to carry its date.
- **The Share extension's strings are plain English, not `String(localized:)`**, as all of
  its strings were before this pass. Localizing the extension is one change for all of them.
- **Two links to one site** read alike to VoiceOver ("Open nytimes.com"). A readable path
  needs the link's title, which the client does not have.
