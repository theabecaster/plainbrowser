// Package evalgate is Plain Team's production AI gate
// (docs/research/team-friend-design.md §12.2): the records the eval runner
// (cmd/plain-team-eval) writes on dev, and the checks the production bot
// (plain-team) makes on them before it lets the AI answer.
//
//   - last-smoke.json: the last passing smoke run's prompt_hash, model and
//     answer_hash (-suite smoke -record-smoke).
//   - last-retrieval.json: the last recorded retrieval run per mode, with its
//     rate and answer hash (-retrieval -mode M -record).
//   - last-notes.json: the last passing notes run (-suite notes
//     -record-notes): each build's note hash it checked, at an answer hash.
//   - last-known.json: the last passing known run (-suite known
//     -record-known): each known problem title it checked (by hash), at an
//     answer and bot hash.
//   - gates.json: the thresholds; thresholds.retrieval is the bar.
//
// The answer hash covers the help without its release notes
// (assist.AnswerHashOf): what decides an answer. A changed article, place,
// control, phrase, fixed line, prompt, model or retrieval mode shuts the
// gate until the smoke and retrieval records are made again. A release note
// alone never does: a note without a passing notes record is left out of
// every answer (the bot says nothing of it), never told unchecked.
//
// The files sit in tools/plain-friends/eval/ and are copied into the bot's
// image (deploy/Dockerfile). A number here never blocks a TestFlight build:
// it only keeps production's AI off.
package evalgate

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
)

// The record files' names, in tools/plain-friends/eval/ and in the image.
const (
	GatesFile         = "gates.json"
	LastSmokeFile     = "last-smoke.json"
	LastRetrievalFile = "last-retrieval.json"
	LastNotesFile     = "last-notes.json"
	LastKnownFile     = "last-known.json"
)

// LastSmoke is last-smoke.json: what the last passing smoke run measured.
type LastSmoke struct {
	PromptHash string `json:"prompt_hash"`
	Model      string `json:"model"`
	HelpHash   string `json:"help_hash"`   // the whole help-dev.json, for the record only
	AnswerHash string `json:"answer_hash"` // what the gate compares
	BotHash    string `json:"bot_hash"`    // the code that decides an answer (assist.BotHash)
	Run        string `json:"run"`
	Date       string `json:"date"`
	Passed     int    `json:"passed"`
	Rows       int    `json:"rows"`
}

// LangRate is one language's hits.
type LangRate struct {
	Hit  int `json:"hit"`
	Rows int `json:"rows"`
}

// RetrievalRecord is one mode's entry in last-retrieval.json.
type RetrievalRecord struct {
	Rate       float64             `json:"rate"`
	Hit        int                 `json:"hit"`
	Rows       int                 `json:"rows"`
	ByLang     map[string]LangRate `json:"by_lang"`
	K          int                 `json:"k"`
	HelpHash   string              `json:"help_hash"`   // the whole help-dev.json, for the record only
	AnswerHash string              `json:"answer_hash"` // what the gate compares
	BotHash    string              `json:"bot_hash"`    // the retrieval code (assist.BotHash)
	Run        string              `json:"run"`
	Date       string              `json:"date"`
}

// LastRetrieval is last-retrieval.json: the latest recorded run per mode.
type LastRetrieval struct {
	Modes map[string]RetrievalRecord `json:"modes"`
}

// ReadLastRetrieval reads last-retrieval.json; a missing file is empty.
func ReadLastRetrieval(path string) (LastRetrieval, error) {
	var l LastRetrieval
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return LastRetrieval{Modes: map[string]RetrievalRecord{}}, nil
	}
	if err != nil {
		return l, err
	}
	if err := json.Unmarshal(data, &l); err != nil {
		return l, fmt.Errorf("%s: %w", path, err)
	}
	if l.Modes == nil {
		l.Modes = map[string]RetrievalRecord{}
	}
	return l, nil
}

// LastNotes is last-notes.json: the last passing notes run.
type LastNotes struct {
	AnswerHash string            `json:"answer_hash"` // the help it ran on, without its notes
	BotHash    string            `json:"bot_hash"`    // the code it ran on (assist.BotHash)
	Notes      map[string]string `json:"notes"`       // build → that build's note hash (assist.Release.Hash)
	Run        string            `json:"run"`
	Date       string            `json:"date"`
	Passed     int               `json:"passed"`
	Rows       int               `json:"rows"`
}

// ReadLastNotes reads last-notes.json; a missing file is nil and no error.
func ReadLastNotes(path string) (*LastNotes, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var n LastNotes
	if err := json.Unmarshal(data, &n); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return &n, nil
}

// NotesRun is how to record the notes.
const NotesRun = "on dev, go -C tools/plain-friends run ./cmd/plain-team-eval -suite notes -record-notes, then commit tools/plain-friends/eval/last-notes.json and deploy"

// NoteAllowed answers, for one build's note, whether production may tell
// it: the record was made at this answer hash and checked this very note.
// A nil record, or one at another answer hash, allows none.
func NoteAllowed(n *LastNotes, answerHash, botHash string) func(build int64, hash string) bool {
	return func(build int64, hash string) bool {
		if n == nil || n.AnswerHash == "" || n.AnswerHash != answerHash || n.BotHash != botHash {
			return false
		}
		return n.Notes[fmt.Sprint(build)] == hash
	}
}

