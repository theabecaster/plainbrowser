package assist

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"hash/fnv"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

// embedHelpJSON is a small bundle where the words of a question and of its
// article differ: BM25 cannot find "pin-chat" for "stick my favourite
// conversation up top"; the fake embedder, which knows those words mean
// "pin", can.
const embedHelpJSON = `{"build": 1, "places": ["messages.pin", "settings.search", "tabs.close", "page.appearance"],
 "articles": [
  {"id": "pin-chat", "title": "Pin a chat", "titles": {"en": "Pin a chat", "es": "Fijar un chat"}, "kind": "howto", "place": "messages.pin",
   "keys": {"en": ["pin"]}, "answer": {"en": "Touch and hold a chat, then Pin."}, "body": {"en": "Touch and hold a chat in Messages, then Pin.", "es": "Mantén pulsado un chat y toca Pin."}},
  {"id": "search-engine", "title": "Change the search engine", "kind": "howto", "place": "settings.search",
   "keys": {"en": ["search engine", "google"]}, "answer": {"en": "Settings › Search Engine."}, "body": {"en": "Settings › Search Engine picks the engine conversation results come from."}},
  {"id": "close-tabs", "title": "Close tabs", "kind": "howto", "place": "tabs.close",
   "keys": {"en": ["close tab"]}, "answer": {"en": "Swipe a tab away."}, "body": {"en": "Swipe a tab away in the tab gallery to close it."}},
  {"id": "appearance", "title": "Page Appearance", "kind": "howto", "place": "page.appearance",
   "keys": {"en": ["dark mode", "text size"]}, "answer": {"en": "Page Appearance changes text size."}, "body": {"en": "Page Appearance changes the text size and dark mode of a page."}},
  {"id": "favorites", "title": "Favorites", "kind": "howto",
   "keys": {"en": ["bookmark"]}, "answer": {"en": "Favorites keep sites."}, "body": {"en": "Favorites keep the sites you open most, up top on a new tab."}}
 ]}`

func embedHelp(t testing.TB) *Help {
	t.Helper()
	h, err := ParseHelpJSON([]byte(embedHelpJSON))
	if err != nil {
		t.Fatal(err)
	}
	return h
}

// fakeEmbedder hashes words into EmbedDimensions buckets, with synonyms
// folded to one word: a stand-in for meaning, deterministic and offline.
type fakeEmbedder struct {
	mu    sync.Mutex
	calls [][]string
	users []string
	fail  func(inputs []string) error
	block bool // wait for the context to end
}

var fakeSynonyms = map[string]string{"stick": "pin", "favourite": "pin", "fijar": "pin", "fijo": "pin"}

func fakeVector(text string) []float32 {
	v := make([]float32, EmbedDimensions)
	for _, w := range Tokens(text) {
		if s, ok := fakeSynonyms[w]; ok {
			w = s
		}
		h := fnv.New32a()
		h.Write([]byte(w))
		v[h.Sum32()%EmbedDimensions]++
	}
	return v
}

func (f *fakeEmbedder) Embed(ctx context.Context, inputs []string, user string) ([][]float32, int, error) {
	f.mu.Lock()
	f.calls = append(f.calls, append([]string{}, inputs...))
	f.users = append(f.users, user)
	f.mu.Unlock()
	if f.block {
		<-ctx.Done()
		return nil, 0, ctx.Err()
	}
	if f.fail != nil {
		if err := f.fail(inputs); err != nil {
			return nil, 0, err
		}
	}
	out := make([][]float32, len(inputs))
	tokens := 0
	for i, in := range inputs {
		out[i] = fakeVector(in)
		tokens += len(strings.Fields(in)) + 1
	}
	return out, tokens, nil
}

func (f *fakeEmbedder) n() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

// questionCalls are the calls that were not the article build.
func (f *fakeEmbedder) questionCalls() [][]string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out [][]string
	for _, c := range f.calls {
		if len(c) <= 2 {
			out = append(out, c)
		}
	}
	return out
}

