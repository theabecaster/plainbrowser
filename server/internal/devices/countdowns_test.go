package devices_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/countdowns"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

var (
	cdEnc = base64.RawURLEncoding
	cdT0  = time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
)

const cdDay = 24 * time.Hour

type cdLogBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *cdLogBuf) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *cdLogBuf) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

type cdEnv struct {
	t      *testing.T
	app    *app.App
	clock  *clock.Fake
	bucket *bucket.Memory
	push   *apnstest.Fake
	mail   *mail.Recorder
	logs   *cdLogBuf
	base   string
	mu     sync.Mutex
	addrN  int
}

func newCDEnv(t *testing.T) *cdEnv {
	t.Helper()
	e := &cdEnv{t: t, clock: clock.NewFake(cdT0), mail: &mail.Recorder{}, logs: &cdLogBuf{}}
	e.bucket = bucket.NewMemory(e.clock.Now)
	e.push = apnstest.New(e.clock.Now)
	cfg := config.Config{
		Env: "prod", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 16,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		TrustProxyHeader: true, LogLevel: "info", ShutdownGrace: 5 * time.Second,
		WebHost: "plainbrowser.com", APIHost: "api.plainbrowser.com", BlockedWords: wordlist.Default(),
	}
	cfg.APNs.Topic = "com.plainbrowser.app"
	deps := app.Deps{
		Log:        slog.New(slog.NewJSONHandler(e.logs, nil)),
		Clock:      e.clock,
		Bucket:     e.bucket,
		ManualJobs: true,
		Push:       e.push,
		Mail:       e.mail,
	}
	a, err := app.Start(context.Background(), cfg, deps)
	if err != nil {
		t.Fatal(err)
	}
	e.app, e.base = a, "http://"+a.Addr()
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = e.app.Close(ctx)
	})
	return e
}

type cdUser struct {
	id        ids.ID
	handle    string
	token     string
	device    ids.ID
	prekey    ids.ID
	pushToken string
}

func (e *cdEnv) user(handle string) *cdUser {
	e.t.Helper()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	hash := sha256.Sum256(raw)
	dev := ids.NewV4()
	u := &cdUser{
		id:        ids.NewV4(),
		handle:    handle,
		token:     cdEnc.EncodeToString(raw),
		device:    dev,
		prekey:    ids.NewV4(),
		pushToken: fmt.Sprintf("%064x", dev[:]),
	}
	now := e.clock.Now()
	secret := bytes.Repeat([]byte{7}, 32)
	e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, $2, 'active', $3, $4)`,
		u.id, now.Add(-30*cdDay), handle, u.id[:])
	e.exec(`UPDATE account_counter SET n = n + 1`)
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, ids.NewV4(), hash[:], u.id, u.device, now, now.Add(3650*cdDay))
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, push_token, push_environment, push_secret)
		VALUES ($1, $2, '\x01', 1, $3, 'production', $4)`, u.device, u.id, u.pushToken, secret)
	e.exec(`INSERT INTO device_queues (device_id, account_id) VALUES ($1, $2)`, u.device, u.id)
	e.exec(`INSERT INTO prekeys (device_id, prekey_id, account_id, pk, sig, not_before, not_after)
		VALUES ($1, $2, $3, '\x01', '\x01', $4, $5)`,
		u.device, u.prekey[:], u.id, now.Add(-time.Hour).UnixMilli(), now.Add(24*time.Hour).UnixMilli())
	return u
}

