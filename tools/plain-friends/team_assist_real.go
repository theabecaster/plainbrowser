package main

// The AI layer (package assist, its own lane): its Service shares the
// bot's *sql.DB and makes its own tables. Built with -tags assist.

import (
	"context"
	"database/sql"
	"time"

	"plainbrowser.com/plain-friends/assist"
)

type assistAdapter struct{ s *assist.Service }

func newAssistant(db *sql.DB, cfg TeamConfig, _ func(string) string) (Assistant, error) {
	c := assist.ConfigFromEnv()
	if cfg.AIOff {
		c.Off = true // PLAIN_TEAM_AI=off: never call the provider
	}
	s, err := assist.New(db, c, time.Now)
	if err != nil {
		return nil, err
	}
	return assistAdapter{s}, nil
}

// assistWorkers is the assistant's call cap from the host variables.
func assistWorkers() int { return assist.ConfigFromEnv().Workers() }

func statusOfAssistant(ctx context.Context, db *sql.DB, _ func(string) string) (any, error) {
	s, err := assist.New(db, assist.ConfigFromEnv(), time.Now)
	if err != nil {
		return nil, err
	}
	return s.Status(ctx)
}

func (a assistAdapter) Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error) {
	o, err := a.s.Handle(ctx, assist.Question{Account: q.Account, Device: q.Device, ID: q.ID, Text: q.Text, Lang: q.Lang,
		Provider: q.Provider, Build: q.Build, Epoch: q.Epoch, Expires: q.Expires, Received: q.Received})
	return AssistOutcome{Send: o.Send, Kind: o.Kind, Text: o.Text, Place: o.Place, Offer: o.Offer, Deadline: o.Deadline}, err
}

func (a assistAdapter) Maintain(ctx context.Context) error { return a.s.Maintain(ctx) }

func (a assistAdapter) StillAuthorized(ctx context.Context, tx *sql.Tx, q AssistQuestion) (bool, error) {
	return assist.ConsentCurrent(ctx, tx, q.Account, q.Provider, q.Epoch)
}

func (a assistAdapter) SetConsent(ctx context.Context, account string, c AssistConsent) error {
	return a.s.SetConsent(ctx, account, assist.Consent{Provider: c.Provider, State: c.State, CardV: c.CardV, Epoch: c.Epoch})
}

func (a assistAdapter) ForgetAccount(ctx context.Context, account string) error {
	return a.s.ForgetAccount(ctx, account)
}