func embedService(t *testing.T, ans Answerer, c *clock, e Embedder, mode string, mutate func(*Config)) *Service {
	t.Helper()
	h := embedHelp(t)
	return newService(t, ans, c, func(cfg *Config) {
		cfg.Help = SeedSource{H: h}
		cfg.Retrieval = mode
		cfg.Embedder = e
		cfg.SafetyKey = []byte("k")
		if mutate != nil {
			mutate(cfg)
		}
	})
}

func embedQ(c *clock, account, text string) Question {
	q := question(c, account, text)
	q.Build = 1
	return q
}

func articleIDs(req Request) []string {
	var out []string
	for _, a := range req.Articles {
		out = append(out, a.ID)
	}
	return out
}

func TestParseRetrieval(t *testing.T) {
	for in, want := range map[string]string{"": RetrievalBM25, "bm25": RetrievalBM25, " Hybrid ": RetrievalHybrid, "embed": RetrievalEmbed, "embeddings": RetrievalBM25} {
		if got := ParseRetrieval(in); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
	t.Setenv("PLAIN_TEAM_RETRIEVAL", "")
	t.Setenv("PLAIN_TEAM_EMBED_DIR", "")
	if c := ConfigFromEnv(); c.Retrieval != RetrievalBM25 || c.EmbedDir != "" {
		t.Fatalf("default: %q %q", c.Retrieval, c.EmbedDir)
	}
}

// Production's bm25 never makes an embedder, even with the OpenAI key.
func TestProductionBM25HasNoEmbedder(t *testing.T) {
	c := newClock()
	s, err := New(openDB(t), Config{Provider: ProviderOpenAI, Key: "sk-test", BaseURL: "http://127.0.0.1:1", Logf: func(string, ...any) {}}, c.Now)
	if err != nil {
		t.Fatal(err)
	}
	if s.emb.e != nil || s.cfg.Retrieval != RetrievalBM25 {
		t.Fatalf("production bm25 made an embedder (%q)", s.cfg.Retrieval)
	}
}

// The front matter is optional and read tolerantly; BM25 indexes it.
func TestFrontMatterTolerant(t *testing.T) {
	h := embedHelp(t)
	for _, a := range h.Articles {
		if a.contextIn("en") != "" || len(a.asksIn("es")) != 0 {
			t.Fatal("fields where there are none")
		}
	}
	if got := h.Articles[0].embedTexts(); len(got) != 2 || !strings.Contains(got[1], "Fijar un chat") {
		t.Fatalf("texts without front matter: %q", got)
	}
	var b map[string]any
	json.Unmarshal([]byte(embedHelpJSON), &b)
	arts := b["articles"].([]any)
	pin := arts[0].(map[string]any)
	pin["context"] = map[string]string{"en": "Messages: the list of your chats", "es": "Mensajes: la lista de tus chats"}
	pin["asks"] = map[string][]string{"en": {"glue my bestie to the summit"}, "es": {"cómo dejo un chat arriba"}}
	arts[1].(map[string]any)["asks"] = 42          // a shape nobody expects: ignored
	arts[2].(map[string]any)["context"] = []int{1} // ignored too
	data, _ := json.Marshal(b)
	h2, err := ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	a := h2.Articles[0]
	if a.contextIn("es") != "Mensajes: la lista de tus chats" || a.contextIn("en") != "Messages: the list of your chats" {
		t.Fatalf("context: %+v", a)
	}
	texts := a.embedTexts()
	if len(texts) != 4 || !strings.HasPrefix(texts[0], "Messages: the list") || texts[2] != "glue my bestie to the summit" || texts[3] != "cómo dejo un chat arriba" {
		t.Fatalf("texts: %q", texts)
	}
	if got := h2.FrontMatterBM25().Search("glue bestie summit", 1); len(got) != 1 || got[0].ID != "pin-chat" {
		t.Fatalf("configuration A did not index asks: %v", got)
	}
	if got := h2.Search("glue bestie summit", 1); len(got) == 1 && got[0].ID == "pin-chat" {
		t.Fatal("the bot's BM25 indexed the asks")
	}
}

func TestPickArticles(t *testing.T) {
	h := embedHelp(t)
	ids := func(a []HelpArticle) string {
		var s []string
		for _, x := range a {
			s = append(s, x.ID)
		}
		return strings.Join(s, ",")
	}
	if got := ids(h.pickArticles([]int{1, 2, 3, 4}, []int{0}, 3)); got != "search-engine,close-tabs,pin-chat" {
		t.Fatal(got)
	}
	if got := ids(h.pickArticles([]int{1, 0, 3}, []int{0}, 3)); got != "search-engine,pin-chat,appearance" {
		t.Fatal(got)
	}
	if got := ids(h.pickArticles([]int{1}, []int{0}, 3)); got != "search-engine,pin-chat" {
		t.Fatal(got)
	}
	// BM25 through pickArticles is Retrieve.
	for _, q := range [][2]string{{"close a tab", ""}, {"dark mode", "pin a chat"}, {"nothing matches zzz", "google"}} {
		var prev []int
		if q[1] != "" {
			prev = h.bm25Rank(q[1], 1)
		}
		if a, b := ids(h.pickArticles(h.bm25Rank(q[0], 3), prev, 3)), ids(h.Retrieve(q[0], q[1])); a != b {
			t.Fatalf("%q: %s, Retrieve %s", q, a, b)
		}
	}
}

func TestFuseRRF(t *testing.T) {
	// c: 1/63 + 1/61; a: 1/61; b and d: 1/62 each, b seen first.
	if got := fuseRRF([]int{0, 1, 2}, []int{2, 3}); !reflect.DeepEqual(got, []int{2, 0, 1, 3}) {
		t.Fatalf("%v", got)
	}
}

// Embed and hybrid find the article BM25 misses; bm25 is unchanged.
func TestEmbedFindsWhatBM25Misses(t *testing.T) {
	text := "how do I stick my favourite conversation up top"
	for _, mode := range []string{RetrievalBM25, RetrievalEmbed, RetrievalHybrid} {
		t.Run(mode, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			e := &fakeEmbedder{}
			s := embedService(t, f, c, e, mode, nil)
			if mode != RetrievalBM25 {
				if err := s.WarmRetrieval(context.Background(), embedHelp(t)); err != nil {
					t.Fatal(err)
				}
			}
			consent(t, s, "a1", 1)
			if _, err := s.Handle(context.Background(), embedQ(c, "a1", text)); err != nil {
				t.Fatal(err)
			}
			got := articleIDs(f.lastRequest())
			has := false
			for _, id := range got {
				has = has || id == "pin-chat"
			}
			if has != (mode != RetrievalBM25) || len(got) > TopArticles {
				t.Fatalf("%s sent %v", mode, got)
			}
			if mode == RetrievalBM25 && e.n() != 0 {
				t.Fatal("bm25 embedded")
			}
			if mode != RetrievalBM25 {
				qc := e.questionCalls()
				if len(qc) != 1 || !reflect.DeepEqual(qc[0], []string{text}) {
					t.Fatalf("question inputs: %q", qc)
				}
				if u := e.users[len(e.users)-1]; u != SafetyID([]byte("k"), "a1") || u == "a1" {
					t.Fatalf("user %q", u)
				}
			}
		})
	}
}

