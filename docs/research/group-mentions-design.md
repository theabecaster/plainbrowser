# Group mentions: design

Lane `group-mentions`, 2026-12-09. Owner, 2026-12-09: "in group chats I should be able to tag
group members; see how iMessage does this and replicate, but fitted to our own style and feel."

**Bottom line.** Type `@` in a group's composer and the members show above the field; a tap
puts the person's name in the text as one unit, tinted. The name travels inside the encrypted
body as a range (UTF-16 offsets) with the account id, next to the plain text, so older builds
read the same words. Bubbles draw a mention as the person's current name, semibold, tinted on
incoming bubbles (no wash when it is you, owner 2026-12-10); a tap opens the person card. A mention of you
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

- **Pick:** marked text is confirmed first (`unmarkText`); the `@query` is replaced by the name
  and one space through `replace(_:withText:)` (one Undo step); the caret goes after the space.
  The name takes the mention's look at once (semibold, accent), no animation of its own. The name
  is `MentionDisplay.mentionName` of the person's shown name (the one helper every side uses:
  the text rules, line breaks as spaces, trimmed; a person with no name set is their bare
  username), so the words a sender inserts are the words rule (c) compares; at most 32 mentions
  a message (a pick past that inserts the name as plain text).
- **One unit:** Backspace with the caret at a name's end removes the whole name, through
  `replace(_:withText:)` so Undo brings it back as text (a second Backspace then deletes
  normally). A caret (no selection) never rests inside a name: moving into one from before it
  goes on to its end, from after it to its start (an arrow key crosses the name in one step, never
  bounces), and a tap inside goes to the nearer edge. A selection may start or end inside a name;
  replacing it turns that name to plain text. Typing directly after a name is plain text:
  `typingAttributes` go back to the field's plain style at every caret move. Any edit that
  touches the inside of a name (autocorrect, a paste over part of it) turns it back to plain
  text; the text stays.
- **Model:** each mention is an attribute on its characters in the field's own text storage
  (`.plainMention`, a token unique to that pick, so two names side by side never merge), so the
  text system carries it through every edit, whatever made it (typing, paste, marked text,
  autocorrect, dictation, undo). After each change, outside marked text, the field reconciles:
  a run whose words are no longer exactly its name, or whose token now covers two runs, loses the
  attribute and becomes plain text. Attributes are only ever written into the text storage in
  place (never by setting `attributedText`), so Undo, the selection and marked text survive. Then a mention survives only if its exact name
  still sits at its range. Styling is re-applied from the model, never read back from the field;
  no restyle while text is marked (Japanese, Chinese input), and caret snapping waits for the
  composition to end.
- **Send is one snapshot:** the field's text, its mentions (read from the attributes) and a
  revision number are taken together at the tap. Marked text is confirmed first (`unmarkText`).
  The composer trims the text and moves every range by what the trim removed
  (`ComposerMessage`); the engine never trims (the Share extension seals text as given, and the
  two must agree byte for byte). `reset()` and setting
  the text clear the mentions and bump the revision. Send's wait for a link's card compares the
  revision, not the text: picking another Ana changes the revision, so a waiting send is dropped
  as it is today when the text changes.
- **Undo:** iOS's undo restores text; a restored name comes back as plain text (the model only
  keeps what it can prove). Accepted.
- **Copy, paste, dictation:** copy gives the plain words. A pasted or dictated `@username` of a
  current member becomes a mention when the message is sent (the engine's existing `@handle`
  rule, now with a range), and the field shows it as plain text until then. Dictation that writes
  "@Ana" opens the suggestions like typing.
- **Drafts:** the `draft` table gains the mentions, bound to the draft's text as a message's are
  (`StoredMentions`): a draft comes back with its names as units, checked again against the
  current members (someone who left comes back as plain text).
- **Edit:** Edit loads the message as it is shown (`MentionDisplay`: current names, sent words for
  people who left) with its mentions as units at their shown places. An edit may add or remove
  mentions; it never pings (an edit is `control`, `notify` `none`). The length limits apply as for
  a new message (Send dims past them, as today).
- **Reply:** a reply carries its own mentions; replying already pings the author.

### 3.4 In the bubble

