package assist

// Embeddings retrieval (docs/decisions.md, "Plain Team's retrieval"). How the
// bot finds the articles it sends the model is PLAIN_TEAM_RETRIEVAL:
//   - bm25 (the default, and production's): keyword search, BuildRequest's
//     Retrieve, exactly as before; no embedding call is ever made.
//   - embed: cosine similarity between the question's vector and the
//     articles' vectors (OpenAI text-embedding-3-small, 512 dimensions).
//   - hybrid: reciprocal rank fusion (k = 60) of the BM25 and embedding
//     rankings, the top FusionWindow of each, either list's candidates kept.
//
// A follow-up keeps the rule of Retrieve: the earlier question's best
// article, by the same ranking, takes the last slot.
//
// Article vectors are built once per help file on the bot's host, at first
// use, one build at a time, and cached on the data volume
// (PLAIN_TEAM_EMBED_DIR, default the database's folder). Until a build
// succeeds, or when the budget says no, retrieval is BM25.
//
// A question is embedded only inside the AI path: after the consent check and
// after the question's moderation, for a consented person, with the hashed
// `user` the answer call's safety identifier uses, and nothing else. It has
// EmbedTimeout; on a timeout or an error the question goes on with BM25's
// articles. Every embedding call, build or question, is reserved and settled
// in assist_calls under the daily and monthly budget (an eval question's in
// the eval ledger), and counted.

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Retrieval modes (PLAIN_TEAM_RETRIEVAL).
const (
	RetrievalBM25   = "bm25"
	RetrievalEmbed  = "embed"
	RetrievalHybrid = "hybrid"
)

// The embeddings settings.
const (
	EmbedModel = "text-embedding-3-small"
	// EmbedDimensions: text-embedding-3 vectors can be shortened with the
	// `dimensions` parameter. 512 of the native 1,536 makes the cache and
	// each question's scoring a third of the size; the eval measures the
	// result, and changing it re-keys the cache.
	EmbedDimensions = 512
	// EmbedPrice is $0.02 per 1M input tokens in nano-dollars per token
	// (developers.openai.com/api/docs/pricing, 2026-12-10).
	EmbedPrice = 20
	// EmbedTimeout is a question embedding's limit; then BM25.
	EmbedTimeout = 700 * time.Millisecond
	// embedMinimum is the least time worth giving a question embedding.
	embedMinimum = 300 * time.Millisecond
	// RRFK is reciprocal rank fusion's constant: score = Σ 1/(RRFK + rank).
	RRFK = 60
	// FusionWindow is how many of each ranking hybrid fuses.
	FusionWindow = 20
	// The endpoint's limits (developers.openai.com/api/reference, embeddings):
	// 8,192 tokens an input, 2,048 inputs and 300,000 tokens a request. An
	// input is cut at embedMaxInputBytes (a byte bounds a token); a batch
	// stays under both request limits by the bytes bound too.
	embedMaxInputBytes  = 8000
	embedMaxBatchInputs = 2048
	embedMaxBatchTokens = 250000
	// embedReplyInputs bounds a batch by its reply too. embedVectorBytes is
	// an estimate of one vector's JSON (26 bytes a float, 128 for the
	// object), not a strict bound: four-space pretty printing takes about 30
	// a float. The halving is the margin (about 52 bytes a float), so a batch
	// of embedReplyInputs fits in embedReplyBytes. One batch of every article text (about 600) was over
	// the 1 MB every other call reads, and arrived cut off: "unreadable
	// embeddings" on dev every 5 minutes (2026-12-17).
	embedVectorBytes = EmbedDimensions*26 + 128
	embedReplyBytes  = 8 << 20
	embedReplyInputs = embedReplyBytes / embedVectorBytes / 2
	// embedTextVersion names how article texts are made: changing it re-keys
	// the cache.
	embedTextVersion = "1"
	// embedBuildTimeout bounds one article build; embedRetry is how long a
	// failed build waits before the next question tries again.
	embedBuildTimeout = 2 * time.Minute
	embedRetry        = 5 * time.Minute
	// embedKeep is how many help files' vectors stay in memory.
	embedKeep = 4
)

