package assist

// What the bot's flag log keeps (team_flags.go; docs/decisions.md, "The
// flag log"): why the model's reply was refused, and the answer's metadata.
// Never words: the reason names a check, a stage or a moderation route, and
// the metadata is article ids, the build, the language, the prompt hash and
// the moderation's categories.

// The flags the assistant raises (Outcome.Flag).
const (
	// FlagRefusal: the provider refused to answer.
	FlagRefusal = "refusal"
	// FlagMalformed: the provider's reply did not parse.
	FlagMalformed = "malformed"
	// FlagModerationReply: the moderation flagged the model's reply.
	FlagModerationReply = "moderation_flag_reply"
	// FlagChecks prefixes a check's category: "checks:link".
	FlagChecks = "checks:"
	// FlagModerationQuestion prefixes the line a flagged question got
	// (moderationLine): "moderation_question:safety", ":reportBlock" or
	// ":offTopic".
	FlagModerationQuestion = "moderation_question:"
)

// FlagMeta is an answer's metadata for the flag log: no words, no account.
type FlagMeta struct {
	Articles   []string `json:"articles"`
	Build      int64    `json:"build"`
	Lang       string   `json:"lang"`
	Prompt     string   `json:"prompt"`
	Categories []string `json:"categories,omitempty"`
}

// flagMeta is the metadata of the answer to q, with the request's articles
// as they are now (the retrieval may change them) and the moderation's
// categories, if any.
func (s *Service) flagMeta(q Question, lang string, req Request, cats []string) *FlagMeta {
	m := &FlagMeta{Articles: []string{}, Build: q.Build, Lang: lang, Prompt: PromptHash()}
	if s.cfg.DeviceAsk {
		m.Prompt = PromptHashDevice()
	}
	for _, a := range req.Articles {
		m.Articles = append(m.Articles, a.ID)
	}
	if len(cats) > 0 {
		m.Categories = append([]string{}, cats...)
	}
	return m
}

// flagged is o with a flag and its metadata.
func (s *Service) flagged(o Outcome, flag string, q Question, lang string, req Request, cats []string) Outcome {
	o.Flag, o.Meta = flag, s.flagMeta(q, lang, req, cats)
	return o
}

// SaysWrong reports whether a message says an answer was wrong: one of the
// "wrong" phrases (docs/help/phrases.json) of the asking build's help, in
// any language. The bot asks it of the message right after an AI answer.
func (s *Service) SaysWrong(build int64, text string) bool {
	var h *Help
	if s.cfg.Help != nil {
		h, _ = s.cfg.Help.Help(build)
	}
	return h.matchesPhrase(PhraseWrong, "", text)
}

// PhraseWrong is the phrase group of a message that says the answer before
// it was wrong ("that's wrong", "eso no es").
const PhraseWrong = "wrong"

// Masked is text as an eval case drafted from a flag may hold it: normalized
// and masked (providerText), like what the provider saw.
func Masked(text string) string { return providerText(text) }
