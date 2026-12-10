package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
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
	help := []byte(`{"articles":[]}`)
	os.WriteFile(filepath.Join(g.help, "help-dev.json"), help, 0o644)
	g.helpHash = assist.HashBytes(help)
	gates, err := os.ReadFile("eval/gates.json") // the committed bar, 0.98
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
	return g
}

func (g *gateFixture) getenv(k string) string { return g.env[k] }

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
	g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: assist.PromptHash(), Model: "gpt-6-luna", HelpHash: g.helpHash, Date: "2026-12-10"})
}

func (g *gateFixture) retrieval(t *testing.T, mode string, rate float64, help string) {
	g.writeJSON(t, evalgate.LastRetrievalFile, evalgate.LastRetrieval{Modes: map[string]evalgate.RetrievalRecord{
		mode: {Rate: rate, Hit: int(rate*1000 + 0.5), Rows: 1000, HelpHash: help, Date: "2026-12-10"}}})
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
		}, aiGateShut, "the help changed since retrieval bm25 was last measured"},
		{"stale smoke help", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: assist.PromptHash(), Model: "gpt-6-luna", HelpHash: "old"})
		}, aiGateShut, "the help changed since the last passing smoke eval"},
		{"another model", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.env["PLAIN_TEAM_AI_MODEL"] = "gpt-6.1-terra"
		}, aiGateShut, "the model (gpt-6.1-terra) is not the one"},
		{"another prompt", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.writeJSON(t, evalgate.LastSmokeFile, evalgate.LastSmoke{PromptHash: "old", Model: "gpt-6-luna", HelpHash: g.helpHash})
		}, aiGateShut, "the prompt changed"},
		{"rate under the bar", func(t *testing.T, g *gateFixture) {
			g.pass(t)
			g.retrieval(t, "bm25", 0.967, g.helpHash)
		}, aiGateShut, "finds the needed article for 96.7 % of questions (967 of 1000, 2026-12-10); the bar is 98 %"},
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
		{"kill switch", func(t *testing.T, g *gateFixture) { g.env["PLAIN_TEAM_AI"] = "off" }, aiGateOff, ""},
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
	g.retrieval(t, "bm25", 0.97, g.helpHash)
	if code, _, _ = run(g); code != 1 {
		t.Fatalf("under the bar: %d", code)
	}
	g.env["PLAIN_TEAM_AI"] = "off"
	if code, out, _ = run(g); code != 0 || !strings.Contains(out, "PLAIN_TEAM_AI=off") {
		t.Fatalf("off: %d %q", code, out)
	}
	delete(g.env, "PLAIN_TEAM_AI")
	g.env["PLAIN_TEAM_ENV"] = "dev"
	if code, out, _ = run(g); code != 0 || !strings.Contains(out, "dev, not gated") {
		t.Fatalf("dev: %d %q", code, out)
	}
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