// The follow-up rule: the earlier question's best article takes the last slot.
func TestEmbedFollowUpKeepsTheEarlierArticle(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	e := &fakeEmbedder{}
	s := embedService(t, f, c, e, RetrievalEmbed, func(cfg *Config) { cfg.Dev = true; cfg.EvalAccounts = []string{evalAcct} })
	if err := s.WarmRetrieval(context.Background(), embedHelp(t)); err != nil {
		t.Fatal(err)
	}
	consent(t, s, evalAcct, 1)
	ev := &Eval{Run: "r1", History: [][2]string{{"stick my favourite chat", "Touch and hold it, then Pin."}}}
	out, err := s.Handle(context.Background(), evalQ(c, evalAcct, "change the search engine, text size, dark mode and tabs", ev))
	if err != nil {
		t.Fatal(err)
	}
	got := articleIDs(f.lastRequest())
	if len(got) != TopArticles || got[TopArticles-1] != "pin-chat" {
		t.Fatalf("sent %v", got)
	}
	if out.Trace.Retrieval != RetrievalEmbed || !reflect.DeepEqual(out.Trace.Articles, got) {
		t.Fatalf("trace %+v", out.Trace)
	}
	if qc := e.questionCalls(); len(qc) != 1 || len(qc[0]) != 2 || qc[0][1] != "stick my favourite chat" {
		t.Fatalf("inputs %q", qc)
	}
}

