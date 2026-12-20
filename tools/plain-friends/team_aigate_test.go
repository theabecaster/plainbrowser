package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
	"plainbrowser.com/plain-friends/proto"
)

// gateFixture is an image's help and eval folders, and production's
// variables with the AI on.
type gateFixture struct {
	help, eval string
	helpHash   string
	env        map[string]string
	// policy is the provider the fixture's server says its privacy policy
	// names (GET /v1/team/provider); "" answers null, "-" answers 404.
	policy string
}

func newGateFixture(t *testing.T) *gateFixture {
	t.Helper()
	dir := t.TempDir()
	g := &gateFixture{help: filepath.Join(dir, "help"), eval: filepath.Join(dir, "eval")}
	for _, d := range []string{g.help, g.eval} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	g.setHelp(t, baseHelp())
	gates, err := os.ReadFile("eval/gates.json") // the committed bar, 0.97 (owner, 2026-12-16)
	if err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(g.eval, evalgate.GatesFile), gates, 0o644)
	s := func() string { return base64.RawURLEncoding.EncodeToString(randSeed()) }
	g.env = map[string]string{
		"PLAIN_TEAM_ACCOUNT_ID": proto.NewV4().String(), "PLAIN_TEAM_SECRET": s(),
		"PLAIN_TEAM_ACCOUNT_KEY_SEED": s(), "PLAIN_TEAM_DEVICE_KEY_SEED": s(), "PLAIN_TEAM_PREKEY_SEED": s(),
		"PLAIN_TEAM_AI_PROVIDER": "openai", "PLAIN_TEAM_AI_KEY": "k",
		"PLAIN_TEAM_HELP_DIR": g.help, "PLAIN_TEAM_EVAL_DIR": g.eval,
	}
	g.policy = "openai"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path != "/v1/team/provider" || r.Header.Get("Plain-Client") == "" || g.policy == "-":
			http.NotFound(w, r)
		case g.policy == "":
			fmt.Fprint(w, `{"provider":null}`)
		default:
			fmt.Fprintf(w, `{"provider":%q}`, g.policy)
		}
	}))
	t.Cleanup(srv.Close)
	g.env["PLAIN_TEAM_SERVER"] = srv.URL
	return g
}

func (g *gateFixture) getenv(k string) string { return g.env[k] }

// baseHelp is a small help-dev.json: one article, a place, a phrase group, a
// fixed line and two builds' release notes.
func baseHelp() map[string]any {
	return map[string]any{
		"build":    0,
		"articles": []any{map[string]any{"id": "tabs", "title": "Tabs", "answer": map[string]any{"en": "Swipe up."}}},
		"places":   []any{"tabs"},
		"phrases":  map[string]any{"othersChats": map[string]any{"en": []any{"other people's chats"}}},
		"lines":    map[string]any{"othersChats": map[string]any{"en": "I can't see other people's chats."}},
		"releases": []any{
			map[string]any{"build": 2612151950, "version": "0.1.0", "lines": []any{map[string]any{"kind": "New", "article": "tabs", "text": "Tabs."}}},
			map[string]any{"build": 2612160849, "version": "0.1.0", "lines": []any{map[string]any{"kind": "Fixed", "article": "tabs", "text": "Swipes."}}},
		},
	}
}

