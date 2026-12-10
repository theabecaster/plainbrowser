# Plain Team: finding the right article (retrieval), 2026-12-10

The bot sends the model the articles its search picks. The gate: the article a question needs is among those sent, for at least 98 % of questions the search was not tuned on.

## Where it stands

BM25 over title, keys and body, k=3:

| Set | Rate |
|---|---|
| Tuning cases (keys were tuned on them) | 98.8 % |
| Held-out third | 92.0 % |

The held-out third is now spent: it was measured twice, and about 30 of its misses were seen. All earlier cases now count as tuning cases.

## Published work

(Sources checked on their primary pages: see below. To be filled from the source check before any retrieval code is used.)

## The fresh set, locked

- **File:** `build/team-friend-design-proof/fresh-set/fresh.jsonl`. It is outside git and read-only.
- **Size:** 331 questions, 200 English and 131 Spanish, covering all 121 articles.
- **sha256:** `78efc40e414196aa905531d113a68b979dabd46763081b70925dc08b67a17550`
- **Written by** a helper that saw only the articles with their keys removed, and the app's control names. It never saw the keys, the cases or the code.
- **Measured once,** with the rule below, by the eval runner's `-lock` and `-once`. Nobody reads it before then.

## The rule, written before any measurement on the fresh set

The configurations, cheapest first:

| | Configuration | Cost per question |
|---|---|---|
| A | BM25 + each article's context line + generated questions ("asks"), k=3 | none |
| B | A + embeddings (text-embedding-3-small), fused by reciprocal rank fusion (k=60, top 20 of each list), k=3 | about $0.0000004 |
| C | B with k=4 | about $0.00003 more model input |
| D | B with k=5 | about $0.00006 more model input |

Steps:
1. Measure every configuration on the tuning cases only: all earlier cases, the device and release rows included.
2. Pick the first configuration, in the order A, B, C, D, whose tuning rate is at least 98.5 % overall and at least 97.5 % in Spanish.
3. If none reaches that, pick the one with the highest tuning rate overall. A tie goes to the earlier letter.
4. Measure only the picked configuration on the fresh set, once. Report the number whatever it is, overall and per language.
5. If A is picked and passes, embeddings stay off and no new cost is spent.
6. Report the end-to-end eval beside it: right answer or honest not-sure, and wrong answers. A search hit is not a right answer.
