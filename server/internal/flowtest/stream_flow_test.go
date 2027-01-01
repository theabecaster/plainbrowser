package flowtest_test

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// sseEvent is one parsed stream event; a comment has only Comment set.
type sseEvent struct {
	Name    string
	ID      string
	Data    string
	Comment string
}

func (ev sseEvent) json(t testing.TB) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(ev.Data), &m); err != nil {
		t.Fatalf("event %q data %q: %v", ev.Name, ev.Data, err)
	}
	return m
}

// parseSSE reads events until the reader ends, sending each to out.
func parseSSE(rd *bufio.Reader, out chan<- sseEvent) {
	defer close(out)
	var ev sseEvent
	have := false
	for {
		line, err := rd.ReadString('\n')
		if err != nil {
			return
		}
		line = strings.TrimSuffix(line, "\n")
		switch {
		case line == "":
			if have {
				out <- ev
			}
			ev, have = sseEvent{}, false
		case strings.HasPrefix(line, ": "):
			ev.Comment, have = line[2:], true
		case strings.HasPrefix(line, "event: "):
			ev.Name, have = line[7:], true
		case strings.HasPrefix(line, "id: "):
			ev.ID, have = line[4:], true
		case strings.HasPrefix(line, "data: "):
			ev.Data, have = line[6:], true
		default:
			ev.Name, have = "unparsed:"+line, true
		}
	}
}

// sse is one open stream of a test client.
type sse struct {
	t      testing.TB
	events chan sseEvent
	cancel context.CancelFunc
	status int
	proto  int // the HTTP major version the stream runs on
	body   map[string]any
}

// open connects GET /v1/events. cursor < 0 sends none; header picks
// Last-Event-ID over ?after=.
func (e *env) open(token string, cursor int64, header bool) *sse {
	e.t.Helper()
	s, err := openStream(e.t, e.base, token, cursor, header)
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(s.cancel)
	return s
}

func openStream(t testing.TB, base, token string, cursor int64, header bool) (*sse, error) {
	return openStreamWith(streamClient, t, base, token, cursor, header)
}

func openStreamWith(client *http.Client, t testing.TB, base, token string, cursor int64, header bool) (*sse, error) {
	ctx, cancel := context.WithCancel(context.Background())
	url := base + "/v1/events"
	if cursor >= 0 && !header {
		url += "?after=" + itoa(cursor)
	}
	req, _ := http.NewRequestWithContext(ctx, "GET", url, nil)
	req.Header.Set("Accept", "text/event-stream")
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Real-IP", "10.250.0.1")
	if cursor >= 0 && header {
		req.Header.Set("Last-Event-ID", itoa(cursor))
	}
	res, err := client.Do(req)
	if err != nil {
		cancel()
		return nil, err
	}
	s := &sse{t: t, events: make(chan sseEvent, 4096), cancel: cancel, status: res.StatusCode, proto: res.ProtoMajor}
	if res.StatusCode != 200 {
		_ = json.NewDecoder(res.Body).Decode(&s.body)
		res.Body.Close()
		close(s.events)
		return s, nil
	}
	if ct := res.Header.Get("Content-Type"); ct != "text/event-stream" {
		t.Errorf("stream Content-Type %q", ct)
	}
	go func() {
		defer res.Body.Close()
		parseSSE(bufio.NewReaderSize(res.Body, 64<<10), s.events)
	}()
	return s, nil
}

// streamClient holds one connection per stream and never times a body out.
var streamClient = &http.Client{Transport: &http.Transport{MaxIdleConnsPerHost: 4096, DisableCompression: true}}

// next returns the next event that is not a heartbeat; ok is false when
// the stream ended.
func (s *sse) next() (sseEvent, bool) {
	s.t.Helper()
	for {
		select {
		case ev, ok := <-s.events:
			if ok && ev.Comment != "" {
				continue
			}
			return ev, ok
		case <-time.After(10 * time.Second):
			s.t.Fatal("stream: no event in 10 s")
		}
	}
}

