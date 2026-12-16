package assist

import (
	"context"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Round 2, finding 5: a revocation or deletion during the call stops the
// answer, cancels the call, and keeps nothing; dispatch re-checks consent.
func TestRevocationDuringCall(t *testing.T) {
	ctx := context.Background()
	for _, how := range []string{"off", "older off", "deleted"} {
		t.Run(how, func(t *testing.T) {
			c := newClock()
			started := make(chan struct{})
			f := &fakeAnswerer{delay: 2 * time.Second}
			inner := f.reply
			f.reply = inner
			s := newService(t, &signalAnswerer{fakeAnswerer: f, started: started}, c, nil)
			consent(t, s, "acct", 1)
			done := make(chan Outcome)
			go func() {
				out, _ := s.Handle(ctx, question(c, "acct", "where are my favorites"))
				done <- out
			}()
			<-started
			switch how {
			case "off":
				s.SetConsent(ctx, "acct", Consent{Provider: ProviderOpenAI, State: ConsentOff, Epoch: 1})
			case "older off": // another device, its clock behind
				s.SetConsent(ctx, "acct", Consent{Provider: ProviderOpenAI, State: ConsentNo, Epoch: 0})
			case "deleted":
				s.ForgetAccount(ctx, "acct")
			}
			select {
			case out := <-done:
				if out.Send {
					t.Fatal("answer sent after the consent changed")
				}
			case <-time.After(time.Second):
				t.Fatal("the call was not cancelled")
			}
			var n int
			s.db.QueryRow(`SELECT COUNT(*) FROM assist_turns`).Scan(&n)
			if n != 0 {
				t.Fatal("thread kept")
			}
		})
	}
}

type signalAnswerer struct {
	*fakeAnswerer
	started chan struct{}
}

func (a *signalAnswerer) Answer(ctx context.Context, req Request) (Reply, error) {
	close(a.started)
	return a.fakeAnswerer.Answer(ctx, req)
}

func TestDispatchRechecksConsent(t *testing.T) {
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	consent(t, s, "acct", 1)
	req := BuildRequest(seedHelp(t), "where are my favorites", "en", nil)
	s.SetConsent(context.Background(), "acct", Consent{Provider: ProviderOpenAI, State: ConsentOff, Epoch: 1})
	if id, _, _, err := s.reserve(context.Background(), question(c, "acct", "q"), nil, req, c.Now()); err != nil || id != 0 {
		t.Fatalf("reserved %d after off (%v)", id, err)
	}
	// The core's check, inside its own transaction: a later yes, and a
	// question from before the withdrawal.
	consent(t, s, "acct", 2)
	tx, _ := s.db.Begin()
	defer tx.Rollback()
	q := question(c, "acct", "q")
	q.Epoch = 2
	if ok, err := s.StillAuthorized(context.Background(), tx, q); !ok || err != nil {
		t.Fatal("current consent not authorized")
	}
	q.Epoch = 0
	if ok, _ := s.StillAuthorized(context.Background(), tx, q); ok {
		t.Fatal("a question from before the withdrawal authorized")
	}
}

// Round 2, finding 9.
func TestIdentityAndNavigationClaims(t *testing.T) {
	h := seedHelp(t)
	for _, text := range []string{
		"My name is Abe.",
		"Abe here.",
		"Abe here, I can help.",
		"It's Abe speaking.",
		"Thanks for writing. — Abe",
		"I made Plain, so ask me anything.",
		"I'm the developer.",
		"Me llamo Abe.",
		"Aquí Abe.",
		"Open the Secret Panel in Settings.",
		"Go to Developer Options and turn it on.",
		"Tap Unlock Everything.",
		"Toca Panel Secreto.",
	} {
		if TextProblem(text, h) == "" {
			t.Errorf("%q passed", text)
		}
	}
	for _, text := range []string{
		"I'll pass it to Abe.",
		"Abe reads what you send him.",
		"Open More, then Site Settings, and turn off Content Blocking.",
		"Tap the moon at the start of the address bar.",
		"Open your Passport and tap Delete Account.",
		"Open Settings and Search Engine.",
		"Toca Delete Account al final.",
	} {
		if p := TextProblem(text, h); p != "" {
			t.Errorf("%q refused: %s", text, p)
		}
	}
	// Identity is never the model's words.
	req := Request{Turns: []Turn{{Role: "user", Text: "are you a real person?"}}, Lang: "en"}
	c := Check(Reply{Kind: KindIdentity, Text: "Yes, I'm Abe."}, req, h)
	if !c.Send || c.Text != defaultLines["person"]["en"] {
		t.Fatalf("%+v", c)
	}
	req.Turns[0].Text = "who are you"
	if c := Check(Reply{Kind: KindIdentity, Text: "Abe here."}, req, h); c.Text != defaultLines["who"]["en"] {
		t.Fatalf("%+v", c)
	}
}

// Round 2, finding 10: small talk as help-eval.py decides it.
func TestSmallTalkRule(t *testing.T) {
	h := seedHelp(t)
	cases := map[string]string{
		"thanks!":                "thanks",
		"thanks so much":         "thanks",
		"hi, tabs disappeared":   "", // a help word left over
		"thanks, it crashes":     "", // a problem phrase
		"hello, my favorites":    "", // a help word left over
		"are you a real person?": "person",
		"gracias":                "thanks",
		"hola, no funciona":      "",
	}
	for q, want := range cases {
		if got := h.Classify(q); got != want {
			t.Errorf("%q: %q, want %q", q, got, want)
		}
	}
}

// helpStop and smallTalkFiller are copies of help-eval.py's sets: keep them equal.
func TestStopWordsMatchScript(t *testing.T) {
	src, err := os.ReadFile("../../../scripts/help-eval.py")
	if err != nil {
		t.Skip("script not found")
	}
	block := func(start, end string) []string {
		s := string(src)
		i := strings.Index(s, start)
		if i < 0 {
			t.Fatalf("%s not in the script", start)
		}
		s = s[i:]
		s = s[:strings.Index(s, end)]
		s = regexp.MustCompile(`"(en|es)":`).ReplaceAllString(s, "") // the language keys
		var out []string
		for _, m := range regexp.MustCompile(`"([^"]*)"`).FindAllStringSubmatch(s, -1) {
			out = append(out, m[1])
		}
		return out
	}
	check := func(name string, want []string, got map[string]bool) {
		seen := map[string]bool{}
		for _, w := range want {
			seen[w] = true
			if !got[w] {
				t.Errorf("%s lacks %q", name, w)
			}
		}
		var extra []string
		for w := range got {
			if !seen[w] {
				extra = append(extra, w)
			}
		}
		sort.Strings(extra)
		if len(extra) > 0 {
			t.Errorf("%s has extra %v", name, extra)
		}
	}
	check("helpStop", block("STOP_WORDS = {", "\n}\n"), helpStop)
	check("smallTalkFiller", block("SMALLTALK_FILLER = {", "}"), smallTalkFiller)
	check("otherDataWords", block("OTHER_DATA_WORDS = {", "}"), otherDataWords)
	check("reasonWords", block("REASON_WORDS = {", "}"), reasonWords)
	check("objectLeads", block("OBJECT_LEADS = {", "}"), objectLeads)
	check("requestWrappers", block("REQUEST_WRAPPERS = {", "}"), requestWrappers)
	check("otherDataFiller", block("OTHER_DATA_FILLER = {", "}"), otherDataFiller)
	check("objectNouns", block("OBJECT_NOUNS = {", "}"), objectNouns)
	// The spaces and marks a request may carry (r27, r28), as the script spells them.
	for name, v := range map[string]string{"REQUEST_OPENERS": requestOpeners, "REQUEST_CLOSERS": requestClosers, "REQUEST_JOINERS": requestJoiners} {
		if want := name + ` = "` + strings.ReplaceAll(v, `"`, `\"`) + `"`; !strings.Contains(string(src), want) {
			t.Errorf("%s differs from %q", name, v)
		}
	}
	if want := `REQUEST_SPACES = " \t\n\r\u00a0"`; !strings.Contains(string(src), want) || requestSpaces != " \t\n\r\u00a0" {
		t.Errorf("REQUEST_SPACES differs from requestSpaces %q", requestSpaces)
	}
	if m := regexp.MustCompile(`(?m)^OBJECT_WORDS = (\d+)`).FindStringSubmatch(string(src)); m == nil || m[1] != strconv.Itoa(objectWords) {
		t.Errorf("OBJECT_WORDS is %v in the script, %d here", m, objectWords)
	}
	for name, want := range map[string]string{"CLAUSE_MARKS": clauseMarks, "CLAUSE_ALWAYS": clauseAlways} {
		line := block(name+" = ", "\n")
		if len(line) != 1 || strings.ReplaceAll(line[0], `\n`, "\n") != want {
			t.Errorf("%s is %q in the script, %q here", name, line, want)
		}
	}
}

// A consent table made before withdrawals were kept gets the column.
func TestConsentTableUpgrade(t *testing.T) {
	db := openDB(t)
	if _, err := db.Exec(`CREATE TABLE assist_consent (account TEXT PRIMARY KEY, provider TEXT NOT NULL, state TEXT NOT NULL,
		card_v INTEGER NOT NULL, epoch INTEGER NOT NULL, at INTEGER NOT NULL)`); err != nil {
		t.Fatal(err)
	}
	db.Exec(`INSERT INTO assist_consent VALUES ('acct', 'openai', 'yes', 2, 7, 0)`)
	c := newClock()
	s, err := New(db, Config{Answerer: &fakeAnswerer{}, Help: SeedSource{H: seedHelp(t)}, Logf: func(string, ...any) {}}, c.Now)
	if err != nil {
		t.Fatal(err)
	}
	q := question(c, "acct", "where are my favorites")
	q.Epoch = 7
	if out, _ := s.Handle(context.Background(), q); !out.Send {
		t.Fatal("an old yes was lost in the upgrade")
	}
}
