# Plain Team: finding the right article (retrieval), 2026-12-10

The bot sends the model the articles its search picks. The gate: the article a question needs is among those sent, for at least 98 % of questions the search was not tuned on.

The bar blocks two things only: turning the assistant's AI on in production (the bot's production AI gate, `plain-team check-config`; `docs/research/team-friend-design.md` §12.2), and this lane's "done". It never blocks a TestFlight build.

## Where it stands

BM25 over title, keys and body, k=3:

| Set | Rate |
|---|---|
| Tuning cases (keys were tuned on them) | 98.8 % |
| Held-out third | 92.0 % |

The held-out third is now spent: it was measured twice, and about 30 of its misses were seen. All earlier cases now count as tuning cases.

## Published work

Each source was opened on 2026-12-10. The Elastic and Anthropic pages were read through a summarizing fetch; the RRF paper was read as a PDF.

| | Finding | Source | Status |
|---|---|---|---|
| 1 | Fuse keyword (BM25) and dense rankings by reciprocal rank fusion. It uses ranks only, needs no score calibration, and has a constant k=60. | Elastic, "Hybrid search" (elastic.co/search-labs/blog/hybrid-search-elasticsearch): RRF "doesn't require any score calibration or normalization". Elastic RRF reference: `rank_constant` "Defaults to `60`". Cormack, Clarke, Büttcher 2009 (cormack.uwaterloo.ca/cormacksigir09-rrf.pdf): "k = 60 was fixed during a pilot investigation"; "the choice was not critical". AWS Builder, "Hybrid search and reranking: what each one actually buys you". | Verified |
| 2 | Adding a short context to each chunk before embedding and BM25 cuts retrieval failures. | Anthropic, "Introducing Contextual Retrieval" (anthropic.com/news/contextual-retrieval): failures at top 20 drop by 35 % with contextual embeddings, 49 % with contextual BM25 added, and 67 % with reranking. | Verified as reductions. The absolute rates 5.7 → 3.7 → 2.9 → 1.9 % fit those reductions but were not seen as quoted text. |
| 3 | Index likely questions with each document (doc2query). Generated queries in other languages help cross-lingual dense retrieval. | Nogueira et al., "Document Expansion by Query Prediction" (arXiv 1904.08375). Zhuang, Shou, Zuccon, "Augmenting Passage Representations with Query Generation for Enhanced Cross-Lingual Dense Retrieval" (arXiv 2305.03950, SIGIR 2023). | Verified |
| 4 | HyDE: the model drafts a hypothetical answer, which is then embedded. One more model call per question. | Gao, Ma, Lin, Callan (arXiv 2212.10496) | Verified. Not planned. |
| 5 | Multilingual retrievers favour other-language documents, so Spanish is measured on its own. | arXiv 2604.05684 ("prioritize unrelated English documents") | Partly: this is a language bias; no primary source for a plain score gap. |
| 6 | A search hit is not answer quality. | eRAG (arXiv 2404.13781): relevance-label evaluation "shows a small correlation" with downstream RAG performance. | Partly: a general critique, and the evidence is mixed. We report both numbers. |
| 7 | text-embedding-3-small is much better across languages than ada-002. | OpenAI (openai.com/index/new-embedding-models-and-api-updates): MIRACL average 44.0 % against 31.4 % for ada-002 (3-large: 54.9 %). | Verified |

**What we take from them:**
- Hybrid search with RRF, not embeddings alone, so exact control names still match.
- A context line per article, and generated questions in English and Spanish indexed with it. These cost nothing per question and are tried first.
- No reranker call and no HyDE. The answering model already reads the k articles; sending 4 or 5 is the cheaper test.
- Spanish is measured on its own.
- The end-to-end eval is reported beside the search rate.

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
