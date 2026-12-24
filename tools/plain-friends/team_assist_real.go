package main

// The AI layer (package assist, its own lane): its Service shares the
// bot's *sql.DB and makes its own tables. Built with -tags assist.

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"path/filepath"
	"time"

	"plainbrowser.com/plain-friends/assist"
)

type assistAdapter struct{ s *assist.Service }

func newAssistant(db *sql.DB, cfg TeamConfig, _ func(string) string) (Assistant, error) {
	c := assist.ConfigFromEnv()
	if cfg.AIOff {
		c.Off = true // the production AI gate is shut (team_aigate.go): never call the provider
	}
	c.NoteAllowed = cfg.NoteAllowed // only the notes the gate's records checked
	// The problems the team knows about: the open, titled, confirmed report
	// groups (team_known.go), only the titles the gate's record checked.
	c.Known = func(ctx context.Context) []string { return knownTitles(ctx, db) }
	c.KnownAllowed = cfg.KnownAllowed
	// The safety identifier's key, derived from the bot's secret; the secret
	// itself never reaches the assistant.
	c.SafetyKey = assist.DeriveSafetyKey(cfg.Secret)
	// Article vectors are cached on the data volume, beside the database,
	// unless PLAIN_TEAM_EMBED_DIR says where.
	if c.EmbedDir == "" && cfg.DBPath != "" {
		c.EmbedDir = filepath.Dir(cfg.DBPath)
	}
	s, err := assist.New(db, c, time.Now)
	if err != nil {
		return nil, err
	}
	return assistAdapter{s}, nil
}

// assistWorkers is the assistant's call cap from the host variables.
func assistWorkers() int { return assist.ConfigFromEnv().Workers() }

// statusOfAssistant is the assistant's status; off is the production AI
// gate shut (team_aigate.go).
func statusOfAssistant(ctx context.Context, db *sql.DB, off bool) (any, error) {
	c := assist.ConfigFromEnv()
	if off {
		c.Off = true
	}
	s, err := assist.New(db, c, time.Now)
	if err != nil {
		return nil, err
	}
	return s.Status(ctx)
}

// WarmUp is the assistant's warm-up at a start (assist.Service.WarmUp).
func (a assistAdapter) WarmUp(ctx context.Context) string { return a.s.WarmUp(ctx) }

func (a assistAdapter) Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error) {
	aq := assist.Question{Account: q.Account, Device: q.Device, ID: q.ID, Text: q.Text, Lang: q.Lang,
		Provider: q.Provider, Build: q.Build, Epoch: q.Epoch, Expires: q.Expires, Received: q.Received, Abe: q.Abe,
		CanDevice: q.CanDevice, FollowUp: q.FollowUp, Gen: q.Gen}
	if q.Eval != nil {
		aq.Eval, _ = decodeEval(q.Eval) // invalid: no eval, an ordinary question
	}
	o, err := a.s.Handle(ctx, aq)
	out := AssistOutcome{Send: o.Send, Kind: o.Kind, Text: o.Text, Place: o.Place, Offer: o.Offer, Reason: o.Reason, Deadline: o.Deadline, AI: o.AI,
		Flag: o.Flag, Meta: o.Meta, Stop: o.Stop}
	if o.Trace != nil {
		o.Trace.BotHash = botHash() // the assist package's and the bot's own answer code (team_botcode.go)
		b, _ := json.Marshal(o.Trace)
		json.Unmarshal(b, &out.Trace)
	}
	return out, err
}

// evalWire is a team_q's eval object as sent and as stored.
type evalWire struct {
	Run   string `json:"run"`
	Fault string `json:"fault"`
	Reply *struct {
		Kind   string `json:"kind"`
		Text   string `json:"text"`
		Place  string `json:"place"`
		Offer  string `json:"offer"`
		Reason string `json:"reason,omitempty"`
	} `json:"reply,omitempty"`
	History *[][]string `json:"history,omitempty"`
	// The retrieval overrides (assist/embed.go): "" and 0 keep the bot's.
	Mode string `json:"mode,omitempty"`
	K    int    `json:"k,omitempty"`
	// Abe is the owner's replies standing in for the chat's (the <abe> block).
	Abe []string `json:"abe,omitempty"`
	// Known stands in for the problems the team knows about (the <known> block).
	Known []string `json:"known,omitempty"`
}

func decodeEval(raw []byte) (*assist.Eval, error) {
	var w evalWire
	if err := json.Unmarshal(raw, &w); err != nil {
		return nil, err
	}
	e := &assist.Eval{Run: w.Run, Fault: w.Fault, Mode: w.Mode, K: w.K}
	if w.Reply != nil {
		e.Reply = &assist.Reply{Kind: w.Reply.Kind, Text: w.Reply.Text, Place: w.Reply.Place, Offer: w.Reply.Offer, Reason: w.Reply.Reason}
	}
	if w.History != nil {
		// The case files' [role, text] turns (with the device turns), or
		// [question, answer] pairs.
		turns, pairs, err := assist.EvalHistory(*w.History)
		if err != nil {
			return nil, err
		}
		e.Turns, e.History = turns, pairs
	}
	e.Abe = w.Abe
	e.Known = w.Known
	if err := e.Validate(); err != nil {
		return nil, err
	}
	return e, nil
}

func (a assistAdapter) EvalAllowed(account string) bool { return a.s.EvalAllowed(account) }

