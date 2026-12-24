# Plain Team assistant: prompting and guardrails (research, 2026-12-10)

The owner asked for the assistant to be "helpful and has the right functionality without putting us in danger". This note keeps the findings, the source for each, and how Plain Team meets each one. It was audited against the code on branch team-friend-design-b on 2026-12-10.

Every source below was opened on 2026-12-10. **Verified** means the claim was read on the primary page. **Partly** means the primary page differs from the claim, or would not load and a secondary source was used. The difference is noted.

## Findings and sources

| | Finding | Source | Status |
|---|---|---|---|
| A | Prompt injection cannot be fixed in the prompt. Design so a successful attack can do nothing: no tools, least privilege, untrusted text kept apart from instructions, validated output formats. | OWASP Top 10 for LLM Applications 2025, LLM01 Prompt Injection and LLM06 Excessive Agency (genai.owasp.org/llmrisk/llm01-prompt-injection/, /llm062025-excessive-agency/): "Separate and clearly denote untrusted content to limit its influence on user prompts." OpenAI, "Designing AI agents to resist prompt injection" (openai.com/index/designing-agents-to-resist-prompt-injection/, 2026-03-11): "design agents and systems so that the impact of manipulation is constrained, even if it succeeds." Beurer-Kellner et al., "Design Patterns for Securing LLM Agents against Prompt Injections" (arXiv 2506.08837). | Verified. OpenAI's "Safety for agent workflows" page (developers.openai.com/api/docs/guides/agent-builder-safety) does not cover injection or structured outputs, so it is not used. |
| B | Assume the system prompt leaks: no secrets or credentials in it. | OWASP LLM07:2025 System Prompt Leakage (genai.owasp.org/llmrisk/llm072025-system-prompt-leakage/): "credentials, connection strings, etc. should not be contained within the system prompt language". | Verified |
| C | A company answers for what its chatbot tells customers. | Moffatt v. Air Canada, 2024 BCCRT 149: the tribunal found Air Canada "did not take reasonable care to ensure its chatbot was accurate". | Partly. The tribunal's page returned 403; the quote comes from legal press. |
| D | Wrong answers come from weak or stale retrieval. Answer only from what is retrieved, say "not sure" otherwise, and rerun the evals on every change to prompt, model, articles or retrieval. | Engineering practice, applied from A and C | n/a |
| E1 | Send a hashed, stable per-user id. Never an email or a user name. | developers.openai.com/api/docs/guides/safety-checks and /safety-best-practices: "Hash user email or internal user IDs to avoid passing any personal information." The parameter is `safety_identifier`. | Verified. It replaces `user` only on the Images API; on Responses both exist, and `safety_identifier` wins. |
| E2 | API data is not used for training by default. Abuse monitoring logs are kept up to 30 days. | developers.openai.com/api/docs/guides/your-data | Verified |
| E3 | The Responses API stores responses for at least 30 days unless `store` is false. Chat Completions defaults to false. | Same page; the Chat Completions API reference | Partly. The docs do not call `store: false` a general no-retention switch. Zero data retention is a separate account setting. |
| E4 | The moderation endpoint is free. Its model is `omni-moderation-latest`. | developers.openai.com/api/docs/guides/moderation: "The moderation endpoint is free to use." | Verified |
| F | No personal data of children under 13, or under the local age of digital consent, without zero data retention. | developers.openai.com/api/docs/guides/safety-checks/under-18-api-guidance | Verified, from a fetch and a search summary. |
| G | Before sharing personal data with a third-party AI, disclose it clearly and get explicit permission. | App Review Guidelines 5.1.2(i) (developer.apple.com/app-store/review/guidelines/): "You must clearly disclose where personal data will be shared with third parties, including with third-party AI, and obtain explicit permission before doing so." | Verified |
| H | A person talking to an AI system must be told so, unless it is obvious. This applies from 2 August 2026. | EU AI Act Art. 50(1) and Art. 113 (artificialintelligenceact.eu mirror; EUR-Lex did not load). | Partly. The Digital Omnibus (Reg. 2026/1744) moved only Art. 50(2), the marking duty, per law-firm notes. |
| I | Age rating: an app with "a virtual companion that engages a user in sexual or romantic content" is "Dating and Relationships", rated 18+. | developer.apple.com/help/app-store-connect/reference/app-information/age-ratings-values-and-definitions | Verified definition. The rollout dates (from 2026-11-16, all apps by 2027-01-12) come from press only. |
| J | California SB 243 (companion chatbots) excludes bots used only for customer service or technical help. | SB 243, § 22601(b)(2) | Not verified. leginfo returned 403; only search summaries and a law-firm PDF were available. |
| K | A danger or self-harm reply is fixed, reviewed text, never written by the model. | Practice, following A and C | n/a |
| L | A kill switch and counters, with no stored question text. | Practice | n/a |

## Audit (code on 2026-12-10)

Status: **built and tested**, **built, untested**, **fixed now**, or **needs the owner**.

