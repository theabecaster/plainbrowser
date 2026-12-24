package main

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"fmt"
	"sort"
	"sync"

	"plainbrowser.com/plain-friends/assist"
)

// The bot hash the production AI gate compares (assist/bothash.go): the
// assist package's answer code, and the bot's own files that shape a
// question before the assistant or an answer after it (Codex, 2026-12-16):
// the question's normalisation and context (team.go, team_work.go), the
// mapping to and from the assistant (team_assist_real.go), and the
// old-build line, a reply of the bot's own (team_oldbuild.go).
//
//go:embed team.go team_work.go team_assist_real.go team_oldbuild.go team_known.go
var botMainFiles embed.FS

var botMainAnswerFiles = []string{"team.go", "team_work.go", "team_assist_real.go", "team_oldbuild.go", "team_known.go"}

// botHash is the hash the eval traces report and the gate compares: the
// assist package's, then each of botMainAnswerFiles by name, length and bytes.
var botHash = sync.OnceValue(func() string {
	names := append([]string(nil), botMainAnswerFiles...)
	sort.Strings(names)
	h := sha256.New()
	fmt.Fprintf(h, "assist\x00%s\x00", assist.BotHash())
	for _, n := range names {
		b, err := botMainFiles.ReadFile(n)
		if err != nil {
			panic(fmt.Sprintf("plain-team: bot hash: %v", err))
		}
		fmt.Fprintf(h, "%s\x00%d\x00", n, len(b))
		h.Write(b)
	}
	return hex.EncodeToString(h.Sum(nil))
})
