# Group mentions: design

Lane `group-mentions`, 2026-12-09. Owner, 2026-12-09: "in group chats I should be able to tag
group members; see how iMessage does this and replicate, but fitted to our own style and feel."

**Bottom line.** Type `@` in a group's composer and the members show above the field; a tap
puts the person's name in the text as one unit, tinted. The name travels inside the encrypted
body as a range (UTF-16 offsets) with the account id, next to the plain text, so older builds
read the same words. Bubbles draw a mention as the person's current name, semibold, tinted on
incoming bubbles, with a wash when it is you; a tap opens the person card. A mention of you
alerts in a muted group, as today's `@username` pings already do. The server learns nothing it
does not learn today. New: an hourly cap of 10 mention alerts per sender per chat.

## 1. What exists today (origin/dev 0e2eb38b)

Mentions are half built, without any interface:

- Typing `@ana` of a member in a group pings Ana: the engine finds `@handle` in the text
  (`MessagesEngine+Actions` `store`), puts her id in the `text` body's `mentions` list (protocol
  §9) and seals her envelopes with `notify` `ping` (`BundleSealer`).
- A recipient keeps `ping` only when its id is in `mentions` **and** the text spells `@` + its
  current handle (protocol §8 "When `ping` stands", `Body.effectiveNotify`); the NSE runs the same
  rule (`NotificationPlan`).
- The server sees `ping` per recipient. It caps pings at 3 a minute per sender per conversation
  (`devices/bundles.go` `pingsPerMin`), counts them (`unread_items.ping`) and pushes them on the
  Mentions row `p.<ref>`, which sounds at most once per 30 s, **also in a muted group**
  (notifications spec §5). The NSE marks `mentionsCurrentUser` on the communication intent.
- Mute's menu and Info already say "A muted group still notifies you of mentions and replies to
  you." (`MessagesWording.mutedGroupNote`); the privacy policy says it too.

What is missing: a way to pick a person, a mention that is a unit, any look in the bubble, a tap,
a mark in the list, and a mention by name (today it must be the literal `@handle`).

## 2. How others do it (sources dated)

| App | Trigger and pick | Look | Data | Muted chat |
|---|---|---|---|---|
| iMessage | "begin typing a contact's name … Tap the contact's name when it appears"; "also … typing @ followed by the contact's name" (Apple, iPhone User Guide, Group conversations, iOS 27 path, read 2026-12-09) | The name, no `@`, blue and bold once it is a mention (MacRumors, 2020-07-02) | Apple does not publish it | "may be notified even if they have the conversation muted"; one global switch, Settings > Apps > Messages > Notify Me (Apple guide) |
| Signal | `@`, then a picker | `@Name`, the reader's own name for that person | Body holds U+FFFC per mention; `BodyRange {start, length, mentionAci}`, "Starting index in UTF-16 code units" (`SignalService.proto`, Signal-Android 58771c08, 2026-12-02; `MessageBody.mentionPlaceholder`, Signal-iOS) | Per chat: `mentionNotificationMode` (`TSThread.swift`) |
| WhatsApp | `@`, pick from the list (WhatsApp FAQ 26000017, read 2026-12-09) | `@Name` tinted | `mentionedJid` list in `ContextInfo`, text holds `@<number>` (WAProto via Baileys, secondary) | A mention overrides the group's mute "unless they've muted your individual chat" (same FAQ) |
| Telegram | `@username`, or a name entity | tinted | `messageEntityMentionName {offset, length, user_id}`; "UTF-16 is used when computing the length and offsets" (core.telegram.org/api/entities, read 2026-12-09) | Replies and mentions notify in a muted group unless the sender is muted (Telegram blog 2015, cited in messages-notifications.md) |

Common ground: ranges with an id, never parsed from text by the reader (Signal, Telegram); UTF-16
offsets; the reader draws the name it knows. iMessage alone offers a bare typed name.

## 3. Decisions

### 3.1 Trigger: `@` only

`@` at the start of the text or after a space, punctuation or a line break (never after a letter
or digit, so `ana@mail.com` stays an address) opens the suggestions; what follows filters them.
No bare-name trigger.

Why: a bare name is common in plain sentences ("Ana said…"); offering a mention there either pops
a list into ordinary typing or needs iMessage's hidden "tap the grey name" step, which few people
find. `@` is what every other messenger uses, iMessage accepts it too, and it is one rule a
first-time user sees work at once. The `@` is the key, not the content: the picked mention is the
name alone, as iMessage shows it.