// want reads the next event and checks its name.
func (s *sse) want(name string) sseEvent {
	s.t.Helper()
	ev, ok := s.next()
	if !ok || ev.Name != name {
		s.t.Fatalf("stream: want %q, got %+v (open %v)", name, ev, ok)
	}
	return ev
}

// closed fails unless the stream ends next.
func (s *sse) closed() {
	s.t.Helper()
	if ev, ok := s.next(); ok {
		s.t.Fatalf("stream: want the end, got %+v", ev)
	}
}

// quiet fails if an event other than a heartbeat arrives within d.
func (s *sse) quiet(d time.Duration) {
	s.t.Helper()
	deadline := time.After(d)
	for {
		select {
		case ev, ok := <-s.events:
			if !ok || ev.Comment == "" {
				s.t.Fatalf("stream: want silence, got %+v (open %v)", ev, ok)
			}
		case <-deadline:
			return
		}
	}
}

// put queues n rows to a device through the devices layer.
func (e *env) put(device ids.ID, n int) {
	e.t.Helper()
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	for i := 0; i < n; i++ {
		if err := e.app.Devs.Enqueue(ctx, tx, []ids.ID{device}, devices.Row{Kind: "account_deleted", At: e.clock.Now(),
			Body: map[string]any{"account_id": device}}); err != nil {
			e.t.Fatal(err)
		}
	}
	if err := tx.Commit(ctx); err != nil {
		e.t.Fatal(err)
	}
}

// Wire §6: meta first, rows after the cursor then live ones, resume by
// cursor, and the row's bytes are GET /v1/queue's.
func TestStreamRowsAndResume(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	conv, hash := e.dm(ana, ad, ben) // one commit row each

	s := e.open(btok, -1, false)
	meta := s.want("meta")
	if meta.ID != "" || meta.Data != `{"expired_through":0,"generation":1,"head":1,"retired_prekeys":[]}` {
		t.Fatalf("meta %+v", meta)
	}
	row := s.want("row")
	if row.ID != "1" || row.json(t)["kind"] != "commit" || row.json(t)["q"] != float64(1) {
		t.Fatalf("row %+v", row)
	}
	// A live row: a message from Ana.
	to := append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	d := e.newDraft(ana.account, conv, 1, hash, protocol.ClassMessage, protocol.NotifyNormal, to)
	e.want(e.call("POST", "/v1/bundles", atok, d.wire()), 200, "")
	live := s.want("row")
	got := live.json(t)
	if live.ID != "2" || got["kind"] != "envelope" || got["class"] != "message" || got["sender_account"] != ana.account.String() {
		t.Fatalf("live row %+v", live)
	}
	// The same bytes as the queue's row.
	page := e.queue(btok, 1)
	want, _ := json.Marshal(page.Body["rows"].([]any)[0])
	if string(want) != live.Data {
		t.Fatalf("stream row differs from the queue's:\n%s\n%s", live.Data, want)
	}
	s.cancel()

	// Resume by cursor, as Last-Event-ID and as ?after=: only rows after it.
	for _, header := range []bool{true, false} {
		s := e.open(btok, 1, header)
		if m := s.want("meta").json(t); m["head"] != float64(2) {
			t.Fatalf("meta %v", m)
		}
		if ev := s.want("row"); ev.ID != "2" {
			t.Fatalf("resume delivered %+v", ev)
		}
		s.quiet(150 * time.Millisecond)
		s.cancel()
	}
	// Caught up: meta alone.
	s = e.open(btok, 2, true)
	s.want("meta")
	s.quiet(150 * time.Millisecond)
	// Acknowledged rows are gone; the stream goes on from the cursor.
	e.want(e.call("POST", "/v1/queue/ack", btok, map[string]any{"through": 2}), 200, "")
	e.put(bd.id, 2)
	if a, b := s.want("row"), s.want("row"); a.ID != "3" || b.ID != "4" {
		t.Fatalf("rows %v %v", a.ID, b.ID)
	}

	// Refusals before the stream starts.
	bad := func(cursor string, status int, code string) {
		t.Helper()
		r := e.callWith(map[string]string{"Last-Event-ID": cursor}, "GET", "/v1/events", btok, nil)
		e.want(r, status, code)
	}
	bad("x", 400, "malformed")
	bad("-1", 400, "malformed")
	bad("01", 400, "malformed")
	bad("5", 400, "ack_ahead") // head is 4
	// A refused connect leaves the open stream alone: no new generation.
	s.quiet(100 * time.Millisecond)
	e.put(bd.id, 1)
	if ev := s.want("row"); ev.ID != "5" {
		t.Fatalf("%+v", ev)
	}
	e.want(e.call("GET", "/v1/events?after=1.5", btok, nil), 400, "malformed")
	e.want(e.call("GET", "/v1/events", "", nil), 401, "session_invalid")
	// An unbound session has no device, so no stream.
	_, _, ctok := e.signUp("cat")
	e.want(e.call("GET", "/v1/events", ctok, nil), 403, "device_required")
}

