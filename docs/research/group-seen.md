# Who has read a message in a group: how Instagram does it (2026-12-09, group-seen lane)

Owner, 2026-12-09: "For group chat read we should indicate who has read it the way Instagram
does, research it and use the same method."

## What the sources say

Instagram documents almost none of this. Its Help Center and Meta's announcements cover the
read-receipt switch, not how a group shows who read what. The details below come from recent
third-party write-ups, and from Messenger, whose inbox Instagram's direct messages share (same
backend since 2020, same "seen heads" lineage). Where a source is thin, it says so.

| # | Question | What sources say | Source (date) |
|---|---|---|---|
| 1 | What shows under a group message | Small profile pictures of the members who opened it, stacked; no "Seen" word in the face version | view-ig-story.com blog (2026-05-30); Messenger's "face pile" since 2014 (TechCrunch, 2014-12-19) |
| 1b | ...or text? | "Seen by" with names, or "Seen by everyone" | rizr.me (2026-09-06, updated 2026-11-12) |
| 2 | Where each marker sits | Under the last message that person read, so people sit at different messages (Messenger's per-person seen heads) | TechCrunch (2014-12-19); Pronto's help page describes the same pattern (undated) |
| 3 | How markers move | Not described anywhere | none |
| 4 | Many members | A cap of faces then a "+" count, a tap for the full list (one unverified blog); large Messenger groups fall back to "seen by" names and a count | search summaries; techlicious.com reader comment (undated) |
| 5 | Tap or long press | Not described by any official source; Messenger on the desktop shows the time on hover over a face | techlicious.com comment (undated) |
| 6 | 1:1 versus group | 1:1: "Seen" (with a time) under the last message you sent. Group: faces | view-ig-story.com (2026-05-30) |
| 7 | Sender versus other members | Not described | none |
| 8 | Read receipts off | Instagram added the switch (all chats or per chat) in March 2024. Turning yours off also hides others' from you | about.fb.com/news/2024/03/instagram-dm-updates (2024-03-04, updated 2024-04-03); help.instagram.com/iphone-app/1586876252167004 (undated); view-ig-story.com (2026-05-30) |

**Where sources disagree.** Faces (view-ig-story, the Messenger lineage) versus "Seen by" names
(rizr.me). Both are probably true at different sizes or app versions: the names read as the
long form of the same row. Whether the receipts switch covers groups at all is stated three ways
(it does; it does not; a group member cannot hide their face per chat).

## The method Plain follows

Inferences are marked *(inferred)*: nothing public confirms them, and they are what Messenger and
Instagram most plausibly do.

1. **A face per person, at the last message they read.** A small round picture of each member
   sits under the last message that member has read, at the trailing edge, overlapping the next
   one by a little. Different people sit at different messages. Own and others' messages both
   count: the face goes under whichever message was last.
2. **It moves, it does not pile up.** When someone reads on, their face leaves the older message
   and appears at the newer one *(inferred: a glide, as Messenger's heads move)*.
3. **Not at your own message.** A member who wrote the last message they read shows no face
   there: their own bubble and avatar already say it *(inferred)*. You never see your own face.
4. **Many members.** Up to four faces, then "+N" *(inferred cap; the "+" count is weakly sourced)*.
5. **The detail.** A tap on the faces lists who they are *(inferred; no source shows a list with
   times in groups, so Plain shows names, no times)*.
6. **1:1 is unchanged.** "Read" under the last message you sent stays the DM's way, as Instagram
   keeps "Seen" there.
7. **Everyone sees everyone's faces**, not only the sender of the message *(inferred: a face pile
   under someone else's message is the whole point of the row)*.
8. **Read receipts off.** You send nothing, and you see nobody's faces (Instagram's reciprocity,
   applied to groups as Plain already applies it to DMs and typing).

## Sources

- https://www.view-ig-story.com/blog/how-to-tell-if-someone-read-your-instagram-dm (2026-05-30)
- https://rizr.me/en/blog/how-to-see-read-receipts-instagram (2026-09-06, updated 2026-11-12)
- https://about.fb.com/news/2024/03/instagram-dm-updates/ (2024-03-04, updated 2024-04-03)
- https://help.instagram.com/iphone-app/1586876252167004 (undated)
- https://techcrunch.com/?p=1097080 (Messenger face pile, 2014-12-19)
- https://www.techlicious.com/tip/how-to-tell-if-your-facebook-messages-have-been-read (reader comments, undated)
- https://support.pronto.io/en/articles/2870351-read-receipts (undated; another app, same pattern)

To settle the inferences, someone would look at a group in the live Instagram app.