// setHelp writes the image's help-dev.json; helpHash is its answer hash.
func (g *gateFixture) setHelp(t *testing.T, h map[string]any) {
	t.Helper()
	b, _ := json.Marshal(h)
	if err := os.WriteFile(filepath.Join(g.help, "help-dev.json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	g.helpHash = assist.AnswerHashOf(b)
}

// notes records the given help's notes as checked at its answer hash.
func (g *gateFixture) notes(t *testing.T, h map[string]any, builds ...int64) {
	t.Helper()
	b, _ := json.Marshal(h)
	ph, err := assist.ParseHelpJSON(b)
	if err != nil {
		t.Fatal(err)
	}
	n := evalgate.LastNotes{AnswerHash: ph.AnswerHash, BotHash: botHash(), Notes: map[string]string{}, Date: "2026-12-16"}
	for _, r := range ph.Releases {
		for _, want := range builds {
			if r.Build == want {
				n.Notes[fmt.Sprint(r.Build)] = r.Hash()
			}
		}
	}
	g.writeJSON(t, evalgate.LastNotesFile, n)
}

func (g *gateFixture) writeJSON(t *testing.T, name string, v any) {
	t.Helper()
	b, _ := json.Marshal(v)
	if err := os.WriteFile(filepath.Join(g.eval, name), b, 0o644); err != nil {
		t.Fatal(err)
	}
}

// pass writes records that open the gate: bm25 at the bar, the smoke run at
// this prompt, model and help.
func (g *gateFixture) pass(t *testing.T) {
	g.retrieval(t, "bm25", 0.98, g.helpHash)
	g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: assist.PromptHash(), Model: "gpt-6-luna", AnswerHash: g.helpHash, BotHash: botHash(), Date: "2026-12-10"})
}

func (g *gateFixture) retrieval(t *testing.T, mode string, rate float64, help string) {
	g.writeJSON(t, evalgate.LastRetrievalFile, evalgate.LastRetrieval{Modes: map[string]evalgate.RetrievalRecord{
		mode: {Rate: rate, Hit: int(rate*1000 + 0.5), Rows: 1000, AnswerHash: help, BotHash: botHash(), Date: "2026-12-10"}}})
}

func TestAIGate(t *testing.T) {
	cases := []struct {
		name  string
		setup func(t *testing.T, g *gateFixture)
		state string
		why   string
	}{
		{"production with no record", func(t *testing.T, g *gateFixture) {}, aiGateShut, "retrieval bm25 has no recorded run"},
		{"no smoke record", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			os.Remove(filepath.Join(g.eval, evalgate.LastSmokeFile))
		}, aiGateShut, "no passing smoke eval is recorded"},
		{"stale help hash", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.retrieval(t, "bm25", 0.99, "old")
		}, aiGateShut, "the help's articles, places or lines changed since retrieval bm25 was last measured"},
		{"stale smoke help", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: assist.PromptHash(), Model: "gpt-6-luna", AnswerHash: "old", BotHash: botHash()})
		}, aiGateShut, "the help's articles, places or lines changed since the last passing smoke eval"},
		{"a smoke record from before the answer hash", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: assist.PromptHash(), Model: "gpt-6-luna", HelpHash: g.helpHash, BotHash: botHash()})
		}, aiGateShut, "the help's articles, places or lines changed since the last passing smoke eval"},
		{"the answer code changed (smoke)", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: assist.PromptHash(), Model: "gpt-6-luna", AnswerHash: g.helpHash, BotHash: "old"})
		}, aiGateShut, "the bot's answer code (checks, fixed lines, fixtures) changed"},
		{"the answer code changed (retrieval)", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastRetrievalFile, evalgate.LastRetrieval{Modes: map[string]evalgate.RetrievalRecord{
				"bm25": {Rate: 0.99, Hit: 990, Rows: 1000, AnswerHash: g.helpHash, BotHash: "old", Date: "2026-12-10"}}})
		}, aiGateShut, "the bot's answer code changed since retrieval bm25"},
		{"another model", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.env["PLAIN_TEAM_AI_MODEL"] = "gpt-6.1-terra"
		}, aiGateShut, "the model (gpt-6.1-terra) is not the one"},
		{"another prompt", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: "old", Model: "gpt-6-luna", AnswerHash: g.helpHash, BotHash: botHash()})
		}, aiGateShut, "the prompt changed"},
		{"rate under the bar", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.retrieval(t, "bm25", 0.967, g.helpHash)
		}, aiGateShut, "finds the needed article for 96.7 % of questions (967 of 1000, 2026-12-10); the bar is 97 %"},
		{"mode mismatch: hybrid recorded, bm25 configured", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.retrieval(t, "hybrid", 0.99, g.helpHash)
		}, aiGateShut, "retrieval bm25 has no recorded run"},
		{"mode mismatch: bm25 recorded, hybrid configured", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.env["PLAIN_TEAM_RETRIEVAL"] = "hybrid"
		}, aiGateShut, "retrieval hybrid has no recorded run"},
		{"no gates.json", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			os.Remove(filepath.Join(g.eval, evalgate.GatesFile))
		}, aiGateShut, "cannot read the retrieval bar"},
		{"no help dir", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			delete(g.env, "PLAIN_TEAM_HELP_DIR")
		}, aiGateShut, "PLAIN_TEAM_HELP_DIR is unset"},
		{"everything passes", func(t *testing.T, g *gateFixture) { g.pass(t) }, aiGateOpen, ""},
		{"hybrid passes in its own mode", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.retrieval(t, "hybrid", 0.985, g.helpHash)
			g.env["PLAIN_TEAM_RETRIEVAL"] = "hybrid"
		}, aiGateOpen, ""},
		{"dev with no record", func(t *testing.T, g *gateFixture) { g.env["PLAIN_TEAM_ENV"] = "dev" }, aiGateDev, ""},
		{"dev under the bar", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.retrieval(t, "bm25", 0.5, "old")
			g.env["PLAIN_TEAM_ENV"] = "dev"
		}, aiGateDev, ""},
		{"no key", func(t *testing.T, g *gateFixture) { delete(g.env, "PLAIN_TEAM_AI_KEY") }, aiGateNoKey, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			g := newGateFixture(t)
			c.setup(t, g)
			v := aiGate(g.getenv)
			if v.State != c.state {
				t.Fatalf("state %s, want %s: %v", v.State, c.state, v.Reasons)
			}
			if c.why != "" && !strings.Contains(strings.Join(v.Reasons, " "), c.why) {
				t.Fatalf("reasons %q, want %q", v.Reasons, c.why)
			}
			if c.state != aiGateShut && len(v.Reasons) != 0 {
				t.Fatalf("reasons when not gated: %v", v.Reasons)
			}
			if v.gated() != (c.state == aiGateShut) {
				t.Fatal("gated")
			}
		})
	}
}