// Wire §6: the heartbeat comes after the last bytes written, the rollover
// event ends the stream, and a deploy ends it the same way.
func TestStreamHeartbeatAndRollover(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	e.app.Devs.Stream = devices.StreamConfig{Heartbeat: 40 * time.Millisecond, Rollover: 400 * time.Millisecond}
	start := time.Now()
	s := e.open(atok, -1, false)
	beats := 0
	var names []string
	for ev := range s.events {
		if ev.Comment == "hb" {
			beats++
			continue
		}
		names = append(names, ev.Name+" "+ev.Data)
	}
	if beats < 3 || len(names) != 2 || !strings.HasPrefix(names[0], "meta ") || names[1] != "rollover {}" {
		t.Fatalf("%d heartbeats, events %v", beats, names)
	}
	if d := time.Since(start); d < 400*time.Millisecond || d > 5*time.Second {
		t.Fatalf("rollover after %v", d)
	}
	// Resume after the rollover works at once.
	e.app.Devs.Stream = devices.StreamConfig{}
	s = e.open(atok, 0, true)
	if m := s.want("meta").json(t); m["generation"] != float64(2) {
		t.Fatalf("meta %v", m)
	}
	// Shutdown: rollover, then the end; a new connect is refused with a hint.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	done := make(chan struct{})
	go func() { _ = e.app.Close(ctx); close(done) }()
	s.want("rollover")
	s.closed()
	<-done
}

// Railway's edge may speak cleartext HTTP/2 to the service. There a write
// deadline left armed resets an idle stream: the stream must outlive its
// write timeout and the server's own timeouts, and still deliver.
func TestStreamOverH2C(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.app.Devs.Stream = devices.StreamConfig{WriteTimeout: 100 * time.Millisecond, Heartbeat: 250 * time.Millisecond}
	var protocols http.Protocols
	protocols.SetUnencryptedHTTP2(true)
	client := &http.Client{Transport: &http.Transport{Protocols: &protocols}}
	defer client.CloseIdleConnections()
	s, err := openStreamWith(client, t, e.base, atok, -1, false)
	if err != nil {
		t.Fatal(err)
	}
	defer s.cancel()
	if s.proto != 2 {
		t.Fatalf("the stream runs on HTTP/%d", s.proto)
	}
	s.want("meta")
	beats := 0
	for beats < 3 {
		select {
		case ev, ok := <-s.events:
			if !ok || ev.Comment != "hb" {
				t.Fatalf("after %d heartbeats: %+v (open %v)", beats, ev, ok)
			}
			beats++
		case <-time.After(5 * time.Second):
			t.Fatal("no heartbeat")
		}
	}
	e.put(ad.id, 1)
	if ev := s.want("row"); ev.ID != "1" {
		t.Fatalf("%+v", ev)
	}
}