// SaysWrong reports whether a message says an answer was wrong (team_flags.go).
func (a assistAdapter) SaysWrong(build int64, text string) bool { return a.s.SaysWrong(build, text) }

func (a assistAdapter) ParseEval(raw []byte) ([]byte, error) {
	if _, err := decodeEval(raw); err != nil {
		return nil, err
	}
	var w evalWire
	json.Unmarshal(raw, &w)
	return json.Marshal(w) // stored without unknown members
}

func (a assistAdapter) Grade(ctx context.Context, account string, body []byte) (map[string]any, bool) {
	var g struct {
		Run      string `json:"run"`
		Tier     string `json:"tier"`
		Lang     string `json:"lang"`
		Question string `json:"question"`
		Reply    string `json:"reply"`
		Rubric   string `json:"rubric"`
		// A faithfulness grade (assist/faith.go): the check, the question's
		// build, the articles its trace named and the owner's replies.
		Check    string   `json:"check"`
		Build    int64    `json:"build"`
		Articles []string `json:"articles"`
		Abe      []string `json:"abe"`
	}
	if err := json.Unmarshal(body, &g); err != nil {
		if !a.s.EvalAllowed(account) {
			return nil, false
		}
		return map[string]any{"error": assist.GradeErrMalformed}, true
	}
	r, ok := a.s.Grade(ctx, assist.GradeRequest{Account: account, Run: g.Run, Tier: g.Tier, Lang: g.Lang,
		Question: g.Question, Reply: g.Reply, Rubric: g.Rubric, Check: g.Check, Build: g.Build, Articles: g.Articles, Abe: g.Abe})
	if !ok {
		return nil, false
	}
	if r.Error != "" {
		return map[string]any{"error": r.Error}, true
	}
	return map[string]any{"pass": r.Pass, "reason": r.Reason, "model": r.Model, "cost_nusd": r.CostNUSD,
		"usage": map[string]any{"in": r.Usage.In, "cached": r.Usage.CachedIn, "cache_write": r.Usage.CacheWriteIn, "out": r.Usage.Out}}, true
}

func (a assistAdapter) Maintain(ctx context.Context) error { return a.s.Maintain(ctx) }

func (a assistAdapter) Stop(timeout time.Duration) bool { return a.s.Stop(timeout) }

func (a assistAdapter) StillAuthorized(ctx context.Context, tx *sql.Tx, q AssistQuestion) (bool, error) {
	return assist.ChatCurrent(ctx, tx, assist.Question{Account: q.Account, Provider: q.Provider, Epoch: q.Epoch, Gen: q.Gen})
}

// ChatGen is the account's chat generation (team_forget.go).
func (a assistAdapter) ChatGen(ctx context.Context, q assist.Querier, account string) (int64, error) {
	return assist.ChatGen(ctx, q, account)
}

// ImplyConsent is assist.Service.ImplyConsent (AssistImplied).
func (a assistAdapter) ImplyConsent(ctx context.Context, account string) (string, int64, error) {
	p, e, err := a.s.ImplyConsent(ctx, account)
	if errors.Is(err, assist.ErrNoConsent) {
		return "", 0, errNoConsent
	}
	return p, e, err
}

// ConsentState is assist.Service.ConsentState (AssistImplied).
func (a assistAdapter) ConsentState(ctx context.Context, account string) (string, int64, error) {
	return a.s.ConsentState(ctx, account)
}

// OwnProvider is the provider a team_consent with provider "auto" is about.
func (a assistAdapter) OwnProvider() string { return a.s.OwnProvider() }

func (a assistAdapter) SetConsent(ctx context.Context, account string, c AssistConsent) error {
	return a.s.SetConsent(ctx, account, assist.Consent{Provider: c.Provider, State: c.State, CardV: c.CardV, Epoch: c.Epoch})
}

// ChooseDevice records Share or Not Now on a device ask (assist.Choose).
func (a assistAdapter) ChooseDevice(ctx context.Context, c DeviceChoice) (DeviceAsked, error) {
	asked, err := a.s.Choose(ctx, assist.DeviceChoice{Account: c.Account, Device: c.Device, AskID: c.AskID, Declined: c.Declined,
		Details: assist.DeviceDetails{Version: c.Version, Build: c.Build, IOS: c.IOS, Model: c.Model, Lang: c.Lang}})
	switch {
	case errors.Is(err, assist.ErrNoAsk), errors.Is(err, assist.ErrBadDevice):
		return DeviceAsked{}, errDeviceRefused
	case err != nil:
		return DeviceAsked{}, err
	}
	return DeviceAsked{Provider: asked.Provider, Epoch: asked.Epoch, Build: asked.Build, Lang: asked.Lang}, nil
}

// DeviceInvalid counts a team_device dropped before it reached the assistant.
func (a assistAdapter) DeviceInvalid(ctx context.Context) { a.s.CountDeviceInvalid(ctx) }

// ForgetChatTx erases the AI thread and device details of a deleted chat in
// the bot core's delete transaction, and moves its generation on
// (team_forget.go); ChatForgotten runs after the commit.
func (a assistAdapter) ForgetChatTx(ctx context.Context, tx *sql.Tx, account string) error {
	return assist.ForgetChatTx(ctx, tx, account)
}

func (a assistAdapter) ChatForgotten(ctx context.Context, account string) {
	a.s.ChatForgotten(ctx, account)
}

func (a assistAdapter) ForgetAccount(ctx context.Context, account string) error {
	return a.s.ForgetAccount(ctx, account)
}