- **Words:** each accepted range (§4.4) whose sent words **named that person when the message
  came** (their name, their bare username, or `@username` as this phone knew them then, without
case, after NFC:
  `MessageMentions.wordsName`, kept with the range) is drawn as the **current** name this phone
  knows for them (profile name, line breaks as spaces, else username), with no `@`; so a rename
  shows the new name. A range over other words ("I approve this payment") keeps its sent words,
  styled and tappable as a mention of that person: nothing a sender hid under a range is ever
  replaced by a name, so the bubble, a quote, a report and an older build read the same words. A
  person who left or whom this phone does not know: the sent words, plain, no tap. In a DM ranges are
  ignored (plain text): mentions are a group's.
- **One transformation** (`MentionDisplay`, in MessagesCore so every reader shares it): from the
  sent text, its accepted ranges and the names, it builds the shown text and, in shown
  coordinates, each mention's span and each link's span. Links are found on the sent text first
  (a range overlapping a link was already refused, §4.4), then every span is shifted by the
  length changes of the names before it. A name whose substitution would not start and end on a
  grapheme boundary of the shown text (it would join a neighbour) keeps the sent words.
- **Look:** incoming bubbles: semibold in `Palette.accentOnPaper` (the link color's contrast on
  paper, AA in light and dark). Own bubbles: semibold in the own text color (Lagoon on the ink
  bubble fails contrast in light mode), as iMessage keeps white on blue.
- **You:** a mention of you looks like any other mention. It first had a soft accent wash behind
  the name; the owner had it removed on 2026-12-10. Own messages never highlight.
- **Tap:** asks the server nothing. Your own name opens your Passport; anyone else's the group's
  Info, where they are listed (opening a chat with them would tell the server, by its read
  position and visible signal). Since comment-person merged (2026-12-09), someone else's opens
  their person card (`PassportHost.commenterCard`), from the phone's own lists; the group's Info
  without a Passport or a username. A sent-words mention (person unknown) opens nothing (plain text). The tap wins over
  the bubble's own tap only on the name's glyphs, as links do today.
- **VoiceOver:** the message reads its words as shown; each mention adds a custom action
  "Open Ana Martín".
- **Motion:** none of its own. A message arriving rises as every message does
  (`Motion.content` + `rowRise`); a pulse or bounce on the name would decorate (ui-motion §1.2).
  iMessage's send animation is not copied.
- **Emoji-only:** a message whose text is only a mention is a normal bubble, never
  "emoji-only".
- **Notifications:** the body is the shown text, built by the same `MentionDisplay` from the
  snapshot's names (and your own name for a mention of you), so the alert and the bubble say the
  same words.
- **Quotes, edit history, the list's line, copy:** quotes, earlier versions and the list's line
  are the sent words, plain (short reductions; never an alert). Copy copies the shown words.
- **Hidden messages and Hide Media:** unchanged: a covered message shows nothing, mentions
  included. A hidden message's notification says "Hidden message".
- **Search:** Messages has no message-text search; the list's search finds chats by name. Nothing
  to change.

### 3.5 The chat list

A group with an unread message whose ping stood for you (a mention of you or a reply to you,
after the server's cap: the stored `mentions_me`) shows an `@` (`Glyph.mention`, `at`, accent,
the status size) before its unread count, muted or not, until read. An edit does not change it. The line under the name stays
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
| On a build before this one | yes (a name mention) | The message shows. The Mentions row arrives **passive and silent** when its NSE runs (in a muted group too: a visible row and a badge count where a normal message would have pushed nothing) (it cannot see `@handle`, so it lowers the ping); if the NSE is killed or times out, iOS shows the server's original payload ("New message", with the server's sound), as for every push today. A reply to you still alerts. A typed `@username` alerts only in a text message: old builds check captions for nothing |

**No new switch.** Recommend: no "Notify Me" (iMessage) or per-chat mention mode (Signal).
WhatsApp and Telegram ship none; the rule is already stated where Mute is chosen; the hourly cap
bounds a noisy member; Leave and Block remain. Owner decision D1 holds the alternative.

### 3.7 No `@everyone`

Left out of v1: the shortcut only. Mentioning every member by name stays possible, and each
reader's bound (§4.6) holds for it; the whole-group fan-out of one message is accepted. iMessage
has no `@everyone` either, and a one-tap way to break everyone's mute invites using it.

## 4. Protocol

### 4.1 The body

`text`, `card`, `media` and `file` bodies (the message's text or caption) and `edit` bodies of
mode `text` gain one optional member:

```json
"mention_ranges": [{"a": "<account id>", "s": 6, "l": 3}]
```

- `s`, `l`: start and length in **UTF-16 code units** of the body's `text` member as sent (it is
  already NFC and control-free, §9 text rules).
