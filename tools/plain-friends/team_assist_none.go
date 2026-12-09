//go:build !assist

package main

// Without the assist package (build tag `assist`, team_assist_real.go) the
// bot has no assistant: team_q is dropped and the app answers from its own
// help; team_consent is ignored.

import (
	"context"
	"database/sql"
)

func newAssistant(*sql.DB, TeamConfig, func(string) string) (Assistant, error) { return nil, nil }

func statusOfAssistant(context.Context, *sql.DB, func(string) string) (any, error) { return nil, nil }
