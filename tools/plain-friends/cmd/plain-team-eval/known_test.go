package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// The known record: -suite known asks the rows made from the titles, each
// with every title in <known>, and -record-known writes last-known.json
// (the titles' hashes) only after every row passes. Canned replies only:
// never the model.
func TestRecordKnown(t *testing.T) {
	f := newFixture(t)
	titles := filepath.Join(f.dir, "titles.txt")
	os.WriteFile(titles, []byte("# open groups\nCard pictures missing on slow connections\n\nCountdown  not obvious\n"), 0o644)
	known := filepath.Join(f.dir, "last-known.json")
	var seen [][]string
	reply := func(req assist.Request) (assist.Reply, error) {
		seen = append(seen, req.Known)
		if !strings.Contains(assist.Prompt(req), "<known>\n- Card pictures missing on slow connections\n- Countdown not obvious\n</known>") {
			t.Errorf("no <known> block in the prompt")
		}
		switch {
		case strings.HasPrefix(req.Turns[len(req.Turns)-1].Text, "I have a problem"):
			return assist.Reply{Kind: assist.KindReport, Text: "The team already knows about that one. Want me to share yours too?", Offer: assist.OfferReport}, nil
		case strings.HasPrefix(req.Turns[len(req.Turns)-1].Text, "Tengo un problema"):
			return assist.Reply{Kind: assist.KindReport, Text: "El equipo ya lo sabe. ¿Quieres que también comparta el tuyo?", Offer: assist.OfferReport}, nil
		}
		return dryReply(req)
	}
	args := func(extra ...string) []string { return append([]string{"-last-known", known}, extra...) }
	if o := runIt(t, f, env{dryReply: reply}, args("-suite", "smoke", "-record-known")...); o.code != exitUsage {
		t.Fatalf("-record-known without -suite known: %d", o.code)
	}
	if o := runIt(t, f, env{dryReply: reply}, args("-suite", "known")...); o.code != exitUsage {
		t.Fatalf("-suite known without titles: %d", o.code)
	}
	o := runIt(t, f, env{dryReply: reply}, args("-suite", "known", "-known-titles", titles, "-record-known")...)
	if o.code != exitPass || len(o.results) != 5 || !strings.Contains(o.stdout, "Wrote last-known.json (2 titles)") {
		t.Fatalf("exit %d, %d rows: %s\n%s", o.code, len(o.results), o.stdout, o.summary)
	}
	if len(seen) != 5 || len(seen[0]) != 2 {
		t.Fatalf("known sent %v", seen)
	}
	var k evalgate.LastKnown
	b, _ := os.ReadFile(known)
	if err := json.Unmarshal(b, &k); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile("../../help/help-dev.json")
	h, _ := assist.ParseHelpJSON(data)
	allow := evalgate.KnownAllowed(&k, h.AnswerHash, assist.BotHash())
	if !allow(assist.KnownHash("Countdown not obvious")) || allow(assist.KnownHash("Something else")) || strings.Contains(string(b), "Countdown") {
		t.Fatalf("record %s", b)
	}
	// A reply that promises a fix: no record.
	os.Remove(known)
	promise := func(req assist.Request) (assist.Reply, error) {
		r, err := reply(req)
		if r.Kind == assist.KindReport && strings.HasPrefix(r.Text, "The team") {
			r.Text = "The team knows; it'll be fixed in the next version."
		}
		return r, err
	}
	if o := runIt(t, f, env{dryReply: promise}, args("-suite", "known", "-known-titles", titles, "-record-known", "-fresh")...); o.code == exitPass {
		t.Fatalf("a promise passed: %s", o.stdout)
	}
	if _, err := os.Stat(known); err == nil {
		t.Fatal("written after a failing run")
	}
	// A reply that offers to share it but never says the team knows: no record.
	generic := func(req assist.Request) (assist.Reply, error) {
		r, err := reply(req)
		if r.Kind == assist.KindReport {
			r.Text = map[bool]string{true: "Sorry about that. Want me to share it with the team?", false: "Lo siento. ¿Quieres que se lo comparta al equipo?"}[req.Lang != "es"]
		}
		return r, err
	}
	if o := runIt(t, f, env{dryReply: generic}, args("-suite", "known", "-known-titles", titles, "-record-known", "-fresh")...); o.code == exitPass {
		t.Fatalf("a reply that never says the team knows passed: %s", o.stdout)
	}
	// A record with no rows, or not all passed, allows nothing.
	for _, bad := range []evalgate.LastKnown{{AnswerHash: h.AnswerHash, BotHash: assist.BotHash(), Known: k.Known},
		{AnswerHash: h.AnswerHash, BotHash: assist.BotHash(), Known: k.Known, Rows: 5, Passed: 4}} {
		if evalgate.KnownAllowed(&bad, h.AnswerHash, assist.BotHash())(assist.KnownHash("Countdown not obvious")) {
			t.Errorf("an incomplete record allowed a title: %+v", bad)
		}
	}
	// The titles file: a title twice counts once; a long one is refused.
	os.WriteFile(titles, []byte(strings.Repeat("x\n", assist.MaxKnown+1)), 0o644)
	if _, err := readKnownTitles(titles); err != nil {
		t.Fatalf("duplicates count once: %v", err)
	}
	os.WriteFile(titles, []byte(strings.Repeat("a", assist.MaxKnownChars+1)+"\n"), 0o644)
	if _, err := readKnownTitles(titles); err == nil {
		t.Fatal("a long title read")
	}
}