func (e *cdEnv) addDevice(u *cdUser) *cdUser {
	e.t.Helper()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	hash := sha256.Sum256(raw)
	dev := ids.NewV4()
	d := &cdUser{
		id:        u.id,
		handle:    u.handle,
		token:     cdEnc.EncodeToString(raw),
		device:    dev,
		prekey:    ids.NewV4(),
		pushToken: fmt.Sprintf("%064x", dev[:]),
	}
	now := e.clock.Now()
	secret := bytes.Repeat([]byte{8}, 32)
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, ids.NewV4(), hash[:], d.id, d.device, now, now.Add(3650*cdDay))
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, push_token, push_environment, push_secret)
		VALUES ($1, $2, '\x01', 1, $3, 'production', $4)`, d.device, d.id, d.pushToken, secret)
	e.exec(`INSERT INTO device_queues (device_id, account_id) VALUES ($1, $2)`, d.device, d.id)
	e.exec(`INSERT INTO prekeys (device_id, prekey_id, account_id, pk, sig, not_before, not_after)
		VALUES ($1, $2, $3, '\x01', '\x01', $4, $5)`,
		d.device, d.prekey[:], d.id, now.Add(-time.Hour).UnixMilli(), now.Add(24*time.Hour).UnixMilli())
	return d
}

type cdResp struct {
	Status int
	Body   map[string]any
	Raw    string
}

func (e *cdEnv) call(method, path, token string, body any) cdResp {
	e.t.Helper()
	e.mu.Lock()
	e.addrN++
	n := e.addrN
	e.mu.Unlock()
	var rd io.Reader
	if body != nil {
		b, ok := body.([]byte)
		if !ok {
			var err error
			if b, err = json.Marshal(body); err != nil {
				e.t.Fatal(err)
			}
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, e.base+path, rd)
	if err != nil {
		e.t.Fatal(err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("X-Real-IP", fmt.Sprintf("10.%d.%d.%d", n>>16&255, n>>8&255, n&255))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	out := cdResp{Status: res.StatusCode, Raw: string(raw)}
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &out.Body); err != nil {
			e.t.Fatalf("%s %s: body is not JSON: %s", method, path, raw)
		}
	}
	return out
}

func (e *cdEnv) exec(sql string, args ...any) {
	e.t.Helper()
	if _, err := e.app.Pool.Exec(context.Background(), sql, args...); err != nil {
		e.t.Fatal(err)
	}
}

func (e *cdEnv) str(sql string, args ...any) string {
	e.t.Helper()
	var s *string
	if err := e.app.Pool.QueryRow(context.Background(), sql, args...).Scan(&s); err != nil {
		e.t.Fatal(err)
	}
	if s == nil {
		return "<null>"
	}
	return *s
}

func (e *cdEnv) count(sql string, args ...any) int {
	e.t.Helper()
	var n int
	if err := e.app.Pool.QueryRow(context.Background(), sql, args...).Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func (e *cdEnv) activityState(device ids.ID) (tok, tag string) {
	e.t.Helper()
	var t, a *string
	if err := e.app.Pool.QueryRow(context.Background(),
		`SELECT activity_token, activity_tag FROM devices WHERE device_id = $1`, device).Scan(&t, &a); err != nil {
		e.t.Fatal(err)
	}
	tok, tag = "<null>", "<null>"
	if t != nil {
		tok = *t
	}
	if a != nil {
		tag = *a
	}
	return tok, tag
}

func (e *cdEnv) putPush(u *cdUser, env string, extra map[string]any) cdResp {
	e.t.Helper()
	body := map[string]any{
		"token":       u.pushToken,
		"environment": env,
		"push_secret": cdEnc.EncodeToString(bytes.Repeat([]byte{7}, 32)),
		"filtering":   false,
	}
	for k, v := range extra {
		body[k] = v
	}
	return e.call("PUT", "/v1/devices/me/push", u.token, body)
}

func (e *cdEnv) createGroup(members ...*cdUser) (ids.ID, [32]byte) {
	e.t.Helper()
	conv := ids.NewV4()
	var memHash [32]byte
	copy(memHash[:], conv[:])
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
		VALUES ($1, 'group', 1, $2, 1, $3)`, conv, memHash[:], e.clock.Now())
	for _, m := range members {
		e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role, state)
			VALUES ($1, $2, 'member', 'accepted')`, conv, m.id)
	}
	return conv, memHash
}

// sendCountdownBundle posts a valid countdown message bundle addressed to
// sender and recipients and returns the countdown key and HTTP response.
func (e *cdEnv) sendCountdownBundle(conv ids.ID, memHash [32]byte, sender *cdUser, recipients []*cdUser, durationS int) (string, cdResp) {
	e.t.Helper()
	clientID := ids.NewV7(e.clock.Now())
	var encKey [32]byte
	encKey[0] = 9
	ct := make([]byte, 272)
	envs := make([]protocol.Envelope, 0, 1+len(recipients))
	envs = append(envs, protocol.Envelope{
		Device: sender.device, Prekey: sender.prekey,
		Class: protocol.ClassSelf, Notify: protocol.NotifyNone, Enc: encKey, CT: ct,
	})
	for _, r := range recipients {
		envs = append(envs, protocol.Envelope{
			Device: r.device, Prekey: r.prekey,
			Class: protocol.ClassMessage, Notify: protocol.NotifyNormal, Enc: encKey, CT: ct,
		})
	}
	pb := protocol.Bundle{
		ClientID:          clientID,
		Conversation:      conv,
		MembershipVersion: 1,
		MembershipHash:    memHash,
		Envelopes:         envs,
	}
	if !pb.Canonical() {
		e.t.Fatal("non-canonical test bundle")
	}
	bh := pb.Hash()
	wireEnvs := make([]map[string]any, len(pb.Envelopes))
	for i, env := range pb.Envelopes {
		cls, ntf := "message", "normal"
		if env.Class == protocol.ClassSelf {
			cls, ntf = "self", "none"
		}
		wireEnvs[i] = map[string]any{
			"device_id": env.Device,
			"prekey_id": cdEnc.EncodeToString(env.Prekey[:]),
			"class":     cls,
			"notify":    ntf,
			"enc":       cdEnc.EncodeToString(env.Enc[:]),
			"ct":        cdEnc.EncodeToString(env.CT),
		}
	}
	key := countdowns.Key(conv, sender.id, clientID)
	body := map[string]any{
		"client_id":          clientID,
		"conversation_id":    conv,
		"membership_version": 1,
		"membership_hash":    cdEnc.EncodeToString(memHash[:]),
		"excluded":           []ids.ID{},
		"hash":               cdEnc.EncodeToString(bh[:]),
		"envelopes":          wireEnvs,
		"countdown":          map[string]any{"key": key, "duration_s": durationS},
	}
	return key, e.call("POST", "/v1/bundles", sender.token, body)
}

// sendCountdownChangeBundle posts a valid countdown_change message bundle
// addressed to sender and recipients.
func (e *cdEnv) sendCountdownChangeBundle(conv ids.ID, memHash [32]byte, sender *cdUser, recipients []*cdUser, change map[string]any) cdResp {
	e.t.Helper()
	clientID := ids.NewV7(e.clock.Now())
	var encKey [32]byte
	encKey[0] = 9
	ct := make([]byte, 272)
	envs := make([]protocol.Envelope, 0, 1+len(recipients))
	envs = append(envs, protocol.Envelope{
		Device: sender.device, Prekey: sender.prekey,
		Class: protocol.ClassSelf, Notify: protocol.NotifyNone, Enc: encKey, CT: ct,
	})
	for _, r := range recipients {
		envs = append(envs, protocol.Envelope{
			Device: r.device, Prekey: r.prekey,
			Class: protocol.ClassMessage, Notify: protocol.NotifyNormal, Enc: encKey, CT: ct,
		})
	}
	pb := protocol.Bundle{
		ClientID:          clientID,
		Conversation:      conv,
		MembershipVersion: 1,
		MembershipHash:    memHash,
		Envelopes:         envs,
	}
	if !pb.Canonical() {
		e.t.Fatal("non-canonical test bundle")
	}
	bh := pb.Hash()
	wireEnvs := make([]map[string]any, len(pb.Envelopes))
	for i, env := range pb.Envelopes {
		cls, ntf := "message", "normal"
		if env.Class == protocol.ClassSelf {
			cls, ntf = "self", "none"
		}
		wireEnvs[i] = map[string]any{
			"device_id": env.Device,
			"prekey_id": cdEnc.EncodeToString(env.Prekey[:]),
			"class":     cls,
			"notify":    ntf,
			"enc":       cdEnc.EncodeToString(env.Enc[:]),
			"ct":        cdEnc.EncodeToString(env.CT),
		}
	}
	body := map[string]any{
		"client_id":          clientID,
		"conversation_id":    conv,
		"membership_version": 1,
		"membership_hash":    cdEnc.EncodeToString(memHash[:]),
		"excluded":           []ids.ID{},
		"hash":               cdEnc.EncodeToString(bh[:]),
		"envelopes":          wireEnvs,
		"countdown_change":   change,
	}
	return e.call("POST", "/v1/bundles", sender.token, body)
}

func cdAPS(t *testing.T, payload []byte) map[string]any {
	t.Helper()
	var top map[string]any
	if err := json.Unmarshal(payload, &top); err != nil {
		t.Fatal(err)
	}
	return top["aps"].(map[string]any)
}

func TestPutPushActivityTagTriStateAndValidation(t *testing.T) {
	e := newCDEnv(t)
	u := e.user("alice")
	tokA := strings.Repeat("aa", 32)
	tokB := strings.Repeat("bb", 32)

	// Set both activity_token and activity_tag.
	if r := e.putPush(u, "production", map[string]any{"activity_token": tokA, "activity_tag": "tag_01-AZaz"}); r.Status != http.StatusNoContent {
		t.Fatalf("set both: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != tokA || tag != "tag_01-AZaz" {
		t.Fatalf("after set: tok=%s tag=%s", tok, tag)
	}

	// Absent keeps both.
	if r := e.putPush(u, "production", nil); r.Status != http.StatusNoContent {
		t.Fatalf("absent: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != tokA || tag != "tag_01-AZaz" {
		t.Fatalf("after absent: tok=%s tag=%s", tok, tag)
	}

	// Update activity_tag alone while activity_token is absent.
	if r := e.putPush(u, "production", map[string]any{"activity_tag": "updatedTag99"}); r.Status != http.StatusNoContent {
		t.Fatalf("update tag: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != tokA || tag != "updatedTag99" {
		t.Fatalf("after tag update: tok=%s tag=%s", tok, tag)
	}

	// Clear activity_tag alone via null.
	if r := e.putPush(u, "production", map[string]any{"activity_tag": nil}); r.Status != http.StatusNoContent {
		t.Fatalf("clear tag: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != tokA || tag != "<null>" {
		t.Fatalf("after tag null: tok=%s tag=%s", tok, tag)
	}

	// Clearing activity_token via null also clears activity_tag (even if activity_tag is absent or present).
	if r := e.putPush(u, "production", map[string]any{"activity_token": tokA, "activity_tag": "keepMe"}); r.Status != http.StatusNoContent {
		t.Fatalf("re-set: %d %s", r.Status, r.Raw)
	}
	if r := e.putPush(u, "production", map[string]any{"activity_token": nil}); r.Status != http.StatusNoContent {
		t.Fatalf("clear activity_token: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != "<null>" || tag != "<null>" {
		t.Fatalf("after activity_token null (tag absent): tok=%s tag=%s", tok, tag)
	}
	if r := e.putPush(u, "production", map[string]any{"activity_token": tokA, "activity_tag": "keepMe"}); r.Status != http.StatusNoContent {
		t.Fatalf("re-set 2: %d %s", r.Status, r.Raw)
	}
	if r := e.putPush(u, "production", map[string]any{"activity_token": nil, "activity_tag": "ignoredOnClear"}); r.Status != http.StatusNoContent {
		t.Fatalf("clear activity_token with tag: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != "<null>" || tag != "<null>" {
		t.Fatalf("after activity_token null (tag set): tok=%s tag=%s", tok, tag)
	}

	// Environment change without activity_token clears both activity_token and activity_tag.
	if r := e.putPush(u, "production", map[string]any{"activity_token": tokA, "activity_tag": "prodTag"}); r.Status != http.StatusNoContent {
		t.Fatalf("set prod: %d %s", r.Status, r.Raw)
	}
	if r := e.putPush(u, "sandbox", nil); r.Status != http.StatusNoContent {
		t.Fatalf("env change: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != "<null>" || tag != "<null>" {
		t.Fatalf("after env change: tok=%s tag=%s", tok, tag)
	}

	// Environment change WITH both activity_token and activity_tag sets both.
	if r := e.putPush(u, "production", map[string]any{"activity_token": tokB, "activity_tag": "newProdTag"}); r.Status != http.StatusNoContent {
		t.Fatalf("env change with both: %d %s", r.Status, r.Raw)
	}
	if tok, tag := e.activityState(u.device); tok != tokB || tag != "newProdTag" {
		t.Fatalf("after env change with both: tok=%s tag=%s", tok, tag)
	}

	// Boundary valid lengths (1 and 64) and alphabets (base64url and hex).
	for _, valid := range []string{"A", strings.Repeat("a", 64), "0123456789abcdef", "AZaz09_-"} {
		if r := e.putPush(u, "production", map[string]any{"activity_tag": valid}); r.Status != http.StatusNoContent {
			t.Fatalf("valid tag %q: %d %s", valid, r.Status, r.Raw)
		}
		if _, tag := e.activityState(u.device); tag != valid {
			t.Fatalf("stored tag %q, want %q", tag, valid)
		}
	}

	// Invalid shapes and characters return 400 malformed.
	for _, bad := range []any{
		"",
		strings.Repeat("a", 65),
		"bad+char",
		"bad/char",
		"bad=pad",
		"space tag",
		"dot.tag",
		123,
		true,
		[]string{"a"},
		map[string]string{"a": "b"},
	} {
		r := e.putPush(u, "production", map[string]any{"activity_tag": bad})
		if r.Status != http.StatusBadRequest || r.Body["error"] != "malformed" {
			t.Fatalf("bad tag %#v: got %d %s, want 400 malformed", bad, r.Status, r.Raw)
		}
	}
}

func TestActivityTagClearPaths(t *testing.T) {
	ctx := context.Background()

	t.Run("delete_push", func(t *testing.T) {
		e := newCDEnv(t)
		u := e.user("alice")
		tok := strings.Repeat("11", 32)
		if r := e.putPush(u, "production", map[string]any{"activity_token": tok, "activity_tag": "tag1"}); r.Status != http.StatusNoContent {
			t.Fatalf("put: %d", r.Status)
		}
		if r := e.call("DELETE", "/v1/devices/me/push", u.token, nil); r.Status != http.StatusNoContent {
			t.Fatalf("delete: %d %s", r.Status, r.Raw)
		}
		if gotTok, gotTag := e.activityState(u.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("after DELETE push: tok=%s tag=%s", gotTok, gotTag)
		}
	})

	t.Run("push_token_takeover", func(t *testing.T) {
		e := newCDEnv(t)
		a, b := e.user("alice"), e.user("bob")
		if r := e.putPush(a, "production", map[string]any{"activity_token": strings.Repeat("22", 32), "activity_tag": "aliceTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put a: %d", r.Status)
		}
		// Bob claims Alice's push token.
		b.pushToken = a.pushToken
		if r := e.putPush(b, "production", nil); r.Status != http.StatusNoContent {
			t.Fatalf("put b: %d %s", r.Status, r.Raw)
		}
		if gotTok, gotTag := e.activityState(a.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("alice after push takeover: tok=%s tag=%s", gotTok, gotTag)
		}
	})

	t.Run("activity_token_takeover", func(t *testing.T) {
		e := newCDEnv(t)
		a, b := e.user("alice"), e.user("bob")
		sharedAct := strings.Repeat("33", 32)
		if r := e.putPush(a, "production", map[string]any{"activity_token": sharedAct, "activity_tag": "aliceTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put a: %d", r.Status)
		}
		if r := e.putPush(b, "production", map[string]any{"activity_token": sharedAct, "activity_tag": "bobTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put b: %d", r.Status)
		}
		if gotTok, gotTag := e.activityState(a.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("alice after activity takeover: tok=%s tag=%s", gotTok, gotTag)
		}
		if gotTok, gotTag := e.activityState(b.device); gotTok != sharedAct || gotTag != "bobTag" {
			t.Fatalf("bob after activity takeover: tok=%s tag=%s", gotTok, gotTag)
		}
	})

	t.Run("apns_410_alert_token", func(t *testing.T) {
		e := newCDEnv(t)
		u := e.user("alice")
		if r := e.putPush(u, "production", map[string]any{"activity_token": strings.Repeat("44", 32), "activity_tag": "aliceTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put: %d", r.Status)
		}
		e.exec(`INSERT INTO push_jobs (device_id, account_id, kind, seq, quiet, body, created_at, due_at)
			VALUES ($1, $2, 'o', 0, false, 'notice', $3, $3)`, u.device, u.id, e.clock.Now())
		e.push.SetRespond(func(int, apns.Environment, apns.Notification) (apns.Result, error) {
			return apns.Result{Status: http.StatusGone, Reason: "Unregistered"}, nil
		})
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce: n=%d err=%v", n, err)
		}
		if gotTok, gotTag := e.activityState(u.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("after alert 410: tok=%s tag=%s", gotTok, gotTag)
		}
	})

	t.Run("apns_410_activity_token", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		bobAct := strings.Repeat("55", 32)
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobAct, "activity_tag": "bobTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		e.push.SetRespond(func(int, apns.Environment, apns.Notification) (apns.Result, error) {
			return apns.Result{Status: http.StatusGone, Reason: "Unregistered"}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if gotTok, gotTag := e.activityState(bob.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("after activity 410: tok=%s tag=%s", gotTok, gotTag)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "token_gone" {
			t.Fatalf("outcome = %s, want token_gone", out)
		}
	})

	t.Run("sign_out_end_devices", func(t *testing.T) {
		e := newCDEnv(t)
		u := e.user("alice")
		if r := e.putPush(u, "production", map[string]any{"activity_token": strings.Repeat("66", 32), "activity_tag": "aliceTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put: %d", r.Status)
		}
		err := db.Tx(ctx, e.app.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.app.Devs.DevicesSignedOut(ctx, tx, u.id, []ids.ID{u.device}, e.clock.Now())
		})
		if err != nil {
			t.Fatal(err)
		}
		if gotTok, gotTag := e.activityState(u.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("after DevicesSignedOut: tok=%s tag=%s", gotTok, gotTag)
		}
	})

	t.Run("restore_stop_delivery", func(t *testing.T) {
		e := newCDEnv(t)
		u := e.user("alice")
		if r := e.putPush(u, "production", map[string]any{"activity_token": strings.Repeat("77", 32), "activity_tag": "aliceTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put: %d", r.Status)
		}
		err := db.Tx(ctx, e.app.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.app.Devs.RestoreStopDelivery(ctx, tx, e.clock.Now())
		})
		if err != nil {
			t.Fatal(err)
		}
		if gotTok, gotTag := e.activityState(u.device); gotTok != "<null>" || gotTag != "<null>" {
			t.Fatalf("after RestoreStopDelivery: tok=%s tag=%s", gotTok, gotTag)
		}
	})
}

func TestCountdownStartNoTagOutcomeAndPayload(t *testing.T) {
	ctx := context.Background()

	// F1: a device with activity_token but no activity_tag is NOT picked as a
	// target at bundle accept: it uses no start quota and gets the normal
	// (non-passive) message push.
	t.Run("untagged_at_accept_not_targeted_normal_push_no_quota", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob, carol := e.user("alice"), e.user("bob"), e.user("carol")
		bobTok := strings.Repeat("88", 32)
		carolTok := strings.Repeat("99", 32)
		const bobTag = "bobTag_0123456789abcde"
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": bobTag}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		// Carol has an activity_token but no activity_tag (simulating an old client).
		if r := e.putPush(carol, "production", map[string]any{"activity_token": carolTok}); r.Status != http.StatusNoContent {
			t.Fatalf("put carol: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob, carol)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob, carol}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, carol.device); n != 0 {
			t.Fatalf("untagged carol became a target: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); n != 1 {
			t.Fatalf("tagged bob missing from targets: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_device_starts WHERE device_id = $1`, carol.device); n != 0 {
			t.Fatalf("untagged carol consumed start quota: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_device_starts WHERE device_id = $1`, bob.device); n != 1 {
			t.Fatalf("bob start quota count = %d, want 1", n)
		}

		// Alert message pushes: Carol gets the normal active push (with sound);
		// Bob gets passive (his push-to-start carries the one alert).
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 2 {
			t.Fatalf("PushOnce: n=%d err=%v", n, err)
		}
		var bobAlert, carolAlert *apnstest.Sent
		for i := range e.push.Sent() {
			s := e.push.Sent()[i]
			if s.N.PushType != "alert" {
				continue
			}
			switch s.N.Token {
			case bob.pushToken:
				bobAlert = &s
			case carol.pushToken:
				carolAlert = &s
			}
		}
		if bobAlert == nil || carolAlert == nil {
			t.Fatalf("missing alert pushes: bob=%v carol=%v", bobAlert != nil, carolAlert != nil)
		}
		bobAPS := cdAPS(t, bobAlert.N.Payload)
		if bobAPS["interruption-level"] != "passive" || bobAPS["sound"] != nil {
			t.Fatalf("bob message push not passive: %s", bobAlert.N.Payload)
		}
		carolAPS := cdAPS(t, carolAlert.N.Payload)
		if carolAPS["interruption-level"] != "active" || carolAPS["sound"] != "default" {
			t.Fatalf("untagged carol message push not normal active: %s", carolAlert.N.Payload)
		}
		e.push.Reset()

		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "sent" {
			t.Fatalf("bob outcome = %s, want sent", out)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != bobTok {
			t.Fatalf("sent = %d pushes, want 1 to bob", len(sent))
		}
		aps := cdAPS(t, sent[0].N.Payload)
		attrs := aps["attributes"].(map[string]any)
		if len(attrs) != 3 || attrs["c"] != key || attrs["a"] != bobTag || attrs["o"] != countdowns.OriginPushed {
			t.Fatalf("attributes = %#v", attrs)
		}
		cs := aps["content-state"].(map[string]any)
		if len(cs) != 3 || cs["z"] != float64(0) || cs["w"] != aps["timestamp"] {
			t.Fatalf("content-state = %#v, timestamp = %#v", cs, aps["timestamp"])
		}
	})

	t.Run("only_untagged_at_accept_no_targets_no_jobs_normal_push", func(t *testing.T) {
		e := newCDEnv(t)
		alice, carol := e.user("alice"), e.user("carol")
		if r := e.putPush(carol, "production", map[string]any{"activity_token": strings.Repeat("aa", 32)}); r.Status != http.StatusNoContent {
			t.Fatalf("put carol: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, carol)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{carol}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, key); n != 0 {
			t.Fatalf("targets = %d, want 0", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_device_starts WHERE device_id = $1`, carol.device); n != 0 {
			t.Fatalf("quota rows = %d, want 0", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, key); n != 0 {
			t.Fatalf("jobs = %d, want 0", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce: n=%d err=%v, want 0", n, err)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("expected 0 channel ops, got %d", len(e.push.Ops()))
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce: n=%d err=%v, want 1", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != carol.pushToken {
			t.Fatalf("sent = %d, want 1 alert push to carol", len(sent))
		}
		carolAPS := cdAPS(t, sent[0].N.Payload)
		if carolAPS["interruption-level"] != "active" || carolAPS["sound"] != "default" {
			t.Fatalf("carol alert push not normal active: %s", sent[0].N.Payload)
		}
	})

	// Defence-in-depth: if activity_tag is cleared after bundle accept and
	// before runCountdownStart runs, the send-time no_tag guard still catches it.
	t.Run("tag_cleared_after_accept_hits_no_tag_guard", func(t *testing.T) {
		e := newCDEnv(t)
		alice, carol := e.user("alice"), e.user("carol")
		if r := e.putPush(carol, "production", map[string]any{"activity_token": strings.Repeat("aa", 32), "activity_tag": "carolTag_0123456789"}); r.Status != http.StatusNoContent {
			t.Fatalf("put carol: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, carol)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{carol}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(carol, "production", map[string]any{"activity_tag": nil}); r.Status != http.StatusNoContent {
			t.Fatalf("clear carol tag: %d", r.Status)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, carol.device); out != "no_tag" {
			t.Fatalf("carol outcome = %s, want no_tag", out)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 pushes, got %d", len(e.push.Sent()))
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("expected 0 channel ops, got %d", len(e.push.Ops()))
		}
	})
}

// Lead ruling: no push-to-start for a member who left.
func TestCountdownStartLeftMemberIneligibleAndNotTargeted(t *testing.T) {
	ctx := context.Background()

	// (a) Leaves after bundle accepted, before start job runs -> "ineligible" and no APNs request.
	t.Run("left_after_bundle_before_start", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("ab", 32), "activity_tag": "bobTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); n != 1 {
			t.Fatalf("bob not initially targeted: %d", n)
		}
		// Bob leaves before runCountdownStart runs.
		e.exec(`DELETE FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`, conv, bob.id)
		e.exec(`INSERT INTO former_members (conversation_id, account_id, through_version, removed_at) VALUES ($1, $2, 2, $3)`,
			conv, bob.id, e.clock.Now())

		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "ineligible" {
			t.Fatalf("outcome = %s, want ineligible", out)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes for left member, got %d", len(e.push.Sent()))
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("expected 0 channel ops for left member, got %d", len(e.push.Ops()))
		}
	})

	// (b) Left before the bundle -> addressing the former member fails the
	// bundle at the HTTP boundary (409 devices_changed), and the accepted
	// bundle for remaining members never targets Carol. Direct candidate-level
	// verification of applyCountdown's m.state = 'accepted' predicate lives in
	// TestApplyCountdownExcludesNonAcceptedAndFormerMembers.
	t.Run("left_before_bundle_never_targeted", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob, carol := e.user("alice"), e.user("bob"), e.user("carol")
		bobTok := strings.Repeat("cd", 32)
		carolTok := strings.Repeat("ef", 32)
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		if r := e.putPush(carol, "production", map[string]any{"activity_token": carolTok, "activity_tag": "carolTag"}); r.Status != http.StatusNoContent {
			t.Fatalf("put carol: %d", r.Status)
		}
		// Carol was a member when addressed, then left before accept.
		conv, memHash := e.createGroup(alice, bob, carol)
		e.exec(`DELETE FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`, conv, carol.id)
		e.exec(`INSERT INTO former_members (conversation_id, account_id, through_version, removed_at) VALUES ($1, $2, 1, $3)`,
			conv, carol.id, e.clock.Now().Add(-time.Minute))

		// Addressing former member Carol is rejected at accept.
		staleKey, staleResp := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob, carol}, 600)
		if staleResp.Status != http.StatusConflict {
			t.Fatalf("stale bundle addressing former member: got %d (%s), want 409", staleResp.Status, staleResp.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, staleKey); n != 0 {
			t.Fatalf("rejected bundle created targets: %d", n)
		}

		// Re-addressed to current members only: accepted, Bob only.
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, carol.device); n != 0 {
			t.Fatalf("former member carol became a target: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); n != 1 {
			t.Fatalf("accepted member bob missing from targets: %d", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != bobTok {
			t.Fatalf("sent = %d pushes, want only bob", len(sent))
		}
	})
}

// Lead ruling (b) 2026-12-13: activity_tag is keyed per install and stored per
// device row only. Two devices of one account registered with distinct
// activity_tag values each receive a push-to-start whose attributes.a equals
// that device's own tag, and neither tag ever appears in server logs.
func TestCountdownStartPerDeviceTagsForOneAccount(t *testing.T) {
	ctx := context.Background()
	e := newCDEnv(t)
	alice, bob1 := e.user("alice"), e.user("bob")
	bob2 := e.addDevice(bob1)

	tok1 := strings.Repeat("1a", 32)
	tok2 := strings.Repeat("2b", 32)
	tag1 := "dev1Tag_0123456789abcd"
	tag2 := "dev2Tag_fedcba98765432"

	if r := e.putPush(bob1, "production", map[string]any{"activity_token": tok1, "activity_tag": tag1}); r.Status != http.StatusNoContent {
		t.Fatalf("put bob1: %d %s", r.Status, r.Raw)
	}
	if r := e.putPush(bob2, "production", map[string]any{"activity_token": tok2, "activity_tag": tag2}); r.Status != http.StatusNoContent {
		t.Fatalf("put bob2: %d %s", r.Status, r.Raw)
	}
	if gotTok, gotTag := e.activityState(bob1.device); gotTok != tok1 || gotTag != tag1 {
		t.Fatalf("bob1 state = (%s, %s)", gotTok, gotTag)
	}
	if gotTok, gotTag := e.activityState(bob2.device); gotTok != tok2 || gotTag != tag2 {
		t.Fatalf("bob2 state = (%s, %s)", gotTok, gotTag)
	}

	conv, memHash := e.createGroup(alice, bob1)
	key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob1, bob2}, 600)
	if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
		t.Fatalf("bundle: %d %s", r.Status, r.Raw)
	}
	if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
		t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
	}

	sent := e.push.Sent()
	if len(sent) != 2 {
		t.Fatalf("sent = %d pushes, want 2 (one per device of bob)", len(sent))
	}
	gotByToken := map[string]string{}
	for _, s := range sent {
		var top map[string]any
		if err := json.Unmarshal(s.N.Payload, &top); err != nil {
			t.Fatal(err)
		}
		aps := top["aps"].(map[string]any)
		attrs := aps["attributes"].(map[string]any)
		if attrs["c"] != key || attrs["o"] != countdowns.OriginPushed {
			t.Fatalf("unexpected attributes for %s: %#v", s.N.Token, attrs)
		}
		a, ok := attrs["a"].(string)
		if !ok {
			t.Fatalf("missing string attributes.a for %s: %#v", s.N.Token, attrs)
		}
		gotByToken[s.N.Token] = a
	}
	if gotByToken[tok1] != tag1 {
		t.Fatalf("device 1 attributes.a = %q, want %q", gotByToken[tok1], tag1)
	}
	if gotByToken[tok2] != tag2 {
		t.Fatalf("device 2 attributes.a = %q, want %q", gotByToken[tok2], tag2)
	}

	logs := e.logs.String()
	for _, secret := range []string{tag1, tag2, tok1, tok2} {
		if strings.Contains(logs, secret) {
			t.Fatalf("server logs contain %q", secret)
		}
	}
}

// F3: runCountdownStart re-checks membership, device status, activity_token,
// activity_tag and push_environment inside the per-target claim statement.
// A leave, token takeover, token rotation or sign-out between the initial read
// and the claim yields no APNs push-to-start request.
func TestCountdownStartClaimRechecksEligibilityAndToken(t *testing.T) {
	ctx := context.Background()

	t.Run("leave_between_read_and_claim", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		bobTok := strings.Repeat("31", 32)
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag_leave"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		hooked := false
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				hooked = true
				e.exec(`DELETE FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`, conv, bob.id)
				e.exec(`INSERT INTO former_members (conversation_id, account_id, through_version, removed_at) VALUES ($1, $2, 2, $3)`,
					conv, bob.id, e.clock.Now())
				return apns.Result{Status: 201}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if !hooked {
			t.Fatal("channel create hook did not run")
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes after leave before claim, got %d", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "ineligible" {
			t.Fatalf("outcome = %s, want ineligible", out)
		}
	})

	t.Run("token_takeover_between_read_and_claim", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob, carol := e.user("alice"), e.user("bob"), e.user("carol")
		sharedTok := strings.Repeat("32", 32)
		if r := e.putPush(bob, "production", map[string]any{"activity_token": sharedTok, "activity_tag": "bobTag_takeover"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		hooked := false
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				hooked = true
				// Carol registers Bob's activity_token on her own device (token takeover).
				if resp := e.putPush(carol, "production", map[string]any{"activity_token": sharedTok, "activity_tag": "carolTag_takeover"}); resp.Status != http.StatusNoContent {
					t.Errorf("carol takeover putPush: %d %s", resp.Status, resp.Raw)
				}
				return apns.Result{Status: 201}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if !hooked {
			t.Fatal("channel create hook did not run")
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes after token takeover before claim, got %d", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "no_token" {
			t.Fatalf("outcome = %s, want no_token", out)
		}
	})

	t.Run("only_token_changes_between_read_and_claim", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		tok1 := strings.Repeat("33", 32)
		tok2 := strings.Repeat("34", 32)
		const tag1 = "bobTag_token_only"
		if r := e.putPush(bob, "production", map[string]any{"activity_token": tok1, "activity_tag": tag1}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		hooked := false
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				hooked = true
				// Change ONLY activity_token; keep activity_tag and push_environment unchanged.
				if resp := e.putPush(bob, "production", map[string]any{"activity_token": tok2}); resp.Status != http.StatusNoContent {
					t.Errorf("bob token-only putPush: %d %s", resp.Status, resp.Raw)
				}
				return apns.Result{Status: 201}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if !hooked {
			t.Fatal("channel create hook did not run")
		}
		if gotTok, gotTag := e.activityState(bob.device); gotTok != tok2 || gotTag != tag1 {
			t.Fatalf("bob state = (%s, %s), want (%s, %s)", gotTok, gotTag, tok2, tag1)
		}
		if gotEnv := e.str(`SELECT push_environment FROM devices WHERE device_id = $1`, bob.device); gotEnv != "production" {
			t.Fatalf("push_environment = %s, want production", gotEnv)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes after token-only change before claim, got %d", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "ineligible" {
			t.Fatalf("outcome = %s, want ineligible", out)
		}
	})

	t.Run("only_tag_changes_between_read_and_claim", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		tok1 := strings.Repeat("36", 32)
		const tag1, tag2 = "bobTag_only_1", "bobTag_only_2"
		if r := e.putPush(bob, "production", map[string]any{"activity_token": tok1, "activity_tag": tag1}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		hooked := false
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				hooked = true
				// Change ONLY activity_tag; keep activity_token and push_environment unchanged.
				if resp := e.putPush(bob, "production", map[string]any{"activity_tag": tag2}); resp.Status != http.StatusNoContent {
					t.Errorf("bob tag-only putPush: %d %s", resp.Status, resp.Raw)
				}
				return apns.Result{Status: 201}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if !hooked {
			t.Fatal("channel create hook did not run")
		}
		if gotTok, gotTag := e.activityState(bob.device); gotTok != tok1 || gotTag != tag2 {
			t.Fatalf("bob state = (%s, %s), want (%s, %s)", gotTok, gotTag, tok1, tag2)
		}
		if gotEnv := e.str(`SELECT push_environment FROM devices WHERE device_id = $1`, bob.device); gotEnv != "production" {
			t.Fatalf("push_environment = %s, want production", gotEnv)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes after tag-only change before claim, got %d", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "ineligible" {
			t.Fatalf("outcome = %s, want ineligible", out)
		}
	})

	t.Run("only_push_environment_changes_between_read_and_claim", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		tok1 := strings.Repeat("37", 32)
		const tag1 = "bobTag_env_only"
		if r := e.putPush(bob, "production", map[string]any{"activity_token": tok1, "activity_tag": tag1}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		hooked := false
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				hooked = true
				// Change ONLY push_environment; keep activity_token and activity_tag identical.
				if resp := e.putPush(bob, "sandbox", map[string]any{"activity_token": tok1, "activity_tag": tag1}); resp.Status != http.StatusNoContent {
					t.Errorf("bob env-only putPush: %d %s", resp.Status, resp.Raw)
				}
				return apns.Result{Status: 201}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if !hooked {
			t.Fatal("channel create hook did not run")
		}
		if gotTok, gotTag := e.activityState(bob.device); gotTok != tok1 || gotTag != tag1 {
			t.Fatalf("bob state = (%s, %s), want (%s, %s)", gotTok, gotTag, tok1, tag1)
		}
		if gotEnv := e.str(`SELECT push_environment FROM devices WHERE device_id = $1`, bob.device); gotEnv != "sandbox" {
			t.Fatalf("push_environment = %s, want sandbox", gotEnv)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes after push_environment-only change before claim, got %d", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "ineligible" {
			t.Fatalf("outcome = %s, want ineligible", out)
		}
	})

	t.Run("sign_out_between_read_and_claim", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("35", 32), "activity_tag": "bobTag_signout"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("bundle: %d %s", r.Status, r.Raw)
		}
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				e.exec(`UPDATE devices SET signed_out_at = $2 WHERE device_id = $1`, bob.device, e.clock.Now())
				return apns.Result{Status: 201}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("expected 0 APNs pushes after sign-out before claim, got %d", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "ineligible" {
			t.Fatalf("outcome = %s, want ineligible", out)
		}
	})
}

// TestCountdownStartTakeoverDuringStampLock lives in countdowns_internal_test.go
// so it can synchronize after channel preparation via the unexported
// countdownStartBeforeTargets hook and assert the waiter is the start fence's
// row lock.

// F4: monotonic publish stamps (§13.4, §13.5 The publisher): one stamp per
// published (e, z), max(now, published_w + 1) when content changes, reused on
// retries and starts, and used by the purge path too.
func TestCountdownPublishStamps(t *testing.T) {
	ctx := context.Background()

	t.Run("same_second_different_contents_strictly_increasing_w", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("41", 32), "activity_tag": "bobTag_stamps"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		base := e.clock.Now().Unix()

		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start bundle: %d %s", r.Status, r.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce start: n=%d err=%v", n, err)
		}
		startAPS := cdAPS(t, e.push.Sent()[0].N.Payload)
		w0 := int64(startAPS["timestamp"].(float64))
		cs0 := startAPS["content-state"].(map[string]any)
		if w0 != base || int64(cs0["w"].(float64)) != w0 || int64(cs0["e"].(float64)) != base+600 {
			t.Fatalf("start stamp: ts=%d cs=%#v want w=%d e=%d", w0, cs0, base, base+600)
		}

		// Two +5 extensions published in the exact same clock second (no clock advance).
		r1 := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": key, "add_s": 300})
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("extend 1: %d %s", r1.Status, r1.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce update 1: n=%d err=%v", n, err)
		}
		r2 := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": key, "add_s": 300})
		if r2.Status != http.StatusOK || r2.Body["countdown"] != "accepted" {
			t.Fatalf("extend 2: %d %s", r2.Status, r2.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce update 2: n=%d err=%v", n, err)
		}

		var broadcasts []apnstest.ChannelOp
		for _, op := range e.push.Ops() {
			if op.Kind == "broadcast" {
				broadcasts = append(broadcasts, op)
			}
		}
		if len(broadcasts) != 2 {
			t.Fatalf("broadcasts = %d, want 2", len(broadcasts))
		}
		aps1 := cdAPS(t, broadcasts[0].B.Payload)
		aps2 := cdAPS(t, broadcasts[1].B.Payload)
		w1 := int64(aps1["timestamp"].(float64))
		w2 := int64(aps2["timestamp"].(float64))
		cs1 := aps1["content-state"].(map[string]any)
		cs2 := aps2["content-state"].(map[string]any)
		if w1 != w0+1 || int64(cs1["w"].(float64)) != w1 || int64(cs1["e"].(float64)) != base+900 {
			t.Fatalf("update 1: ts=%d cs=%#v want w=%d e=%d", w1, cs1, w0+1, base+900)
		}
		if w2 != w1+1 || int64(cs2["w"].(float64)) != w2 || int64(cs2["e"].(float64)) != base+1200 {
			t.Fatalf("update 2: ts=%d cs=%#v want w=%d e=%d", w2, cs2, w1+1, base+1200)
		}
		if !(w0 < w1 && w1 < w2) {
			t.Fatalf("stamps not strictly increasing: %d, %d, %d", w0, w1, w2)
		}
	})

	t.Run("retry_same_content_reuses_w", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("42", 32), "activity_tag": "bobTag_retry"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		base := e.clock.Now().Unix()

		// First start attempt fails retryably at base; retry at base+10s must reuse w=base.
		e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
			if i == 1 {
				return apns.Result{Status: 500, Reason: "InternalServerError"}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start bundle: %d %s", r.Status, r.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce start 1: n=%d err=%v", n, err)
		}
		e.clock.Advance(10 * time.Second)
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce start retry: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 2 {
			t.Fatalf("start pushes = %d, want 2", len(sent))
		}
		s1, s2 := cdAPS(t, sent[0].N.Payload), cdAPS(t, sent[1].N.Payload)
		if int64(s1["timestamp"].(float64)) != base || int64(s2["timestamp"].(float64)) != base ||
			string(sent[0].N.Payload) != string(sent[1].N.Payload) {
			t.Fatalf("start retry did not reuse stamp: first=%s retry=%s", sent[0].N.Payload, sent[1].N.Payload)
		}

		// First update broadcast fails retryably at base+10s; retry at base+20s must reuse w=base+10.
		updateAt := e.clock.Now().Unix()
		broadcastAttempts := 0
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "broadcast" {
				broadcastAttempts++
				if broadcastAttempts == 1 {
					return apns.Result{Status: 500, Reason: "InternalServerError"}, nil
				}
				return apns.Result{Status: 200}, nil
			}
			return apns.Result{Status: 201}, nil
		})
		if resp := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": key, "add_s": 300}); resp.Status != http.StatusOK || resp.Body["countdown"] != "accepted" {
			t.Fatalf("extend: %d %s", resp.Status, resp.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce update 1: n=%d err=%v", n, err)
		}
		e.clock.Advance(10 * time.Second)
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce update retry: n=%d err=%v", n, err)
		}
		var bcs []apnstest.ChannelOp
		for _, op := range e.push.Ops() {
			if op.Kind == "broadcast" {
				bcs = append(bcs, op)
			}
		}
		if len(bcs) != 2 {
			t.Fatalf("broadcasts = %d, want 2", len(bcs))
		}
		b1, b2 := cdAPS(t, bcs[0].B.Payload), cdAPS(t, bcs[1].B.Payload)
		if int64(b1["timestamp"].(float64)) != updateAt || int64(b2["timestamp"].(float64)) != updateAt ||
			string(bcs[0].B.Payload) != string(bcs[1].B.Payload) {
			t.Fatalf("update retry did not reuse stamp: first=%s retry=%s", bcs[0].B.Payload, bcs[1].B.Payload)
		}
	})

	t.Run("start_after_update_carries_update_e_z_w", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob, carol, dave := e.user("alice"), e.user("bob"), e.user("carol"), e.user("dave")
		bobTok := strings.Repeat("43", 32)
		carolTok := strings.Repeat("44", 32)
		daveTok := strings.Repeat("45", 32)
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag_u"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		if r := e.putPush(carol, "production", map[string]any{"activity_token": carolTok, "activity_tag": "carolTag_u"}); r.Status != http.StatusNoContent {
			t.Fatalf("put carol: %d", r.Status)
		}
		if r := e.putPush(dave, "production", map[string]any{"activity_token": daveTok, "activity_tag": "daveTag_u"}); r.Status != http.StatusNoContent {
			t.Fatalf("put dave: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob, carol, dave)
		base := e.clock.Now().Unix()
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob, carol, dave}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start bundle: %d %s", r.Status, r.Raw)
		}
		// Hold Carol and Dave so Bob's start completes first and creates the channel.
		e.exec(`UPDATE countdown_targets SET outcome = 'hold' WHERE key = $1 AND device_id IN ($2, $3)`, key, carol.device, dave.device)
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce initial start: n=%d err=%v", n, err)
		}
		// Publish an update (+5) in the same second -> published (e=base+900, z=0, w=base+1).
		if resp := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob, carol, dave}, map[string]any{"key": key, "add_s": 300}); resp.Status != http.StatusOK || resp.Body["countdown"] != "accepted" {
			t.Fatalf("extend: %d %s", resp.Status, resp.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce update: n=%d err=%v", n, err)
		}
		e.push.Reset()

		// Advance clock well past the update's stamp and run a start for Carol:
		// Carol must carry the update's exact (e=base+900, z=0, w=base+1).
		e.clock.Advance(30 * time.Second)
		e.exec(`UPDATE countdown_targets SET outcome = 'retry' WHERE key = $1 AND device_id = $2`, key, carol.device)
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'start', $2, $3)`,
			key, e.clock.Now(), e.clock.Now().Add(time.Hour))
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce carol start: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != carolTok {
			t.Fatalf("carol start pushes = %d, want 1", len(sent))
		}
		caps := cdAPS(t, sent[0].N.Payload)
		ccs := caps["content-state"].(map[string]any)
		wantE := base + 900
		wantW := base + 1
		if int64(caps["timestamp"].(float64)) != wantW || int64(ccs["w"].(float64)) != wantW ||
			int64(ccs["e"].(float64)) != wantE || int64(ccs["z"].(float64)) != 0 {
			t.Fatalf("carol start after update: ts=%v cs=%#v want (e=%d, z=0, w=%d)", caps["timestamp"], ccs, wantE, wantW)
		}

		// Also verify z=1 is carried from published content when a start runs.
		e.push.Reset()
		e.clock.Advance(30 * time.Second)
		wantWZ := wantW + 1
		e.exec(`UPDATE countdowns SET published_z = 1, published_w = $2 WHERE key = $1`, key, wantWZ)
		e.exec(`UPDATE countdown_targets SET outcome = 'retry' WHERE key = $1 AND device_id = $2`, key, dave.device)
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'start', $2, $3)`,
			key, e.clock.Now(), e.clock.Now().Add(time.Hour))
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce dave start: n=%d err=%v", n, err)
		}
		sent = e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != daveTok {
			t.Fatalf("dave start pushes = %d, want 1", len(sent))
		}
		daps := cdAPS(t, sent[0].N.Payload)
		dcs := daps["content-state"].(map[string]any)
		if int64(daps["timestamp"].(float64)) != wantWZ || int64(dcs["w"].(float64)) != wantWZ ||
			int64(dcs["e"].(float64)) != wantE || int64(dcs["z"].(float64)) != 1 {
			t.Fatalf("dave start after z=1 publish: ts=%v cs=%#v want (e=%d, z=1, w=%d)", daps["timestamp"], dcs, wantE, wantWZ)
		}
	})

	t.Run("account_delete_purge_monotonic_stamp_and_retry", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("46", 32), "activity_tag": "bobTag_purge"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		base := e.clock.Now().Unix()
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start bundle: %d %s", r.Status, r.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce start: n=%d err=%v", n, err)
		}
		// Publish an update (+5) in the same clock second -> stamp w1 = base + 1.
		if resp := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": key, "add_s": 300}); resp.Status != http.StatusOK || resp.Body["countdown"] != "accepted" {
			t.Fatalf("extend: %d %s", resp.Status, resp.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce update: n=%d err=%v", n, err)
		}
		var updateBCs []apnstest.ChannelOp
		for _, op := range e.push.Ops() {
			if op.Kind == "broadcast" {
				updateBCs = append(updateBCs, op)
			}
		}
		if len(updateBCs) != 1 {
			t.Fatalf("update broadcasts = %d, want 1", len(updateBCs))
		}
		uaps := cdAPS(t, updateBCs[0].B.Payload)
		w1 := int64(uaps["timestamp"].(float64))
		if w1 != base+1 || int64(uaps["content-state"].(map[string]any)["w"].(float64)) != w1 {
			t.Fatalf("update stamp: ts=%d payload=%s, want w1=%d", w1, updateBCs[0].B.Payload, base+1)
		}

		// Delete Alice's account via the real HTTP path in the same clock
		// second (now == base < w1): the countdown row is deleted and its
		// channel is detached (key IS NULL) with final_w stored before the
		// row goes.
		if resp := e.call("POST", "/v1/account/delete", alice.token, map[string]any{}); resp.Status != http.StatusOK {
			t.Fatalf("delete account: %d %s", resp.Status, resp.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("countdown row still present after account delete: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND final_w = $1`, w1+1); n != 1 {
			t.Fatalf("detached channel missing final_w=%d: count=%d", w1+1, n)
		}

		// First purge broadcast fails retryably; retry succeeds after the clock
		// advances past w1+1. Both attempts must use the stored final_w (> w1)
		// with aps.timestamp == w.
		e.push.Reset()
		broadcastAttempts := 0
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			switch op.Kind {
			case "broadcast":
				broadcastAttempts++
				if broadcastAttempts == 1 {
					return apns.Result{Status: 500, Reason: "InternalServerError"}, nil
				}
				return apns.Result{Status: 200}, nil
			case "delete":
				return apns.Result{Status: 204}, nil
			default:
				return apns.Result{Status: 200}, nil
			}
		})
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce purge 1: n=%d err=%v", n, err)
		}
		e.clock.Advance(10 * time.Second)
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce purge retry: n=%d err=%v", n, err)
		}
		var bcs, dels []apnstest.ChannelOp
		for _, op := range e.push.Ops() {
			switch op.Kind {
			case "broadcast":
				bcs = append(bcs, op)
			case "delete":
				dels = append(dels, op)
			}
		}
		if len(bcs) != 2 || len(dels) != 1 {
			t.Fatalf("purge ops: %d broadcasts, %d deletes; want 2, 1", len(bcs), len(dels))
		}
		paps1, paps2 := cdAPS(t, bcs[0].B.Payload), cdAPS(t, bcs[1].B.Payload)
		pcs1, pcs2 := paps1["content-state"].(map[string]any), paps2["content-state"].(map[string]any)
		endW1 := int64(pcs1["w"].(float64))
		endW2 := int64(pcs2["w"].(float64))
		if paps1["event"] != "end" || endW1 <= w1 || int64(paps1["timestamp"].(float64)) != endW1 {
			t.Fatalf("purge 1 payload: %s (want event=end, w > %d, timestamp == w)", bcs[0].B.Payload, w1)
		}
		if paps2["event"] != "end" || endW2 != endW1 || int64(paps2["timestamp"].(float64)) != endW2 {
			t.Fatalf("purge retry payload: %s (want event=end, w == %d, timestamp == w)", bcs[1].B.Payload, endW1)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels`); n != 0 {
			t.Fatalf("channels left after purge: %d", n)
		}
	})

	t.Run("sweep_detach_stores_final_w", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("47", 32), "activity_tag": "bobTag_sweep"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d", r.Status)
		}
		conv, memHash := e.createGroup(alice, bob)
		key, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start bundle: %d %s", r.Status, r.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce start: n=%d err=%v", n, err)
		}
		// Move to expiry with published_w ahead of now, and hold channel
		// deletion at APNs so the detached row stays inspectable.
		e.clock.Advance(countdowns.Life)
		expSec := e.clock.Now().Unix()
		e.exec(`UPDATE countdowns SET published_e = $2, published_z = 0, published_w = $3 WHERE key = $1`,
			key, expSec+60, expSec+5)
		e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "delete" {
				return apns.Result{Status: 503, Reason: "ServiceUnavailable"}, nil
			}
			return apns.Result{Status: 200}, nil
		})
		if err := e.app.Devs.SweepCountdowns(ctx); err != nil {
			t.Fatalf("SweepCountdowns: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("expired countdown not deleted: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND final_w = $1`, expSec+6); n != 1 {
			t.Fatalf("swept channel missing final_w=%d: count=%d", expSec+6, n)
		}
	})
}

