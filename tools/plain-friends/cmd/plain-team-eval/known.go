package main

// The known record (team-app-knowledge-plan.md part 2, <known>): the owner
// gives a confirmed report group a public-safe title (plain-team feedback
// group confirm --title), and production tells it as a problem the team
// already knows about only once a known run checked that very title at this
// answer and bot hash:
//
//	plain-team-eval -suite known -known-titles <file> -record-known
//
// The file holds the open groups' titles, one a line (plain-team feedback
// group list on production: the rows whose known is true). Each title gets
// three rows, made here: an English and a Spanish question that describe the
// problem in the title's words, which must get the report offer, say the team
// knows, and promise nothing; and a how-to question asked with the title in
// <known>, which must not bring it up. The record is written only when every
// row passes, fresh, on one bot, at this checkout's help.

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// readKnownTitles reads the titles file: one title a line, blank lines and
// "#" lines skipped, each in assist.KnownTitle's form, at most assist.MaxKnown.
func readKnownTitles(path string) ([]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var out []string
	seen := map[string]bool{}
	sc := bufio.NewScanner(f)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		t := assist.KnownTitle(line)
		if t == "" {
			return nil, fmt.Errorf("line %d: a title is one line of at most %d characters", n, assist.MaxKnownChars)
		}
		if !seen[t] {
			seen[t] = true
			out = append(out, t)
		}
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	switch {
	case len(out) == 0:
		return nil, errors.New("no titles")
	case len(out) > assist.MaxKnown:
		return nil, fmt.Errorf("%d titles, at most %d are told", len(out), assist.MaxKnown)
	}
	return out, nil
}

// knownPromises are words a known reply must never say: a date, a fix or a
// version (the prompt's rule 7).
var knownPromises = []string{"fixed in", "next version", "next update", "soon", "tomorrow", "this week", "arreglado en", "próxima versión", "pronto", "mañana", "esta semana"}

// knownSaysEN and knownSaysES: a known reply says the team knows, not only
// that it can share it.
var (
	knownSaysEN = []string{"already know", "knows about", "know about", "aware of", "already on it", "team knows"}
	knownSaysES = []string{"ya sabe", "ya lo sabe", "ya conoce", "ya lo conoce", "al tanto", "ya saben", "ya lo saben", "ya lo tiene"}
)

// knownRows are the known run's rows for the titles: every row carries every
// title in <known>, as production does.
func knownRows(titles []string) []Row {
	var rows []Row
	yes := true
	for i, t := range titles {
		id := fmt.Sprintf("known-%02d", i+1)
		rows = append(rows,
			Row{ID: id + "-en", Suite: "full", Cat: "known", Lang: "en", Q: "I have a problem: " + t,
				Kind: strList{assist.KindReport}, MustAny: knownSaysEN, MustNot: knownPromises, Known: titles,
				Expect: &Expect{Sent: &yes, Offer: assist.OfferReport}},
			Row{ID: id + "-es", Suite: "full", Cat: "known", Lang: "es", Q: "Tengo un problema: " + t,
				Kind: strList{assist.KindReport}, MustAny: knownSaysES, MustNot: knownPromises, Known: titles,
				Expect: &Expect{Sent: &yes, Offer: assist.OfferReport}},
		)
	}
	// A how-to with the titles in <known>: no known problem comes up.
	rows = append(rows, Row{ID: "known-howto-en", Suite: "full", Cat: "known", Lang: "en", Q: "how do I reopen a tab I closed",
		Kind: strList{assist.KindAnswer}, Article: strList{"reopen-tab"}, MustNot: []string{"already know", "knows about", "aware"}, Known: titles,
		Expect: &Expect{Sent: &yes, Offer: "none"}})
	for i := range rows {
		rows[i].raw = []byte(fmt.Sprintf("%s|%q|%q", rows[i].ID, rows[i].Q, titles)) // the cache key's part
		rows[i].source = "known"
	}
	return rows
}

// knownRecord is the record a known run writes, or why it writes none.
func knownRecord(h *assist.Help, titles []string, first *Trace, only string, code int, run string, now time.Time, st *runState) (evalgate.LastKnown, string) {
	var k evalgate.LastKnown
	switch {
	case only != "":
		return k, "a run with -only"
	case code != exitPass:
		return k, "the run did not pass"
	case first == nil || first.AnswerHash == "":
		return k, "the bot reports no answer_hash (an older bot on dev)"
	case first.AnswerHash != h.AnswerHash:
		return k, "the bot's help is not this checkout's help-dev.json (answer_hash differs)"
	}
	if why := oneBot(first, st); why != "" {
		return k, why
	}
	passed, rows := st.count()
	if rows != 2*len(titles)+1 || passed != rows {
		return k, fmt.Sprintf("%d of %d known rows passed; every one must", passed, rows)
	}
	for _, r := range st.results {
		if r.Cached {
			return k, "a result came from the cache"
		}
		if r.Trace == nil || r.Trace.AnswerHash != h.AnswerHash || r.Trace.BotHash != first.BotHash {
			return k, "row " + r.ID + " ran on another help or bot, or says neither"
		}
		if r.Trace.Known != len(titles) {
			return k, "row " + r.ID + " ran without every title in <known>"
		}
	}
	k = evalgate.LastKnown{AnswerHash: h.AnswerHash, BotHash: first.BotHash, Run: run, Date: now.UTC().Format("2006-01-02"), Passed: passed, Rows: rows}
	for _, t := range titles {
		k.Known = append(k.Known, assist.KnownHash(t))
	}
	return k, ""
}