// Nobody without consent, and nothing before the consent check or after a
// flagged moderation, ever causes an embedding call, the build included.
func TestNoEmbeddingWithoutConsent(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	e := &fakeEmbedder{}
	mod := &fakeModerator{flag: func(text string) (Moderation, error) {
		if strings.Contains(text, "flagme") {
			return Moderation{Flagged: true, Categories: []string{"harassment"}}, nil
		}
		return Moderation{}, nil
	}}
	s := embedService(t, f, c, e, RetrievalHybrid, func(cfg *Config) { cfg.Moderator = mod })
	ctx := context.Background()
	// No consent at all.
	s.Handle(ctx, embedQ(c, "nobody", "stick my favourite chat up top"))
	// Consent withdrawn.
	consent(t, s, "gone", 1)
	if err := s.SetConsent(ctx, "gone", Consent{Provider: ProviderOpenAI, State: ConsentNo, CardV: MinConsentCardV, Epoch: 2}); err != nil {
		t.Fatal(err)
	}
	q := embedQ(c, "gone", "stick my favourite chat up top")
	q.Epoch = 2
	s.Handle(ctx, q)
	// Consent for another provider.
	consent(t, s, "other", 1)
	q = embedQ(c, "other", "stick my favourite chat up top")
	q.Provider = ProviderAnthropic
	s.Handle(ctx, q)
	// Consented, but answered locally or flagged by moderation.
	consent(t, s, "yes", 1)
	s.Handle(ctx, embedQ(c, "yes", "are you a bot?"))
	s.Handle(ctx, embedQ(c, "yes", "flagme stick my favourite chat"))
	s.emb.wg.Wait()
	if e.n() != 0 || f.calls.Load() != 0 {
		t.Fatalf("%d embedding calls, %d answers", e.n(), f.calls.Load())
	}
	// The kill switch.
	off := embedService(t, f, c, e, RetrievalHybrid, func(cfg *Config) { cfg.Off = true })
	consent(t, off, "yes", 1)
	off.Handle(ctx, embedQ(c, "yes", "stick my favourite chat"))
	if e.n() != 0 {
		t.Fatal("the kill switch embedded")
	}
	// Moderation down: no embedding either (the answer still goes, as before).
	down := embedService(t, f, c, e, RetrievalHybrid, func(cfg *Config) {
		cfg.Moderator = &fakeModerator{flag: func(string) (Moderation, error) { return Moderation{}, errors.New("down") }}
	})
	consent(t, down, "yes", 1)
	down.Handle(ctx, embedQ(c, "yes", "stick my favourite chat"))
	down.emb.wg.Wait()
	if e.n() != 0 {
		t.Fatal("an unmoderated question embedded")
	}
}

