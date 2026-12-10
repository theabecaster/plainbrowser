package main

// The production AI gate (docs/research/team-friend-design.md §12.2): the
// assistant answers people in production only while the eval records baked
// into the image (evalgate) match what this bot would run. Otherwise the AI
// stays off: the app answers from its own help, and reports, replies and
// everything else keep working. The bot never exits over it. A number here
// never blocks a TestFlight build of the app.
//
// The dev bot (PLAIN_TEAM_ENV=dev) is never gated, so the evals can run there.

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// defaultEvalDir is where the Dockerfile puts gates.json and the records;
// PLAIN_TEAM_EVAL_DIR moves it (tests).
const defaultEvalDir = "/usr/local/share/plain-team/eval"

// AI gate states.
const (
	aiGateDev   = "dev"    // PLAIN_TEAM_ENV=dev: never gated
	aiGateOff   = "off"    // PLAIN_TEAM_AI=off: the kill switch
	aiGateNoKey = "no_key" // no PLAIN_TEAM_AI_KEY: the AI cannot run
	aiGateOpen  = "on"     // production, every record passes
	aiGateShut  = "gated"  // production would run the AI; a record is missing or fails
)

// aiGateVerdict is the gate's answer, for the start log, status and
// check-config.
type aiGateVerdict struct {
	State      string   `json:"state"`
	Reasons    []string `json:"reasons"` // why it is gated; empty otherwise
	Retrieval  string   `json:"retrieval"`
	Model      string   `json:"model"`
	PromptHash string   `json:"prompt_hash"`
	HelpHash   string   `json:"help_hash"`
	EvalDir    string   `json:"eval_dir"`
}

// gated reports whether production's AI is on in the variables but kept off.
func (v aiGateVerdict) gated() bool { return v.State == aiGateShut }

// line is the verdict as one line of text.
func (v aiGateVerdict) line() string {
	switch v.State {
	case aiGateDev:
		return "AI gate: dev, not gated"
	case aiGateOff:
		return "AI gate: PLAIN_TEAM_AI=off, the AI is off"
	case aiGateNoKey:
		return "AI gate: no PLAIN_TEAM_AI_KEY, the AI is off"
	case aiGateOpen:
		return fmt.Sprintf("AI gate: open, the evals passed (retrieval %s, model %s)", v.Retrieval, v.Model)
	}
	return "AI gate: production AI is off: " + strings.Join(v.Reasons, " ")
}

// aiGate decides whether production may run the AI, from the host variables
// and the records in PLAIN_TEAM_EVAL_DIR (default defaultEvalDir).
func aiGate(getenv func(string) string) aiGateVerdict {
	trim := func(k string) string { return strings.TrimSpace(getenv(k)) }
	v := aiGateVerdict{Retrieval: assist.ParseRetrieval(getenv("PLAIN_TEAM_RETRIEVAL")), PromptHash: assist.PromptHash(), Reasons: []string{}}
	provider := trim("PLAIN_TEAM_AI_PROVIDER")
	v.Model = trim("PLAIN_TEAM_AI_MODEL")
	if v.Model == "" {
		v.Model = assist.DefaultModels[provider]
	}
	v.EvalDir = trim("PLAIN_TEAM_EVAL_DIR")
	if v.EvalDir == "" {
		v.EvalDir = defaultEvalDir
	}
	switch {
	case assist.IsDevEnv(getenv("PLAIN_TEAM_ENV")):
		v.State = aiGateDev
		return v
	case strings.EqualFold(trim("PLAIN_TEAM_AI"), "off"):
		v.State = aiGateOff
		return v
	case trim("PLAIN_TEAM_AI_KEY") == "":
		v.State = aiGateNoKey
		return v
	}
	v.State = aiGateShut
	why := func(s string) { v.Reasons = append(v.Reasons, s) }

	// The help the evals ran on is the dev bundle, help-dev.json, in the image.
	if dir := trim("PLAIN_TEAM_HELP_DIR"); dir == "" {
		why("PLAIN_TEAM_HELP_DIR is unset: no help-dev.json to check the records against.")
	} else if data, err := os.ReadFile(filepath.Join(dir, "help-dev.json")); err != nil {
		why(fmt.Sprintf("cannot read the image's help-dev.json (%v).", err))
	} else {
		v.HelpHash = assist.HashBytes(data)
	}

	bar, err := evalgate.RetrievalBar(filepath.Join(v.EvalDir, evalgate.GatesFile))
	if err != nil {
		why(fmt.Sprintf("cannot read the retrieval bar (%v).", err))
	}
	if last, err := evalgate.ReadLastRetrieval(filepath.Join(v.EvalDir, evalgate.LastRetrievalFile)); err != nil {
		why(fmt.Sprintf("cannot read last-retrieval.json (%v).", err))
	} else if bar > 0 && v.HelpHash != "" {
		if r := evalgate.RetrievalReason(last, v.Retrieval, v.HelpHash, bar); r != "" {
			why(r)
		}
	}

	if v.Model == "" {
		why(fmt.Sprintf("PLAIN_TEAM_AI_PROVIDER (%q) names no known provider, so there is no model to match the smoke eval.", provider))
	} else if smoke, err := evalgate.ReadLastSmoke(filepath.Join(v.EvalDir, evalgate.LastSmokeFile)); err != nil {
		why(fmt.Sprintf("cannot read last-smoke.json (%v).", err))
	} else if v.HelpHash != "" {
		if r := evalgate.SmokeReason(smoke, v.PromptHash, v.Model, v.HelpHash); r != "" {
			why(r)
		}
	}
	if len(v.Reasons) == 0 {
		v.State = aiGateOpen
	}
	return v
}

// cmdCheckConfig is plain-team check-config [--json], as plain-server's:
// the host variables and the AI gate, no database. Exit 0 when the
// variables parse and production's AI is not gated off, 1 when the AI is on
// in the variables but the gate keeps it off, 2 when a variable is wrong.
// It prints names and reasons, never values.
func cmdCheckConfig(asJSON bool, getenv func(string) string, stdout, stderr io.Writer) int {
	if _, err := teamConfigFromEnv(defaultTeamDB, getenv); err != nil {
		fmt.Fprintln(stderr, "plain-team:", err)
		return 2
	}
	v := aiGate(getenv)
	out := &cliOut{w: stdout, json: asJSON}
	out.emit(map[string]any{"ok": !v.gated(), "config": "ok", "ai_gate": v}, "config ok\n"+v.line()+"\n")
	if v.gated() {
		return 1
	}
	return 0
}