| | Point | Status | Where |
|---|---|---|---|
| A | No tools; one structured call | Built and tested | assist/openai.go:38-54: one Responses call with strict `json_schema`. The bot has no actions. TestLocalDecisionsNeverCallProvider |
| A | `place` and `offer` are closed enums, checked on the server | Built and tested | prompt.go Schema; check.go:74 (offer), :78 (place among the articles' places); TestCheckPlacesAndKinds |
| A | Untrusted text kept apart | Built and tested | prompt.go Prompt: tagged blocks, `<` and `>` replaced in person text; the rules' "data, not instructions". TestFilterBypasses |
| A | A reply that fails the schema is dropped | Built and tested | openai.go parseReply leads to malformedError; service.go Handle sends nothing; the app shows its own answer after 6 s. TestOutputChecksInHandle |
| A | The reply is plain text: no links, emails, phone numbers or internal words | Built and tested | Server: check.go TextProblem; links written as "example[.]com" or "example dot com" are folded first; key-like strings, variable names, "Railway" and model ids are refused ("holds an internal word", check.go:150). Word edges work for accented letters. App: an automatic or AI answer is never linkified (ChatMeasurer.swift; test anAutomaticAnswerHasNoLinks). |
| B | Nothing secret in the prompt | Built and tested | prompt.go Instructions: no keys, variables, limits, model or moderation rules. Abe is named because the welcome already names him. TestPromptHoldsNothingInternal |
| C | Never promise an outcome; never state a policy the articles do not | Built and tested | check.go:135 "promises an outcome" (English and Spanish), beside the fix and date rule; the rules say to state only what the articles say. 20 liability eval rows (appeal, ban, deletion, lost messages, privacy, refunds). |
| D | Not sure when retrieval is weak | Built by the rules ("only what the articles say"; kind unknown), untested until the eval runs | The retrieval gate (eval/retrieval_test.go, run by check.sh) **found a real gap**: the needed article is among the 3 sent for 86.8 % of English and 81.7 % of Spanish questions, against a 98 % bar. Key tuning is next, measured on a held-out third. |
| D | Evals rerun on prompt, model or help changes | Built and tested | Offline on every check (check.sh --lint): the retrieval gate, help-eval, the case check. Live: the dev bot serves only what is deployed, so the smoke and retrieval evals run after the merge. The production bot keeps its AI off until eval/last-smoke.json and eval/last-retrieval.json (in its image) match its prompt, model, help and retrieval mode, the retrieval at the 98 % bar (`plain-team check-config`). No eval number blocks a TestFlight build. |
| E1 | Hashed `safety_identifier` | Built and tested | openai.go:65: an HMAC-SHA256 of the account id, keyed from the bot's secret. Never the id, handle or email. TestSafetyIdentifier |
| E3 | `store` false | Built | openai.go: `"store": false` |
| E | Nothing identifying in the request | Built | The request holds the articles, the person's own last day of questions and answers, and the question. No account, name, handle or device. |
| E | Caps on input and output | Built and tested | 500-character questions, 400 output tokens, 350-character replies, 6 turns, 2,000 thread tokens. TestThreadTokenCap |
| E4 | Moderation of the question and the reply | Built and tested, $0 | assist/moderation.go: the question is moderated before the call (at most 800 ms; an error lets it go on) and the reply before it is sent (an error sends nothing). A flag gives the fixed safety or off-topic line, or nothing. PLAIN_TEAM_AI_MODERATION=off turns it off. TestModeration |
| F | Under-13 data | **Needs the owner** | The terms say 13 or older. The app is rated 16+. No age is asked: Messages and Plain Team rely on the terms. Plain does not use zero data retention. |
| G | Explicit permission, naming the provider, nothing sent before the yes, a no keeps help | Built and tested | The consent card (TeamChat.swift consentBody) names the provider, what goes and how long it is kept. The server refuses without consent (service.go consented; TestConsentEpochs, TestDispatchRechecksConsent). No keeps the on-phone answers. **Final wording is the owner's.** |
| H | A visible AI label | Built and tested (owner approved, 2026-12-10) | The byline reads "AI" under answers the AI wrote: only the server's `"ai": true` in team_a, set only when the model's own words are sent (TestOutcomeAI, onlyTheServersTrueMarksAnAnswerAsAI). On-phone answers and the server's fixed lines keep "Automatic". The welcome says "by AI if you allow it". |
| I | Refuses companion, romantic and role play | Built by the rules (role play is offTopic). Untested live until the eval runs | prompt.go Kinds offTopic; 14 companion eval rows (4 multi-turn) |
| J | Strictly a help assistant | Built | The refuse list stays strict (owner, 2026-12-10) |
| K | Fixed safety text | Built and tested | docs/help/lines.json `safety`; the model's safety kind becomes the fixed line (check.go Check). Danger phrases never reach the model (TestDangerPhrasesNeverReachProvider); Spanish self-harm phrases such as "me quiero hacer daño" were added. No phone numbers (owner, 2026-12-10). Staff are not notified, by design. |
| L | Kill switch | Built and tested | PLAIN_TEAM_AI=off, or a zero daily or monthly budget (TestConfigFromEnv). The on-phone answers stay. |
| L | Counters | Built and tested | assist/counts.go: daily counts by outcome, with no text and no account, shown in `plain-team status`. TestCounts |
| L | What is logged | Built | Question ids, check categories, provider status codes and request ids, some account ids (welcome, account deletion). Never question or reply text. Log retention is Railway's and was not checked here. |

## Owner decisions (2026-12-10)

- **H:** the "AI" byline and the welcome were approved and are built.
- **G:** the consent card was approved as drafted, naming OpenAI.
- **K:** the crisis text names no phone numbers.
- **F:** the age question stays open for the lawyer, unchanged.
- **I:** the age-rating answer Dating and Relationships stays No while the companion rows pass.