// A timeout or an error falls back to BM25 with the same answer path: the
// same articles, the same answer as a bm25 bot's.
func TestEmbedFailureFallsBackToBM25(t *testing.T) {
	text := "how do I close a tab"
	ctx := context.Background()
	c := newClock()
	fb := &fakeAnswerer{}
	sb := embedService(t, fb, c, nil, RetrievalBM25, nil)
	consent(t, sb, "a1", 1)
	want, err := sb.Handle(ctx, embedQ(c, "a1", text))
	if err != nil || !want.Send {
		t.Fatalf("bm25: %+v %v", want, err)
	}
	wantArts := articleIDs(fb.lastRequest())
	errDown := errors.New("embeddings down")
	for name, e := range map[string]*fakeEmbedder{
		"error":   {fail: func(in []string) error { return map[bool]error{true: errDown}[len(in) <= 2] }},
		"timeout": {},
	} {
		t.Run(name, func(t *testing.T) {
			f := &fakeAnswerer{}
			s := embedService(t, f, c, e, RetrievalHybrid, nil)
			if err := s.WarmRetrieval(ctx, embedHelp(t)); err != nil {
				t.Fatal(err)
			}
			e.block = name == "timeout"
			consent(t, s, "a1", 1)
			start := time.Now()
			got, err := s.Handle(ctx, embedQ(c, "a1", text))
			if err != nil {
				t.Fatal(err)
			}
			if name == "timeout" && time.Since(start) > EmbedTimeout+500*time.Millisecond {
				t.Fatalf("waited %v", time.Since(start))
			}
			got.Deadline, want.Deadline = time.Time{}, time.Time{}
			if !reflect.DeepEqual(got, want) || !reflect.DeepEqual(articleIDs(f.lastRequest()), wantArts) {
				t.Fatalf("got %+v %v, want %+v %v", got, articleIDs(f.lastRequest()), want, wantArts)
			}
			st, _ := s.Status(ctx)
			if st.CountsToday[CountRetrievalFallback+name] != 1 {
				t.Fatalf("counts %v", st.CountsToday)
			}
			// The failed embedding keeps its worst case in the budget.
			var reserved, actual int64
			s.db.QueryRow(`SELECT reserved_nusd, actual_nusd FROM assist_calls WHERE model = ? ORDER BY id DESC LIMIT 1`, EmbedModel).Scan(&reserved, &actual)
			if actual != reserved || actual == 0 {
				t.Fatalf("settled %d of %d", actual, reserved)
			}
		})
	}
}

// Until the vectors are built, retrieval is BM25; the build runs once in the
// background, goes through the budget, and is cached on disk.
func TestArticleBuildBudgetAndCache(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := newClock()
	f := &fakeAnswerer{}
	e := &fakeEmbedder{}
	s := embedService(t, f, c, e, RetrievalEmbed, func(cfg *Config) { cfg.EmbedDir = dir })
	consent(t, s, "a1", 1)
	// First use: not ready, BM25 answers, the build starts.
	if _, err := s.Handle(ctx, embedQ(c, "a1", "stick my favourite chat up top")); err != nil {
		t.Fatal(err)
	}
	s.emb.wg.Wait()
	st, _ := s.Status(ctx)
	if st.CountsToday[CountRetrievalFallback+fallbackNotReady] != 1 || st.CountsToday[CountEmbedBuild] != 1 || e.n() != 1 {
		t.Fatalf("counts %v, %d calls", st.CountsToday, e.n())
	}
	// The build is a budget row with its real cost; an embedding is not a call.
	var reserved, actual int64
	var account string
	if err := s.db.QueryRow(`SELECT account, reserved_nusd, actual_nusd FROM assist_calls WHERE model = ?`, EmbedModel).Scan(&account, &reserved, &actual); err != nil {
		t.Fatal(err)
	}
	if account != "" || actual <= 0 || actual > reserved || actual%EmbedPrice != 0 {
		t.Fatalf("build row %q %d %d", account, reserved, actual)
	}
	if st.CallsToday != 1 {
		t.Fatalf("calls today %d: the build counted as a call", st.CallsToday)
	}
	// Second question: the vectors are ready.
	s.Handle(ctx, embedQ(c, "a1", "stick my favourite chat up top"))
	if got := articleIDs(f.lastRequest()); got[0] != "pin-chat" {
		t.Fatalf("sent %v", got)
	}
	// The cache file: one, keyed by the help, the model and the size; a new
	// service reads it without a call.
	files, _ := filepath.Glob(filepath.Join(dir, "plain-team-embed-*.json"))
	if len(files) != 1 || filepath.Base(files[0]) != "plain-team-embed-"+embedKey(embedHelp(t).Hash)+".json" {
		t.Fatalf("cache files %v", files)
	}
	if fi, _ := os.Stat(files[0]); fi.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", fi.Mode())
	}
	e2 := &fakeEmbedder{}
	s2 := embedService(t, f, c, e2, RetrievalEmbed, func(cfg *Config) { cfg.EmbedDir = dir })
	if err := s2.WarmRetrieval(ctx, embedHelp(t)); err != nil || e2.n() != 0 {
		t.Fatalf("cache not used: %v, %d calls", err, e2.n())
	}
	// Another help file is another key; a damaged file is rebuilt.
	if embedKey("other") == embedKey(embedHelp(t).Hash) {
		t.Fatal("same key")
	}
	os.WriteFile(files[0], []byte("{"), 0o600)
	e3 := &fakeEmbedder{}
	s3 := embedService(t, f, c, e3, RetrievalEmbed, func(cfg *Config) { cfg.EmbedDir = dir })
	if err := s3.WarmRetrieval(ctx, embedHelp(t)); err != nil || e3.n() != 1 {
		t.Fatalf("damaged cache: %v, %d calls", err, e3.n())
	}
}