// countdownBundleBody builds a valid countdown message bundle body without
// posting it, so callers can inspect or retry the exact same bundle.
func (e *cdEnv) countdownBundleBody(conv ids.ID, memHash [32]byte, sender *cdUser, recipients []*cdUser, durationS int) (string, map[string]any) {
	e.t.Helper()
	clientID := ids.NewV7(e.clock.Now())
	var encKey [32]byte
	encKey[0] = 9
	ct := make([]byte, 272)
	envs := make([]protocol.Envelope, 0, 1+len(recipients))
	envs = append(envs, protocol.Envelope{
		Device: sender.device, Prekey: sender.prekey,
		Class: protocol.ClassSelf, Notify: protocol.NotifyNone, Enc: encKey, CT: ct,
	})
	for _, r := range recipients {
		envs = append(envs, protocol.Envelope{
			Device: r.device, Prekey: r.prekey,
			Class: protocol.ClassMessage, Notify: protocol.NotifyNormal, Enc: encKey, CT: ct,
		})
	}
	pb := protocol.Bundle{
		ClientID:          clientID,
		Conversation:      conv,
		MembershipVersion: 1,
		MembershipHash:    memHash,
		Envelopes:         envs,
	}
	if !pb.Canonical() {
		e.t.Fatal("non-canonical test bundle")
	}
	bh := pb.Hash()
	wireEnvs := make([]map[string]any, len(pb.Envelopes))
	for i, env := range pb.Envelopes {
		cls, ntf := "message", "normal"
		if env.Class == protocol.ClassSelf {
			cls, ntf = "self", "none"
		}
		wireEnvs[i] = map[string]any{
			"device_id": env.Device,
			"prekey_id": cdEnc.EncodeToString(env.Prekey[:]),
			"class":     cls,
			"notify":    ntf,
			"enc":       cdEnc.EncodeToString(env.Enc[:]),
			"ct":        cdEnc.EncodeToString(env.CT),
		}
	}
	key := countdowns.Key(conv, sender.id, clientID)
	body := map[string]any{
		"client_id":          clientID,
		"conversation_id":    conv,
		"membership_version": 1,
		"membership_hash":    cdEnc.EncodeToString(memHash[:]),
		"excluded":           []ids.ID{},
		"hash":               cdEnc.EncodeToString(bh[:]),
		"envelopes":          wireEnvs,
		"countdown":          map[string]any{"key": key, "duration_s": durationS},
	}
	return key, body
}