// Count names of retrieval: CountRetrieval + the mode used, CountRetrievalFallback
// + why BM25 was used instead, and the article builds.
const (
	CountRetrieval         = "retrieval:"
	CountRetrievalFallback = "retrieval_fallback:"
	CountEmbedBuild        = "embed_build"
	CountEmbedBuildError   = "embed_build_error"
)

// Why a question fell back to BM25 (trace and counts).
const (
	fallbackNoEmbedder  = "no_embedder"
	fallbackNotReady    = "not_ready"
	fallbackUnmoderated = "unmoderated"
	fallbackTime        = "time"
	fallbackBudget      = "budget"
	fallbackTimeout     = "timeout"
	fallbackError       = "error"
)

// ParseRetrieval reads PLAIN_TEAM_RETRIEVAL: unset or anything unknown is
// bm25, so a typo can only mean production's retrieval.
func ParseRetrieval(v string) string {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case RetrievalEmbed:
		return RetrievalEmbed
	case RetrievalHybrid:
		return RetrievalHybrid
	}
	return RetrievalBM25
}

// ValidRetrieval reports whether v names a mode ("" is the configured one).
func ValidRetrieval(v string) bool {
	return v == "" || v == RetrievalBM25 || v == RetrievalEmbed || v == RetrievalHybrid
}

// readEmbedEnv reads PLAIN_TEAM_RETRIEVAL and PLAIN_TEAM_EMBED_DIR.
func (c *Config) readEmbedEnv() {
	c.Retrieval = ParseRetrieval(os.Getenv("PLAIN_TEAM_RETRIEVAL"))
	c.EmbedDir = strings.TrimSpace(os.Getenv("PLAIN_TEAM_EMBED_DIR"))
}

// ---- The optional front matter ----

// LangText is a text per language. It reads a string (English) or a
// language map; anything else is ignored, never an error, so a bundle with a
// field it does not expect still loads.
type LangText map[string]string

func (t *LangText) UnmarshalJSON(b []byte) error {
	var s string
	if json.Unmarshal(b, &s) == nil {
		*t = LangText{"en": s}
		return nil
	}
	var m map[string]string
	if json.Unmarshal(b, &m) == nil {
		*t = m
		return nil
	}
	*t = nil
	return nil
}

// LangList is a list per language. It reads a string, a list (English), or a
// language map of lists or strings; anything else is ignored.
type LangList map[string][]string