// check-config: 0 when the AI may run (or is not production's), 1 when the
// variables turn production's AI on but the gate keeps it off, 2 when a
// variable is wrong. Names and reasons only, never a value.
func TestTeamCheckConfig(t *testing.T) {
	run := func(g *gateFixture, args ...string) (int, string, string) {
		var out, errb bytes.Buffer
		code := teamMain(append([]string{"check-config"}, args...), &out, &errb, g.getenv)
		return code, out.String(), errb.String()
	}
	g := newGateFixture(t)
	code, out, _ := run(g)
	if code != 1 || !strings.Contains(out, "config ok\nAI gate: production AI is off: retrieval bm25 has no recorded run") {
		t.Fatalf("gated: %d %q", code, out)
	}
	if strings.Contains(out, g.env["PLAIN_TEAM_SECRET"]) {
		t.Fatal("a value printed")
	}
	code, out, _ = run(g, "--json")
	var m map[string]any
	if err := json.Unmarshal([]byte(out), &m); err != nil || code != 1 || m["ok"] != false || m["ai_gate"].(map[string]any)["state"] != aiGateShut {
		t.Fatalf("gated json: %d %q", code, out)
	}
	g.pass(t)
	if code, out, _ = run(g); code != 0 || !strings.Contains(out, "AI gate: open") {
		t.Fatalf("open: %d %q", code, out)
	}
	code, out, _ = run(g, "--json")
	if err := json.Unmarshal([]byte(out), &m); err != nil || code != 0 || m["ok"] != true {
		t.Fatalf("open json: %d %q", code, out)
	}
	g.retrieval(t, "bm25", 0.96, g.helpHash)
	if code, _, _ = run(g); code != 1 {
		t.Fatalf("under the bar: %d", code)
	}
	g.env["PLAIN_TEAM_ENV"] = "dev"
	if code, out, _ = run(g); code != 0 || !strings.Contains(out, "dev, not gated") {
		t.Fatalf("dev: %d %q", code, out)
	}
	// Audit B3: the bot's provider must be the one the server's privacy
	// policy names.
	if code, out, _ = run(g); code != 0 || !strings.Contains(out, "provider: the one the privacy policy names") {
		t.Fatalf("same provider: %d %q", code, out)
	}
	for policy, want := range map[string]string{
		"anthropic": "PLAIN_TEAM_AI_PROVIDER differs",
		"":          "has no Plain Team provider",
		"-":         "answered 404",
	} {
		g.policy = policy
		code, out, errs := run(g)
		if code != 2 || out != "" || !strings.Contains(errs, want) || strings.Contains(errs, "openai") {
			t.Fatalf("policy %q: %d %q %q", policy, code, out, errs)
		}
	}
	g.policy = "openai"
	server := g.env["PLAIN_TEAM_SERVER"]
	g.env["PLAIN_TEAM_SERVER"] = "http://127.0.0.1:1/?k=v"
	if code, _, errs := run(g); code != 2 || !strings.Contains(errs, "cannot reach PLAIN_TEAM_SERVER") || strings.Contains(errs, "127.0.0.1") {
		t.Fatalf("server down: %d %q", code, errs)
	}
	g.env["PLAIN_TEAM_SERVER"] = server
	g.policy = "anthropic"
	g.env["PLAIN_TEAM_AI_PROVIDER"] = ""
	if code, out, _ = run(g); code != 0 || !strings.Contains(out, "provider: no provider") {
		t.Fatalf("dev without a provider: %d %q", code, out)
	}
	g.env["PLAIN_TEAM_AI_PROVIDER"] = "openai"
	g.policy = "openai"
	delete(g.env, "PLAIN_TEAM_SECRET")
	code, out, errs := run(g)
	if code != 2 || out != "" || !strings.Contains(errs, "PLAIN_TEAM_SECRET") {
		t.Fatalf("bad config: %d %q %q", code, out, errs)
	}
}