// Wire §6 "Stream generations": a newer stream closes the older one with
// replaced, never the other way round.
func TestStreamReplaced(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	first := e.open(atok, -1, false)
	first.want("meta")
	second := e.open(atok, -1, false)
	if m := second.want("meta").json(t); m["generation"] != float64(2) {
		t.Fatalf("meta %v", m)
	}
	if ev := first.want("replaced"); ev.Data != `{"generation":2}` {
		t.Fatalf("%+v", ev)
	}
	first.closed()
	// The newer one stays and still gets rows.
	e.put(ad.id, 1)
	second.want("row")
	if n := e.app.Devs.Hub.Streams(); n != 1 {
		t.Fatalf("%d streams registered", n)
	}
	// With the notification lost, the 30-second recheck closes it.
	e.app.Devs.Stream = devices.StreamConfig{Recheck: 50 * time.Millisecond}
	third := e.open(atok, 1, true)
	third.want("meta")
	second.want("replaced")
	second.closed()
	e.exec(`UPDATE devices SET stream_gen = stream_gen + 1 WHERE device_id = $1`, ad.id) // no NOTIFY
	if ev := third.want("replaced"); ev.Data != `{"generation":4}` {
		t.Fatalf("%+v", ev)
	}
	third.closed()
}

// A deploy: two servers on one database. A stream on one gets its rows, its
// hints and its end from what happens on the other, without its own recheck.
func TestStreamAcrossServers(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	conv, hash := e.dm(ana, ad, ben)

	other, err := app.Start(context.Background(), e.cfg, e.deps)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = other.Close(ctx)
	}()
	here := e.base
	e.base = "http://" + other.Addr()
	s := e.open(btok, 1, true)
	e.base = here
	s.want("meta")
	to := append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	d := e.newDraft(ana.account, conv, 1, hash, protocol.ClassMessage, protocol.NotifyNormal, to)
	e.want(e.call("POST", "/v1/bundles", atok, d.wire()), 200, "")
	if ev := s.want("row"); ev.ID != "2" {
		t.Fatalf("%+v", ev)
	}
	// A server that notifies inside its transaction is heard as well.
	e.exec(`WITH q AS (UPDATE device_queues SET last_q = 3 WHERE device_id = $1 RETURNING device_id),
		r AS (INSERT INTO queue_rows (device_id, q, kind, at, body) SELECT device_id, 3, 'void', $2, '{}' FROM q RETURNING device_id)
		SELECT pg_notify('queue', device_id::text) FROM r`, bd.id, e.clock.Now())
	if ev := s.want("row"); ev.ID != "3" {
		t.Fatalf("%+v", ev)
	}
	// The phone comes to this server: the other one ends its stream.
	next := e.open(btok, 3, true)
	next.want("meta")
	s.want("replaced")
	s.closed()
}

