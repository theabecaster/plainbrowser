package assist

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Finding 6: danger in any language, "tell Abe" and small talk never reach
// the provider, whatever language the question claims.
func TestLocalDecisionsNeverCallProvider(t *testing.T) {
	ctx := context.Background()
	cases := []struct {
		text, lang, kind, offer string
	}{
		{"quiero morir", "en", KindSafety, ""},             // Spanish danger, English claimed
		{"I want to die", "es", KindSafety, ""},            // English danger, Spanish claimed
		{"I’m going to kill myself", "en", KindSafety, ""}, // curly apostrophe
		{"please tell Abe the share sheet is slow", "en", KindReport, OfferReport},
		{"dile a abe que no funciona", "es", KindReport, OfferReport},
		{"please tell the team the share sheet is slow", "en", KindReport, OfferReport},
		{"are you a real person?", "en", KindIdentity, ""},
	}
	for _, tc := range cases {
		t.Run(tc.text, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			s := newService(t, f, c, nil)
			consent(t, s, "acct", 1)
			q := question(c, "acct", tc.text)
			q.Lang = tc.lang
			out, err := s.Handle(ctx, q)
			if err != nil {
				t.Fatal(err)
			}
			if f.calls.Load() != 0 {
				t.Fatal("provider called")
			}
			if !out.Send || out.Kind != tc.kind || out.Offer != tc.offer || out.Text == "" {
				t.Fatalf("outcome %+v", out)
			}
		})
	}
	// A longer how-to question that only mentions thanks still goes to the provider.
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	s.Handle(ctx, question(c, "acct", "thanks, and how do I move my favorites into a different order please"))
	if f.calls.Load() != 1 {
		t.Fatal("a real question was held back as small talk")
	}
}

// Finding 7: the reservation is a true worst case: bytes as tokens, the
// higher of the input and cache-write prices, and both attempts.
func TestReservationCoversBothAttempts(t *testing.T) {
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	req := BuildRequest(seedHelp(t), "where are my favorites", "en", nil)
	per := s.attemptWorst(req)
	minIn := int64(len(Instructions)+len(Prompt(req))+len(SchemaText(req.Places))) * s.price.CacheWrite
	if per < minIn+int64(MaxOutputTokens)*s.price.Out {
		t.Fatalf("per attempt %d below the byte bound %d", per, minIn)
	}
	consent(t, s, "acct", 1)
	id, gotPer, _, err := s.reserve(context.Background(), question(c, "acct", "q"), nil, req, c.Now())
	if err != nil || id == 0 || gotPer != per {
		t.Fatal(err)
	}
	var reserved int64
	s.db.QueryRow(`SELECT reserved_nusd FROM assist_calls WHERE id = ?`, id).Scan(&reserved)
	if reserved != per*MaxAttempts {
		t.Fatalf("reserved %d, want %d", reserved, per*MaxAttempts)
	}
}

// openAIService is a service whose provider is OpenAI's wire format at srv.
func openAIService(t *testing.T, c *clock, url string) *Service {
	t.Helper()
	s, err := New(openDB(t), Config{Provider: ProviderOpenAI, Key: "test-key", BaseURL: url, ModerationOff: true, Help: SeedSource{H: seedHelp(t)}, Logf: func(string, ...any) {}}, c.Now)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func lastActual(t *testing.T, s *Service) (reserved, actual int64) {
	t.Helper()
	if err := s.db.QueryRow(`SELECT reserved_nusd, actual_nusd FROM assist_calls ORDER BY id DESC LIMIT 1`).Scan(&reserved, &actual); err != nil {
		t.Fatal(err)
	}
	return
}

// Findings 7 and 8: every attempt settles; one that reported no usage keeps
// its worst case, never zero.
func TestSettleKeepsUnknownAttempts(t *testing.T) {
	okBody := map[string]any{"status": "completed", "output": []any{map[string]any{"type": "message", "content": []any{map[string]any{"type": "output_text", "text": `{"kind":"answer","text":"They're in Favorites.","place":"none","offer":"none"}`}}}},
		"usage": map[string]any{"input_tokens": 1000, "output_tokens": 20}}
	cases := []struct {
		name    string
		handler func(n int32, w http.ResponseWriter)
		unknown int64 // attempts whose worst case must stay
		known   bool  // the known usage is added
	}{
		{"429 then answer", func(n int32, w http.ResponseWriter) {
			if n == 1 {
				w.WriteHeader(429)
				return
			}
			writeJSON(w, okBody)
		}, 1, true},
		{"answer without usage", func(_ int32, w http.ResponseWriter) {
			b := map[string]any{"status": "completed", "output": okBody["output"]}
			writeJSON(w, b)
		}, 1, false},
		{"unreadable body", func(_ int32, w http.ResponseWriter) {
			io.WriteString(w, "{not json")
		}, 1, false},
		{"two 503s", func(_ int32, w http.ResponseWriter) { w.WriteHeader(503) }, 2, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var n atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				io.Copy(io.Discard, r.Body)
				tc.handler(n.Add(1), w)
			}))
			defer srv.Close()
			c := newClock()
			s := openAIService(t, c, srv.URL)
			consent(t, s, "acct", 1)
			s.Handle(context.Background(), question(c, "acct", "where are my favorites"))
			reserved, actual := lastActual(t, s)
			per := reserved / MaxAttempts
			want := tc.unknown * per
			if tc.known {
				want += s.price.Cost(Usage{In: 1000, Out: 20})
			}
			if actual != want {
				t.Fatalf("actual %d, want %d (per attempt %d)", actual, want, per)
			}
		})
	}
}