func (l *LangList) UnmarshalJSON(b []byte) error {
	var s string
	if json.Unmarshal(b, &s) == nil {
		*l = LangList{"en": {s}}
		return nil
	}
	var list []string
	if json.Unmarshal(b, &list) == nil {
		*l = LangList{"en": list}
		return nil
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(b, &m) == nil {
		out := LangList{}
		for lang, v := range m {
			var one LangList
			one.UnmarshalJSON(v)
			out[lang] = append(out[lang], one["en"]...)
		}
		*l = out
		return nil
	}
	*l = nil
	return nil
}

// firstOf returns the first non-empty string.
func firstOf(s ...string) string {
	for _, x := range s {
		if x = strings.TrimSpace(x); x != "" {
			return x
		}
	}
	return ""
}

// contextIn is the article's context line in lang, or "" (never another
// language's: BM25 would count it twice).
func (a HelpArticle) contextIn(lang string) string {
	return firstOf(a.Context[lang])
}

// asksIn is the article's likely questions in lang.
func (a HelpArticle) asksIn(lang string) []string {
	var out []string
	add := func(list []string) {
		for _, s := range list {
			if s = strings.TrimSpace(s); s != "" {
				out = append(out, s)
			}
		}
	}
	add(a.Asks[lang])
	return out
}

// titleIn is the article's title in lang, or "".
func (a HelpArticle) titleIn(lang string) string {
	if lang == "en" {
		return firstOf(a.Titles["en"], a.Title)
	}
	return firstOf(a.Titles[lang])
}

// embedTexts are an article's inputs: per language, the context line, the
// title and the body as one text; then each likely question alone.
func (a HelpArticle) embedTexts() []string {
	var out []string
	for _, lang := range []string{"en", "es"} {
		title, body := a.titleIn(lang), strings.TrimSpace(a.Body[lang])
		if title == "" && body == "" {
			continue
		}
		parts := []string{}
		for _, p := range []string{a.contextIn(lang), title, body} {
			if p != "" {
				parts = append(parts, p)
			}
		}
		out = append(out, clipBytes(strings.Join(parts, "\n"), embedMaxInputBytes))
	}
	for _, lang := range []string{"en", "es"} {
		for _, ask := range a.asksIn(lang) {
			out = append(out, clipBytes(ask, embedMaxInputBytes))
		}
	}
	return out
}

// clipBytes cuts s to at most n bytes on a rune boundary.
func clipBytes(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

// ---- The embedder ----

// Embedder makes one vector per input. Tokens is what the call billed.
type Embedder interface {
	Embed(ctx context.Context, inputs []string, user string) (vecs [][]float32, tokens int, err error)
}

// openAIEmbedder calls POST /v1/embeddings: input, model, dimensions,
// encoding_format and user (the hashed account id; this endpoint has no
// safety_identifier). Nothing else is sent.
type openAIEmbedder struct {
	key, base string
	hc        *http.Client
}

// embedBody is the request body.
func embedBody(inputs []string, user string) map[string]any {
	m := map[string]any{"input": inputs, "model": EmbedModel, "dimensions": EmbedDimensions, "encoding_format": "float"}
	if user != "" {
		m["user"] = user
	}
	return m
}

func (e *openAIEmbedder) Embed(ctx context.Context, inputs []string, user string) ([][]float32, int, error) {
	body, err := json.Marshal(embedBody(inputs, user))
	if err != nil {
		return nil, 0, err
	}
	base := e.base
	if base == "" {
		base = "https://api.openai.com"
	}
	hr, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(base, "/")+"/v1/embeddings", bytes.NewReader(body))
	if err != nil {
		return nil, 0, err
	}
	hr.Header.Set("Authorization", "Bearer "+e.key)
	hr.Header.Set("Content-Type", "application/json")
	data, status, reqID, err := doLimit(e.hc, hr, "x-request-id", embedReplyBytes+1)
	if err != nil {
		return nil, 0, err
	}
	if status != http.StatusOK {
		return nil, 0, &StatusError{Provider: ProviderOpenAI, Status: status, RequestID: reqID}
	}
	if len(data) > embedReplyBytes {
		return nil, 0, &malformedError{why: "embeddings: reply too long"}
	}
	return parseEmbeddings(data, len(inputs))
}

// parseEmbeddings reads an embeddings response: one vector of
// EmbedDimensions per input, in input order.
func parseEmbeddings(data []byte, n int) ([][]float32, int, error) {
	var resp struct {
		Data []struct {
			Index     int       `json:"index"`
			Embedding []float32 `json:"embedding"`
		} `json:"data"`
		Usage struct {
			PromptTokens int `json:"prompt_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(data, &resp); err != nil {
		return nil, 0, &malformedError{why: "unreadable embeddings"}
	}
	tokens := resp.Usage.PromptTokens
	if len(resp.Data) != n {
		return nil, tokens, &malformedError{why: "embeddings: wrong count"}
	}
	out := make([][]float32, n)
	for _, d := range resp.Data {
		if d.Index < 0 || d.Index >= n || out[d.Index] != nil || len(d.Embedding) != EmbedDimensions {
			return nil, tokens, &malformedError{why: "embeddings: bad vector"}
		}
		out[d.Index] = d.Embedding
	}
	return out, tokens, nil
}

// worstTokens bounds the tokens inputs can bill.
func worstTokens(inputs []string) int64 {
	var n int64
	for _, in := range inputs {
		n += int64(MaxTokens(in))
	}
	return n
}

// ---- The article vectors ----

// embedIndex is one help file's article vectors: entry i belongs to article
// owner[i]; vectors are unit length, so a dot product is the cosine.
type embedIndex struct {
	owner []int
	vecs  [][]float32
}

// embedKey names a help file's vectors: the help file's sha256 (Help.Hash),
// the model, the dimensions and the text version.
func embedKey(helpHash string) string {
	sum := sha256.Sum256([]byte(helpHash + "\n" + EmbedModel + "\n" + strconv.Itoa(EmbedDimensions) + "\n" + embedTextVersion))
	return hex.EncodeToString(sum[:])
}

// embedPath is the cache file of a help file's vectors in dir.
func embedPath(dir, helpHash string) string {
	return filepath.Join(dir, "plain-team-embed-"+embedKey(helpHash)+".json")
}

// embedFile is the cache file: each vector as little-endian float32s.
type embedFile struct {
	Key        string       `json:"key"`
	Model      string       `json:"model"`
	Dimensions int          `json:"dimensions"`
	HelpHash   string       `json:"help_hash"`
	Entries    []embedEntry `json:"entries"`
}

type embedEntry struct {
	ID  string `json:"id"`
	Vec []byte `json:"vec"`
}

func unit(v []float32) []float32 {
	var n float64
	for _, x := range v {
		n += float64(x) * float64(x)
	}
	if n == 0 {
		return v
	}
	inv := float32(1 / math.Sqrt(n))
	out := make([]float32, len(v))
	for i, x := range v {
		out[i] = x * inv
	}
	return out
}

func dot(a, b []float32) float32 {
	var s float32
	for i := range a {
		s += a[i] * b[i]
	}
	return s
}

// loadIndex reads a cache file; any mismatch with h is an error (rebuild).
func loadIndex(path string, h *Help) (*embedIndex, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var f embedFile
	if err := json.Unmarshal(data, &f); err != nil {
		return nil, err
	}
	if f.Key != embedKey(h.Hash) || f.Model != EmbedModel || f.Dimensions != EmbedDimensions || f.HelpHash != h.Hash {
		return nil, errors.New("embed cache: another help, model or size")
	}
	byID := map[string]int{}
	for i, a := range h.Articles {
		byID[a.ID] = i
	}
	ix := &embedIndex{}
	for _, e := range f.Entries {
		i, ok := byID[e.ID]
		if !ok || len(e.Vec) != 4*EmbedDimensions {
			return nil, errors.New("embed cache: an entry does not fit the help")
		}
		v := make([]float32, EmbedDimensions)
		for k := range v {
			v[k] = math.Float32frombits(binary.LittleEndian.Uint32(e.Vec[4*k:]))
		}
		ix.owner = append(ix.owner, i)
		ix.vecs = append(ix.vecs, unit(v))
	}
	if len(ix.vecs) == 0 {
		return nil, errors.New("embed cache: empty")
	}
	return ix, nil
}

// save writes the cache file atomically, readable by the bot only.
func (ix *embedIndex) save(path string, h *Help) error {
	f := embedFile{Key: embedKey(h.Hash), Model: EmbedModel, Dimensions: EmbedDimensions, HelpHash: h.Hash}
	for i, v := range ix.vecs {
		b := make([]byte, 4*len(v))
		for k, x := range v {
			binary.LittleEndian.PutUint32(b[4*k:], math.Float32bits(x))
		}
		f.Entries = append(f.Entries, embedEntry{ID: h.Articles[ix.owner[i]].ID, Vec: b})
	}
	data, err := json.Marshal(f)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// rank returns article indices by their best vector's cosine with v, best
// first, at most n (n <= 0: every article).
func (ix *embedIndex) rank(v []float32, n int) []int {
	v = unit(v)
	best := map[int]float32{}
	for i, w := range ix.vecs {
		s := dot(v, w)
		if b, ok := best[ix.owner[i]]; !ok || s > b {
			best[ix.owner[i]] = s
		}
	}
	out := make([]int, 0, len(best))
	for a := range best {
		out = append(out, a)
	}
	sort.Slice(out, func(i, j int) bool {
		if best[out[i]] != best[out[j]] {
			return best[out[i]] > best[out[j]]
		}
		return out[i] < out[j]
	})
	if n > 0 && len(out) > n {
		out = out[:n]
	}
	return out
}

// embedState holds the article vectors and their builds.
type embedState struct {
	e Embedder

	mu       sync.Mutex
	ready    map[string]*embedIndex // help hash → vectors
	order    []string               // ready's keys, oldest first
	building bool
	failed   map[string]time.Time // help hash → when its last build failed

	buildMu sync.Mutex // one build at a time
	wg      sync.WaitGroup

	// stop ends a build under way at the process's stop (Stop); stopped
	// keeps new ones from starting.
	stopCtx context.Context
	stop    context.CancelFunc
	stopped bool
}

// Stop ends what the service runs on its own (a cold article-vector build)
// and waits, at most timeout, for it: its spend is settled before the state
// closes. False when it did not end in time.
func (s *Service) Stop(timeout time.Duration) bool {
	// The embeddings stop first; then one timer waits for them and for the questions'
	// second moderation tries, which end by their deadlines, seconds at most (Codex r9).
	e := s.emb
	if e != nil {
		e.mu.Lock()
		e.stopped = true
		e.mu.Unlock()
		e.stop()
	}
	done := make(chan struct{})
	go func() {
		s.late.Wait()
		if e != nil {
			e.wg.Wait()
		}
		close(done)
	}()
	select {
	case <-done:
		return true
	case <-time.After(timeout):
		return false
	}
}

// setupEmbed picks the embedder: a test's, or OpenAI's with the answer key.
// None without the key or with another provider: retrieval is then BM25.
func (s *Service) setupEmbed() {
	s.cfg.Retrieval = ParseRetrieval(s.cfg.Retrieval)
	s.emb = &embedState{ready: map[string]*embedIndex{}, failed: map[string]time.Time{}}
	s.emb.stopCtx, s.emb.stop = context.WithCancel(context.Background())
	switch {
	case s.cfg.Embedder != nil:
		s.emb.e = s.cfg.Embedder
	case s.cfg.Retrieval == RetrievalBM25 && !s.cfg.Dev:
		// Production's bm25 never embeds, whatever else is set.
	case s.cfg.Provider == ProviderOpenAI && s.cfg.Key != "" && s.cfg.Answerer == nil:
		s.emb.e = &openAIEmbedder{key: s.cfg.Key, base: s.cfg.BaseURL, hc: &http.Client{Timeout: 30 * time.Second}}
	}
	if s.cfg.Retrieval != RetrievalBM25 && s.emb.e == nil {
		s.cfg.Logf("assist: PLAIN_TEAM_RETRIEVAL=%s needs the OpenAI key: retrieval is bm25", s.cfg.Retrieval)
	}
}

// index returns h's vectors, or nil and starts their build in the background
// (one at a time; a failed build waits embedRetry).
func (s *Service) index(h *Help) *embedIndex {
	e := s.emb
	e.mu.Lock()
	defer e.mu.Unlock()
	if ix := e.ready[h.Hash]; ix != nil {
		return ix
	}
	if at, ok := e.failed[h.Hash]; e.building || e.stopped || (ok && s.now().Sub(at) < embedRetry) {
		return nil
	}
	e.building = true
	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		ctx, cancel := context.WithTimeout(e.stopCtx, embedBuildTimeout)
		defer cancel()
		err := s.WarmRetrieval(ctx, h)
		e.mu.Lock()
		e.building = false
		e.mu.Unlock()
		if err != nil {
			s.cfg.Logf("assist: article vectors for help %s: %v (retrieval is bm25 until they build)", clip(h.Hash, 12), err)
		}
	}()
	return nil
}

// errEmbedBudget is a build the budget refused.
var errEmbedBudget = errors.New("the budget says no")

// WarmRetrieval makes h's article vectors now: from the cache file, else by
// embedding them (under the budget). It waits for a build in progress.
func (s *Service) WarmRetrieval(ctx context.Context, h *Help) error {
	e := s.emb
	if e.e == nil {
		return errors.New("no embedder")
	}
	e.buildMu.Lock()
	defer e.buildMu.Unlock()
	e.mu.Lock()
	ready := e.ready[h.Hash] != nil
	e.mu.Unlock()
	if ready {
		return nil
	}
	ix, err := s.buildIndex(ctx, h)
	e.mu.Lock()
	defer e.mu.Unlock()
	if err != nil {
		e.failed[h.Hash] = s.now()
		return err
	}
	delete(e.failed, h.Hash)
	e.ready[h.Hash] = ix
	e.order = append(e.order, h.Hash)
	for len(e.order) > embedKeep {
		delete(e.ready, e.order[0])
		e.order = e.order[1:]
	}
	return nil
}

// buildIndex reads h's vectors from the cache, or embeds every article text
// in batches under one reservation and writes the cache.
func (s *Service) buildIndex(ctx context.Context, h *Help) (*embedIndex, error) {
	path := ""
	if s.cfg.EmbedDir != "" {
		path = embedPath(s.cfg.EmbedDir, h.Hash)
		if ix, err := loadIndex(path, h); err == nil {
			return ix, nil
		}
	}
	var inputs []string
	var owner []int
	for i, a := range h.Articles {
		for _, t := range a.embedTexts() {
			inputs = append(inputs, t)
			owner = append(owner, i)
		}
	}
	if len(inputs) == 0 {
		return nil, errors.New("no article text")
	}
	now := s.now()
	worst := worstTokens(inputs) * EmbedPrice
	id, err := s.reserveEmbed(ctx, nil, nil, worst, now)
	if err != nil {
		return nil, err
	}
	if id == 0 {
		s.count(ctx, now, CountEmbedBuildError)
		return nil, errEmbedBudget
	}
	ix := &embedIndex{owner: owner}
	var spent int64
	var callErr error
	for start := 0; start < len(inputs) && callErr == nil; {
		end, tokens := start, int64(0)
		for end < len(inputs) && end-start < min(embedMaxBatchInputs, embedReplyInputs) && tokens+int64(MaxTokens(inputs[end])) <= embedMaxBatchTokens {
			tokens += int64(MaxTokens(inputs[end]))
			end++
		}
		vecs, billed, err := s.emb.e.Embed(ctx, inputs[start:end], "")
		switch {
		case err != nil:
			// What a failed batch billed is unknown: it keeps its worst case.
			spent += tokens * EmbedPrice
			callErr = err
		case len(vecs) != end-start:
			spent += tokens * EmbedPrice
			callErr = errors.New("wrong vector count")
		default:
			spent += int64(billed) * EmbedPrice
			for _, v := range vecs {
				if len(v) != EmbedDimensions {
					callErr = errors.New("wrong vector size")
					break
				}
				ix.vecs = append(ix.vecs, unit(v))
			}
		}
		start = end
	}
	if err := s.settle(context.WithoutCancel(ctx), false, id, min(spent, worst)); err != nil {
		return nil, err
	}
	if callErr != nil {
		s.count(ctx, now, CountEmbedBuildError)
		return nil, callErr
	}
	s.count(ctx, now, CountEmbedBuild)
	if path != "" {
		if err := ix.save(path, h); err != nil {
			s.cfg.Logf("assist: article vectors not cached: %v", err)
		}
	}
	return ix, nil
}

// reserveEmbed reserves an embeddings call's worst case. A build (q nil) is
// the bot's: the daily and monthly budget. A question's also checks its
// consent, the total-day and the person's caps, so a person over a cap never
// causes an embedding; an eval question's goes to the eval ledger. The row's
// account is empty, so embeddings never count as a person's answers. It
// returns 0 when a cap or the consent says no.
func (s *Service) reserveEmbed(ctx context.Context, q *Question, ev *Eval, worst int64, now time.Time) (int64, error) {
	var id int64
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		if q != nil {
			if ok, err := ChatCurrent(ctx, tx, *q); err != nil || !ok {
				return err
			}
		}
		if ev != nil {
			var err error
			id, _, err = s.reserveEval(ctx, tx, ev.Run, ev.Fault == FaultRunCeiling, worst, now)
			return err
		}
		day, month := now.UTC().Format("2006-01-02"), now.UTC().Format("2006-01")
		var daySpend, monthSpend int64
		var dayCalls, personDay, personMinute int
		account := ""
		if q != nil {
			account = q.Account
		}
		if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0),
			COALESCE(SUM(CASE WHEN model != ? THEN 1 ELSE 0 END), 0),
			COALESCE(SUM(CASE WHEN account = ? THEN 1 ELSE 0 END), 0)
			FROM assist_calls WHERE day = ?`, EmbedModel, account, day).Scan(&daySpend, &dayCalls, &personDay); err != nil {
			return err
		}
		if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0) FROM assist_calls WHERE month = ?`, month).Scan(&monthSpend); err != nil {
			return err
		}
		if daySpend+worst > usdToNano(s.cfg.DailyUSD) || monthSpend+worst > usdToNano(s.cfg.MonthlyUSD) {
			return nil
		}
		if q != nil {
			if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM assist_calls WHERE account = ? AND at > ?`,
				account, now.Add(-time.Minute).Unix()).Scan(&personMinute); err != nil {
				return err
			}
			minuteCap, err := s.minuteCap(ctx, tx, account, now)
			if err != nil {
				return err
			}
			if dayCalls >= s.cfg.TotalDay || personDay >= s.cfg.PerPersonDay || personMinute >= minuteCap {
				return nil
			}
		}
		res, err := tx.ExecContext(ctx, `INSERT INTO assist_calls (account, at, day, month, reserved_nusd, model) VALUES ('', ?, ?, ?, ?, ?)`,
			now.Unix(), day, month, worst, EmbedModel)
		if err != nil {
			return err
		}
		id, err = res.LastInsertId()
		return err
	})
	if err != nil {
		return 0, err
	}
	return id, nil
}