// The budget says no: no build, no call, BM25. A failed build waits
// embedRetry, then tries again.
func TestArticleBuildRefusedOrFailed(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	e := &fakeEmbedder{}
	s := embedService(t, f, c, e, RetrievalHybrid, func(cfg *Config) { cfg.DailyUSD = 0.000001 })
	if err := s.WarmRetrieval(ctx, embedHelp(t)); !errors.Is(err, errEmbedBudget) || e.n() != 0 {
		t.Fatalf("over budget: %v, %d calls", err, e.n())
	}

	var fail sync.Mutex
	failing := true
	e2 := &fakeEmbedder{fail: func([]string) error {
		fail.Lock()
		defer fail.Unlock()
		if failing {
			return errors.New("down")
		}
		return nil
	}}
	s2 := embedService(t, f, c, e2, RetrievalHybrid, nil)
	consent(t, s2, "a1", 1)
	ask := func() {
		if _, err := s2.Handle(ctx, embedQ(c, "a1", "stick my favourite chat")); err != nil {
			t.Fatal(err)
		}
		s2.emb.wg.Wait()
	}
	ask() // builds, fails
	ask() // waits
	if e2.n() != 1 {
		t.Fatalf("%d builds before the retry time", e2.n())
	}
	fail.Lock()
	failing = false
	fail.Unlock()
	c.Add(embedRetry)
	ask() // builds again: BM25 still for this one
	ask() // embeds
	if got := articleIDs(f.lastRequest()); got[0] != "pin-chat" {
		t.Fatalf("sent %v", got)
	}
	st, _ := s2.Status(ctx)
	if st.CountsToday[CountEmbedBuildError] != 1 || st.CountsToday[CountEmbedBuild] != 1 || st.CountsToday[CountRetrieval+RetrievalHybrid] != 1 {
		t.Fatalf("counts %v", st.CountsToday)
	}
}

// Embedding rows count in the budget but never as answers: a total-day cap
// of one still allows the one answer.
func TestEmbeddingsAreNotCalls(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	e := &fakeEmbedder{}
	s := embedService(t, f, c, e, RetrievalHybrid, func(cfg *Config) { cfg.TotalDay = 1; cfg.PerPersonMinute = 1 })
	if err := s.WarmRetrieval(ctx, embedHelp(t)); err != nil {
		t.Fatal(err)
	}
	consent(t, s, "a1", 1)
	out, err := s.Handle(ctx, embedQ(c, "a1", "stick my favourite chat"))
	if err != nil || !out.Send || f.calls.Load() != 1 || len(e.questionCalls()) != 1 {
		t.Fatalf("%+v %v: %d answers, %d embeddings", out, err, f.calls.Load(), len(e.questionCalls()))
	}
	// Over the person's caps now: no embedding for the next question.
	s.Handle(ctx, embedQ(c, "a1", "stick my favourite chat"))
	if len(e.questionCalls()) != 1 {
		t.Fatal("a capped person caused an embedding")
	}
}