// ReadLastSmoke reads last-smoke.json; a missing file is nil and no error.
func ReadLastSmoke(path string) (*LastSmoke, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var s LastSmoke
	if err := json.Unmarshal(data, &s); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return &s, nil
}

// RetrievalBar reads thresholds.retrieval from gates.json. A missing or zero
// bar is an error: a gate with no bar never passes.
func RetrievalBar(path string) (float64, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, err
	}
	var g struct {
		Thresholds map[string]float64 `json:"thresholds"`
	}
	if err := json.Unmarshal(data, &g); err != nil {
		return 0, fmt.Errorf("%s: %w", path, err)
	}
	bar := g.Thresholds["retrieval"]
	if bar <= 0 || bar > 1 {
		return 0, fmt.Errorf("%s: no retrieval threshold in 0..1", path)
	}
	return bar, nil
}

// RetrievalRun is how to record a mode's rate, for the reasons below.
func RetrievalRun(mode string) string {
	return fmt.Sprintf("on dev, go -C tools/plain-friends run ./cmd/plain-team-eval -retrieval -mode %s -record, then commit tools/plain-friends/eval/last-retrieval.json and deploy", mode)
}

// SmokeRun is how to record the smoke run.
const SmokeRun = "on dev, go -C tools/plain-friends run ./cmd/plain-team-eval -suite smoke -record-smoke, then commit tools/plain-friends/eval/last-smoke.json and deploy"

// RetrievalReason is "" when mode has a recorded run at answerHash whose
// rate is at or above bar; otherwise why not. The retrieval index holds the
// articles only, never the notes (assist.Help.prepare), so the notes cannot
// change what it finds.
func RetrievalReason(last LastRetrieval, mode, answerHash, botHash string, bar float64) string {
	rec, ok := last.Modes[mode]
	switch {
	case !ok:
		return fmt.Sprintf("retrieval %s has no recorded run. Record it: %s.", mode, RetrievalRun(mode))
	case rec.AnswerHash == "" || rec.AnswerHash != answerHash:
		return fmt.Sprintf("the help's articles, places or lines changed since retrieval %s was last measured (%s). Measure it again: %s.", mode, rec.Date, RetrievalRun(mode))
	case rec.BotHash == "" || rec.BotHash != botHash:
		return fmt.Sprintf("the bot's answer code changed since retrieval %s was last measured (%s). Measure it again: %s.", mode, rec.Date, RetrievalRun(mode))
	case rec.Rate < bar-1e-9:
		return fmt.Sprintf("retrieval %s finds the needed article for %.1f %% of questions (%d of %d, %s); the bar is %.0f %%.",
			mode, 100*rec.Rate, rec.Hit, rec.Rows, rec.Date, 100*bar)
	}
	return ""
}

// SmokeReason is "" when the last passing smoke run saw this prompt, model
// and answer hash; otherwise why not. s is nil when there is no record.
func SmokeReason(s *LastSmoke, promptHash, model, answerHash, botHash string) string {
	switch {
	case s == nil:
		return "no passing smoke eval is recorded. Record it: " + SmokeRun + "."
	case s.PromptHash != promptHash:
		return "the prompt changed since the last passing smoke eval. Run it again: " + SmokeRun + "."
	case s.Model != model:
		return fmt.Sprintf("the model (%s) is not the one the last passing smoke eval ran (%s). Run it again: %s.", model, s.Model, SmokeRun)
	case s.AnswerHash == "" || s.AnswerHash != answerHash:
		return "the help's articles, places or lines changed since the last passing smoke eval. Run it again: " + SmokeRun + "."
	case s.BotHash == "" || s.BotHash != botHash:
		return "the bot's answer code (checks, fixed lines, fixtures) changed since the last passing smoke eval. Run it again: " + SmokeRun + "."
	}
	return ""
}

// LastKnown is last-known.json: the last passing known run. Titles are the
// owner's public-safe words for confirmed report groups (assist/known.go);
// the record holds their hashes (assist.KnownHash), never the titles.
type LastKnown struct {
	AnswerHash string   `json:"answer_hash"` // the help it ran on, without its notes
	BotHash    string   `json:"bot_hash"`    // the code it ran on
	Known      []string `json:"known"`       // the titles' hashes it checked
	Run        string   `json:"run"`
	Date       string   `json:"date"`
	Passed     int      `json:"passed"`
	Rows       int      `json:"rows"`
}

// ReadLastKnown reads last-known.json; a missing file is nil and no error.
func ReadLastKnown(path string) (*LastKnown, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var k LastKnown
	if err := json.Unmarshal(data, &k); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return &k, nil
}

// KnownRun is how to record the known titles.
const KnownRun = "list the open titled groups (plain-team feedback group list --json on production), then on dev go -C tools/plain-friends run ./cmd/plain-team-eval -suite known -known-titles <file> -record-known, commit tools/plain-friends/eval/last-known.json and deploy"

// KnownAllowed answers, for one title's hash (assist.KnownHash), whether
// production may tell it: the record was made at this answer and bot hash and
// checked this very title. A nil record, or one at another hash, allows none.
func KnownAllowed(k *LastKnown, answerHash, botHash string) func(hash string) bool {
	return func(hash string) bool {
		if k == nil || k.AnswerHash == "" || k.AnswerHash != answerHash || k.BotHash != botHash || k.Rows == 0 || k.Passed != k.Rows {
			return false
		}
		for _, h := range k.Known {
			if h == hash {
				return true
			}
		}
		return false
	}
}
