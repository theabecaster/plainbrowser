package main

// The notes record (lead, 2026-12-16): the production AI gate's smoke and
// retrieval records name the help without its release notes (the answer
// hash), and the notes have a record of their own, last-notes.json, made by
// a short run after a TestFlight cut:
//
//	plain-team-eval -suite notes -record-notes
//
// It asks the release rows only (cat "release"), and it writes the record
// only when every one of them passes, fresh, and every trace shows the bot
// ran this checkout's help (answer_hash). The release rows run on fixture
// notes (fixed made-up builds), so they prove how the prompt and the checks
// handle notes at this answer hash; the real notes are proved by the place
// test: every note
// line passes the checks' place test: its article is in its build's help,
// and its text names no control or place that help lacks (assist.UnknownControl,
// assist.UnknownNavigation, as a reply is checked). The record holds each
// build's note hash: production tells a note only when its hash is there.
//
// One timing rule, for this run and the smoke run (lead, 2026-12-16; smoke
// since 2026-12-17): a row whose
// only failure on both tries is the deadline is asked a third time, and
// counts if that try passes on content. A slow model call is timing, not
// content: in the settle and chain runs two release rows hit 6.2 to 6.3 s on
// both tries, and release questions have a heavier latency tail (3.5 % of
// calls over 4 s, against 0.7 % for the rest) with the same prompt size, the
// same answer length, the same cache share and no reasoning. Content still
// decides: any other failure refuses the record, as before.

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// notesPlaceProblems lists every note line that fails the place test, none
// when all pass. A note says what its own build brings, in that build's
// words (a button renamed later keeps its old name in the older note), so
// each note is checked against its own build's help, help-<build>.json in
// dir, and against h (help-dev.json) when there is none (next.md, a build
// whose bundle is not committed yet).
func notesPlaceProblems(h *assist.Help, dir string) []string {
	var out []string
	for _, r := range h.Releases {
		own := h
		if dir != "" && r.Build > 0 {
			if data, err := os.ReadFile(filepath.Join(dir, fmt.Sprintf("help-%d.json", r.Build))); err == nil {
				if b, err := assist.ParseHelpJSON(data); err == nil {
					own = b
				}
			}
		}
		ids := map[string]bool{}
		for _, a := range own.Articles {
			ids[a.ID] = true
		}
		for i, l := range r.Lines {
			at := fmt.Sprintf("note %d line %d (%s %s)", r.Build, i+1, l.Kind, l.Article)
			text := assist.Normalize(l.Text)
			switch {
			case l.Article != "" && !ids[l.Article]:
				out = append(out, at+": its article is not in the help")
			case assist.UnknownControl(text, own) != "":
				out = append(out, at+": names a control not in the help: "+assist.UnknownControl(text, own))
			case assist.UnknownNavigation(text, own) != "":
				out = append(out, at+": names a place not in the help: "+assist.UnknownNavigation(text, own))
			}
		}
	}
	return out
}

// oneBot is "" when every trace of the run that names a bot hash names the
// first's, so a record never covers a run that a deploy split between two
// bots; else why not.
func oneBot(first *Trace, st *runState) string {
	if first == nil || first.BotHash == "" {
		return "the bot reports no bot_hash (an older bot on dev)"
	}
	for _, r := range st.results {
		if r.Trace != nil && r.Trace.BotHash != "" && r.Trace.BotHash != first.BotHash {
			return "row " + r.ID + " ran on another bot (bot_hash differs): a deploy during the run"
		}
	}
	return ""
}

// notesRecord is the record a notes run writes, or why it writes none.
func notesRecord(h *assist.Help, helpDir string, first *Trace, only string, code int, run string, now time.Time, st *runState) (evalgate.LastNotes, string) {
	var n evalgate.LastNotes
	switch {
	case only != "":
		return n, "a run with -only"
	case code != exitPass:
		return n, "the run did not pass"
	case first == nil || first.AnswerHash == "":
		return n, "the bot reports no answer_hash (an older bot on dev)"
	case first.AnswerHash != h.AnswerHash:
		return n, "the bot's help is not this checkout's help-dev.json (answer_hash differs)"
	}
	if why := oneBot(first, st); why != "" {
		return n, why
	}
	passed, rows := st.count()
	if rows == 0 || passed != rows {
		return n, fmt.Sprintf("%d of %d release rows passed; every one must", passed, rows)
	}
	for _, r := range st.results {
		if r.Cached {
			return n, "a result came from the cache"
		}
		if r.Trace != nil && r.Trace.AnswerHash != "" && r.Trace.AnswerHash != h.AnswerHash {
			return n, "row " + r.ID + " ran on another help (answer_hash differs)"
		}
	}
	if p := notesPlaceProblems(h, helpDir); len(p) > 0 {
		return n, fmt.Sprintf("%d note lines fail the place test, first: %s", len(p), p[0])
	}
	n = evalgate.LastNotes{AnswerHash: h.AnswerHash, BotHash: first.BotHash, Notes: map[string]string{}, Run: run, Date: now.UTC().Format("2006-01-02"),
		Passed: passed, Rows: rows}
	for _, r := range h.Releases {
		if r.Build > 0 {
			n.Notes[strconv.FormatInt(r.Build, 10)] = r.Hash()
		}
	}
	return n, ""
}