// status shows the gate, and the assistant's own state is off while gated.
func TestTeamStatusShowsTheGate(t *testing.T) {
	fx := newTeamFixture(t)
	g := newGateFixture(t)
	status := func() map[string]any {
		var out, errb bytes.Buffer
		if code := teamMain([]string{"status", "--json", "--db", fx.path}, &out, &errb, g.getenv); code != 0 {
			t.Fatalf("status: %d %s", code, errb.String())
		}
		var m map[string]any
		if err := json.Unmarshal(out.Bytes(), &m); err != nil {
			t.Fatal(err)
		}
		return m
	}
	// assist reads its own variables from the process.
	t.Setenv("PLAIN_TEAM_AI_PROVIDER", "openai")
	t.Setenv("PLAIN_TEAM_AI_KEY", "k")
	m := status()
	gate := m["ai_gate"].(map[string]any)
	if gate["state"] != aiGateShut || m["ai_off"] != true || !strings.Contains(gate["reasons"].([]any)[0].(string), "no recorded run") {
		t.Fatalf("gated: %v", m)
	}
	if ai, _ := m["ai"].(map[string]any); ai["state"] != "off" {
		t.Fatalf("assistant: %v", m["ai"])
	}
	var out, errb bytes.Buffer
	teamMain([]string{"status", "--db", fx.path}, &out, &errb, g.getenv)
	if !strings.Contains(out.String(), "AI gate: production AI is off: ") {
		t.Fatalf("text: %q", out.String())
	}
	g.pass(t)
	m = status()
	if m["ai_gate"].(map[string]any)["state"] != aiGateOpen || m["ai_off"] != false {
		t.Fatalf("open: %v", m)
	}
	if ai, _ := m["ai"].(map[string]any); ai["state"] != "on" {
		t.Fatalf("assistant: %v", m["ai"])
	}
}

