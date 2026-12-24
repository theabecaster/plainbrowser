# Show All's reach beyond what is loaded: what the store must give first (2026-12-10)

The starting point for a later lane (lead, 2026-12-10). Today Show All shows the hidden messages
loaded at the tap (and, from the chat's gallery, the ones the gallery has loaded); what pages in
later comes covered, with its own Show All. The lead asked for more: every hidden message of the
chat that exists at the tap, so an older page read later, or the gallery, shows it too, while a
hidden message that arrives after the tap stays covered.

The hidden-rework lane built that four ways in one evening, and Codex review rounds 30 to 38
(`build/hidden-rework-proof/reviews/`) found a hole in each. None of them is a bug in one line:
the store does not record what the rule needs. This note lists the holes and what the store
would have to keep. Design first, then build (lead).

## The rule, stated precisely

After Show All at time T, a message M shows without a new tap if and only if:

1. M was in this phone's store at T (not a new arrival, not one a new phone's history brought in
   after T);
2. M was hidden at T: marked, or carrying media while its chat had Hide Media on;
3. M's hiding has not ended since T (an Unhide, Hide Media turned off), even if it began again
   (a Hide after an Unhide is a new Hide, so it covers);
4. the visit has not ended (Hide Again, leaving, the background), and the user has not hidden
   the last shown message (that ends the unlock: owner, 2026-12-10).

Every attempt failed on 1 or 3 because the UI sees the store only as snapshots, and nothing in
a snapshot tells when a row came in or whether a mark was taken away and set again in between.

## The six holes

1. **"In the store at T" has no stable measure.** A sender's date says nothing (a late delivery
   carries an early date). `message.sort_key` is the chat's order, not arrival: the new phone's
   history log inserts older messages with low keys after T. The row id (`message.id`) is
   arrival order, but the table has `INTEGER PRIMARY KEY` without `AUTOINCREMENT`
   (`MessagesSchema.swift`), so SQLite can reuse the highest id after a delete, and a photo that
   arrives after T can take an id that was there at T. History pages load by `sort_key`, so a row
   imported before T can also sit above the newest loaded row and be left out by a row cutoff.
2. **A mark's history is invisible.** `hidden_mark` holds the current set only. An Unhide then a
   Hide of the same message (on another device, or here and on another device) leaves the same
   row, so a snapshot before and after looks unchanged, though the second Hide is new and must
   cover. The UI's observation also coalesces changes (`MessagesObservation`), so even
   watching every change misses the pair.
3. **Hide Media has the same problem.** Off then on between two looks is invisible; media
   reached by Show All while it was on must cover after it is turned off and on again.
4. **A row's content can arrive after the row.** A message waiting to be opened (undecryptable)
   is a row at T without media; history or a retry later fills the same row with a photo. Under
   Hide Media it then counts as "media hidden at T" though nothing was hidden at T.
5. **Reading the store at the tap is asynchronous.** A store read started at the tap ends later;
   what arrives or changes in between enters the snapshot, and a visit that ends meanwhile (the
   background) must drop the read. Marks can also exist before their message (a new phone
   receives the settings record first), so a mark id alone is no proof the message was there.
6. **Grants outlive their reason outside the loaded window.** A message shown by a tap or Show
   All that scrolls out of the loaded history, and is then unhidden and hidden again elsewhere,
   keeps its grant: the conversation only sees the transitions of what it has loaded. A quote of
   a message not loaded can never tell either way.

## What the store would need

- **An arrival number per message that is never reused:** a store-wide counter (in the store's
  meta table, or `AUTOINCREMENT`), set when the row is inserted and set again when a row's
  content first arrives (hole 4). History imports take a new number (they arrive now).
- **A revision per hiding change:** every Hide (a `hidden_mark` row) takes a new number from the
  same counter; an Unhide removes it, and a later Hide makes a new row with a new number. Hide
  Media keeps the number of its last turning on.
- **The counter's value at the tap, synchronously:** the conversation knows it from its last
  read (a value it already holds, so nothing after it is counted).
- **The rule then reads:** M shows if `arrival(M) <= T` and (`markRevision(M) <= T`, or Hide
  Media's revision `<= T` and M carries media). Revisions after T mean a new Hide; a missing
  mark means no hiding. No snapshot, no observation of transitions, the same answer for the
  chat, an older page, the gallery and a quote (which needs its target's two numbers).
- **Sync:** marks arrive from the account's settings record; the revision is this phone's own
  (when it applied the change), which is what "after the tap" means here.

## Tests the lane should start from

One per hole: a late delivery dated early; a history import below the loaded window after T; a
deleted top row and a new photo reusing its id; Unhide then Hide between two reads, here and
from another device; Hide Media off and on; an undecryptable row filled with a photo after T; a
visit ending during the read; a shown message scrolled out, then Unhidden and hidden elsewhere;
a quote of an unloaded target. The fixtures need arrival numbers and revisions too.
