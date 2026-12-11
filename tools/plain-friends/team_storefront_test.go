package main

import (
	"encoding/base64"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// The EU gate on the bot (docs/research/team-friend-design.md §10.7): a
// question from a listed App Store storefront never reaches the model, and
// neither does one that names no storefront (a build from before the gate)
// or a malformed one. An unlisted storefront is asked as before.
func TestStorefrontGateKeepsQuestionsFromTheModel(t *testing.T) {
	fx := newTeamFixture(t)
	fx.team.cfg.OffStorefronts = map[string]bool{"FRA": true, "DEU": true}
	p := fx.fs.person()
	fx.ai.out = AssistOutcome{Send: true, Kind: "answer", Text: "That's Page Appearance."}
	ask := func(extra string) int {
		before := len(fx.ai.asked)
		id := proto.NewV4().String()
		body := fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":"how do I make sites dark","build":2612091530,"lang":"en","provider":"openai","epoch":3,"expires":%d%s}`,
			id, fx.clock.now().Add(5*time.Second).Unix(), extra)
		fx.deliver(p, body) // a malformed body is skipped: the counts below say what happened
		for fx.team.answerOne(fx.ctx) {
		}
		return len(fx.ai.asked) - before
	}
	for _, extra := range []string{``, `,"storefront":"FRA"`, `,"storefront":"deu"`, `,"storefront":""`, `,"storefront":"FR"`,
		`,"storefront":"FRAN"`, `,"storefront":"F1A"`, `,"storefront":7`} {
		if n := ask(extra); n != 0 {
			t.Errorf("%q reached the model", extra)
		}
	}
	if fx.count(`SELECT count(*) FROM questions`) != 0 || fx.count(`SELECT count(*) FROM outbox WHERE kind != 'eval'`) != 0 {
		t.Fatal("a gated question was kept or answered")
	}
	if ask(`,"storefront":"USA"`) != 1 || ask(`,"storefront":"jpn"`) != 1 {
		t.Fatal("an unlisted storefront was not asked")
	}
	// The list is the variable's: an empty list still gates a missing storefront.
	fx.team.cfg.OffStorefronts = map[string]bool{}
	if ask(``) != 0 || ask(`,"storefront":"FRA"`) != 1 {
		t.Fatal("an empty list")
	}
}

// The consent body carries the storefront too: a yes from a listed one is
// not recorded (the app never shows the card there). A withdrawal always
// is, and so is a yes from a build that sends no storefront (its questions
// are gated anyway, and a later build keeps the person's word).
func TestStorefrontGateOnConsent(t *testing.T) {
	fx := newTeamFixture(t)
	fx.team.cfg.OffStorefronts = map[string]bool{"FRA": true}
	p := fx.fs.person()
	for _, body := range []string{
		`{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"yes","epoch":4,"storefront":"FRA"}`,
		`{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"yes","epoch":5,"storefront":"F"}`,
		`{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"off","epoch":6,"storefront":"FRA"}`,
		`{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"yes","epoch":7}`,
		`{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"yes","epoch":8,"storefront":"USA"}`,
	} {
		fx.deliver(p, body)
	}
	var epochs []int64
	for _, c := range fx.ai.consents {
		epochs = append(epochs, c.Epoch)
	}
	if !slices.Equal(epochs, []int64{6, 7, 8}) {
		t.Fatalf("recorded %v", epochs)
	}
}

// PLAIN_TEAM_AI_OFF_STOREFRONTS: unset is the EU and EEA, the same list as
// the server's; "none" lists nothing; a malformed value stops the start.
func TestStorefrontVariable(t *testing.T) {
	s := func() string { return base64.RawURLEncoding.EncodeToString(randSeed()) }
	env := map[string]string{"PLAIN_TEAM_ACCOUNT_ID": proto.NewV4().String(), "PLAIN_TEAM_SECRET": s(),
		"PLAIN_TEAM_ACCOUNT_KEY_SEED": s(), "PLAIN_TEAM_DEVICE_KEY_SEED": s(), "PLAIN_TEAM_PREKEY_SEED": s()}
	get := func(k string) string { return env[k] }
	cfg, err := teamConfigFromEnv("/x", get)
	if err != nil || len(cfg.OffStorefronts) != 30 || !cfg.OffStorefronts["FRA"] || !cfg.OffStorefronts["NOR"] || cfg.OffStorefronts["USA"] {
		t.Fatalf("default: %v %v", cfg.OffStorefronts, err)
	}
	// The server holds the same default (server/internal/config/team_ai.go).
	src, err := os.ReadFile("../../server/internal/config/team_ai.go")
	if err != nil {
		t.Fatal(err)
	}
	block := regexp.MustCompile(`(?s)var euEEAStorefronts = \[\]string\{(.*?)\}`).FindSubmatch(src)
	if block == nil {
		t.Fatal("the server's list is not where it was")
	}
	var server []string
	for _, m := range regexp.MustCompile(`"([A-Z]{3})"`).FindAllSubmatch(block[1], -1) {
		server = append(server, string(m[1]))
	}
	var bot []string
	for c := range cfg.OffStorefronts {
		bot = append(bot, c)
	}
	slices.Sort(server)
	slices.Sort(bot)
	if !slices.Equal(server, bot) {
		t.Fatalf("server %v, bot %v", server, bot)
	}
	env["PLAIN_TEAM_AI_OFF_STOREFRONTS"] = "none"
	if cfg, err := teamConfigFromEnv("/x", get); err != nil || len(cfg.OffStorefronts) != 0 || cfg.OffStorefronts == nil {
		t.Fatalf("none: %v %v", cfg.OffStorefronts, err)
	}
	env["PLAIN_TEAM_AI_OFF_STOREFRONTS"] = "gbr, FRA"
	if cfg, err := teamConfigFromEnv("/x", get); err != nil || len(cfg.OffStorefronts) != 2 || !cfg.OffStorefronts["GBR"] {
		t.Fatalf("own list: %v %v", cfg.OffStorefronts, err)
	}
	for _, bad := range []string{"FR", "FRA,,X", " , "} {
		env["PLAIN_TEAM_AI_OFF_STOREFRONTS"] = bad
		if _, err := teamConfigFromEnv("/x", get); err == nil || !strings.Contains(err.Error(), "PLAIN_TEAM_AI_OFF_STOREFRONTS") {
			t.Errorf("%q: %v", bad, err)
		}
	}
}