// ---- Ranking ----

// bm25Rank is the BM25 ranking of a text, best first, at most n.
func (h *Help) bm25Rank(text string, n int) []int {
	var out []int
	for _, hit := range h.index.search(text) {
		if n > 0 && len(out) == n {
			break
		}
		out = append(out, hit.Index)
	}
	return out
}

// fuseRRF merges rankings by reciprocal rank fusion: each list's candidates
// score Σ 1/(RRFK + rank), rank from 1; a candidate of either list is kept.
// Ties keep the order of first appearance.
func fuseRRF(lists ...[]int) []int {
	score := map[int]float64{}
	var order []int
	for _, list := range lists {
		for r, a := range list {
			if _, seen := score[a]; !seen {
				order = append(order, a)
			}
			score[a] += 1 / float64(RRFK+r+1)
		}
	}
	sort.SliceStable(order, func(i, j int) bool { return score[order[i]] > score[order[j]] })
	return order
}

// pickArticles is Retrieve's rule over any ranking: the question's first k;
// when there is an earlier question, its best article takes the last slot if
// it is not there already.
func (h *Help) pickArticles(question, previous []int, k int) []HelpArticle {
	var out []HelpArticle
	for _, i := range question {
		if len(out) == k {
			break
		}
		out = append(out, h.Articles[i])
	}
	if len(previous) == 0 {
		return out
	}
	prev := h.Articles[previous[0]]
	for _, a := range out {
		if a.ID == prev.ID {
			return out
		}
	}
	if len(out) == k {
		out = out[:k-1]
	}
	return append(out, prev)
}

