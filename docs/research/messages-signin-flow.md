# Messages sign-in: the flow (2026-12-05)

The owner, after testing on the Duo: "this whole sign-in flow needs to be thought about to be user
friendly to all users, that was the point, not to stick to rules that in the end make it all
confusing." This file is the flow from a first-time user's side. Where an older spec disagrees
(messages-auth.md, messages-placement.md §5, messages-share-profile.md), this file wins and the
spec follows it.

## Who it is for

Someone who wants to message a friend who sent them Plain. They do not know what a handle, a key,
a device or a passport is, and should not need to. They may not want to use Apple, may be on a
slow network, may use VoiceOver or large text, and may be holding the phone in one hand.

## Rules

1. Two ways in, one tap each: **Continue with Apple**, **Continue with Email**. Each both signs up
   and signs in; the person never chooses between "sign up" and "sign in".
2. A new account sees one more screen: **name and username**, prefilled, then they are in.
   A returning account sees nothing more: it lands where it was.
3. No codes to invite, no passwords, no passkeys, no confirmations, no explanations nobody asked
   for. The words "passport", "handle", "keys", "devices" and "encrypted" are not on these
   screens (one small lock line on the first screen is the exception: people look for it).
4. Every error says what happened and what to do next, in one sentence.
5. The card and its stamp stay only as motion that costs no tap and no wait.

## Screens

### 1. Start

Where: the Messages chip's sheet, and the intro's Messages step.