// The eval's retrieval-only fault: articles traced, no model call, cost
// embeddings only, in the eval ledger; k and mode overrides for eval only.
func TestEvalRetrievalOnly(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	e := &fakeEmbedder{}
	s := embedService(t, f, c, e, RetrievalBM25, func(cfg *Config) { cfg.Dev = true; cfg.EvalAccounts = []string{evalAcct} })
	if err := s.WarmRetrieval(ctx, embedHelp(t)); err != nil {
		t.Fatal(err)
	}
	consent(t, s, evalAcct, 1)
	text := "stick my favourite conversation up top"
	out, err := s.Handle(ctx, evalQ(c, evalAcct, text, &Eval{Run: "r1", Fault: FaultRetrieval}))
	if err != nil || out.Send || out.Trace == nil || out.Trace.Stage != StageRetrieval || out.Trace.Retrieval != RetrievalBM25 {
		t.Fatalf("%+v %v", out, err)
	}
	if len(e.questionCalls()) != 0 {
		t.Fatal("bm25 embedded")
	}
	out, _ = s.Handle(ctx, evalQ(c, evalAcct, text, &Eval{Run: "r1", Fault: FaultRetrieval, Mode: RetrievalHybrid, K: 5}))
	tr := out.Trace
	if tr.Stage != StageRetrieval || tr.Retrieval != RetrievalHybrid || len(tr.Articles) != 5 || !strings.Contains(strings.Join(tr.Articles[:3], ","), "pin-chat") || tr.EmbedNUSD <= 0 || tr.CostNUSD != 0 {
		t.Fatalf("trace %+v", tr)
	}
	if f.calls.Load() != 0 {
		t.Fatal("the retrieval fault called the model")
	}
	var evalNano int64
	s.db.QueryRow(`SELECT COALESCE(SUM(nano), 0) FROM eval_spend`).Scan(&evalNano)
	if evalNano != tr.EmbedNUSD {
		t.Fatalf("eval ledger %d, trace %d", evalNano, tr.EmbedNUSD)
	}
	// Bad overrides are refused; another account's are ignored.
	for _, ev := range []Eval{{Run: "r", K: 2}, {Run: "r", K: 6}, {Run: "r", Mode: "rerank"}} {
		if ev.Validate() == nil {
			t.Fatalf("%+v valid", ev)
		}
	}
	consent(t, s, "a2", 1)
	out, _ = s.Handle(ctx, evalQ(c, "a2", text, &Eval{Run: "r1", Fault: FaultRetrieval, Mode: RetrievalHybrid}))
	if out.Trace != nil || f.calls.Load() != 1 || len(e.questionCalls()) != 1 {
		t.Fatalf("a non-eval account got eval behaviour: %+v", out)
	}
}

// The OpenAI embedder sends exactly input, model, dimensions,
// encoding_format and user, to /v1/embeddings. No real call: a local server.
func TestOpenAIEmbedderBody(t *testing.T) {
	var got map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/embeddings" || r.Header.Get("Authorization") != "Bearer sk-test" {
			http.Error(w, "bad", 400)
			return
		}
		b, _ := io.ReadAll(r.Body)
		json.Unmarshal(b, &got)
		vec := make([]float32, EmbedDimensions)
		vec[0] = 1
		json.NewEncoder(w).Encode(map[string]any{"data": []any{map[string]any{"index": 0, "embedding": vec}}, "usage": map[string]any{"prompt_tokens": 7}})
	}))
	defer srv.Close()
	e := &openAIEmbedder{key: "sk-test", base: srv.URL, hc: srv.Client()}
	vecs, tokens, err := e.Embed(context.Background(), []string{"where are my tabs"}, "hashed-id")
	if err != nil || len(vecs) != 1 || tokens != 7 {
		t.Fatalf("%v %d %v", vecs, tokens, err)
	}
	want := map[string]any{"input": []any{"where are my tabs"}, "model": EmbedModel, "dimensions": float64(EmbedDimensions), "encoding_format": "float", "user": "hashed-id"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("body %v", got)
	}
	if _, _, err := parseEmbeddings([]byte(`{"data":[{"index":0,"embedding":[1,2]}]}`), 1); err == nil {
		t.Fatal("a short vector passed")
	}
}

