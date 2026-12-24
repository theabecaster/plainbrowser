package main

import (
	"context"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
	"plainbrowser.com/plain-friends/proto"
)

// Only open, confirmed, titled groups are known, and only their titles: no
// reporter, no words, no count.
func TestKnownTitlesFromGroups(t *testing.T) {
	fx := newTeamFixture(t)
	a, b := fx.fs.person(), fx.fs.person()
	for i, p := range []*testPerson{a, b, a, b, a, b} {
		fx.deliver(p, reportBody(proto.NewV4().String(), fmt.Sprintf("Cards blank %d", i), "my secret words", true))
	}
	b64 := func(s string) string { return base64.RawURLEncoding.EncodeToString([]byte(s)) }
	if _, code := runCLI(t, fx, "feedback", "group", "confirm", "1", "2", "--title", b64("Card pictures   missing on slow connections")); code != 0 {
		t.Fatal("confirm with a title")
	}
	runCLI(t, fx, "feedback", "group", "confirm", "3", "4") // untitled: not known
	if _, code := runCLI(t, fx, "feedback", "group", "confirm", "5", "6", "--title", b64("Countdown not obvious")); code != 0 {
		t.Fatal("confirm 5 6")
	}
	ctx := context.Background()
	got := knownTitles(ctx, fx.team.db)
	if fmt.Sprint(got) != "[Countdown not obvious Card pictures missing on slow connections]" {
		t.Fatalf("known %q", got)
	}
	for _, g := range got {
		if strings.Contains(g, "secret") || strings.Contains(g, "Cards blank") {
			t.Fatalf("a reporter's words in a title: %q", g)
		}
	}
	// Fixed: out. Its reports all closed: out.
	runCLI(t, fx, "feedback", "close", "5", "--fixed-in", "2612150900")
	if got := knownTitles(ctx, fx.team.db); fmt.Sprint(got) != "[Card pictures missing on slow connections]" {
		t.Fatalf("after fixed: %q", got)
	}
	runCLI(t, fx, "feedback", "close", "1")
	runCLI(t, fx, "feedback", "close", "2")
	if got := knownTitles(ctx, fx.team.db); len(got) != 0 {
		t.Fatalf("after closed: %q", got)
	}
	// A title given later, and taken away.
	if m, code := runCLI(t, fx, "feedback", "group", "title", "2", "--title", b64("Blank cards")); code != 0 || m["titled"] != true {
		t.Fatalf("title %v", m)
	}
	if got := knownTitles(ctx, fx.team.db); fmt.Sprint(got) != "[Blank cards]" {
		t.Fatalf("titled later: %q", got)
	}
	m, _ := runCLI(t, fx, "feedback", "group", "list")
	if gs := m["groups"].([]any); len(gs) != 3 || gs[1].(map[string]any)["known"] != true || gs[0].(map[string]any)["known"] != false {
		t.Fatalf("list %v", m)
	}
	if _, code := runCLI(t, fx, "feedback", "group", "title", "2", "--clear"); code != 0 {
		t.Fatal("clear")
	}
	if got := knownTitles(ctx, fx.team.db); len(got) != 0 {
		t.Fatalf("cleared: %q", got)
	}
	// Refused: two lines' worth, too long, not base64, both or neither flag, no group.
	for _, args := range [][]string{
		{"feedback", "group", "title", "2", "--title", b64(strings.Repeat("a", assist.MaxKnownChars+1))},
		{"feedback", "group", "title", "2", "--title", b64("Cards blank for ana@example.org")},
		{"feedback", "group", "title", "2", "--title", "!!"},
		{"feedback", "group", "title", "2"},
		{"feedback", "group", "title", "2", "--clear", "--title", b64("x")},
		{"feedback", "group", "title", "99", "--title", b64("x")},
	} {
		if _, code := runCLI(t, fx, args...); code == 0 {
			t.Errorf("%v taken", args)
		}
	}
}

// Production tells a known title only when last-known.json checked it at
// this answer and bot hash; dev tells all.
func TestAIGateKnown(t *testing.T) {
	g := newGateFixture(t)
	g.pass(t)
	v := aiGate(g.getenv)
	if v.State != aiGateOpen || !strings.Contains(v.KnownWhy, "no known record") {
		t.Fatalf("no record: %s %q", v.State, v.KnownWhy)
	}
	if allow := v.KnownAllowed(); allow == nil || allow("Countdown not obvious") {
		t.Fatal("production told an unchecked title")
	}
	k := evalgate.LastKnown{AnswerHash: g.helpHash, BotHash: botHash(), Known: []string{assist.KnownHash("Countdown not obvious")}, Date: "2026-12-18", Passed: 5, Rows: 5}
	g.writeJSON(t, evalgate.LastKnownFile, k)
	v = aiGate(g.getenv)
	allow := v.KnownAllowed()
	if v.KnownWhy != "" || !allow("Countdown  not obvious") || allow("Blank cards") {
		t.Fatalf("checked: %q", v.KnownWhy)
	}
	k.AnswerHash = "other"
	g.writeJSON(t, evalgate.LastKnownFile, k)
	if v = aiGate(g.getenv); v.KnownAllowed()("Countdown not obvious") || !strings.Contains(v.line(), "no known problem is told") {
		t.Fatalf("other help: %q", v.line())
	}
	os.WriteFile(filepath.Join(g.eval, evalgate.LastKnownFile), []byte("{"), 0o644)
	if v = aiGate(g.getenv); v.State != aiGateOpen || v.KnownAllowed()("Countdown not obvious") {
		t.Fatal("a broken record shut the gate or told a title")
	}
	g.env["PLAIN_TEAM_ENV"] = "dev"
	if v = aiGate(g.getenv); v.KnownAllowed() != nil {
		t.Fatal("dev filters known titles")
	}
}
