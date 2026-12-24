package main

// The production AI gate (docs/research/team-friend-design.md §12.2): the
// assistant answers people in production only while the eval records baked
// into the image (evalgate) match what this bot would run. Otherwise the AI
// stays off: the app answers from its own help, and reports, replies and
// everything else keep working. The bot never exits over it. A number here
// never blocks a TestFlight build of the app.
//
// The dev bot (PLAIN_TEAM_ENV=dev) is never gated, so the evals can run there.
//
// The records name the answer hash (the help without its release notes,
// assist.AnswerHashOf): a TestFlight cut that only adds a note keeps the gate
// open. Each build's note is told only when last-notes.json checked that very
// note at this answer hash; any other note is left out of every answer.

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// defaultEvalDir is where the Dockerfile puts gates.json and the records;
// PLAIN_TEAM_EVAL_DIR moves it (tests).
const defaultEvalDir = "/usr/local/share/plain-team/eval"

// AI gate states.
const (
	aiGateDev   = "dev"    // PLAIN_TEAM_ENV=dev: never gated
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
	AnswerHash string   `json:"answer_hash"`
	BotHash    string   `json:"bot_hash"`
	EvalDir    string   `json:"eval_dir"`
	// Notes are the builds whose notes production tells (checked by
	// last-notes.json); NotesLeftOut the image's other notes, never told,
	// with NotesWhy. Both empty on dev and when the gate is shut.
	Notes        []int64 `json:"notes"`
	NotesLeftOut []int64 `json:"notes_left_out"`
	NotesWhy     string  `json:"notes_why,omitempty"`
	// KnownWhy says why no known problem title is told in production (no
	// record, or one made on other help or code); "" when the record holds.
	// The titles themselves live in the bot's store (feedback group).
	KnownWhy     string `json:"known_why,omitempty"`
	noteAllowed  func(build int64, hash string) bool
	knownAllowed func(hash string) bool
	notesOf      []assist.Release
}

// NoteAllowed is what the assistant's help source tells from: nil (every
// note) unless the gate is open in production, then only the notes
// last-notes.json checked.
func (v aiGateVerdict) NoteAllowed() func(build int64, hash string) bool {
	if v.State != aiGateOpen {
		return nil
	}
	if v.noteAllowed == nil {
		return func(int64, string) bool { return false }
	}
	return v.noteAllowed
}

// KnownAllowed is what the assistant tells known problem titles from (assist
// Config.KnownAllowed): nil (every title) unless the gate is open in
// production, then only the titles last-known.json checked.
func (v aiGateVerdict) KnownAllowed() func(title string) bool {
	if v.State != aiGateOpen {
		return nil
	}
	allowed := v.knownAllowed
	if allowed == nil {
		allowed = evalgate.KnownAllowed(nil, "", "")
	}
	return func(title string) bool { return allowed(assist.KnownHash(title)) }
}

// gated reports whether production's AI is on in the variables but kept off.
func (v aiGateVerdict) gated() bool { return v.State == aiGateShut }

// line is the verdict as one line of text.
func (v aiGateVerdict) line() string {
	switch v.State {
	case aiGateDev:
		return "AI gate: dev, not gated"
	case aiGateNoKey:
		return "AI gate: no PLAIN_TEAM_AI_KEY, the AI is off"
	case aiGateOpen:
		line := fmt.Sprintf("AI gate: open, the evals passed (retrieval %s, model %s)", v.Retrieval, v.Model)
		if len(v.NotesLeftOut) > 0 {
			line += fmt.Sprintf("; release notes of %d builds left out of answers: %s", len(v.NotesLeftOut), v.NotesWhy)
		}
		if v.KnownWhy != "" {
			line += "; " + v.KnownWhy
		}
		return line
	}
	return "AI gate: production AI is off: " + strings.Join(v.Reasons, " ")
}