### 3.2 The suggestions (above the field)

- **Where:** a list inside the composer's stack, above the input row, in the place the reply,
  edit and card rows use; it replaces nothing and pushes nothing off: the composer rides the
  keyboard as today, the history above shrinks. One paper card, the composer's hairline border.
- **Rows:** a 28 pt avatar (the person's photo or initial on their wash), the shown name in body,
  "@username" under it in footnote secondary (`ChatPerson.handleLine`; left out when the name is
  the handle). 44 pt minimum row height, growing with Dynamic Type.
- **Who:** current members of this group, never you, never someone you blocked (their content
  cannot reach you, `messages-api` §8), never someone who left. DMs show no suggestions (the
  other person is the whole audience).
- **Filter:** every word of the name and the username by prefix, case- and accent-insensitive
  ("luc" finds Lucía, "@ana_m" finds Ana Martín). A bare `@` lists everyone. Order: the people
  who wrote most recently in the loaded history first, then by name. The query ends at a line
  break or after 32 characters; one space is allowed inside it ("@ana m") while something still
  matches. No match: the list closes (no empty state: nothing to say).
- **Size:** up to 4 rows show (`FixedChoices.messagesMentionRows`), more scroll inside the card;
  the card never takes more than 40% of the room between the header and the keyboard, so on the
  SE, the Duo outer screen and at accessibility sizes it shows 2 or 3 rows and scrolls.
- **Same name:** two Anas show as two rows, each with its photo and username: the list is the
  chooser.
- **Keys:** with a hardware keyboard, ↑ ↓ move a highlight (the first row starts highlighted),
  Return or Tab picks, Escape closes it for this `@`. While it shows, Return picks instead of
  sending (the composer's Return rule otherwise unchanged).
- **VoiceOver:** each row is a button, "Ana Martín, @ana". When the list appears VoiceOver hears
  "3 people" (`UIAccessibility.post(.announcement)`), not a focus jump, so typing continues; the
  rows are next in reading order after the field.
- **Motion:** the card opens and closes as a part opening in place: height and opacity on
  `Motion.content` (the composer grows, the history keeps its bottom), interruptible from the
  drawn state; rows changing while it stays open reflow on `Motion.quick` without a height jump
  per keystroke beyond the card's own spring; under Reduce Motion it fades in and out
  (`Motion.animate(_:crossfading:)`). No haptic: the result is on screen.

### 3.3 The mention in the text field: one unit

- **Pick:** the `@query` is replaced by the name and one space; the caret goes after the space.
  The name takes the mention's look at once (semibold, accent), no animation of its own.
- **One unit:** Backspace at its end removes the whole name (a second Backspace then deletes
  normally). The caret never lands inside a name: a tap or an arrow inside it moves the caret to
  the nearer edge. Typing directly after a name (no space) is plain text after the unit. Any edit
  that touches the inside of a name (a selection over part of it, autocorrect, a paste over it)
  turns it back to plain text; the text stays.
- **Model:** the composer keeps `[MentionDraft(range: NSRange, account, name)]` beside the text;
  `shouldChangeTextIn` shifts or drops them, and after each change a mention survives only if its
  exact name still sits at its range. Styling is re-applied from the model, never read back from
  the field. Marked text (Japanese, Chinese input) is left alone until confirmed.
- **Undo:** iOS's undo restores text; a restored name comes back as plain text (the model only
  keeps what it can prove). Accepted.
- **Copy, paste, dictation:** copy gives the plain words. A pasted or dictated `@username` of a
  current member becomes a mention when the message is sent (the engine's existing `@handle`
  rule, now with a range), and the field shows it as plain text until then. Dictation that writes
  "@Ana" opens the suggestions like typing.
- **Drafts:** a draft keeps text only (today's `draft` table); a draft with mentions comes back as
  plain text, and its `@username`s still mention at send. Not worth a schema for drafts.
- **Edit:** Edit loads the message's mentions back as units. An edit may add or remove mentions;
  it never pings (an edit is `control`, `notify` `none`).
- **Reply:** a reply carries its own mentions; replying already pings the author.

### 3.4 In the bubble

- **Words:** each valid range is drawn as the **current** name this phone knows for that account
  (its profile name, else its username), with no `@`. A person who left or whom this phone does
  not know keeps the sent words. A range that fails validation is plain text (§4.4).
- **Look:** incoming bubbles: semibold in `Palette.accentOnPaper` (the link color's contrast on
  paper, AA in light and dark). Own bubbles: semibold in the own text color (Lagoon on the ink
  bubble fails contrast in light mode), as iMessage keeps white on blue.
- **You:** a mention of you in an incoming bubble also gets a soft accent wash behind the name
  (accent at 16% light, 24% dark), so it is found when scrolling. Own messages never highlight.
- **Tap:** opens the person card over the chat: the same card a scan, a link or a commenter
  opens (comment-person lane: `PassportHost.commenterCard(accountID:handle:)`,
  `FoundCardView`), from the phone's own lists, no request. A tap on your own name opens your
  Passport. A sent-words mention (person unknown) opens nothing (plain text). The tap wins over
  the bubble's own tap only on the name's glyphs, as links do today.
- **VoiceOver:** the message reads its words as shown; each mention adds a custom action
  "Open Ana Martín".
- **Motion:** none of its own. A message arriving rises as every message does
  (`Motion.content` + `rowRise`); a pulse or bounce on the name would decorate (ui-motion §1.2).
  iMessage's send animation is not copied.
- **Links, emoji-only:** link detection runs on the shown words; a mention never sits inside a
  link (a range overlapping a link is dropped). A message whose text is only a mention is a
  normal bubble, never "emoji-only".
- **Quotes, edit history, the list's line, notifications, copy:** the sent words, plain. They
  are short reductions; the names there are what the sender saw. Copy copies the shown words.
- **Hidden messages and Hide Media:** unchanged: a covered message shows nothing, mentions
  included. A hidden message's notification says "Hidden message".
- **Search:** Messages has no message-text search; the list's search finds chats by name. Nothing
  to change.

### 3.5 The chat list

A chat with an unread mention of you or reply to you shows an `@` (`Glyph.mention`, `at`, accent,
the status size) before its unread count, muted or not, until read. The line under the name stays
the last message. No "Ana mentioned you": the mark says it in one symbol, the text says what was
said, and WhatsApp's `@` mark is the same idea. (Owner decision D3 below.)

### 3.6 Notifications (exactly)

Nothing changes in how the server decides; the NSE's ping rule widens (§4.3).

| You are | A message mentions you | You get |
|---|---|---|
| In an unmuted group | yes | The Mentions row: title the group, body "Ana: Robin, are you in?", sound and banner at most once per 30 s per chat, "2 mentions" when more wait; marked `mentionsCurrentUser` for Focus and summaries |
| In a muted group (any length) | yes | The same as unmuted. This is the existing rule ("A muted group still notifies you of mentions and replies to you.") |
| Either | the sender passed 3 mentions a minute or **10 an hour** in this chat (new) | The rest arrive as ordinary messages: in a muted group nothing alerts; unmuted, the Messages row |
| Either | the sender is blocked | Nothing: the server stops content both ways (wire §8) |
| Either | the message is hidden, or Show Previews is off | "Hidden message" / "New message", as today |
| On a build before this one | yes (a name mention) | The message shows; the Mentions row arrives **passive and silent** (its NSE cannot see `@handle`, so it lowers the ping). Typed `@username`s still alert on old builds |

**No new switch.** Recommend: no "Notify Me" (iMessage) or per-chat mention mode (Signal).
WhatsApp and Telegram ship none; the rule is already stated where Mute is chosen; the hourly cap
bounds a noisy member; Leave and Block remain. Owner decision D1 holds the alternative.

### 3.7 No `@everyone`

Left out of v1: it is a mute bypass for the whole group at once (up to 31 people), iMessage has
none, and the abuse limits would have to count it separately. Typing `@` lists everyone, so
mentioning a few is still quick.

## 4. Protocol

### 4.1 The body

`text`, `card`, `media` and `file` bodies (the message's text or caption) and `edit` bodies of
mode `text` gain one optional member:

```json
"mention_ranges": [{"a": "<account id>", "s": 6, "l": 3}]
```

- `s`, `l`: start and length in **UTF-16 code units** of the body's `text` member as sent (it is
  already NFC and control-free, §9 text rules).
- `text` bodies keep `mentions` (the ids, unique, in order of first range) so builds before this
  one ping exactly as today. Other kinds gain only `mention_ranges` (no build reads `mentions`
  there).
- At most 32 ranges, sorted by `s`, not overlapping.

**Why UTF-16.** Signal and Telegram both count UTF-16 code units, the unit of `NSString`,
`NSAttributedString`, `UITextView`, Android's `Spannable` and JavaScript, so iOS, a future
Android build and the web never convert. Unicode scalars (the protocol's length unit) would need a
conversion at every edge of UIKit; grapheme offsets change with Unicode versions and are refused.
A UTF-16 offset can fall inside a surrogate pair or a grapheme cluster: validation refuses that
(§4.4).

### 4.2 Sender rules [app]

- Ranges are computed on the final cleaned text: the composer hands over text and mentions; the
  engine cleans each piece between mentions separately (NFC, controls), trims, cuts at 4,000
  scalars, re-derives the offsets, and checks `sanitized(text) == text`; a mention that does not
  survive whole is dropped (rare: a combining mark right after a name).
- A typed, pasted or dictated `@username` of a current member, outside a range, becomes a range
  over those characters (today's rule, now visible).
- Only current members other than yourself; at most 32 ranges.
- `notify` `ping` to every mentioned member, as today (`pingAccounts`).

### 4.3 Recipient rules: when `ping` stands [recipient, NSE]

`ping` stands for the reader when (a) the reply target is its message (unchanged), or (b) its id
is in `mentions` and the text spells `@` + its current handle (unchanged), or **(c) new: a valid
range (§4.4) names its account**. The NSE runs the same check against the snapshot (it knows the
conversation's members at the envelope's version, step 5). A recipient still never raises a
value.

### 4.4 Validation [recipient, NSE]

Ranges are dropped as a whole (the message shows its plain text, never `malformed`, never lost)
when `mention_ranges` is not an array of objects, has more than 32 entries, or the `text` member
changed under sanitizing. One range is dropped when its `a` is not a lowercase UUID, its `s` or
`l` is not an integer, `l` is 0 or over 256, `s + l` passes the text's UTF-16 length, either end
is not on a grapheme cluster boundary of the text, it overlaps an earlier range, its account is
not a member at the envelope's `membership_version` or is the sender. Unknown members of a range
object are ignored. Clients never trust `mentions` without a matching range or `@handle`.

### 4.5 What the server learns

**Nothing new.** No new server field, no new push key, no new header value: `mention_ranges`
lives only inside the sealed body. The server already learns, per recipient, that an envelope is
`ping` (a mention of them **or** a reply to their message, indistinguishable), counts it and keeps
it in `unread_items` until read or 30 days (notifications spec §6, "`notify`"). That is how a
muted group can alert: mute is applied by the server, and without the filtering entitlement the
NSE cannot drop a push it was sent (it must show something). Deciding "is this about me?" only on
the phone would need the server to push every muted message and the NSE to throw most away,
which needs `com.apple.developer.usernotifications.filtering`, which Plain does not have for 1.0.
With it, a later version could send `ping` to nobody, push muted groups as "maybe", and let the
NSE drop what does not mention the reader, so the server would learn nothing. Recorded as the
upgrade path, not built.

A non-member learns nothing: envelopes go only to members' devices. A member learns who was
mentioned, which the visible text says anyway.

### 4.6 Abuse limits

- 32 mentions a message (the group's size).
- Server: pings per sender per conversation, 3 a minute (existing) **and 10 an hour (new)**;
  past either, the row is `normal`. In a muted group a normal message pushes nothing, so one
  member can break a mute at most 10 times an hour, sounding at most once per 30 s.
- Mentions of someone who left, blocked people, or yourself are never sent.

### 4.7 Compatibility

| Sender | Reader | Result |
|---|---|---|
| New | Old build | Reads `text` unchanged (it holds the names), ignores `mention_ranges` (unknown members are ignored, §9). A name mention does not ping it (no `@handle`); `@username` typed still does. Edits and captions likewise. History records keep the raw body |
| Old | New | No ranges: `@username` of a member listed in `mentions` is shown as a mention range over those characters, drawn as the current name; pings as today |
| New | New, `mention_ranges` malformed | Plain text, never `malformed` (the message stands) |
| Snapshot records (history kind 2) | | The stored message's JSON gains `mentions` (the ranges); a reader without it shows plain text |

## 5. States

| State | Shows |
|---|---|
| Group, `@` typed at a word start, matches | The suggestions (§3.2) |
| DM, read-only chat, editing a message's caption where Edit allows | DM and read-only: never. Editing: yes |
| `@` inside a word (an address) | Nothing |
| A member leaves while the list is open | Their row goes (`Motion.quick`); a picked mention of them drops to plain text at send |
| Mention of a member who left | Sent words, plain style, no tap |
| Mention of you | Wash; Mentions row; `@` mark in the list until read |
| Muted group, mention of you | Alert (§3.6), `@` mark |
| Covered (hidden) message | The cover only |
| Over 10 mentions an hour from one person | Plain messages, no alert in a muted group |

## 6. Tests

- **Unit, MessagesCore:** range parsing and validation (bounds, overlap, surrogate split,
  grapheme split, 33 ranges, non-member, sender, changed by sanitizing, wrong types → plain);
  `effectiveNotify` (c) for every kind; old-format body both ways (fixture `body-text-mention.json`
  read by the old parser, an old body read by the new).
- **Unit, Messages:** the engine's piecewise cleaning and offsets; `@username` to range; edit
  carries ranges; apply stores ranges and resolves current names; left member falls back; NSE
  plan: mute override with a range, a lowered forged range, hidden.
- **Unit, FeatureUI:** the suggestion filter (accents, handles, order, blocked and self out); the
  composer's mention model (Backspace deletes a unit, caret snaps, an edit inside breaks it,
  typing after it, marked text untouched, trims and offsets); the measurer's shown words,
  styles and tap ranges; own vs incoming, self wash.
- **Server:** the hourly cap in `TestPingCap`.
- **UI (fixtures, `-PlainTestMessages`):** type `@`, see the list, filter, pick, send, see the
  mention in the bubble; tap it, the card opens; Backspace removes the unit; a mention of you
  shows the wash; a member who left shows the sent words; a hardware Return picks.
- **Captures:** matrix rows se, 17, max, duo-outer, duo-inner, 17-dark, 17-ax3 (no RTL row
  exists); frame strips of the list appearing and leaving and of a mention arriving.
- **Perf:** signposts `messages.mention.suggest` (from the `@` keystroke to the list's first
  frame), `messages.mention.pick`, `messages.mention.open`; `messages.send` exists. Hitches while
  typing with the list open (a UI perf test).

## 7. Privacy policy

No change from this feature: the policy already says "in a muted group, only a mention of you or a
reply to you does", and no new data leaves the phone. Noted for the owner (D4): the policy does not
say the server can tell a message is a mention of or reply to someone (it keeps that flag with the
unread count until read); that is true since mentions began, not new here.

## 8. Build plan (small steps)

1. MessagesCore: `MentionRange`, parse and validate `mention_ranges`, `effectiveNotify` (c),
   tests and fixtures.
2. Messages: encoder, the engine's send path (pieces, offsets, `@username` ranges), storage
   (`message.mentions`, `message_edit.mentions`, snapshot JSON), apply with membership check,
   `MessageItem` mentions with resolved names, edit path, NSE plan; tests.
3. Server: the hourly cap and its flow test.
4. FeatureUI: `MentionSuggestions` filter, the suggestion card, the composer's mention model and
   field behavior, hardware keys, VoiceOver; tests.
5. FeatureUI: measurer and cell (shown words, styles, wash, taps, actions); the list's `@` mark.
6. ShellUI: the adapter, the tap to the person card (comment-person's seam; needs that lane
   merged first, or merged into this branch), fixtures for captures.
7. UI tests, signposts, docs (decisions, state-rules, ui-reference, protocol §8/§9, api §15),
   captures, strips, reviews.

## 9. Owner decisions

- **D1. A switch for mentions in muted chats.** Recommend none (above). Alternative: WhatsApp's
  rule, no switch: a mention does not break a group's mute when you muted your DM with its sender
  (the server knows both mutes; no new data).
- **D2. Bare-name trigger (iMessage).** Recommend `@` only (§3.1).
- **D3. The list: `@` mark vs "Ana mentioned you".** Recommend the mark.
- **D4. Privacy policy:** one clause saying the server can tell a message is a mention of or
  reply to you, to alert in a muted group. Existing behavior; the owner's wording.
- **D5. Old builds:** a name mention reaches builds before this one as a quiet row. Accept
  (recommended: post-1.0, builds update), or keep inserting `@username` (not iMessage).