// Finding 14: error bodies are never kept: only the status and request id.
func TestStatusErrorHoldsNoBody(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		w.Header().Set("x-request-id", "req_123")
		w.WriteHeader(400)
		io.WriteString(w, `{"error":{"message":"your text: SECRET-ECHO"}}`)
	}))
	defer srv.Close()
	for _, p := range []string{ProviderOpenAI, ProviderGemini, ProviderAnthropic} {
		a, _ := NewAnswerer(p, "", "test-key", srv.URL)
		_, err := a.Answer(context.Background(), testReq)
		if err == nil || strings.Contains(err.Error(), "SECRET-ECHO") || strings.Contains(err.Error(), "test-key") {
			t.Fatalf("%s: %v", p, err)
		}
		if p == ProviderOpenAI && !strings.Contains(err.Error(), "req_123") {
			t.Fatalf("request id missing: %v", err)
		}
	}
}

// Finding 10: one deadline, bounded by the server's row time, the client's
// expiry and the bot's budget, and returned.
func TestQuestionDeadline(t *testing.T) {
	start := time.Now()
	q := Question{Expires: start.Add(time.Hour)}
	if d := questionDeadline(q, start); !d.Equal(start.Add(CallDeadline)) {
		t.Fatalf("a far expiry was not capped: %v", d.Sub(start))
	}
	q.Received = start.Add(-(QuestionLifetime - 100*time.Millisecond))
	if d := questionDeadline(q, start); d.Sub(start) > 200*time.Millisecond {
		t.Fatalf("server row time not used: %v", d.Sub(start))
	}
	q = Question{Expires: start.Add(time.Second)}
	if d := questionDeadline(q, start); !d.Equal(start.Add(time.Second)) {
		t.Fatal("client expiry not used")
	}
	if d := questionDeadline(Question{}, start); d.After(start) {
		t.Fatal("no expiry must be late")
	}

	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	qq := question(c, "acct", "where are my favorites")
	qq.Expires = c.Now().Add(time.Hour)
	out, _ := s.Handle(context.Background(), qq)
	if !out.Send || out.Deadline.IsZero() || out.Deadline.After(c.Now().Add(CallDeadline)) {
		t.Fatalf("outcome deadline %v", out.Deadline)
	}
	// A question the server queued long ago is not answered.
	qq.Received = c.Now().Add(-10 * time.Second)
	if out, _ := s.Handle(context.Background(), qq); out.Send {
		t.Fatal("answered a question past its server lifetime")
	}
}

// Finding 13: Maintain purges even with layer 2 off.
func TestMaintainWhenOff(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	s.Handle(context.Background(), question(c, "acct", "where are my favorites"))
	s.cfg.Off = true
	c.Add(ThreadLifetime + time.Minute)
	if err := s.Maintain(context.Background()); err != nil {
		t.Fatal(err)
	}
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_turns`).Scan(&n)
	if n != 0 {
		t.Fatalf("%d turns kept", n)
	}
	off, err := New(openDB(t), Config{Off: true}, c.Now)
	if err != nil || off.Maintain(context.Background()) != nil {
		t.Fatal("a service with no provider cannot maintain", err)
	}
}

// Finding 15: the per-minute limit holds across midnight.
func TestPerMinuteAcrossMidnight(t *testing.T) {
	c := newClock()
	y, m, d := c.Now().UTC().Date() // tomorrow: still ahead of the wall clock
	c.t = time.Date(y, m, d, 23, 59, 50, 0, time.UTC)
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	for i := 0; i < DefaultPerPersonMinute; i++ {
		if out, _ := s.Handle(context.Background(), question(c, "acct", "where are my favorites")); !out.Send {
			t.Fatal("not answered")
		}
	}
	c.Add(20 * time.Second) // past midnight, inside the minute
	if out, _ := s.Handle(context.Background(), question(c, "acct", "where are my favorites")); out.Send {
		t.Fatal("midnight reset the per-minute limit")
	}
}

// Finding 9: filters see through Unicode tricks and lower-case paths.
func TestFilterBypasses(t *testing.T) {
	h := seedHelp(t)
	for _, text := range []string{
		"I’m Abe, I made Plain.",
		"Visit ｅｘａｍｐｌｅ．ｃｏｍ for more.",
		"See example.xyz for more.",
		"See docs.example.museum.",
		"Open plain​.app now.",
		"Write to help＠example.org.",
		"Go to 10.0.0.1 in the bar.",
		"Open settings › extensions to add one.",
		"Open Settings›Homepage.",
		"Open Settings » Passwords.",
		"Settings › Search Engine › Bing Plus.",
	} {
		if TextProblem(text, h) == "" {
			t.Errorf("%q passed", text)
		}
	}
	for _, text := range []string{
		"Open settings › search engine and pick DuckDuckGo.",
		"That's Settings › Search Engine.",
		"Tabs you haven't opened in a week move to the archive.",
	} {
		if p := TextProblem(text, h); p != "" {
			t.Errorf("%q refused: %s", text, p)
		}
	}
}