// RetrieveK is Retrieve with k articles: BM25 and the follow-up rule (the
// eval's k option, and the offline gate's k report).
func (h *Help) RetrieveK(question, previous string, k int) []HelpArticle {
	var prev []int
	if previous != "" {
		prev = h.bm25Rank(previous, 1)
	}
	return h.pickArticles(h.bm25Rank(question, k), prev, k)
}

// useArticles sets the request's articles, the places they allow, and the
// app map's rows for them and the question (MapFor).
func (req *Request) useArticles(h *Help, arts []HelpArticle, question string) {
	req.Articles, req.Places = nil, nil
	defer func() { req.Map = h.MapFor(question, req.Articles) }()
	seen := map[string]bool{}
	for _, a := range arts {
		req.Articles = append(req.Articles, a.forModel(req.Lang))
		if p := a.PlaceOf(); p != "" && !seen[p] && h.HasPlace(p) {
			seen[p] = true
			req.Places = append(req.Places, p)
		}
	}
}

// previousQuestion is the thread's last question, as BuildRequest takes it.
func previousQuestion(thread []Turn) string {
	for i := len(thread) - 1; i >= 0; i-- {
		if thread[i].Role == "user" {
			return thread[i].Text
		}
	}
	return ""
}

// ---- The question ----

// retrieve sets req's articles by the configured retrieval (an eval question
// may name its mode and k). It runs after the consent check and the
// question's moderation: moderated is false when moderation was configured and
// did not pass the question, and then no embedding is made. It reports
// whether the question stops here: the eval's retrieval fault, which traces
// the articles and makes no model call.
func (s *Service) retrieve(ctx context.Context, q Question, ev *Eval, tr *Trace, h *Help, req *Request, thread []Turn, moderated bool, start, deadline time.Time) bool {
	mode, k := s.cfg.Retrieval, TopArticles
	only := false
	if ev != nil {
		if ev.Mode != "" {
			mode = ev.Mode
		}
		if ev.K != 0 {
			k = ev.K
		}
		only = ev.Fault == FaultRetrieval
	}
	if mode == RetrievalBM25 && k == TopArticles {
		if tr != nil {
			tr.Retrieval = RetrievalBM25
		}
		if only {
			tr.at(StageRetrieval, "")
		}
		return only // BuildRequest's articles stand: production's path, untouched
	}
	prev := previousQuestion(thread)
	used, why := RetrievalBM25, ""
	var arts []HelpArticle
	if mode != RetrievalBM25 {
		arts, why = s.embedRetrieve(ctx, q, ev, tr, h, prev, mode, k, moderated, deadline)
		if arts != nil {
			used = mode
		}
		if why != "" {
			s.count(ctx, start, CountRetrievalFallback+why)
		} else {
			s.count(ctx, start, CountRetrieval+mode)
		}
	}
	if arts == nil {
		arts = h.RetrieveK(q.Text, prev, k)
	}
	req.useArticles(h, arts, q.Text)
	if tr != nil {
		tr.Retrieval, tr.RetrievalFallback = used, why
		tr.Articles, tr.Places = []string{}, append([]string{}, req.Places...)
		for _, a := range req.Articles {
			tr.Articles = append(tr.Articles, a.ID)
		}
	}
	if only {
		tr.at(StageRetrieval, "")
	}
	return only
}