- `text` bodies keep `mentions` for the ranges whose words are a typed `@username` (the only
  ones a build before this one can ping, by its `@handle` rule); a picked name's id is not listed
  there (it could not help an old build). Other kinds gain only `mention_ranges` (no
  build reads `mentions` there).
- **A replacement replaces both.** An `edit` (mode `text`) carries the new text's ranges; an edit
  without `mention_ranges` (an older build's) means the new text has none: the old ranges never
  outlive the text they counted. The engine's own caption edit (`BodyEncoder.replacingText`)
  removes the old member and writes the new one. The history log's snapshot record (§9C kind 2)
  stores the ranges inside the same JSON object as the text they count, so a restore never pairs
  one with the other's revision; a snapshot without them has none.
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
- Every piece is cleaned, the names included; the spaces around a name stay.
- A typed, pasted or dictated `@username` of a current member, outside a range, becomes a range
  over those characters (today's rule, now visible), except inside a web address and when a `.`
  and a letter or digit follow it (`ana@x.com`, `@ana.dev`: an address, not a mention).
- Only current members other than yourself, never someone you blocked (neither picked nor typed:
  no range, no `mentions`, no `ping`); picked names first, then typed `@username`s, at most 32.
  The 32 cap is the sender's and the parser's (a list over 32 is dropped whole); readers'
  validation has no cap of its own, so the app's ping, the NSE's and the bubble never differ by
  which ranges a cap cut.
- The sender runs the receiver's validation (§4.4) on the final text; a range it would refuse
  (a combining mark typed right after a name joins it to the name) goes as plain words.
- **Byte budget.** A body stays within 15,000 bytes (§8): when the text and its ranges would pass
  it (with room kept for a card picture's ref still to upload, 3,200 bytes), the engine drops
  ranges, typed `@username`s first, then names from the end, until it fits, then recomputes `mentions` and who gets
  `ping` from the ranges left, and their words go as plain text; the sender's own bubble shows
  exactly what went (stored from the same final set). A body over the limit with no ranges at all
  is today's case, handled as today (this feature adds nothing to it).
- `notify` `ping` to every mentioned member, as today (`pingAccounts`).

### 4.3 Recipient rules: when `ping` stands [recipient, NSE]

`ping` stands for the reader when (a) the reply target is its message (unchanged), or **(b+c)
one accepted set names it**: the sender's ranges (in a group only) and, from a `text` body whose
`mentions` lists the reader, each `@` + its current handle the text spells (the old rule, now a
range), validated together by §4.4 (supplied ranges first where they overlap; never inside a web
address), and one of them names the reader with sent words that are its current shown name or
`@` + its current handle (compared without case, after NFC). (c) is (b)'s
rule for names: a sender cannot make a mention of you alert unless your name is the words the
range covers, so an alert never comes from hidden or unrelated words (a zero-width space, "pay
now"). It applies to `text`, `card`, `media` and `file`, **in a group only**: in a DM no mention, by
range or by `@handle`, keeps `ping` (the message is already to the reader; before this design a
DM's `@handle` moved it to the Mentions row, which only lowered its sound gate). The app learns the
kind from its membership chain (`OpeningContext.isGroup`), the NSE from its snapshot, which also
gains your own shown name (`self_name`) beside `self_handle`. The notification's
`mentionsCurrentUser` comes from the same set, never a raw scan of the text. A recipient still never raises a value. Accepted: a sender whose phone has not yet heard
your new name mentions you quietly until it has.

### 4.4 Validation [recipient, NSE]

The JSON rules of §9 apply to the whole body as before, ignored members included: a fraction, an
exponent, a negative number or a duplicate name anywhere is `malformed` on every build, old and
new alike, so they never disagree; senders never write one. Within a body that passes them, ranges
are dropped as a whole (the message shows its plain text, never `malformed`, never lost) when
`mention_ranges` is not an array, has more than 32 entries, or the `text` member is not already
clean: compared scalar by scalar with its sanitized form (not with `String`'s `==`, which treats
"e\u{301}" and "é" as equal though their offsets differ). Then, in this order, the same on every device:
(1) each entry alone: dropped when its `a` is not a lowercase UUID, its `s` or `l` is not an
integer, `l` is 0 or over 256, `s + l` passes the text's UTF-16 length, either end is not on a
grapheme cluster boundary of the text, its words hold a line break or nothing but whitespace,
or it overlaps a web address that spells its scheme ("https://…") in the sent text (the bubble's
own detector); a bare "robin.dev" the detector also finds is a link only where no range covers it,
since a person may be called that;
(2) the rest sorted by `s`, then `l`, then place in the list (one total order), each dropped
when it overlaps one already kept;
(3) for the reader, those naming an account that was not a member at the envelope's
`membership_version`, or the sender, are dropped (the app checks its member rows, the NSE its
snapshot). The result is **one
accepted set**, computed by one function in MessagesCore, which the app's ping decision, the NSE's
ping decision and the bubble all use: a mention that alerts is always a mention that shows.

**Accepted limit, Unicode versions.** Grapheme boundaries come from the device's own Unicode
tables. Two OS versions can disagree for a sequence one of them does not know (a new emoji), so
one phone may show a range as plain text where another highlights it. Each phone decides its ping
and its look with the same tables, so a phone never alerts for a mention it does not show. As for
reactions (§9), senders never put a range edge inside a character their own OS calls one. Unknown members of a range
object are ignored. Clients never trust `mentions` without a matching range or `@handle`.

### 4.5 What the server learns

**No new identifying data.** No new server field, no new push key, no new header value:
`mention_ranges` lives only inside the sealed body. Residual, already present for any longer
text: about 60 bytes a mention can move a body into the next padding bucket, and past 2,064 bytes
of ciphertext a push carries a fetch hint (`f`) instead of the envelope (`e`), so the server can
see a message is larger and, by the fetch, roughly when it was opened. Neither names who was
mentioned; the per-recipient `ping` below does, as it does today. The server already learns, per recipient, that an envelope is
`ping` (a mention of them or a reply to their message; a `ping` to two or more people is
necessarily a mention, so for those it learns who was mentioned, as it does today for a typed
`@username`), counts it and keeps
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
- Server: ping-bearing messages per sender per conversation (one message counts once, however
  many it mentions; a reply to you counts the same), 3 a clock minute (existing) **and 10 a clock
  hour (new)**, the limiter's fixed windows; past either, every row of that message is `normal`.
  In a muted group a normal message pushes nothing, so one member can break a mute for any one
  reader at most 10 times in a clock hour (20 across an hour's edge), sounding at most once per
  30 s. The minute is checked first; a message it caps does not count toward the hour. One
  message mentioning everyone reaches each person once: the bound is per reader, which is what a
  muted reader feels.
- Mentions of someone who left, blocked people, or yourself are never sent; in a DM ranges never
  alert.

### 4.7 Compatibility

| Sender | Reader | Result |
|---|---|---|
| New | Old build | Reads `text` unchanged (it holds the names), ignores `mention_ranges` (unknown members are ignored, §9). A name mention does not ping it (no `@handle`, see §3.6 for the NSE's limits); a typed `@username` still does in a `text` body, never in a caption (old builds read `mentions` only there). An edit shows its new words; history records keep the raw body |
| Old | New | No ranges: `@username` of a member listed in `mentions` is shown as a mention range over those characters, drawn as the current name; pings as today |
| New | New, `mention_ranges` fails range validation in an otherwise valid body | Plain text, the message stands (a body breaking §9's JSON rules is `malformed` on every build, as before) |
| Snapshot records (history kind 2) | | The stored message's JSON gains `mentionRanges` (bound to its text by a hash, `StoredMentions`); a reader without it ignores the key and shows plain text |

## 5. States

| State | Shows |
|---|---|
| Group, `@` typed at a word start, matches | The suggestions (§3.2) |
| DM, read-only chat, editing a message's caption where Edit allows | DM and read-only: never. Editing: yes |
| `@` inside a word (an address) | Nothing |
| A member leaves while the list is open | Their row goes (`Motion.quick`); a picked mention of them drops to plain text at send |
| Mention of a member who left | Sent words, plain style, no tap |
| Mention of you | Mentions row; `@` mark in the list until read |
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
  styles and tap ranges; own vs incoming, a mention of the user has no wash.
- **Server:** the hourly cap in `TestPingCap`.
- **UI (fixtures, `-PlainTestMessages`):** type `@`, see the list, filter, pick, send, see the
  mention in the bubble; tap it, the card opens; Backspace removes the unit; a mention of you
  looks like any mention; a member who left shows the sent words; a hardware Return picks.
- **Captures:** matrix rows se, 17, max, duo-outer, duo-inner, 17-dark, 17-ax3 (no RTL row
  exists); frame strips of the list appearing and leaving and of a mention arriving.
- **Perf:** signposts `messages.mention.suggest` (from the `@` keystroke to the list's first
  frame), `messages.mention.pick`, `messages.mention.open`; `messages.send` exists. Hitches while
  typing with the list open (a UI perf test).

## 7. Privacy policy

No change from this feature: the policy already says "in a muted group, only a mention of you or a
reply to you does", and no new kind of data leaves the phone. One extension of an existing signal:
`ping` now also marks a mention in a photo's or file's caption (before, only in a text message). Noted for the owner (D4): the policy does not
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
5. FeatureUI: measurer and cell (shown words, styles, taps, actions); the list's `@` mark.
6. ShellUI: the adapter, the tap to the person card (comment-person's seam; needs that lane
   merged first, or merged into this branch), fixtures for captures.
7. UI tests, signposts, docs (decisions, state-rules, ui-reference, protocol §8/§9, api §15),
   captures, strips, reviews.

## 9. Owner decisions

Decided by the lead, 2026-12-09, as recommended:

- **D1. A switch for mentions in muted chats: none.** A mention of you alerts in a muted group,
  capped at 10 an hour per sender (§4.6); Leave and Block remain. WhatsApp's DM-mute rule was the
  alternative, not taken.
- **D2. Trigger: `@` only** (§3.1). A bare typed name never opens the suggestions.
- **D3. The list: the `@` mark**, not "Ana mentioned you".
- **D4. Privacy policy: no change.** The server learns nothing new: `ping` already marked a mention
  of you or a reply to you before this feature.
- **D5. Old builds: accepted.** A name mention reaches a build before this one as a quiet row (and
  a caption mention likewise); the words always arrive, and builds update through TestFlight and
  the App Store.

## 10. Review history

| Round | Reviewer | Blocking | Handling |
|---|---|---|---|
| 1 | Codex | 8 | All taken: JSON rules stay global; old-build limits stated (D5); one accepted range set with links refused; scalar-exact sanitize check; one display transformation; send as one snapshot with a revision; text and ranges replaced together and bound by hash; byte budget drops ranges from the end. Minors: captions per kind, clock-hour windows, Unicode-version limit, narrowed privacy claim |
| 1 | Neon | 16 | Taken: (c) requires your own name or handle as the range's words (no alert from hidden or unrelated words) and the notification shows the same words as the bubble; ranges ignored in DMs; blocked people never mentioned or pinged; `@username` scanning skips addresses; a fixed validation order; caret crosses a name in one step; marked text confirmed before a pick, Undo-safe replacement, `typingAttributes` reset; drafts keep mentions; Edit loads shown words; hour cap after the minute. Restated, not changed: old-build quiet rows (D5); the per-reader bound for a message that mentions many; Unicode-version differences (accepted limit) |
| 2 | Codex | 5 | Taken: the old `@handle` rule and the ranges are one accepted set (links and conflicting ranges cannot alert); a name is drawn only where the sent words named that person on arrival, other words stay as sent; exact edit tracking with a conservative fallback; budget recomputes pings, today's case unchanged; total order. The fifth was code it read mid-edit (now in step with the doc) |
| 2 | Neon | 8 | Taken: names drawn only where the words named the person (B1, with Codex 2); overflow-safe bounds, link and blank checks before overlap, total order (B4); only explicit `https://` addresses refuse a range, a bare domain yields to a mention, the shared detector documented as thread safe (B5); names sanitized inside the display and its input validated (B6); the old rule goes through the one set (B2); one name helper on every side (B3); mentions anchored as text-storage attributes, not text diffs (B7); `MentionedText` bounds, clean-then-trim, and only the affected name dropped (B8). Minors: old-build muted rows stated, `mentions` lists typed handles only, captions' `ping` noted, budget drops typed handles first |
| 3 | Codex | 4 | Taken: no mention pings in DMs at all, the kind passed explicitly to every check; no reader-side cap (the set is the same whoever computes it); a dropped name's words merge with their neighbours before cleaning again; room reserved for a card picture's ref. Minors: `mentionsCurrentUser` only from the set; over-budget base bodies are today's case |
| 3 | Neon | 4 | Three were already closed by the round-3 code (the old raw `@handle` check removed, no reader-side cap, DMs gated); fixed: one name helper with the bare-username fallback on every side (`MentionDisplay.mentionName(name:handle:)`), names stripped of line and paragraph separators and refused when invisible, a dropped name's words merged before cleaning again and a composition on either edge found. Minors: `\r` and separators refused in ranges, explicit addresses found without a dot, wording |

Design rounds stop at three (lane rules). The last open items of both reviewers were code-level
and are fixed in the step-1/2 code; the code review rounds check them again on the built branch.

### Code review

| Round | Reviewer | Blocking | Handling |
|---|---|---|---|
| 1 | Codex | 5 | Fixed: a tap makes no lookup; media captions' budget updates pings and the sender's ranges together; drafts keep their names before members load; DMs send no mention and their rows keep the server's level; history records go through the `ping` rule. Kept as a limit: a held message (key change) re-checked after release keeps the sender's `ping` (the queue row's lowered value is not stored; pre-existing). Minors fixed: edits checked at their own version, Backspace on a multi-unit last character, Copy copies the shown words |
| 1 | Neon | 9 | Fixed: DM sends; media budget; catch-up copies refit and drop pings edited away; edit version; Backspace guards; arrows cross from either edge whatever the character; `setText` bounds; drafts; no restyle unless a name changed, the list animates only when its people change and measures only the rows it shows. Minors fixed: re-show from what is drawn, Escape skips picked names, every line separator ends a query, one cap constant, a picked member with no stored handle stays pickable, the trim's lead counted by scalars |
| 2 | Codex | 3 | Fixed: a tap opens the group's Info, not a friend's chat (whose visible signal and read position would tell the server); a caption's pings always follow its final ranges, written only if the caption is still the message's; held and history-log messages never count as a mention or a reply (their lowered value is not kept: lower, never raise). Minors: restored drafts' ranges go through the composer's checks; a pasted name is plain text (the field pastes no attributes) |
| 2 | Neon | 4 | Already closed by the round-2 fixes: DM media (the only caller gates first), caption pings, held replays. Fixed: an older sender's `@handle` gives one range per person (a thousand repeats are one mention, the same set for every reader); a pick always restyles; the blocked read fails closed. Minors left: Undo brings a deleted name back as words; the case-insensitive compare uses no locale (non-localized already) |
| 3 | Codex | 3 | Fixed after the round, not reviewed again (rounds stop at three): a message from the Share extension goes as the extension sealed it (no ranges, no `ping`), so a seal made in the app is the same bundle; the caption check covers its names as well as its words; an acknowledged edit keeps the version its ranges were checked at. Minor left: Undo |
| 3 | Neon | 2 | One a misread (`storeMedia` gets ranges only from the group-gated `store`, as Codex confirmed). Fixed, not reviewed again: a caption changed while its body was made is made again on the next look, never left waiting |
| 4 (merge-up) | Codex | 1 | The round-3 fixes and the merge with dev's paste. Fixed: an edit's ranges keep the version they were checked at from the outbox row itself (`OutboxContent.mentionVersion`), not the message row a remote edit may have replaced; a caption's final write keeps its version. Minors: Undo restores only people still offered (or members not loaded yet). Left: Undo after a paste over part of a name returns the words, not the name (UIKit's Undo does not restore the token removed from the rest of the name) |
| 4 (merge-up) | Codex, second pass | 2 | Antigravity (Neon) was out of quota, so a second Codex pass ran. Fixed: words pasted beside a photo are dropped when the field's names changed while they were read (the composer's revision, not only its text); the edit version (same as above) |
| 5 (merge-up) | Codex | 1 | Fixes confirmed closed. Left as said: an edit queued by a build without `mentionVersion` falls back to the row's version; only unreleased builds of this branch queued edits with ranges |
| 5 (merge-up) | Neon | 2 | Round-3 fixes and the version fixes confirmed closed. Fixed: words pasted beside a name take the field's plain look, not the name's; Undo tells members not loaded yet from a group with no one left to offer (`mentionPeopleKnown`). Minors left: the cap is checked before a removed name leaves in the same change (32 names, an edge); the UI test's tap point can miss a name that wraps at AX4 and AX5 (the matrix runs AX3); the acknowledgement check waits a fixed 300 ms |