// aiGate decides whether production may run the AI, from the host variables
// and the records in PLAIN_TEAM_EVAL_DIR (default defaultEvalDir).
func aiGate(getenv func(string) string) aiGateVerdict {
	trim := func(k string) string { return strings.TrimSpace(getenv(k)) }
	v := aiGateVerdict{Retrieval: assist.ParseRetrieval(getenv("PLAIN_TEAM_RETRIEVAL")), PromptHash: assist.PromptHash(), BotHash: botHash(),
		Reasons: []string{}}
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
		v.HelpHash, v.AnswerHash = assist.HashBytes(data), assist.AnswerHashOf(data)
		if h, err := assist.ParseHelpJSON(data); err == nil {
			v.notesOf = h.Releases
		}
	}

	bar, err := evalgate.RetrievalBar(filepath.Join(v.EvalDir, evalgate.GatesFile))
	if err != nil {
		why(fmt.Sprintf("cannot read the retrieval bar (%v).", err))
	}
	if last, err := evalgate.ReadLastRetrieval(filepath.Join(v.EvalDir, evalgate.LastRetrievalFile)); err != nil {
		why(fmt.Sprintf("cannot read last-retrieval.json (%v).", err))
	} else if bar > 0 && v.AnswerHash != "" {
		if r := evalgate.RetrievalReason(last, v.Retrieval, v.AnswerHash, v.BotHash, bar); r != "" {
			why(r)
		}
	}

	if v.Model == "" {
		why(fmt.Sprintf("PLAIN_TEAM_AI_PROVIDER (%q) names no known provider, so there is no model to match the smoke eval.", provider))
	} else if smoke, err := evalgate.ReadLastSmoke(filepath.Join(v.EvalDir, evalgate.LastSmokeFile)); err != nil {
		why(fmt.Sprintf("cannot read last-smoke.json (%v).", err))
	} else if v.AnswerHash != "" {
		if r := evalgate.SmokeReason(smoke, v.PromptHash, v.Model, v.AnswerHash, v.BotHash); r != "" {
			why(r)
		}
	}
	if len(v.Reasons) != 0 {
		return v
	}
	v.State = aiGateOpen
	// The notes: never a reason to shut the gate, only to leave a note out.
	notes, err := evalgate.ReadLastNotes(filepath.Join(v.EvalDir, evalgate.LastNotesFile))
	switch {
	case err != nil:
		v.NotesWhy = fmt.Sprintf("cannot read last-notes.json (%v)", err)
	case notes == nil:
		v.NotesWhy = "no notes record. Record it: " + evalgate.NotesRun
	case notes.AnswerHash != v.AnswerHash:
		v.NotesWhy = "the notes record was made on other articles. Record it again: " + evalgate.NotesRun
	case notes.BotHash != v.BotHash:
		v.NotesWhy = "the notes record was made on other answer code. Record it again: " + evalgate.NotesRun
	default:
		v.NotesWhy = "not checked by the notes record. Record it again: " + evalgate.NotesRun
	}
	v.noteAllowed = evalgate.NoteAllowed(notes, v.AnswerHash, v.BotHash)
	if err != nil {
		v.noteAllowed = evalgate.NoteAllowed(nil, v.AnswerHash, v.BotHash)
	}
	v.Notes, v.NotesLeftOut = []int64{}, []int64{}
	for _, r := range v.notesOf {
		if r.Build == 0 {
			continue // next.md: production never tells it
		}
		if v.noteAllowed(r.Build, r.Hash()) {
			v.Notes = append(v.Notes, r.Build)
		} else {
			v.NotesLeftOut = append(v.NotesLeftOut, r.Build)
		}
	}
	if len(v.NotesLeftOut) == 0 {
		v.NotesWhy = ""
	}
	// The known problem titles: never a reason to shut the gate either, only
	// to leave a title out.
	known, err := evalgate.ReadLastKnown(filepath.Join(v.EvalDir, evalgate.LastKnownFile))
	switch {
	case err != nil:
		v.KnownWhy = fmt.Sprintf("cannot read last-known.json (%v); no known problem is told", err)
		known = nil
	case known == nil:
		v.KnownWhy = "no known record: no known problem is told. Record it: " + evalgate.KnownRun
	case known.AnswerHash != v.AnswerHash || known.BotHash != v.BotHash:
		v.KnownWhy = "the known record was made on other articles or answer code: no known problem is told. Record it again: " + evalgate.KnownRun
	}
	v.knownAllowed = evalgate.KnownAllowed(known, v.AnswerHash, v.BotHash)
	return v
}

// cmdCheckConfig is plain-team check-config [--json], as plain-server's:
// the host variables and the AI gate, no database. Exit 0 when the
// variables parse and production's AI is not gated off, 1 when the AI is on
// in the variables but the gate keeps it off, 2 when a variable is wrong.
// It prints names and reasons, never values.
func cmdCheckConfig(asJSON bool, getenv func(string) string, stdout, stderr io.Writer) int {
	cfg, err := teamConfigFromEnv(defaultTeamDB, getenv)
	if err != nil {
		fmt.Fprintln(stderr, "plain-team:", err)
		return 2
	}
	provider := strings.TrimSpace(getenv("PLAIN_TEAM_AI_PROVIDER"))
	policy := "no provider: no question leaves the bot"
	if provider != "" {
		if why := checkPolicyProvider(cfg.Server, provider); why != "" {
			fmt.Fprintln(stderr, "plain-team:", why)
			return 2
		}
		policy = "the one the privacy policy names"
	}
	v := aiGate(getenv)
	out := &cliOut{w: stdout, json: asJSON}
	out.emit(map[string]any{"ok": !v.gated(), "config": "ok", "ai_gate": v, "policy_provider": "same"},
		"config ok\n"+v.line()+"\nprovider: "+policy+"\n")
	if v.gated() {
		return 1
	}
	return 0
}

// checkPolicyProvider compares the bot's PLAIN_TEAM_AI_PROVIDER with the
// provider whose processor the server's privacy policy names (audit B3): the
// server's PLAIN_TEAM_AI_PROVIDER, read from GET /v1/team/provider. The two
// services keep their own copy of the variable; this is what keeps them
// equal. It returns "" when they are equal, else why not, naming variables
// and never a value. A server that cannot be read fails too: check-config
// cannot say the policy is right.
func checkPolicyProvider(server, provider string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, server+"/v1/team/provider", nil)
	if err != nil {
		return "PLAIN_TEAM_SERVER is not a URL"
	}
	req.Header.Set("Plain-Client", "ios/1/1")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		// The error would name the address: only that it failed.
		return "cannot reach PLAIN_TEAM_SERVER to read the provider the privacy policy names (GET /v1/team/provider)"
	}
	defer res.Body.Close()
	var body struct {
		Provider *string `json:"provider"`
	}
	if res.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(res.Body, 4096)).Decode(&body) != nil {
		return fmt.Sprintf("cannot read the provider the privacy policy names from PLAIN_TEAM_SERVER (GET /v1/team/provider answered %d; deploy the server first)", res.StatusCode)
	}
	switch {
	case body.Provider == nil:
		return "PLAIN_TEAM_AI_PROVIDER is set but the server at PLAIN_TEAM_SERVER has no Plain Team provider, so its privacy policy names no processor for it"
	case *body.Provider != provider:
		return "PLAIN_TEAM_AI_PROVIDER differs from the server's PLAIN_TEAM_AI_PROVIDER, whose processor the privacy policy names: set both to one provider"
	}
	return ""
}