// A whole help's article texts come back as several MB of JSON: the build
// splits them into batches whose replies fit embedReplyBytes, and each
// reply is read whole (dev, 2026-12-17: one 600-text batch was cut at 1 MB,
// "unreadable embeddings"). The local server answers like the provider,
// pretty printed, with long floats.
func TestEmbedBatchesFitTheirReply(t *testing.T) {
	var batches []int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Input []string `json:"input"`
		}
		b, _ := io.ReadAll(r.Body)
		json.Unmarshal(b, &req)
		batches = append(batches, len(req.Input))
		var data []any
		for i := range req.Input {
			vec := make([]float32, EmbedDimensions)
			for j := range vec {
				vec[j] = -0.012345678 - float32(j)*1e-9
			}
			data = append(data, map[string]any{"object": "embedding", "index": i, "embedding": vec})
		}
		out, _ := json.MarshalIndent(map[string]any{"object": "list", "data": data, "model": EmbedModel,
			"usage": map[string]any{"prompt_tokens": 10 * len(req.Input), "total_tokens": 10 * len(req.Input)}}, "", "    ")
		w.Write(out)
	}))
	defer srv.Close()
	e := &openAIEmbedder{key: "sk-test", base: srv.URL, hc: srv.Client()}
	inputs := make([]string, embedReplyInputs)
	for i := range inputs {
		inputs[i] = "where are my tabs"
	}
	vecs, _, err := e.Embed(context.Background(), inputs, "")
	if err != nil || len(vecs) != len(inputs) {
		t.Fatalf("a full batch: %d vectors, %v", len(vecs), err)
	}
	if embedReplyInputs < 64 || embedReplyInputs >= 600 {
		t.Fatalf("embedReplyInputs %d: a help (about 600 texts) must take more than one batch, and a batch at least 64", embedReplyInputs)
	}
	batches = nil
	h := devHelp(t)
	s := embedService(t, &fakeAnswerer{}, newClock(), e, RetrievalHybrid, func(cfg *Config) {
		cfg.Help = SeedSource{H: h}
		cfg.DailyUSD, cfg.MonthlyUSD = 5, 50
	})
	if err := s.WarmRetrieval(context.Background(), h); err != nil {
		t.Fatalf("the dev help's vectors: %v", err)
	}
	for _, n := range batches {
		if n > embedReplyInputs {
			t.Fatalf("a batch of %d inputs, over %d", n, embedReplyInputs)
		}
	}
	if len(batches) < 2 {
		t.Fatalf("batches %v", batches)
	}
}

// A reply of exactly embedReplyBytes is read whole; one byte more is refused
// as too long, never parsed cut off. Both are valid JSON padded with spaces.
func TestEmbedReplyLimit(t *testing.T) {
	vec := make([]float32, EmbedDimensions)
	vec[0] = 1
	body, _ := json.Marshal(map[string]any{"data": []any{map[string]any{"index": 0, "embedding": vec}}, "usage": map[string]any{"prompt_tokens": 3}})
	for _, extra := range []int{0, 1} {
		padded := append(append([]byte{}, body[:len(body)-1]...), bytes.Repeat([]byte(" "), embedReplyBytes-len(body)+extra)...)
		padded = append(padded, '}')
		if len(padded) != embedReplyBytes+extra {
			t.Fatalf("padded to %d", len(padded))
		}
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write(padded) }))
		e := &openAIEmbedder{key: "sk-test", base: srv.URL, hc: srv.Client()}
		vecs, _, err := e.Embed(context.Background(), []string{"where are my tabs"}, "")
		srv.Close()
		var m *malformedError
		switch {
		case extra == 0 && (err != nil || len(vecs) != 1):
			t.Fatalf("exactly the limit: %d vectors, %v", len(vecs), err)
		case extra == 1 && (!errors.As(err, &m) || m.why != "embeddings: reply too long"):
			t.Fatalf("one byte over: %v", err)
		}
	}
}