// The answer hash (lead, 2026-12-16): a changed article, place, control,
// phrase or fixed line shuts the gate exactly as before; a release note
// alone does not, and a note is told only when last-notes.json checked that
// very note at this answer hash.
func TestAIGateAnswerHashAndNotes(t *testing.T) {
	shuts := map[string]func(h map[string]any){
		"an article": func(h map[string]any) {
			h["articles"].([]any)[0].(map[string]any)["answer"] = map[string]any{"en": "Swipe down."}
		},
		"a new article": func(h map[string]any) {
			h["articles"] = append(h["articles"].([]any), map[string]any{"id": "new", "title": "New"})
		},
		"a place":   func(h map[string]any) { h["places"] = []any{"tabs", "settings"} },
		"a control": func(h map[string]any) { h["strings"] = []any{"Close All"} },
		"a phrase": func(h map[string]any) {
			h["phrases"].(map[string]any)["othersChats"] = map[string]any{"en": []any{"someone's chat"}}
		},
		"a fixed line": func(h map[string]any) { h["lines"].(map[string]any)["othersChats"] = map[string]any{"en": "No."} },
	}
	for name, change := range shuts {
		t.Run(name, func(t *testing.T) {
			g := newGateFixture(t)
			g.pass(t)
			h := baseHelp()
			change(h)
			g.setHelp(t, h)
			if v := aiGate(g.getenv); v.State != aiGateShut || !strings.Contains(strings.Join(v.Reasons, " "), "articles, places or lines changed") {
				t.Fatalf("%s changed: %s %v", name, v.State, v.Reasons)
			}
		})
	}
	// A note alone: the gate stays open; the new note is left out until the
	// notes record checks it, the checked one is told.
	g := newGateFixture(t)
	g.pass(t)
	g.notes(t, baseHelp(), 2612151950, 2612160849)
	v := aiGate(g.getenv)
	if v.State != aiGateOpen || len(v.Notes) != 2 || len(v.NotesLeftOut) != 0 {
		t.Fatalf("both checked: %s %v %v", v.State, v.Notes, v.NotesLeftOut)
	}
	h := baseHelp()
	h["releases"] = append(h["releases"].([]any), map[string]any{"build": 2612161200, "version": "0.1.0",
		"lines": []any{map[string]any{"kind": "New", "article": "tabs", "text": "Pins."}}})
	g.setHelp(t, h)
	v = aiGate(g.getenv)
	if v.State != aiGateOpen || fmt.Sprint(v.Notes) != "[2612151950 2612160849]" || fmt.Sprint(v.NotesLeftOut) != "[2612161200]" {
		t.Fatalf("a new note: %s %v %v %v", v.State, v.Notes, v.NotesLeftOut, v.Reasons)
	}
	allow := v.NoteAllowed()
	if allow == nil {
		t.Fatal("production tells every note")
	}
	// A checked note whose text changed since is left out too.
	h["releases"].([]any)[0].(map[string]any)["lines"] = []any{map[string]any{"kind": "New", "article": "tabs", "text": "Tabs, now."}}
	g.setHelp(t, h)
	v = aiGate(g.getenv)
	if v.State != aiGateOpen || fmt.Sprint(v.Notes) != "[2612160849]" {
		t.Fatalf("a changed note: %v %v", v.Notes, v.NotesLeftOut)
	}
	// The record made on other articles allows no note; none at all, none.
	g.notes(t, map[string]any{"articles": []any{map[string]any{"id": "other", "title": "Other"}}, "releases": h["releases"]}, 2612160849)
	if v = aiGate(g.getenv); v.State != aiGateOpen || len(v.Notes) != 0 || !strings.Contains(v.NotesWhy, "other articles") {
		t.Fatalf("other articles: %v %q", v.Notes, v.NotesWhy)
	}
	os.Remove(filepath.Join(g.eval, evalgate.LastNotesFile))
	if v = aiGate(g.getenv); v.State != aiGateOpen || len(v.Notes) != 0 || !strings.Contains(v.line(), "left out of answers") {
		t.Fatalf("no notes record: %v %q", v.Notes, v.line())
	}
	// Dev tells every note.
	g.env["PLAIN_TEAM_ENV"] = "dev"
	if v = aiGate(g.getenv); v.NoteAllowed() != nil {
		t.Fatal("dev filters notes")
	}
}