func (e *cdEnv) drainCountdowns(ctx context.Context) int {
	e.t.Helper()
	total := 0
	for range 64 {
		n, err := e.app.Devs.CountdownOnce(ctx)
		if err != nil {
			e.t.Fatalf("CountdownOnce: %v", err)
		}
		total += n
		if n == 0 {
			return total
		}
	}
	e.t.Fatal("drainCountdowns: did not converge")
	return total
}

func (e *cdEnv) drainPushes(ctx context.Context) int {
	e.t.Helper()
	total := 0
	for range 64 {
		n, err := e.app.Devs.PushOnce(ctx)
		if err != nil {
			e.t.Fatalf("PushOnce: %v", err)
		}
		total += n
		if n == 0 {
			return total
		}
	}
	e.t.Fatal("drainPushes: did not converge")
	return total
}

// TestCountdownOneRunningPerConversation verifies the one-running-countdown-
// per-conversation rule (owner, 2026-12-14): any second start while a
// countdown runs in the same chat is skipped (no replacement, no row, no
// push-to-start, normal message delivery and push), starts succeed again after
// cancel or expiry, the hourly cap still bounds start/Cancel/start loops, and
// duplicate retries of a skipped bundle answer "skipped".
func TestCountdownOneRunningPerConversation(t *testing.T) {
	ctx := context.Background()

	t.Run("other_member_second_start_skipped", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		aliceTok := strings.Repeat("a1", 32)
		bobTok := strings.Repeat("b1", 32)
		if r := e.putPush(alice, "production", map[string]any{"activity_token": aliceTok, "activity_tag": "aliceTag_1"}); r.Status != http.StatusNoContent {
			t.Fatalf("put alice: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag_1"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("first start: %d %s", r1.Status, r1.Raw)
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce first: n=%d err=%v", n, err)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce first: n=%d err=%v", n, err)
		}
		e.push.Reset()

		k2, r2 := e.sendCountdownBundle(conv, memHash, bob, []*cdUser{alice}, 600)
		if r2.Status != http.StatusOK || r2.Body["countdown"] != "skipped" {
			t.Fatalf("second start by other member: %d %s", r2.Status, r2.Raw)
		}
		seq2 := int64(r2.Body["seq"].(float64))
		if n := e.count(`SELECT count(*) FROM queue_rows WHERE device_id = $1 AND conversation_id = $2 AND seq = $3 AND kind = 'envelope'`,
			alice.device, conv, seq2); n != 1 {
			t.Fatalf("alice envelope rows for skipped start = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k2); n != 0 {
			t.Fatalf("skipped start inserted countdowns row: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k2); n != 0 {
			t.Fatalf("skipped start inserted countdown_targets: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, k2); n != 0 {
			t.Fatalf("skipped start inserted countdown_jobs: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_starts WHERE sender = $1`, bob.id); n != 0 {
			t.Fatalf("skipped start logged countdown_starts: %d", n)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k1); st != "running" {
			t.Fatalf("first countdown state = %s, want running", st)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after skipped start: n=%d err=%v", n, err)
		}
		if len(e.push.Sent()) != 0 || len(e.push.Ops()) != 0 {
			t.Fatalf("unexpected countdown push/ops: sent=%d ops=%d", len(e.push.Sent()), len(e.push.Ops()))
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce after skipped start: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.PushType != "alert" || sent[0].N.Token != alice.pushToken {
			t.Fatalf("expected 1 alert push to alice, got %d", len(sent))
		}
		aps := cdAPS(t, sent[0].N.Payload)
		if aps["interruption-level"] != "active" || aps["sound"] != "default" {
			t.Fatalf("alice message push not normal active: %s", sent[0].N.Payload)
		}
	})

	t.Run("same_sender_second_start_skipped_first_not_replaced", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("b2", 32), "activity_tag": "bobTag_2"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("first start: %d %s", r1.Status, r1.Raw)
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce first: n=%d err=%v", n, err)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce first: n=%d err=%v", n, err)
		}
		e.push.Reset()

		k2, r2 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 900)
		if r2.Status != http.StatusOK || r2.Body["countdown"] != "skipped" {
			t.Fatalf("same-sender second start: %d %s", r2.Status, r2.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k2); n != 0 {
			t.Fatalf("second start inserted countdowns row: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k2); n != 0 {
			t.Fatalf("second start inserted countdown_targets: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_starts WHERE sender = $1`, alice.id); n != 1 {
			t.Fatalf("countdown_starts for alice = %d, want 1", n)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k1); st != "running" {
			t.Fatalf("first countdown state = %s, want running (not replaced)", st)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'zero' AND done_at IS NULL`, k1); n != 1 {
			t.Fatalf("first countdown zero job dropped: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'end' AND done_at IS NULL AND due_at > $2`, k1, e.clock.Now()); n != 1 {
			t.Fatalf("first countdown end job moved up: %d", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after same-sender second start: n=%d err=%v", n, err)
		}
		if len(e.push.Sent()) != 0 || len(e.push.Ops()) != 0 {
			t.Fatalf("unexpected countdown push/ops (end push or push-to-start): sent=%d ops=%d", len(e.push.Sent()), len(e.push.Ops()))
		}
		// k1's message push to Bob was passive, so k2's normal push is active with sound.
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce after same-sender second start: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.PushType != "alert" || sent[0].N.Token != bob.pushToken {
			t.Fatalf("expected 1 alert push to bob, got %d", len(sent))
		}
		aps := cdAPS(t, sent[0].N.Payload)
		if aps["interruption-level"] != "active" || aps["sound"] != "default" {
			t.Fatalf("bob message push not normal active: %s", sent[0].N.Payload)
		}
	})

	t.Run("old_build_second_start_skipped_cleanly", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("b3", 32), "activity_tag": "bobTag_3"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("first start: %d %s", r1.Status, r1.Raw)
		}
		e.drainPushes(ctx)
		e.drainCountdowns(ctx)
		e.push.Reset()

		// A bundle shaped exactly as builds b68-b70 send: countdown member with
		// valid key and duration_s from the same sender who already has one running.
		k2, body := e.countdownBundleBody(conv, memHash, alice, []*cdUser{bob}, 600)
		r2 := e.call("POST", "/v1/bundles", alice.token, body)
		if r2.Status != http.StatusOK || r2.Body["countdown"] != "skipped" {
			t.Fatalf("old-build second start: %d %s", r2.Status, r2.Raw)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k1); st != "running" {
			t.Fatalf("first countdown state = %s, want running", st)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k2); n != 0 {
			t.Fatalf("old-build second start inserted row: %d", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if len(e.push.Sent()) != 0 || len(e.push.Ops()) != 0 {
			t.Fatalf("unexpected countdown push/ops: sent=%d ops=%d", len(e.push.Sent()), len(e.push.Ops()))
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce: n=%d err=%v", n, err)
		}
	})

	t.Run("new_start_accepted_after_cancel_and_after_ends_at_passed", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		aliceTok := strings.Repeat("a4", 32)
		bobTok := strings.Repeat("b4", 32)
		if r := e.putPush(alice, "production", map[string]any{"activity_token": aliceTok, "activity_tag": "aliceTag_4"}); r.Status != http.StatusNoContent {
			t.Fatalf("put alice: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag_4"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		// After Cancel, a new start is accepted and gets its push-to-start.
		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("start k1: %d %s", r1.Status, r1.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce k1 start: n=%d err=%v", n, err)
		}
		rc := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": k1, "cancel": true})
		if rc.Status != http.StatusOK || rc.Body["countdown"] != "accepted" {
			t.Fatalf("cancel k1: %d %s", rc.Status, rc.Raw)
		}
		e.drainCountdowns(ctx)
		e.push.Reset()

		k2, r2 := e.sendCountdownBundle(conv, memHash, bob, []*cdUser{alice}, 600)
		if r2.Status != http.StatusOK || r2.Body["countdown"] != "accepted" {
			t.Fatalf("start k2 after cancel: %d %s", r2.Status, r2.Raw)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce k2 start: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != aliceTok {
			t.Fatalf("k2 push-to-start: got %d pushes, want 1 to alice", len(sent))
		}
		if attrs := cdAPS(t, sent[0].N.Payload)["attributes"].(map[string]any); attrs["c"] != k2 {
			t.Fatalf("k2 push-to-start key = %v, want %s", attrs["c"], k2)
		}

		// After ends_at passes (even while k2's row still has state='running'),
		// a new start is accepted and gets its push-to-start.
		e.push.Reset()
		e.clock.Advance(600 * time.Second)
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k2); st != "running" {
			t.Fatalf("k2 state before zero job = %s, want running", st)
		}
		k3, r3 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r3.Status != http.StatusOK || r3.Body["countdown"] != "accepted" {
			t.Fatalf("start k3 after ends_at passed: %d %s", r3.Status, r3.Raw)
		}
		e.drainCountdowns(ctx)
		foundK3 := false
		for _, s := range e.push.Sent() {
			if s.N.PushType == "liveactivity" && s.N.Token == bobTok {
				if attrs, ok := cdAPS(t, s.N.Payload)["attributes"].(map[string]any); ok && attrs["c"] == k3 {
					foundK3 = true
				}
			}
		}
		if !foundK3 {
			t.Fatalf("missing push-to-start to bob for k3 after k2 ends_at passed")
		}
	})

	// Phones read the accept time in whole milliseconds (queue rows carry
	// at.UnixMilli()), so a start in the same millisecond as the running
	// countdown's end is after it on every phone: the server must agree.
	t.Run("millisecond_precision_matches_phones", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		conv, memHash := e.createGroup(alice, bob)
		base := e.clock.Now().Truncate(time.Millisecond)
		e.clock.Set(base.Add(900 * time.Microsecond))
		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("first start: %d %s", r1.Status, r1.Raw)
		}
		// 800 µs before the end in microseconds, inside the end's own millisecond.
		e.clock.Set(base.Add(600*time.Second + 100*time.Microsecond))
		k2, r2 := e.sendCountdownBundle(conv, memHash, bob, []*cdUser{alice}, 600)
		if r2.Status != http.StatusOK {
			t.Fatalf("second start: %d %s", r2.Status, r2.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k2); n != 1 {
			t.Fatalf("second start in the end's millisecond has %d rows, want 1 (phones see the first as ended)", n)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k1); st != "running" {
			t.Fatalf("first countdown state = %s, want running (nothing ends it early)", st)
		}
	})

	t.Run("hourly_cap_still_skips_fifth", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("b5", 32), "activity_tag": "bobTag_5"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		for i := range countdowns.StartsPerChatHour {
			k, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
			if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
				t.Fatalf("start %d: %d %s", i+1, r.Status, r.Raw)
			}
			e.drainCountdowns(ctx)
			rc := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": k, "cancel": true})
			if rc.Status != http.StatusOK || rc.Body["countdown"] != "accepted" {
				t.Fatalf("cancel %d: %d %s", i+1, rc.Status, rc.Raw)
			}
			e.drainCountdowns(ctx)
			e.clock.Advance(time.Second)
		}
		e.push.Reset()

		k5, r5 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r5.Status != http.StatusOK || r5.Body["countdown"] != "skipped" {
			t.Fatalf("5th start in hour: %d %s", r5.Status, r5.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k5); n != 0 {
			t.Fatalf("5th start inserted countdowns row: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k5); n != 0 {
			t.Fatalf("5th start inserted countdown_targets: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_starts WHERE sender = $1 AND conversation_id = $2`, alice.id, conv); n != countdowns.StartsPerChatHour {
			t.Fatalf("countdown_starts = %d, want %d", n, countdowns.StartsPerChatHour)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after 5th start: n=%d err=%v", n, err)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("unexpected push-to-start on 5th start: %d", len(e.push.Sent()))
		}
	})

	t.Run("duplicate_retry_of_skipped_bundle_answers_skipped", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(alice, "production", map[string]any{"activity_token": strings.Repeat("a6", 32), "activity_tag": "aliceTag_6"}); r.Status != http.StatusNoContent {
			t.Fatalf("put alice: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("b6", 32), "activity_tag": "bobTag_6"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "accepted" {
			t.Fatalf("start k1: %d %s", r1.Status, r1.Raw)
		}

		k2, body := e.countdownBundleBody(conv, memHash, bob, []*cdUser{alice}, 600)
		first := e.call("POST", "/v1/bundles", bob.token, body)
		if first.Status != http.StatusOK || first.Body["duplicate"] != false || first.Body["countdown"] != "skipped" {
			t.Fatalf("first skipped post: %d %s", first.Status, first.Raw)
		}
		retry1 := e.call("POST", "/v1/bundles", bob.token, body)
		if retry1.Status != http.StatusOK || retry1.Body["duplicate"] != true || retry1.Body["countdown"] != "skipped" || retry1.Body["seq"] != first.Body["seq"] {
			t.Fatalf("duplicate retry while running: %d %s", retry1.Status, retry1.Raw)
		}
		// Even after k1 is cancelled, retrying the same skipped bundle stays idempotent.
		rc := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": k1, "cancel": true})
		if rc.Status != http.StatusOK || rc.Body["countdown"] != "accepted" {
			t.Fatalf("cancel k1: %d %s", rc.Status, rc.Raw)
		}
		retry2 := e.call("POST", "/v1/bundles", bob.token, body)
		if retry2.Status != http.StatusOK || retry2.Body["duplicate"] != true || retry2.Body["countdown"] != "skipped" || retry2.Body["seq"] != first.Body["seq"] {
			t.Fatalf("duplicate retry after cancel: %d %s", retry2.Status, retry2.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k2); n != 0 {
			t.Fatalf("duplicate retry created countdowns row: %d", n)
		}
	})
}

// TestCountdownCardlessQuotaRows verifies that daily-cap, running-cap and
// channel-breaker skips still insert a card-less running countdowns row (with
// no targets, no channel, no push-to-start and normal message pushes) so the
// server agrees with phones on which countdowns exist, the running cap counts
// only carded rows, and +5/Cancel apply to card-less rows.
func TestCountdownCardlessQuotaRows(t *testing.T) {
	ctx := context.Background()

	t.Run("daily_cap_inserts_cardless_row_and_blocks_other_member", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(alice, "production", map[string]any{"activity_token": strings.Repeat("a7", 32), "activity_tag": "aliceTag_7"}); r.Status != http.StatusNoContent {
			t.Fatalf("put alice: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("b7", 32), "activity_tag": "bobTag_7"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		// Exhaust StartsPerDay (12) in 3 hourly rounds of StartsPerChatHour (4)
		// start+cancel cycles so neither the hourly per-chat cap nor the per-device
		// hourly cap nor the message sound gate interferes with the 13th start.
		rounds := countdowns.StartsPerDay / countdowns.StartsPerChatHour
		for round := range rounds {
			for i := range countdowns.StartsPerChatHour {
				k, r := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
				if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
					t.Fatalf("round %d start %d: %d %s", round+1, i+1, r.Status, r.Raw)
				}
				e.drainCountdowns(ctx)
				rc := e.sendCountdownChangeBundle(conv, memHash, alice, []*cdUser{bob}, map[string]any{"key": k, "cancel": true})
				if rc.Status != http.StatusOK || rc.Body["countdown"] != "accepted" {
					t.Fatalf("round %d cancel %d: %d %s", round+1, i+1, rc.Status, rc.Raw)
				}
				e.drainCountdowns(ctx)
				e.clock.Advance(time.Second)
			}
			e.drainPushes(ctx)
			e.clock.Advance(65 * time.Minute)
		}
		e.push.Reset()

		startAt := e.clock.Now()
		k13, r13 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r13.Status != http.StatusOK || r13.Body["countdown"] != "skipped" {
			t.Fatalf("13th start over daily cap: %d %s", r13.Status, r13.Raw)
		}
		var state string
		var endsAt, expiresAt time.Time
		if err := e.app.Pool.QueryRow(ctx, `SELECT state, ends_at, expires_at FROM countdowns WHERE key = $1`, k13).Scan(&state, &endsAt, &expiresAt); err != nil {
			t.Fatalf("card-less countdowns row missing for k13: %v", err)
		}
		if state != "running" || !endsAt.Equal(startAt.Add(600*time.Second)) || !expiresAt.Equal(startAt.Add(countdowns.Life)) {
			t.Fatalf("k13 row = state=%s ends=%s expires=%s, want running/%s/%s",
				state, endsAt, expiresAt, startAt.Add(600*time.Second), startAt.Add(countdowns.Life))
		}
		if n := e.count(`SELECT count(*) FROM countdown_starts WHERE sender = $1 AND NOT started`, alice.id); n != 1 {
			t.Fatalf("countdown_starts started=false count = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k13); n != 0 {
			t.Fatalf("k13 targets = %d, want 0", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, k13); n != 0 {
			t.Fatalf("k13 jobs = %d, want 0", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k13); n != 0 {
			t.Fatalf("k13 channels = %d, want 0", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after daily-cap start: n=%d err=%v", n, err)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("unexpected push-to-start on daily-cap start: %d", len(e.push.Sent()))
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce after daily-cap start: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.PushType != "alert" || sent[0].N.Token != bob.pushToken {
			t.Fatalf("expected 1 alert push to bob, got %d", len(sent))
		}
		if aps := cdAPS(t, sent[0].N.Payload); aps["interruption-level"] != "active" || aps["sound"] != "default" {
			t.Fatalf("bob message push for card-less countdown not normal active: %s", sent[0].N.Payload)
		}
		e.push.Reset()

		// While Alice's card-less countdown runs, Bob's start in the same chat is skipped.
		kBob, rBob := e.sendCountdownBundle(conv, memHash, bob, []*cdUser{alice}, 600)
		if rBob.Status != http.StatusOK || rBob.Body["countdown"] != "skipped" {
			t.Fatalf("bob start while card-less runs: %d %s", rBob.Status, rBob.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, kBob); n != 0 {
			t.Fatalf("bob start inserted countdowns row: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_starts WHERE sender = $1`, bob.id); n != 0 {
			t.Fatalf("bob start logged countdown_starts: %d", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after bob skipped start: n=%d err=%v", n, err)
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce after bob skipped start: n=%d err=%v", n, err)
		}
		sent = e.push.Sent()
		if len(sent) != 1 || sent[0].N.PushType != "alert" || sent[0].N.Token != alice.pushToken {
			t.Fatalf("expected 1 alert push to alice, got %d", len(sent))
		}
		if aps := cdAPS(t, sent[0].N.Payload); aps["interruption-level"] != "active" || aps["sound"] != "default" {
			t.Fatalf("alice message push not normal active: %s", sent[0].N.Payload)
		}
	})

	t.Run("running_cap_counts_only_carded_rows", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob, carol := e.user("alice"), e.user("bob"), e.user("carol")
		bobTok := strings.Repeat("b8", 32)
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag_8"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		// Carol has no activity_token/tag, so countdowns to Carol are card-less.
		convNC1, mhNC1 := e.createGroup(alice, carol)
		convNC2, mhNC2 := e.createGroup(alice, carol)
		for i, c := range []struct {
			id ids.ID
			mh [32]byte
		}{{convNC1, mhNC1}, {convNC2, mhNC2}} {
			k, r := e.sendCountdownBundle(c.id, c.mh, alice, []*cdUser{carol}, 600)
			if r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
				t.Fatalf("card-less start %d: %d %s", i+1, r.Status, r.Raw)
			}
			if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k); n != 0 {
				t.Fatalf("card-less start %d targets = %d, want 0", i+1, n)
			}
		}

		// Despite 2 running card-less rows, Alice still has her full 2-card running allowance.
		convC1, mhC1 := e.createGroup(alice, bob)
		convC2, mhC2 := e.createGroup(alice, bob)
		kC1, rC1 := e.sendCountdownBundle(convC1, mhC1, alice, []*cdUser{bob}, 600)
		if rC1.Status != http.StatusOK || rC1.Body["countdown"] != "accepted" {
			t.Fatalf("carded start 1: %d %s", rC1.Status, rC1.Raw)
		}
		kC2, rC2 := e.sendCountdownBundle(convC2, mhC2, alice, []*cdUser{bob}, 600)
		if rC2.Status != http.StatusOK || rC2.Body["countdown"] != "accepted" {
			t.Fatalf("carded start 2: %d %s", rC2.Status, rC2.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key IN ($1, $2)`, kC1, kC2); n != 2 {
			t.Fatalf("carded targets = %d, want 2", n)
		}
		e.drainCountdowns(ctx)
		e.drainPushes(ctx)
		e.push.Reset()

		// A 3rd carded attempt hits RunningPerSender (2): answered "skipped",
		// inserts a card-less row (no targets/jobs, normal alert push) that still
		// blocks another member in that chat.
		convC3, mhC3 := e.createGroup(alice, bob)
		kOver, rOver := e.sendCountdownBundle(convC3, mhC3, alice, []*cdUser{bob}, 600)
		if rOver.Status != http.StatusOK || rOver.Body["countdown"] != "skipped" {
			t.Fatalf("3rd carded start over running cap: %d %s", rOver.Status, rOver.Raw)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, kOver); st != "running" {
			t.Fatalf("kOver state = %s, want running", st)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, kOver); n != 0 {
			t.Fatalf("kOver targets = %d, want 0", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, kOver); n != 0 {
			t.Fatalf("kOver jobs = %d, want 0", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after running-cap start: n=%d err=%v", n, err)
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce after running-cap start: n=%d err=%v", n, err)
		}
		if aps := cdAPS(t, e.push.Sent()[0].N.Payload); aps["interruption-level"] != "active" || aps["sound"] != "default" {
			t.Fatalf("bob push on running-cap start not active: %s", e.push.Sent()[0].N.Payload)
		}
		kBobBlocked, rBob := e.sendCountdownBundle(convC3, mhC3, bob, []*cdUser{alice}, 600)
		if rBob.Status != http.StatusOK || rBob.Body["countdown"] != "skipped" {
			t.Fatalf("bob start in convC3 while kOver runs: %d %s", rBob.Status, rBob.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, kBobBlocked); n != 0 {
			t.Fatalf("bob blocked start inserted row: %d", n)
		}

		// Cancelling one carded row frees a card slot even while 3 card-less rows
		// (2 untagged + kOver) remain running.
		rc := e.sendCountdownChangeBundle(convC1, mhC1, alice, []*cdUser{bob}, map[string]any{"key": kC1, "cancel": true})
		if rc.Status != http.StatusOK || rc.Body["countdown"] != "accepted" {
			t.Fatalf("cancel kC1: %d %s", rc.Status, rc.Raw)
		}
		e.drainCountdowns(ctx)
		e.push.Reset()

		convC4, mhC4 := e.createGroup(alice, bob)
		kC3, rC3 := e.sendCountdownBundle(convC4, mhC4, alice, []*cdUser{bob}, 600)
		if rC3.Status != http.StatusOK || rC3.Body["countdown"] != "accepted" {
			t.Fatalf("new carded start after cancel: %d %s", rC3.Status, rC3.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, kC3); n != 1 {
			t.Fatalf("kC3 targets = %d, want 1", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce kC3: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != bobTok {
			t.Fatalf("kC3 push-to-start: got %d pushes, want 1 to bob", len(sent))
		}
	})

	t.Run("extend_and_cancel_cardless_row_then_new_start_accepted", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		aliceTok := strings.Repeat("a9", 32)
		bobTok := strings.Repeat("b9", 32)
		if r := e.putPush(alice, "production", map[string]any{"activity_token": aliceTok, "activity_tag": "aliceTag_9"}); r.Status != http.StatusNoContent {
			t.Fatalf("put alice: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(bob, "production", map[string]any{"activity_token": bobTok, "activity_tag": "bobTag_9"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv1, mh1 := e.createGroup(alice, bob)
		conv2, mh2 := e.createGroup(alice, bob)
		conv3, mh3 := e.createGroup(alice, bob)

		// Fill Alice's 2-card running allowance in conv1 and conv2 so conv3 gets a
		// card-less row.
		if _, r := e.sendCountdownBundle(conv1, mh1, alice, []*cdUser{bob}, 600); r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start conv1: %d %s", r.Status, r.Raw)
		}
		if _, r := e.sendCountdownBundle(conv2, mh2, alice, []*cdUser{bob}, 600); r.Status != http.StatusOK || r.Body["countdown"] != "accepted" {
			t.Fatalf("start conv2: %d %s", r.Status, r.Raw)
		}
		e.drainCountdowns(ctx)
		e.push.Reset()

		k3, r3 := e.sendCountdownBundle(conv3, mh3, alice, []*cdUser{bob}, 600)
		if r3.Status != http.StatusOK || r3.Body["countdown"] != "skipped" {
			t.Fatalf("card-less start in conv3: %d %s", r3.Status, r3.Raw)
		}
		var endsBefore time.Time
		if err := e.app.Pool.QueryRow(ctx, `SELECT ends_at FROM countdowns WHERE key = $1`, k3).Scan(&endsBefore); err != nil {
			t.Fatalf("read k3 ends_at: %v", err)
		}

		// +5 updates ends_at and extensions on the card-less row without queueing jobs.
		rext := e.sendCountdownChangeBundle(conv3, mh3, alice, []*cdUser{bob}, map[string]any{"key": k3, "add_s": 300})
		if rext.Status != http.StatusOK || rext.Body["countdown"] != "accepted" {
			t.Fatalf("+5 on card-less row: %d %s", rext.Status, rext.Raw)
		}
		var endsAfter time.Time
		var ext int
		if err := e.app.Pool.QueryRow(ctx, `SELECT ends_at, extensions FROM countdowns WHERE key = $1`, k3).Scan(&endsAfter, &ext); err != nil {
			t.Fatalf("read k3 after +5: %v", err)
		}
		if ext != 1 || !endsAfter.Equal(endsBefore.Add(300*time.Second)) {
			t.Fatalf("after +5: ext=%d ends=%s, want 1/%s", ext, endsAfter, endsBefore.Add(300*time.Second))
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, k3); n != 0 {
			t.Fatalf("k3 jobs after +5 = %d, want 0", n)
		}

		// Past the original 600s end (but before the extended 900s end), k3 still
		// blocks another member from starting in conv3.
		e.clock.Advance(650 * time.Second)
		e.drainCountdowns(ctx)
		e.push.Reset()
		kBlocked, rBlk := e.sendCountdownBundle(conv3, mh3, bob, []*cdUser{alice}, 600)
		if rBlk.Status != http.StatusOK || rBlk.Body["countdown"] != "skipped" {
			t.Fatalf("bob start during extended card-less window: %d %s", rBlk.Status, rBlk.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, kBlocked); n != 0 {
			t.Fatalf("blocked bob start inserted row: %d", n)
		}

		// Cancel ends the card-less row without queueing jobs, and a new start
		// right after is accepted with its push-to-start.
		rc := e.sendCountdownChangeBundle(conv3, mh3, alice, []*cdUser{bob}, map[string]any{"key": k3, "cancel": true})
		if rc.Status != http.StatusOK || rc.Body["countdown"] != "accepted" {
			t.Fatalf("cancel card-less row: %d %s", rc.Status, rc.Raw)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k3); st != "cancelled" {
			t.Fatalf("k3 state after cancel = %s, want cancelled", st)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, k3); n != 0 {
			t.Fatalf("k3 jobs after cancel = %d, want 0", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after cancel card-less: n=%d err=%v", n, err)
		}
		e.push.Reset()

		kNew, rNew := e.sendCountdownBundle(conv3, mh3, bob, []*cdUser{alice}, 600)
		if rNew.Status != http.StatusOK || rNew.Body["countdown"] != "accepted" {
			t.Fatalf("new start after card-less cancel: %d %s", rNew.Status, rNew.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, kNew); n != 1 {
			t.Fatalf("kNew targets = %d, want 1", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce kNew: n=%d err=%v", n, err)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != aliceTok {
			t.Fatalf("kNew push-to-start: got %d pushes, want 1 to alice", len(sent))
		}
		if attrs := cdAPS(t, sent[0].N.Payload)["attributes"].(map[string]any); attrs["c"] != kNew {
			t.Fatalf("kNew push-to-start key = %v, want %s", attrs["c"], kNew)
		}
	})

	t.Run("channel_breaker_inserts_cardless_row_and_blocks_other_member", func(t *testing.T) {
		e := newCDEnv(t)
		alice, bob := e.user("alice"), e.user("bob")
		if r := e.putPush(alice, "production", map[string]any{"activity_token": strings.Repeat("aa", 32), "activity_tag": "aliceTag_brk"}); r.Status != http.StatusNoContent {
			t.Fatalf("put alice: %d %s", r.Status, r.Raw)
		}
		if r := e.putPush(bob, "production", map[string]any{"activity_token": strings.Repeat("bb", 32), "activity_tag": "bobTag_brk"}); r.Status != http.StatusNoContent {
			t.Fatalf("put bob: %d %s", r.Status, r.Raw)
		}
		conv, memHash := e.createGroup(alice, bob)

		// Fill countdown_channels to the breaker threshold.
		now := e.clock.Now()
		e.exec(`INSERT INTO countdown_channels (environment, channel_id, created_at, expires_at)
			SELECT 'production', 'brk-' || g, $1, $2 FROM generate_series(1, $3) g`,
			now, now.Add(countdowns.Life), countdowns.ChannelBreaker)

		k1, r1 := e.sendCountdownBundle(conv, memHash, alice, []*cdUser{bob}, 600)
		if r1.Status != http.StatusOK || r1.Body["countdown"] != "skipped" {
			t.Fatalf("start at channel breaker: %d %s", r1.Status, r1.Raw)
		}
		if st := e.str(`SELECT state FROM countdowns WHERE key = $1`, k1); st != "running" {
			t.Fatalf("breaker k1 state = %s, want running", st)
		}
		if n := e.count(`SELECT count(*) FROM countdown_starts WHERE sender = $1 AND NOT started`, alice.id); n != 1 {
			t.Fatalf("breaker countdown_starts started=false = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k1); n != 0 {
			t.Fatalf("breaker k1 targets = %d, want 0", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1`, k1); n != 0 {
			t.Fatalf("breaker k1 jobs = %d, want 0", n)
		}
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("CountdownOnce after breaker start: n=%d err=%v", n, err)
		}
		if n, err := e.app.Devs.PushOnce(ctx); err != nil || n != 1 {
			t.Fatalf("PushOnce after breaker start: n=%d err=%v", n, err)
		}
		if aps := cdAPS(t, e.push.Sent()[0].N.Payload); aps["interruption-level"] != "active" || aps["sound"] != "default" {
			t.Fatalf("bob push on breaker start not active: %s", e.push.Sent()[0].N.Payload)
		}
		e.push.Reset()

		// Bob's start in the same chat is blocked while Alice's breaker-skipped row runs.
		k2, r2 := e.sendCountdownBundle(conv, memHash, bob, []*cdUser{alice}, 600)
		if r2.Status != http.StatusOK || r2.Body["countdown"] != "skipped" {
			t.Fatalf("bob start while breaker card-less runs: %d %s", r2.Status, r2.Raw)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, k2); n != 0 {
			t.Fatalf("bob start inserted countdowns row: %d", n)
		}
	})
}
