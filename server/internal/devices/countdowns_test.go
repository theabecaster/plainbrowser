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

	t.Run("mixed_tagged_and_untagged", func(t *testing.T) {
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
		if n, err := e.app.Devs.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", n, err)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, carol.device); out != "no_tag" {
			t.Fatalf("carol outcome = %s, want no_tag", out)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.device); out != "sent" {
			t.Fatalf("bob outcome = %s, want sent", out)
		}
		sent := e.push.Sent()
		if len(sent) != 1 || sent[0].N.Token != bobTok {
			t.Fatalf("sent = %d pushes, want 1 to bob", len(sent))
		}
		var top map[string]any
		if err := json.Unmarshal(sent[0].N.Payload, &top); err != nil {
			t.Fatal(err)
		}
		aps := top["aps"].(map[string]any)
		attrs := aps["attributes"].(map[string]any)
		if len(attrs) != 3 || attrs["c"] != key || attrs["a"] != bobTag || attrs["o"] != countdowns.OriginPushed {
			t.Fatalf("attributes = %#v", attrs)
		}
		cs := aps["content-state"].(map[string]any)
		if len(cs) != 3 || cs["z"] != float64(0) || cs["w"] != aps["timestamp"] {
			t.Fatalf("content-state = %#v, timestamp = %#v", cs, aps["timestamp"])
		}
	})

	t.Run("only_untagged_sends_nothing_and_creates_no_channel", func(t *testing.T) {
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

	// (b) Left before the bundle -> never a target in countdown_targets and no APNs request.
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
		// Carol left before Alice sends the countdown bundle (only Alice and Bob remain in conversation_members).
		conv, memHash := e.createGroup(alice, bob)
		e.exec(`INSERT INTO former_members (conversation_id, account_id, through_version, removed_at) VALUES ($1, $2, 1, $3)`,
			conv, carol.id, e.clock.Now().Add(-time.Minute))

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