// embedRetrieve embeds the question (and the earlier one, for the follow-up
// rule) and ranks by mode. On any failure it returns nil and why: the caller
// uses BM25.
func (s *Service) embedRetrieve(ctx context.Context, q Question, ev *Eval, tr *Trace, h *Help, prev, mode string, k int, moderated bool, deadline time.Time) ([]HelpArticle, string) {
	if s.emb.e == nil {
		return nil, fallbackNoEmbedder
	}
	if s.mod != nil && !moderated {
		return nil, fallbackUnmoderated
	}
	ix := s.index(h)
	if ix == nil {
		return nil, fallbackNotReady
	}
	// The embedding leaves the answer its minimum, and the reply's moderation its slot.
	left := deadline.Sub(s.now()) - AnswerMinimum
	if s.mod != nil {
		left -= ModerationBudget
	}
	limit := min(EmbedTimeout, left)
	if limit < embedMinimum {
		return nil, fallbackTime
	}
	inputs := []string{q.Text}
	if prev != "" {
		inputs = append(inputs, prev)
	}
	worst := worstTokens(inputs) * EmbedPrice
	id, err := s.reserveEmbed(ctx, &q, ev, worst, s.now())
	if err != nil || id == 0 {
		return nil, fallbackBudget
	}
	ectx, cancel := context.WithTimeout(ctx, limit)
	vecs, billed, err := s.emb.e.Embed(ectx, inputs, s.safetyID(q.Account))
	timedOut := ectx.Err() != nil
	cancel()
	actual := worst
	if err == nil {
		actual = min(int64(billed)*EmbedPrice, worst)
	}
	if serr := s.settle(context.WithoutCancel(ctx), ev != nil, id, actual); serr != nil {
		s.cfg.Logf("assist: settle an embedding: %v", serr)
	}
	if tr != nil {
		tr.EmbedNUSD += actual
	}
	switch {
	case err != nil && (timedOut || errors.Is(err, context.DeadlineExceeded)):
		return nil, fallbackTimeout
	case err != nil, len(vecs) != len(inputs):
		return nil, fallbackError
	}
	for _, v := range vecs {
		if len(v) != EmbedDimensions {
			return nil, fallbackError
		}
	}
	rank := func(text string, v []float32) []int {
		if mode == RetrievalHybrid {
			return fuseRRF(h.bm25Rank(text, FusionWindow), ix.rank(v, FusionWindow))
		}
		return ix.rank(v, 0)
	}
	var prevRank []int
	if prev != "" {
		prevRank = rank(prev, vecs[1])
	}
	return h.pickArticles(rank(q.Text, vecs[0]), prevRank, k), ""
}