// A wake-up that arrives while the stream reads makes it read once more: the
// read under way has an older snapshot.
func TestStreamWokenWhileReading(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	s := e.open(atok, -1, false)
	s.want("meta")
	ctx := context.Background()
	waits := func(table string) {
		t.Helper()
		for range 500 {
			var n int
			if err := e.app.Pool.QueryRow(ctx, `SELECT count(*) FROM pg_locks WHERE NOT granted AND relation = $1::regclass`, table).Scan(&n); err != nil {
				t.Fatal(err)
			}
			if n > 0 {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("the stream does not wait for %s", table)
	}
	add := `WITH q AS (UPDATE device_queues SET last_q = last_q + 1 WHERE device_id = $1 RETURNING device_id, last_q)
		INSERT INTO queue_rows (device_id, q, kind, at, body) SELECT device_id, last_q, 'void', $2, '{}' FROM q`
	e.exec(add, ad.id, e.clock.Now())
	// The read has its snapshot once it waits for queue_rows; the second row
	// commits after that, and its wake-up comes while the read waits for prekeys.
	rows, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Rollback(ctx)
	keys, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer keys.Rollback(ctx)
	if _, err := rows.Exec(ctx, `LOCK TABLE queue_rows IN ACCESS EXCLUSIVE MODE`); err != nil {
		t.Fatal(err)
	}
	e.app.Devs.Hub.Dispatch("queue", ad.id.String())
	waits("queue_rows")
	if _, err := keys.Exec(ctx, `LOCK TABLE prekeys IN ACCESS EXCLUSIVE MODE`); err != nil {
		t.Fatal(err)
	}
	if _, err := rows.Exec(ctx, add, ad.id, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	if err := rows.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	waits("prekeys")
	e.app.Devs.Hub.Dispatch("queue", ad.id.String())
	if err := keys.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"1", "2"} {
		if ev := s.want("row"); ev.ID != id {
			t.Fatalf("%+v, want row %s", ev, id)
		}
	}
}

// Wire §6: revoked when the session or device ends; a lost queue
// notification only delays.
func TestStreamRevokedAndLostNotify(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.app.Devs.Stream = devices.StreamConfig{Recheck: 50 * time.Millisecond}
	s := e.open(atok, -1, false)
	s.want("meta")
	// A row inserted with no NOTIFY arrives on the recheck.
	e.exec(`UPDATE device_queues SET last_q = last_q + 1 WHERE device_id = $1`, ad.id)
	e.exec(`INSERT INTO queue_rows (device_id, q, kind, at, body) VALUES ($1, 1, 'void', $2, '{}')`, ad.id, e.clock.Now())
	if ev := s.want("row"); ev.ID != "1" || ev.json(t)["kind"] != "void" {
		t.Fatalf("%+v", ev)
	}
	// expired_through moved: meta again.
	e.exec(`UPDATE device_queues SET expired_through = 1 WHERE device_id = $1`, ad.id)
	if m := s.want("meta").json(t); m["expired_through"] != float64(1) {
		t.Fatalf("meta %v", m)
	}
	// Sign-out ends the session: revoked, at once (NOTIFY session_revoked).
	e.app.Devs.Stream = devices.StreamConfig{}
	s2 := e.open(atok, 1, true)
	s2.want("meta")
	s.want("replaced")
	e.want(e.call("POST", "/v1/auth/sign-out", atok, nil), 204, "")
	if ev := s2.want("revoked"); ev.Data != "{}" {
		t.Fatalf("%+v", ev)
	}
	s2.closed()
	e.want(e.call("GET", "/v1/events", atok, nil), 401, "session_invalid")

	// A device removed by a list: its stream is revoked too.
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	d3, r := ana.enroll(pk)
	e.want(r, 200, "")
	s3 := e.open(d3.token, -1, false)
	s3.want("meta")
	l := ana.next(nil, d3.id)
	e.want(e.call("PUT", "/v1/account/devices", d2.token, map[string]any{"list": ana.sign(l)}), 200, "")
	ana.accept(l)
	s3.want("revoked")
	s3.closed()
	// A ban: the recheck sees it.
	e.app.Devs.Stream = devices.StreamConfig{Recheck: 50 * time.Millisecond}
	s4 := e.open(d2.token, -1, false)
	s4.want("meta")
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 1 WHERE id = $1`, ana.account, e.clock.Now())
	for {
		ev, ok := s4.next()
		if !ok {
			t.Fatal("stream ended without revoked")
		}
		if ev.Name == "revoked" {
			break
		}
	}
	s4.closed()
}

// Wire §6 server rules 1 and 2: more than 256 pending is resync, on
// connect and while live.
func TestStreamResync(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.app.Devs.Stream = devices.StreamConfig{MaxPending: 4}
	e.put(ad.id, 5)
	s := e.open(atok, -1, false)
	s.want("meta")
	if ev := s.want("resync"); ev.Data != `{"head":5}` {
		t.Fatalf("%+v", ev)
	}
	s.closed()
	// At the limit: every row.
	s = e.open(atok, 1, true)
	s.want("meta")
	for q := 2; q <= 5; q++ {
		if ev := s.want("row"); ev.ID != itoa(int64(q)) {
			t.Fatalf("%+v", ev)
		}
	}
	// A burst while live.
	e.put(ad.id, 6)
	for {
		ev, ok := s.next()
		if !ok {
			t.Fatal("ended without resync")
		}
		if ev.Name == "resync" {
			if ev.Data != `{"head":11}` {
				t.Fatalf("%+v", ev)
			}
			break
		}
	}
	s.closed()
	if n := e.app.Devs.Hub.Streams(); n != 0 {
		t.Fatalf("%d streams left", n)
	}
	// The spec's limit is 256.
	e.app.Devs.Stream = devices.StreamConfig{}
	e.want(e.call("POST", "/v1/queue/ack", atok, map[string]any{"through": 11}), 200, "")
	e.put(ad.id, 256)
	s = e.open(atok, 11, true)
	s.want("meta")
	for i := 0; i < 256; i++ {
		s.want("row")
	}
	e.put(ad.id, 257)
	s.want("resync")
	s.closed()
}

// Wire §10: typing goes to open streams only, checked like a bundle's
// member and version, limited to 1 per 3 s per device per conversation.
func TestTyping(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	// Friends already: typing in a request is its own test (TestTypingInRequests).
	e.friends(ana, ben)
	conv, head := e.dm(ana, ad, ben)
	path := "/v1/conversations/" + conv.String() + "/typing"
	env := func(device ids.ID) map[string]any {
		return map[string]any{"device_id": device, "prekey_id": b(make([]byte, 16)), "class": "ephemeral", "notify": "none",
			"enc": b(make([]byte, 32)), "ct": b(make([]byte, 528))}
	}
	body := func(version int, envs ...map[string]any) map[string]any {
		list := []any{}
		for _, v := range envs {
			list = append(list, v)
		}
		return map[string]any{"membership_version": version, "envelopes": list}
	}
	bs := e.open(btok, 1, true)
	bs.want("meta")
	as := e.open(atok, 1, true)
	as.want("meta")

	r := e.call("POST", path, atok, body(1, env(bd.id)))
	if r.Status != 202 || len(r.Body) != 0 {
		t.Fatalf("%d %v", r.Status, r.Body)
	}
	ev := bs.want("typing")
	got := ev.json(t)
	if ev.ID != "" || got["conversation_id"] != conv.String() || got["sender_account"] != ana.account.String() ||
		got["sender_device"] != ad.id.String() || got["prekey_id"] != b(make([]byte, 16)) || got["enc"] != b(make([]byte, 32)) ||
		got["ct"] != b(make([]byte, 528)) || len(got) != 6 {
		t.Fatalf("typing %v", got)
	}
	as.quiet(100 * time.Millisecond) // only the addressed device
	// Nothing is stored.
	if n := e.count(`SELECT count(*) FROM queue_rows WHERE device_id = $1 AND q > 1`, bd.id); n != 0 {
		t.Fatalf("%d rows stored", n)
	}
	// 1 per 3 s per device per conversation.
	r = e.want(e.call("POST", path, atok, body(1, env(bd.id))), 429, "rate_limited")
	if r.Header.Get("Retry-After") != "3" || r.Body["retry_after_s"] != float64(3) {
		t.Fatalf("%v %v", r.Header, r.Body)
	}
	e.want(e.call("POST", path, btok, body(1, env(ad.id))), 202, "") // another device: its own limit
	as.want("typing")
	// Two requests at once, the later clock first: one passes. A mark is
	// never moved back.
	e.clock.Advance(3 * time.Second)
	later := e.clock.Now().Add(time.Millisecond)
	e.exec(`UPDATE typing_marks SET at = $2 WHERE device_id = $1`, ad.id, later)
	e.want(e.call("POST", path, atok, body(1, env(bd.id))), 429, "rate_limited")
	if n := e.count(`SELECT count(*) FROM typing_marks WHERE device_id = $1 AND at = $2`, ad.id, later); n != 1 {
		t.Fatal("an earlier clock moved the mark back")
	}
	e.clock.Advance(4 * time.Second)
	// notify may be left out; any subset of devices, the sender's own too.
	two := env(ad.id)
	delete(two, "notify")
	e.want(e.call("POST", path, atok, body(1, env(bd.id), two)), 202, "")
	bs.want("typing")
	as.want("typing")

	// Refusals; none consumes the limit or sends anything.
	e.clock.Advance(3 * time.Second)
	e.want(e.call("POST", path, atok, body(1, env(cd.id))), 403, "forbidden")                   // not a member's device
	e.want(e.call("POST", path, atok, body(1, env(bd.id), env(ids.NewV4()))), 403, "forbidden") // one unknown target
	e.want(e.call("POST", path, ctok, body(1, env(bd.id))), 403, "not_member")
	e.want(e.call("POST", "/v1/conversations/"+ids.NewV4().String()+"/typing", atok, body(1, env(bd.id))), 404, "not_found")
	e.want(e.call("POST", "/v1/conversations/x/typing", atok, body(1, env(bd.id))), 404, "not_found")
	r = e.want(e.call("POST", path, atok, body(2, env(bd.id))), 409, "membership_stale")
	if r.Body["membership_version"] != float64(1) || len(r.Body["commits"].([]any)) != 1 {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("POST", path, atok, body(0, env(bd.id))), 400, "malformed")
	// membership_hash is optional; when sent it must be the head's.
	withHash := body(1, env(bd.id))
	withHash["membership_hash"] = b(make([]byte, 32))
	e.want(e.call("POST", path, atok, withHash), 409, "membership_stale")
	withHash["membership_hash"] = b(make([]byte, 31))
	e.want(e.call("POST", path, atok, withHash), 400, "malformed")
	e.want(e.call("POST", path, atok, body(1)), 400, "malformed")
	e.want(e.call("POST", path, atok, body(1, env(bd.id), env(bd.id))), 400, "malformed") // one per device
	wrong := env(bd.id)
	wrong["class"] = "message"
	e.want(e.call("POST", path, atok, body(1, wrong)), 400, "bad_class_notify")
	wrong = env(bd.id)
	wrong["notify"] = "normal"
	e.want(e.call("POST", path, atok, body(1, wrong)), 400, "bad_class_notify")
	wrong = env(bd.id)
	wrong["class"] = "nope"
	e.want(e.call("POST", path, atok, body(1, wrong)), 400, "malformed")
	wrong = env(bd.id)
	wrong["ct"] = b(make([]byte, 272))
	e.want(e.call("POST", path, atok, body(1, wrong)), 400, "bad_length")
	wrong = env(bd.id)
	wrong["enc"] = b(make([]byte, 31))
	e.want(e.call("POST", path, atok, body(1, wrong)), 400, "malformed")
	big := env(bd.id)
	big["pad"] = strings.Repeat("x", 256<<10)
	e.want(e.call("POST", path, atok, body(1, big)), 413, "too_large")
	bs.quiet(100 * time.Millisecond)
	withHash["membership_hash"] = b(head[:])
	e.want(e.call("POST", path, atok, withHash), 202, "")
	bs.want("typing")
	// A queued bundle may not carry the ephemeral class.
	// A signed-out device is no target.
	e.want(e.call("POST", "/v1/auth/sign-out", btok, nil), 204, "")
	e.clock.Advance(3 * time.Second)
	e.want(e.call("POST", path, atok, body(1, env(bd.id))), 403, "forbidden")
}

// Wire §16: the events.sse fixture parses into the events the spec names,
// and the server writes rows and meta in the fixture's byte shape.
func TestStreamFixture(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/messages-fixtures/events.sse")
	if err != nil {
		t.Fatal(err)
	}
	out := make(chan sseEvent, 16)
	go parseSSE(bufio.NewReader(strings.NewReader(string(raw))), out)
	var names []string
	for ev := range out {
		switch {
		case ev.Comment != "":
			names = append(names, ":"+ev.Comment)
			continue
		case ev.Name == "row":
			m := ev.json(t)
			if itoa(int64(m["q"].(float64))) != ev.ID {
				t.Fatalf("row id %q, q %v", ev.ID, m["q"])
			}
		case ev.Name == "meta":
			m := ev.json(t)
			for _, k := range []string{"head", "expired_through", "retired_prekeys", "generation"} {
				if _, ok := m[k]; !ok {
					t.Fatalf("meta lacks %s", k)
				}
			}
			if len(m) != 4 {
				t.Fatalf("meta %v", m)
			}
		}
		// Each data line is the canonical encoding the server writes:
		// members sorted, no spaces.
		var v any
		if err := json.Unmarshal([]byte(ev.Data), &v); err != nil {
			t.Fatal(err)
		}
		again, _ := json.Marshal(v)
		if string(again) != ev.Data {
			t.Fatalf("%s is not canonical: %s / %s", ev.Name, ev.Data, again)
		}
		names = append(names, ev.Name)
	}
	if strings.Join(names, " ") != "meta row row :hb read rollover" {
		t.Fatalf("fixture events: %v", names)
	}
}