// The help source tells only the notes the gate allows, from whichever
// bundle holds them.
func TestNotesFollowTheGate(t *testing.T) {
	dir := t.TempDir()
	h := baseHelp()
	h["build"] = 2612160849
	b, _ := json.Marshal(h)
	os.WriteFile(filepath.Join(dir, "help-2612160849.json"), b, 0o644)
	ph, _ := assist.ParseHelpJSON(b)
	checked := ph.Releases[0]
	src := &assist.DirSource{Dir: dir, NoteAllowed: func(build int64, hash string) bool { return build == checked.Build && hash == checked.Hash() }}
	notes := src.Notes()
	if len(notes) != 1 || notes[0].Build != checked.Build {
		t.Fatalf("notes %v", notes)
	}
	if all := (&assist.DirSource{Dir: dir}).Notes(); len(all) != 2 {
		t.Fatalf("no filter: %d", len(all))
	}
}

// A help naming a top-level member twice hashes whole: parsing merges the
// two, so a change hidden in the first copy still changes the hash.
func TestAnswerHashDuplicateMembers(t *testing.T) {
	a := []byte(`{"articles":[{"id":"a","title":"A"}],"lines":{"x":"1"},"lines":{"y":"2"},"releases":[]}`)
	b := []byte(`{"articles":[{"id":"a","title":"A"}],"lines":{"x":"3"},"lines":{"y":"2"},"releases":[]}`)
	if assist.AnswerHashOf(a) == assist.AnswerHashOf(b) {
		t.Fatal("a change in a duplicate member kept the hash")
	}
	c := []byte(`{"articles":[{"id":"a","title":"A"}],"lines":{"y":"2"},"releases":[{"build":1}]}`)
	d := []byte(`{"articles":[{"id":"a","title":"A"}],"lines":{"y":"2"},"releases":[{"build":2}]}`)
	if assist.AnswerHashOf(c) != assist.AnswerHashOf(d) {
		t.Fatal("a release change moved the answer hash")
	}
}

// public-key prints the anchor's public key from the seed, the same key the
// bot signs with, and never the seed.
func TestTeamPublicKey(t *testing.T) {
	g := newGateFixture(t)
	var out, errb bytes.Buffer
	if code := teamMain([]string{"public-key", "--json"}, &out, &errb, g.getenv); code != 0 {
		t.Fatalf("exit %d %s", code, errb.String())
	}
	var m map[string]any
	if err := json.Unmarshal(out.Bytes(), &m); err != nil {
		t.Fatal(err)
	}
	seed, _ := parseSeed("x", g.env["PLAIN_TEAM_ACCOUNT_KEY_SEED"])
	st := &State{AccountKeySeed: seed}
	want := base64.RawURLEncoding.EncodeToString(st.accountKey().Public().(ed25519.PublicKey))
	if m["account_key"] != want || m["account_id"] != strings.ToLower(g.env["PLAIN_TEAM_ACCOUNT_ID"]) {
		t.Fatalf("got %v, want key %s", m, want)
	}
	if strings.Contains(out.String(), g.env["PLAIN_TEAM_ACCOUNT_KEY_SEED"]) || strings.Contains(out.String(), base64.RawURLEncoding.EncodeToString(seed)) {
		t.Fatal("the seed was printed")
	}
	out.Reset()
	teamMain([]string{"public-key"}, &out, &errb, g.getenv)
	if !strings.Contains(out.String(), "account_key "+want) {
		t.Fatalf("text: %q", out.String())
	}
	delete(g.env, "PLAIN_TEAM_ACCOUNT_KEY_SEED")
	if code := teamMain([]string{"public-key"}, &out, &errb, g.getenv); code != 2 {
		t.Fatalf("no seed: %d", code)
	}
}
