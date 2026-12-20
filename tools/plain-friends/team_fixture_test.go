package main

// A fake server and fixtures for team mode's tests: real keys, real
// sealing, real commits; the server stores what it is sent and answers
// the way messages-api §5 says (dedup by client id and hash).

import (
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

type sentBundle struct {
	b    api.Bundle
	hash string
	seq  int64
}

type teamFake struct {
	t       *testing.T
	mu      sync.Mutex
	srv     *httptest.Server
	lists   map[proto.ID]proto.SignedList
	devs    map[proto.ID][]api.DeviceEntry
	deleted map[proto.ID]bool
	handles map[proto.ID]string // the handle a devices answer names
	// tokens are the bearer tokens each devices read came with.
	tokens   []string
	commits  map[proto.ID][]api.CommitEntry
	bundles  map[proto.ID]*sentBundle // by client id: the accepted one
	posts    []api.Bundle             // every POST /v1/bundles
	seq      int64
	failNext int // the next bundle is stored, then answered 503 (a lost answer)
	devCalls int
	// holdBundles, when set, runs inside each POST /v1/bundles first;
	// refuseBundles, when set, is a 403 body every bundle gets.
	holdBundles   func()
	refuseBundles string
	// holdDevices, when set, runs first in each GET of an account's devices
	// (a send's read before it seals).
	holdDevices func()
	// prekeyAnswer, when set, answers each uploaded prekey (status, body).
	prekeyAnswer func(p *proto.Prekey) (int, string)
	uploads      []uint64 // not_before of every prekey upload, one per request
	acked        int64
}

func newTeamFake(t *testing.T) *teamFake {
	fs := &teamFake{t: t, lists: map[proto.ID]proto.SignedList{}, devs: map[proto.ID][]api.DeviceEntry{},
		deleted: map[proto.ID]bool{}, handles: map[proto.ID]string{}, commits: map[proto.ID][]api.CommitEntry{}, bundles: map[proto.ID]*sentBundle{}}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/account/identity", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			DeviceID proto.ID             `json:"device_id"`
			List     proto.SignedList     `json:"list"`
			Prekeys  []proto.SignedPrekey `json:"prekeys"`
		}
		json.NewDecoder(r.Body).Decode(&in)
		l, err := in.List.Open()
		if err != nil {
			t.Errorf("identity: %v", err)
			w.WriteHeader(400)
			return
		}
		fs.mu.Lock()
		fs.lists[l.AccountID] = in.List
		fs.devs[l.AccountID] = []api.DeviceEntry{{DeviceID: in.DeviceID, Prekeys: in.Prekeys[:1]}}
		fs.mu.Unlock()
		fmt.Fprint(w, `{}`)
	})
	mux.HandleFunc("POST /v1/devices/me/prekeys", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Prekeys []proto.SignedPrekey `json:"prekeys"`
		}
		json.NewDecoder(r.Body).Decode(&in)
		fs.mu.Lock()
		answer := fs.prekeyAnswer
		for _, sp := range in.Prekeys {
			if p, err := proto.ParsePrekey(sp.PK); err == nil {
				fs.uploads = append(fs.uploads, p.NotBefore)
			}
		}
		fs.mu.Unlock()
		if answer != nil && len(in.Prekeys) == 1 {
			p, _ := proto.ParsePrekey(in.Prekeys[0].PK)
			if code, body := answer(p); code != 200 {
				w.WriteHeader(code)
				fmt.Fprint(w, body)
				return
			}
		}
		fmt.Fprint(w, `{}`)
	})
	mux.HandleFunc("POST /v1/queue/ack", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Through int64 }
		json.NewDecoder(r.Body).Decode(&in)
		fs.mu.Lock()
		fs.acked = max(fs.acked, in.Through)
		fs.mu.Unlock()
		fmt.Fprint(w, `{}`)
	})
	mux.HandleFunc("GET /v1/accounts/{id}/devices", func(w http.ResponseWriter, r *http.Request) {
		id, _ := proto.ParseID(r.PathValue("id"))
		fs.mu.Lock()
		hold := fs.holdDevices
		fs.mu.Unlock()
		if hold != nil {
			hold()
		}
		fs.mu.Lock()
		defer fs.mu.Unlock()
		fs.devCalls++
		if fs.deleted[id] {
			fmt.Fprintf(w, `{"account_id":%q,"deleted":true,"list":null,"devices":[]}`, id)
			return
		}
		l, ok := fs.lists[id]
		if !ok {
			w.WriteHeader(404)
			fmt.Fprint(w, `{"error":"not_found"}`)
			return
		}
		fs.tokens = append(fs.tokens, r.Header.Get("Authorization"))
		json.NewEncoder(w).Encode(api.Devices{AccountID: id, Handle: fs.handles[id], List: &l, Devices: fs.devs[id]})
	})
	mux.HandleFunc("GET /v1/accounts/{id}/devices/history", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"lists":[]}`)
	})
	mux.HandleFunc("GET /v1/conversations/{id}/commits", func(w http.ResponseWriter, r *http.Request) {
		id, _ := proto.ParseID(r.PathValue("id"))
		after, _ := strconv.ParseUint(r.URL.Query().Get("after"), 10, 64)
		fs.mu.Lock()
		defer fs.mu.Unlock()
		cs := fs.commits[id]
		if len(cs) == 0 {
			w.WriteHeader(404)
			fmt.Fprint(w, `{"error":"not_found"}`)
			return
		}
		var out []api.CommitEntry
		for i, c := range cs {
			if uint64(i+1) > after {
				out = append(out, c)
			}
		}
		json.NewEncoder(w).Encode(map[string]any{"commits": out})
	})
	mux.HandleFunc("POST /v1/conversations/{id}/commits", func(w http.ResponseWriter, r *http.Request) {
		id, _ := proto.ParseID(r.PathValue("id"))
		var in struct {
			Commit proto.B64 `json:"commit"`
			Sig    proto.B64 `json:"sig"`
		}
		json.NewDecoder(r.Body).Decode(&in)
		c, err := proto.ParseCommit(in.Commit)
		if err != nil {
			w.WriteHeader(400)
			return
		}
		fs.mu.Lock()
		defer fs.mu.Unlock()
		if c.NewVersion != uint64(len(fs.commits[id])+1) {
			w.WriteHeader(409)
			fmt.Fprint(w, `{"error":"exists"}`)
			return
		}
		fs.seq++
		fs.commits[id] = append(fs.commits[id], api.CommitEntry{Seq: fs.seq, Commit: in.Commit, Sig: in.Sig})
		fmt.Fprintf(w, `{"seq":%d}`, fs.seq)
	})
	mux.HandleFunc("POST /v1/bundles", func(w http.ResponseWriter, r *http.Request) {
		fs.mu.Lock()
		hold := fs.holdBundles
		fs.mu.Unlock()
		if hold != nil {
			hold()
		}
		fs.mu.Lock()
		refuse := fs.refuseBundles
		fs.mu.Unlock()
		if refuse != "" {
			w.WriteHeader(403)
			fmt.Fprint(w, refuse)
			return
		}
		var b api.Bundle
		json.NewDecoder(r.Body).Decode(&b)
		fs.mu.Lock()
		defer fs.mu.Unlock()
		fs.posts = append(fs.posts, b)
		h := string(b.Hash)
		if prev := fs.bundles[b.ClientID]; prev != nil {
			if prev.hash == h {
				fmt.Fprintf(w, `{"seq":%d,"duplicate":true}`, prev.seq)
				return
			}
			w.WriteHeader(409)
			fmt.Fprintf(w, `{"error":"id_reused","seq":%d}`, prev.seq)
			return
		}
		fs.seq++
		fs.bundles[b.ClientID] = &sentBundle{b: b, hash: h, seq: fs.seq}
		if fs.failNext > 0 {
			fs.failNext--
			w.WriteHeader(503)
			fmt.Fprint(w, `{"error":"unavailable"}`)
			return
		}
		fmt.Fprintf(w, `{"seq":%d,"duplicate":false}`, fs.seq)
	})
	fs.srv = httptest.NewServer(mux)
	t.Cleanup(fs.srv.Close)
	return fs
}

// testPerson is someone with real keys on the fake server.
type testPerson struct {
	id, dev proto.ID
	acct    ed25519.PrivateKey
	devKey  ed25519.PrivateKey
	pre     *ecdh.PrivateKey
	pid     proto.ID
}

func randSeed() []byte {
	b := make([]byte, 32)
	rand.Read(b)
	return b
}

func (fs *teamFake) person() *testPerson { return fs.personWith(nil) }

// personWith makes a person; with second set, a second device of the
// same account, whose keys it fills in.
func (fs *teamFake) personWith(second *testPerson) *testPerson {
	p := &testPerson{id: proto.NewV4(), dev: proto.NewV4(), acct: ed25519.NewKeyFromSeed(randSeed()), devKey: ed25519.NewKeyFromSeed(randSeed())}
	devs := []*testPerson{p}
	if second != nil {
		second.id, second.dev, second.acct, second.devKey = p.id, proto.NewV4(), p.acct, ed25519.NewKeyFromSeed(randSeed())
		devs = append(devs, second)
	}
	l := &proto.DeviceList{AccountID: p.id, AccountKey: p.acct.Public().(ed25519.PublicKey), Version: 1, IssuedAt: uint64(time.Now().UnixMilli())}
	for _, d := range devs {
		l.Devices = append(l.Devices, proto.ListDevice{ID: d.dev, Key: d.devKey.Public().(ed25519.PublicKey), AddedIn: 1})
	}
	sort.Slice(l.Devices, func(i, j int) bool { return l.Devices[i].ID.Less(l.Devices[j].ID) })
	signed := proto.SignList(l, p.acct)
	now := uint64(time.Now().UnixMilli())
	nb := now - now%proto.PrekeyWindow
	var entries []api.DeviceEntry
	for _, d := range devs {
		d.pre, _ = ecdh.X25519().GenerateKey(rand.Reader)
		pk := (&proto.Prekey{AccountID: p.id, DeviceID: d.dev, ListVersion: 1, Pub: d.pre.PublicKey().Bytes(), NotBefore: nb, NotAfter: nb + proto.PrekeyWindow}).Encode()
		d.pid = proto.PrekeyID(d.pre.PublicKey().Bytes())
		entries = append(entries, api.DeviceEntry{DeviceID: d.dev, Prekeys: []proto.SignedPrekey{{PK: pk, Sig: ed25519.Sign(d.devKey, pk)}}})
	}
	fs.mu.Lock()
	fs.lists[p.id] = signed
	fs.devs[p.id] = entries
	fs.mu.Unlock()
	return p
}

// opened are the bodies of the accepted bundles that reached p's device,
// with their class.
func (fs *teamFake) opened(t *testing.T, p *testPerson) (bodies []map[string]any, classes []string) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	var list []*sentBundle
	for _, sb := range fs.bundles {
		list = append(list, sb)
	}
	for i := range list {
		for j := i + 1; j < len(list); j++ {
			if list[j].seq < list[i].seq {
				list[i], list[j] = list[j], list[i]
			}
		}
	}
	for _, sb := range list {
		for _, e := range sb.b.Envelopes {
			if e.DeviceID != p.dev {
				continue
			}
			pt, err := proto.OpenHPKE(p.pre.Bytes(), proto.HPKEInfo(p.id, p.dev, p.pid), e.Enc, e.CT)
			if err != nil {
				t.Fatalf("open: %v", err)
			}
			o, err := proto.ParsePlaintext(pt)
			if err != nil {
				t.Fatal(err)
			}
			var m map[string]any
			json.Unmarshal(o.Body, &m)
			bodies = append(bodies, m)
			classes = append(classes, e.Class)
		}
	}
	return bodies, classes
}

func (fs *teamFake) accepted() int {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	return len(fs.bundles)
}

// fakeClock is Team's clock.
type fakeClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *fakeClock) now() time.Time      { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *fakeClock) add(d time.Duration) { c.mu.Lock(); c.t = c.t.Add(d); c.mu.Unlock() }
func (c *fakeClock) set(t time.Time)     { c.mu.Lock(); c.t = t; c.mu.Unlock() }

type fakeAI struct {
	consentErr error
	mu         sync.Mutex
	asked      []AssistQuestion
	out        AssistOutcome
	consents   []AssistConsent
	forgot     []string
	forgetErr  error
	implied    []string
	// noYes: the account has no current yes (ImplyConsent says errNoConsent),
	// and state is what ConsentState says ("none" when empty).
	noYes   bool
	records map[string]fakeRecord // noYes: each account's consent after SetConsent
	state   string
}

func (a *fakeAI) Handle(_ context.Context, q AssistQuestion) (AssistOutcome, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.asked = append(a.asked, q)
	return a.out, nil
}

// ImplyConsent is AssistImplied: a provider "auto" question's yes.
func (a *fakeAI) ImplyConsent(_ context.Context, account string) (string, int64, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.implied = append(a.implied, account)
	if a.noYes {
		return "", 0, errNoConsent
	}
	return "openai", 7, nil
}

// ConsentState is AssistImplied: the account's choice for the phone.
func (a *fakeAI) ConsentState(_ context.Context, account string) (string, int64, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.noYes {
		return "yes", 7, nil
	}
	if r, ok := a.records[account]; ok {
		return r.state, r.epoch, nil
	}
	if a.state == "" {
		return "none", 0, nil
	}
	return a.state, 9, nil
}

// OwnProvider is the provider "auto" stands for.
func (a *fakeAI) OwnProvider() string { return "openai" }

func (a *fakeAI) SetConsent(_ context.Context, account string, c AssistConsent) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.consentErr != nil {
		return a.consentErr
	}
	a.consents = append(a.consents, c)
	if a.records == nil {
		a.records = map[string]fakeRecord{}
	}
	state := "no"
	if c.State == "yes" {
		state = "yes"
	}
	a.records[account] = fakeRecord{state, c.Epoch}
	return nil
}

// fakeRecord is an account's consent as the fake keeps it (noYes only).
type fakeRecord struct {
	state string
	epoch int64
}

func (a *fakeAI) ForgetAccount(_ context.Context, account string) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.forgetErr != nil {
		return a.forgetErr
	}
	a.forgot = append(a.forgot, account)
	return nil
}

type fakeMailer struct {
	mu   sync.Mutex
	sent []Mail
	keys []string // every try's key
	fail error
}

func (m *fakeMailer) Send(_ context.Context, x Mail) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.keys = append(m.keys, x.Key)
	if m.fail != nil {
		return m.fail
	}
	m.sent = append(m.sent, x)
	return nil
}

// teamFixture is a team bot with a published identity on the fake server.
type teamFixture struct {
	t     *testing.T
	fs    *teamFake
	path  string
	clock *fakeClock
	ai    *fakeAI
	mail  *fakeMailer
	team  *Team
	f     *Friend
	ctx   context.Context
	cfg   TeamConfig
	// noLog: questions go without "log": true (the phone has not shown the notice yet), so
	// their flags are metadata-only rows.
	noLog bool
}

// wednesday 10:00 UTC.
var teamStart = time.Date(2026, 12, 9, 10, 0, 0, 0, time.UTC)

func newTeamFixture(t *testing.T) *teamFixture {
	saveFailed = func(f *Friend, err error) { t.Errorf("save failed: %v", err) }
	t.Cleanup(func() { saveFailed = exitOnSaveFailure })
	fs := newTeamFake(t)
	keys, err := newTeamKeys(randSeed(), randSeed(), randSeed())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "plain-team.db")
	fx := &teamFixture{t: t, fs: fs, path: path, clock: &fakeClock{t: teamStart}, ai: &fakeAI{}, mail: &fakeMailer{}, ctx: context.Background()}
	fx.cfg = TeamConfig{Server: fs.srv.URL, DBPath: path, AccountID: proto.NewV4(), Secret: "x", Keys: keys, Mail: MailConfig{Daily: 2}}
	fx.open()
	if err := fx.f.publishIdentity(fx.ctx); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		select {
		case err := <-fx.team.fatalCh:
			t.Errorf("a worker's fatal error: %v", err)
		default:
		}
	})
	return fx
}

// open (or reopen, as a restart) the bot on the same file.
func (fx *teamFixture) open() {
	if fx.team != nil {
		fx.team.db.Close()
	}
	db, err := openDB(fx.path)
	if err != nil {
		fx.t.Fatal(err)
	}
	fx.t.Cleanup(func() { db.Close() })
	fx.team = newTeam(fx.cfg, db, fx.ai, fx.mail, fx.clock.now)
	f, err := newTeamFriend(fx.team)
	if err != nil {
		fx.t.Fatal(err)
	}
	f.log.SetOutput(testWriter{fx.t})
	f.c.Token, f.st.Session = "tok", "tok"
	f.heartbeatPath = ""
	fx.f = f
}

type testWriter struct{ t *testing.T }

func (w testWriter) Write(b []byte) (int, error) {
	w.t.Log(strings.TrimSpace(string(b)))
	return len(b), nil
}

// dm opens the DM with p the way the bot does.
func (fx *teamFixture) dm(p *testPerson) proto.ID {
	if err := fx.team.openDM(fx.ctx, fx.f, fx.f.netClient(), p.id, true); err != nil {
		fx.t.Fatal(err)
	}
	return proto.DMConversationID(fx.f.st.AccountID, p.id)
}

// in builds an incoming envelope from p in the DM.
func (fx *teamFixture) in(p *testPerson, raw string) *Incoming {
	b, err := proto.ParseBody([]byte(raw))
	if err != nil {
		fx.t.Fatalf("body %s: %v", raw, err)
	}
	h := &proto.Header{Class: proto.ClassMessage, ConversationID: fx.dm(p), SenderAccount: p.id, SenderDevice: p.dev,
		ClientID: proto.NewV7(time.Now())}
	return &Incoming{Header: h, Body: b, Raw: []byte(raw), Row: api.Row{At: fx.clock.now().UnixMilli()}, commit: func() {}}
}

func (fx *teamFixture) deliver(p *testPerson, raw string) error {
	return fx.team.onEnvelope(fx.ctx, fx.f, fx.in(p, raw))
}

func reportBody(id, subject, words string, contact bool) string {
	return fmt.Sprintf(`{"t":"team_report","v":1,"id":%q,"subject":%q,"words":%q,"version":"1.0","build":2612091530,"ios":"27.2","device":"phone-large","lang":"en","contact":%v}`,
		id, subject, words, contact)
}

func (fx *teamFixture) count(q string, args ...any) int64 { return fx.team.count(q, args...) }

// envelope seals body from p to the bot in their DM as a real queue row.
func (fx *teamFixture) envelope(p *testPerson, raw string, q int64) api.Row {
	dm := fx.dm(p)
	head := fx.f.conv(dm).Head()
	now := uint64(time.Now().UnixMilli())
	pk, err := fx.cfg.Keys.prekey(now / proto.PrekeyWindow)
	if err != nil {
		fx.t.Fatal(err)
	}
	pub := pk.PublicKey().Bytes()
	pid := proto.PrekeyID(pub)
	client := proto.NewV7(time.Now())
	h := &proto.Header{Class: proto.ClassMessage, Notify: proto.NotifyNone, ConversationID: dm, MembershipVersion: head.Version,
		MembershipHash: head.Hash, SenderAccount: p.id, SenderDevice: p.dev, RecipientAccount: fx.f.st.AccountID,
		RecipientDevice: fx.f.st.DeviceID, PrekeyID: pid, ClientID: client, SenderTS: proto.V7Millis(client)}
	enc, ct, err := proto.Seal(h, []byte(raw), p.devKey, pub)
	if err != nil {
		fx.t.Fatal(err)
	}
	seq := fx.f.conv(dm).Seqs[0] + q
	return api.Row{Kind: "envelope", Q: q, Seq: seq, At: fx.clock.now().UnixMilli(), ConversationID: dm, SenderAccount: p.id,
		SenderDevice: p.dev, ClientID: client, Class: "message", Notify: "none", PrekeyID: pid[:], Enc: enc, CT: ct}
}