- Title: **Messages**
- Line: **Message friends who use Plain.**
- Small line with a lock: **Only you and your friends can read them.**
- **Continue with Apple** (Apple's own button, full width)
- **Continue with Email** (full width, the same height, a bordered button: an equal choice, not
  a fallback)
- In the intro only: **Not Now**

Continue with Apple raises Apple's sheet (name only, never the email). Then a new account goes to
screen 3, a returning one closes the sheet and opens Messages. Continue with Email goes to
screen 2.

### 2. Email (only after Continue with Email)

Step A, one field:

- Title: **Continue with Email**
- Field: **Email** (email keyboard, email autofill, focused at once)
- Button: **Send Code** (on only when the text looks like an email)
- Line under it: **We'll email you a 6-digit code. No password needed.**

Step B, same screen, the field becomes the code:

- Line: **Enter the code we sent to ana@example.com.**
- Field: 6 digits (number pad, one-time-code autofill from Mail). Six digits sign in at once
  ("Checking code" is announced; a second submit is ignored). **Continue** is there too, for
  VoiceOver and paste. After a failure the digits stay, selected, to fix.
- **Resend Code**, off with a countdown ("Resend Code in 0:24") for 30 seconds, then on. After a
  resend: "New code sent." Only the newest code works.
- Line: **No email? Check your spam folder, or resend the code.**
- **Change Email** goes back to step A, with the email kept.
- VoiceOver: when the code field appears, "Code sent to ana@example.com" is announced and focus
  moves to it.

Then: a new account goes to screen 3, a returning one opens Messages.

### 3. Your profile (new accounts only)

- Title: **Your Profile**
- Field: **Name (optional)**, prefilled from Apple when Apple gave one; empty for email.
- Field: **Username**, with a fixed `@` before it, prefilled from the name, editable, lowercase.
  Never from the email address (it would show part of it). With no name, it fills in as the name
  is typed, until the person edits it. A mark at its end, spoken in words for VoiceOver:
  "Checking", "Available", "Not available".
- Line under it: **People you message see your name and username.** Replaced by the problem
  when there is one.
- The card above the fields shows the username as it is typed (no title, no "passport"). It goes
  while the keyboard is up on a short screen and at the accessibility text sizes.
- Button: **Start Messaging**. On while the username is available.

Start Messaging saves both. The card's stamp lands while the save runs (no added wait), then the
sheet closes into Messages. If the person closes the sheet here, the account exists without a
username; the next open of Messages comes back to this screen.

### 4. Messages

The conversation list, or the conversation a friend's link pointed to: a Plain profile link that
arrived before sign-in is kept in memory and opens its card once the person is in. An empty list
shows Add a Friend.

## Closing midway

- Apple's sheet closed: back to Start, no line.
- Email or code step closed: the email (and a live code step) is kept while Plain runs; the next
  open comes back to it.
- Profile step closed: the account exists; Messages opens on this step next time.

## Words for what goes wrong

| When | Line | Next step on screen |
|---|---|---|
| No connection | You're offline. Check your connection and try again. | The same button, or Try Again |
| Server down or slow | Messages can't be reached. Try again in a moment. | The same button, or Try Again |
| Too many tries | Too many tries. Try again in a few minutes. | The same button |
| Apple refused or failed | Couldn't sign in with Apple. Try again, or continue with email. | Both buttons |
| Email not valid | Enter a full email address, like name@example.com. | The field |
| Code wrong | That code doesn't match. Enter the 6-digit code from the email. | The field, digits kept |
| Code expired or too many tries | That code has expired. Tap Resend Code for a new one. | Resend Code |
| The code could not be sent | We couldn't send your code. Try again in a moment. | Send Code, Change Email |
| Username taken or reserved | @ana isn't available. Try another. | The field |
| Username too short | Use at least 3 characters. (after a pause in typing) | The field |
| Username characters | Use letters, numbers, periods or underscores. | The field |
| Account cap reached | New accounts are paused for now. | |
| Account banned | This account can't use Messages. | none |
| App too old | Update Plain to use Messages. | none |

A closed Apple sheet shows nothing: closing is a choice, not an error.

## Returning users

- The same buttons. The server knows the Apple ID or the email; the app skips screen 3 and opens
  Messages on the list (or on the conversation a link pointed to).
- Apple and email are separate ways in: an email that is not the one behind the Apple ID makes a
  new account. Linking both to one account is phase 2. On a new phone, the conversation history
  does not move (end-to-end encryption keeps it on the phone); friends and the username do.
- Signed out by the server ("Sign in again to get messages."): the start screen with that line
  above the buttons.

## Accessibility

- VoiceOver: the start screen reads title, line, lock line, then the buttons in order. The code
  field is one element ("Code, 6 digits"); a failure is announced. Busy buttons say "In
  progress".
- Large text: everything scrolls; buttons and the email wrap and grow; the card shrinks first,
  then goes at the accessibility sizes. The focused field and its line stay visible.
- One hand: the buttons and the field's action sit low, above the keyboard, where they fit.
- Autofill: `.emailAddress` with the email keyboard; `.oneTimeCode` with the number pad;
  `.name` for the name; `.username` for the username.

## Layouts

Every screen is one column, at most the intro's content width, centered. On the Duo's inner screen
and other regular-width windows the column stays that width in a centered sheet (the form sheet's
size), the card at its regular size, never stretched; in landscape with the keyboard up the card
goes and the field and button stay visible. Checked on every screen of docs/device-matrix.md.

## What changes on the server

- `POST /v1/auth/email/start {email}` and `POST /v1/auth/email/finish {email, code}`; email as a
  sign-in method beside Apple; Delete Account reauthenticates with a fresh code. Details in
  messages-auth.md §4A and messages-api.md.
- Open sign-up: no invite gate (decisions, 2026-12-05).

## Review

Codex UX review (2026-12-05, one round, as a first-time non-technical user, a VoiceOver user, a
large-text user and someone without Apple): taken in above: the friend's link survives sign-in;
"Change Email", spam hint, "New code sent"; closing midway; usernames never from the email;
"Name (optional)", "People you message see your name and username", "Start Messaging"; equal
weight for email; VoiceOver focus and spoken states; errors that name the next step. Not taken:
a line on Start asking returning users to pick the same method (it adds words for everyone;
the sign-in-again line covers the returning case), Contact Support and Update buttons on the
banned and update lines (out of this flow's scope).
