package devices

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/countdowns"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/jobs"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/testpg"
)

// F5: applyCountdown excludes both former members (absent from
// conversation_members) and non-accepted members (state = 'request') even when
// their devices enter the candidate list directly. Removing either the whole
// conversation_members EXISTS predicate or its m.state = 'accepted' clause in
// applyCountdown causes this test to fail.
func TestApplyCountdownExcludesNonAcceptedAndFormerMembers(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	s := &Service{Pool: pool}
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)

	makeUser := func(handle string, withActivity bool) (acct, dev ids.ID) {
		t.Helper()
		acct, dev = ids.NewV4(), ids.NewV4()
		if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id)
			VALUES ($1, $2, 'active', $3, $4)`, acct, now.Add(-30*24*time.Hour), handle, acct[:]); err != nil {
			t.Fatal(err)
		}
		var actTok, actTag *string
		var actAt *time.Time
		if withActivity {
			tok := fmt.Sprintf("%064x", acct[:])
			tag := "tag_" + handle + "_0123456789"
			actTok, actTag, actAt = &tok, &tag, &now
		}
		if _, err := pool.Exec(ctx, `INSERT INTO devices (device_id, account_id, device_key, added_in, in_list, push_token, push_environment, activity_token, activity_token_at, activity_tag)
			VALUES ($1, $2, '\x01', 1, true, $3, 'production', $4, $5, $6)`,
			dev, acct, fmt.Sprintf("%064x", dev[:]), actTok, actAt, actTag); err != nil {
			t.Fatal(err)
		}
		return acct, dev
	}

	alice, aliceDev := makeUser("alice", false)
	bob, bobDev := makeUser("bob", true)
	carol, carolDev := makeUser("carol", true)
	dave, daveDev := makeUser("dave", true)

	convID := ids.NewV4()
	var memHash [32]byte
	copy(memHash[:], convID[:])
	if _, err := pool.Exec(ctx, `INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
		VALUES ($1, 'group', 2, $2, 1, $3)`, convID, memHash[:], now); err != nil {
		t.Fatal(err)
	}
	// Alice and Bob are accepted members; Dave is a non-accepted ('request')
	// member; Carol has left (present only in former_members).
	for _, m := range []struct {
		acct  ids.ID
		state string
	}{
		{alice, "accepted"},
		{bob, "accepted"},
		{dave, "request"},
	} {
		if _, err := pool.Exec(ctx, `INSERT INTO conversation_members (conversation_id, account_id, role, state)
			VALUES ($1, $2, 'member', $3)`, convID, m.acct, m.state); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := pool.Exec(ctx, `INSERT INTO former_members (conversation_id, account_id, through_version, removed_at)
		VALUES ($1, $2, 1, $3)`, convID, carol, now.Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}

	clientID := ids.NewV7(now)
	key := countdowns.Key(convID, alice, clientID)
	c := &conversation{ID: convID, Kind: "group", Version: 2, Hash: memHash[:], LastSeq: 1}
	b := &bundle{
		Bundle: protocol.Bundle{
			ClientID:     clientID,
			Conversation: convID,
			Envelopes: []protocol.Envelope{
				{Device: aliceDev, Class: protocol.ClassSelf, Notify: protocol.NotifyNone},
				{Device: bobDev, Class: protocol.ClassMessage, Notify: protocol.NotifyNormal},
				{Device: carolDev, Class: protocol.ClassMessage, Notify: protocol.NotifyNormal},
				{Device: daveDev, Class: protocol.ClassMessage, Notify: protocol.NotifyNormal},
			},
		},
		class: protocol.ClassMessage,
		cd:    &countdownMeta{start: &countdowns.Start{Key: key, Duration: 600}},
	}
	owner := map[ids.ID]ids.ID{
		aliceDev: alice,
		bobDev:   bob,
		carolDev: carol,
		daveDev:  dave,
	}
	// Leave d.request/blocked/muted empty so Bob, Carol and Dave all enter
	// applyCountdown's candidate slice and rely on the SQL membership check.
	d := &delivery{
		blocked: map[ids.ID]bool{},
		request: map[ids.ID]bool{},
		muted:   map[ids.ID]bool{},
	}

	var passive map[ids.ID]bool
	var ans string
	if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var err error
		passive, ans, err = s.applyCountdown(ctx, tx, c, b, d, alice, owner, 2, now)
		return err
	}); err != nil {
		t.Fatal(err)
	}

	if ans != countdownAccepted {
		t.Fatalf("answer = %q, want %q", ans, countdownAccepted)
	}
	if !passive[bobDev] || len(passive) != 1 {
		t.Fatalf("passive = %v, want only bob (%s)", passive, bobDev)
	}
	if passive[carolDev] {
		t.Fatal("former member carol was marked passive")
	}
	if passive[daveDev] {
		t.Fatal("request-state member dave was marked passive")
	}

	count := func(sql string, args ...any) int {
		t.Helper()
		var n int
		if err := pool.QueryRow(ctx, sql, args...).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	if n := count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bobDev); n != 1 {
		t.Fatalf("bob target count = %d, want 1", n)
	}
	if n := count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, carolDev); n != 0 {
		t.Fatalf("former member carol became a target: %d", n)
	}
	if n := count(`SELECT count(*) FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, daveDev); n != 0 {
		t.Fatalf("request-state member dave became a target: %d", n)
	}
	if n := count(`SELECT count(*) FROM countdown_device_starts WHERE device_id IN ($1, $2)`, carolDev, daveDev); n != 0 {
		t.Fatalf("excluded members consumed start quota: %d", n)
	}
}

type cdInternalUser struct {
	acct   ids.ID
	dev    ids.ID
	actTok string
	actTag string
	env    string
}

type cdInternalEnv struct {
	t    *testing.T
	pool *pgxpool.Pool
	clk  *clock.Fake
	push *apnstest.Fake
	svc  *Service
	seq  int64
}

func newCDInternalEnv(t *testing.T) *cdInternalEnv {
	t.Helper()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	pool := testpg.Pool(t)
	clk := clock.NewFake(now)
	push := apnstest.New(clk.Now)
	svc := &Service{
		Pool:      pool,
		Clock:     clk,
		Log:       slog.New(slog.NewTextHandler(io.Discard, nil)),
		Push:      push,
		PushTopic: "com.plainbrowser.app",
	}
	return &cdInternalEnv{t: t, pool: pool, clk: clk, push: push, svc: svc, seq: 1}
}

func (e *cdInternalEnv) exec(sql string, args ...any) {
	e.t.Helper()
	if _, err := e.pool.Exec(context.Background(), sql, args...); err != nil {
		e.t.Fatal(err)
	}
}

func (e *cdInternalEnv) count(sql string, args ...any) int {
	e.t.Helper()
	var n int
	if err := e.pool.QueryRow(context.Background(), sql, args...).Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func (e *cdInternalEnv) str(sql string, args ...any) string {
	e.t.Helper()
	var s *string
	if err := e.pool.QueryRow(context.Background(), sql, args...).Scan(&s); err != nil {
		e.t.Fatal(err)
	}
	if s == nil {
		return "<null>"
	}
	return *s
}

func (e *cdInternalEnv) user(handle, env string, withActivity bool) cdInternalUser {
	e.t.Helper()
	now := e.clk.Now()
	acct, dev := ids.NewV4(), ids.NewV4()
	e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id)
		VALUES ($1, $2, 'active', $3, $4)`, acct, now.Add(-30*24*time.Hour), handle, acct[:])
	var actTok, actTag *string
	var actAt *time.Time
	u := cdInternalUser{acct: acct, dev: dev, env: env}
	if withActivity {
		tok := fmt.Sprintf("%064x", dev[:])
		tag := "tag_" + handle + "_0123456789"
		actTok, actTag, actAt = &tok, &tag, &now
		u.actTok, u.actTag = tok, tag
	}
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, in_list, push_token, push_environment, activity_token, activity_token_at, activity_tag)
		VALUES ($1, $2, '\x01', 1, true, $3, $4, $5, $6, $7)`,
		dev, acct, fmt.Sprintf("%064x", acct[:]), env, actTok, actAt, actTag)
	return u
}

func (e *cdInternalEnv) group(members ...cdInternalUser) ids.ID {
	e.t.Helper()
	conv := ids.NewV4()
	var memHash [32]byte
	copy(memHash[:], conv[:])
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
		VALUES ($1, 'group', 1, $2, 1, $3)`, conv, memHash[:], e.clk.Now())
	for _, m := range members {
		e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role, state)
			VALUES ($1, $2, 'member', 'accepted')`, conv, m.acct)
	}
	return conv
}

func (e *cdInternalEnv) insertCountdown(conv ids.ID, sender cdInternalUser, durationS int, targets ...cdInternalUser) string {
	e.t.Helper()
	now := e.clk.Now()
	e.seq++
	clientID := ids.NewV7(now)
	key := countdowns.Key(conv, sender.acct, clientID)
	end := now.Add(time.Duration(durationS) * time.Second)
	expires := now.Add(countdowns.Life)
	e.exec(`INSERT INTO countdowns (key, conversation_id, sender, seq, at, duration_s, ends_at, expires_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, key, conv, sender.acct, e.seq, now, durationS, end, expires)
	for _, tgt := range targets {
		e.exec(`INSERT INTO countdown_targets (key, device_id, created_at) VALUES ($1, $2, $3)`, key, tgt.dev, now)
	}
	e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES
		($1, 'start', $2, $3), ($1, 'zero', $3, $4), ($1, 'end', $5, $4)`,
		key, now, end, expires, end.Add(countdowns.Settle))
	return key
}

func (e *cdInternalEnv) waitForAdvisoryLockWaiter(ctx context.Context, classID int32) {
	e.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		var waiting bool
		err := e.pool.QueryRow(ctx, `SELECT EXISTS (
			SELECT 1 FROM pg_locks
			WHERE database = (SELECT oid FROM pg_database WHERE datname = current_database())
			  AND locktype = 'advisory'
			  AND objsubid = 2
			  AND classid::bigint = $1
			  AND NOT granted
		)`, int64(classID)).Scan(&waiting)
		if err != nil {
			e.t.Fatal(err)
		}
		if waiting {
			return
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("timed out waiting for advisory lock waiter on class %d", classID)
		}
		timer := time.NewTimer(5 * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			e.t.Fatalf("context cancelled waiting for advisory lock waiter on class %d: %v", classID, ctx.Err())
		}
	}
}

func (e *cdInternalEnv) hasAdvisoryLock(ctx context.Context, classID int32) bool {
	e.t.Helper()
	var held bool
	err := e.pool.QueryRow(ctx, `SELECT EXISTS (
		SELECT 1 FROM pg_locks
		WHERE database = (SELECT oid FROM pg_database WHERE datname = current_database())
		  AND locktype = 'advisory'
		  AND objsubid = 2
		  AND classid::bigint = $1
		  AND granted
	)`, int64(classID)).Scan(&held)
	if err != nil {
		e.t.Fatal(err)
	}
	return held
}

func (e *cdInternalEnv) advisoryLockPIDs(ctx context.Context, classID int32, key string) []int32 {
	e.t.Helper()
	rows, err := e.pool.Query(ctx, `SELECT pid FROM pg_locks
		WHERE database = (SELECT oid FROM pg_database WHERE datname = current_database())
		  AND locktype = 'advisory'
		  AND objsubid = 2
		  AND classid::int4 = $1
		  AND objid::int4 = hashtext($2::text)
		  AND granted`, classID, key)
	if err != nil {
		e.t.Fatal(err)
	}
	pids, err := pgx.CollectRows(rows, pgx.RowTo[int32])
	if err != nil {
		e.t.Fatal(err)
	}
	return pids
}

func decodeInternalAPS(t *testing.T, payload []byte) map[string]any {
	t.Helper()
	var top map[string]any
	if err := json.Unmarshal(payload, &top); err != nil {
		t.Fatal(err)
	}
	return top["aps"].(map[string]any)
}

type decodedCountdownPush struct {
	e         int64
	z         int16
	w         int64
	ts        int64
	staleDate int64
}

func decodeInternalCountdownPush(t *testing.T, payload []byte) decodedCountdownPush {
	t.Helper()
	aps := decodeInternalAPS(t, payload)
	cs, ok := aps["content-state"].(map[string]any)
	if !ok {
		t.Fatalf("payload missing content-state: %v", aps)
	}
	getNum := func(m map[string]any, name string) int64 {
		t.Helper()
		v, ok := m[name].(float64)
		if !ok {
			t.Fatalf("payload missing numeric %q: %v", name, m)
		}
		return int64(v)
	}
	var staleDate int64
	if _, present := aps["stale-date"]; present {
		staleDate = getNum(aps, "stale-date")
	}
	return decodedCountdownPush{
		e:         getNum(cs, "e"),
		z:         int16(getNum(cs, "z")),
		w:         getNum(cs, "w"),
		ts:        getNum(aps, "timestamp"),
		staleDate: staleDate,
	}
}

// L3a item 0 + items 2 & 3 (plan §8 step 7a, §13.5 The publisher):
// (a) lease_expiry_fence_stops_stale_run: run A stalls before sending targets,
// its 60 s job lease expires, run B claims the job, finishes the start (with
// carol left in 'retry' at max attempts) and an update publishes a higher w;
// when run A resumes it must send no start with w < published_w (and stops
// once it sees the job fence is gone). On the old code run A cached its stamp
// before claiming targets and never re-checked the job fence, so it claimed
// carol and sent a push-to-start carrying the stale w < published_w.
// (b) rereads_published_content_under_publish_lock: while run A is paused with
// a still-valid fence, published (e, z, w) advances; when run A resumes it
// re-reads the current published content under the publish lock and sends it.
func TestCountdownStartAfterLeaseExpiryCarriesNewestContent(t *testing.T) {
	t.Run("lease_expiry_fence_stops_stale_run", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", true)
		conv := e.group(alice, bob, carol)
		base := e.clk.Now().Unix()

		key := e.insertCountdown(conv, alice, 600, bob, carol)
		// Run A takes attempt 4; run B takes attempt 5 (countdownMaxAttempts)
		// so run B closes the start job while carol remains in outcome='retry'.
		e.exec(`UPDATE countdown_jobs SET attempts = $2 WHERE key = $1 AND kind = 'start'`, key, countdownMaxAttempts-2)

		runAStalled := make(chan struct{})
		resumeRunA := make(chan struct{})
		var stalled atomic.Bool
		e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(runAStalled)
			select {
			case <-resumeRunA:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		runADone := make(chan onceRes, 1)
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runADone <- onceRes{n: n, err: err}
		}()
		var resumeOnce sync.Once
		resume := func() { resumeOnce.Do(func() { close(resumeRunA) }) }
		runAJoined := false
		defer func() {
			resume()
			if !runAJoined {
				select {
				case <-runADone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-runAStalled:
		case res := <-runADone:
			runAJoined = true
			t.Fatalf("run A finished before stalling: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for run A to stall")
		}

		// Expire run A's 60 s job lease and let run B claim the start job.
		e.clk.Advance(countdownLease + time.Second)
		e.push.SetRespond(func(_ int, _ apns.Environment, n apns.Notification) (apns.Result, error) {
			if n.Token == carol.actTok {
				return apns.Result{Status: http.StatusInternalServerError, Reason: "InternalServerError"}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("run B CountdownOnce: n=%d err=%v", n, err)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "sent" {
			t.Fatalf("bob outcome after run B = %s, want sent", out)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, carol.dev); out != "retry" {
			t.Fatalf("carol outcome after run B = %s, want retry", out)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'start' AND done_at IS NOT NULL`, key); n != 1 {
			t.Fatalf("start job not closed after run B: count=%d", n)
		}

		// Publish an extension (+5 min) with a higher w.
		e.push.SetRespond(nil)
		e.clk.Advance(2 * time.Second)
		now := e.clk.Now()
		e.exec(`UPDATE countdowns SET ends_at = ends_at + interval '300 seconds', extensions = extensions + 1 WHERE key = $1`, key)
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(time.Hour))
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("update CountdownOnce: n=%d err=%v", n, err)
		}
		var publishedW int64
		if err := e.pool.QueryRow(ctx, `SELECT published_w FROM countdowns WHERE key = $1`, key).Scan(&publishedW); err != nil {
			t.Fatal(err)
		}
		if publishedW <= base {
			t.Fatalf("published_w = %d, want > %d", publishedW, base)
		}
		var bcs []apnstest.ChannelOp
		for _, op := range e.push.Ops() {
			if op.Kind == "broadcast" {
				bcs = append(bcs, op)
			}
		}
		if len(bcs) != 1 {
			t.Fatalf("update broadcasts = %d, want 1", len(bcs))
		}
		bcAPS := decodeInternalAPS(t, bcs[0].B.Payload)
		if got := int64(bcAPS["timestamp"].(float64)); got != publishedW {
			t.Fatalf("broadcast timestamp = %d, want %d", got, publishedW)
		}

		sentBeforeResume := len(e.push.Sent())
		resume()
		var resA onceRes
		select {
		case resA = <-runADone:
			runAJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for run A to finish")
		}
		if resA.err != nil || resA.n != 1 {
			t.Fatalf("run A CountdownOnce: n=%d err=%v", resA.n, resA.err)
		}

		var pubE, pubW *int64
		var pubZ *int16
		if err := e.pool.QueryRow(ctx, `SELECT published_e, published_z, published_w FROM countdowns WHERE key = $1`, key).
			Scan(&pubE, &pubZ, &pubW); err != nil {
			t.Fatal(err)
		}
		if pubE == nil || pubZ == nil || pubW == nil {
			t.Fatalf("countdowns published columns nil after update: e=%v z=%v w=%v", pubE, pubZ, pubW)
		}
		sentAfter := e.push.Sent()[sentBeforeResume:]
		for i, s := range sentAfter {
			got := decodeInternalCountdownPush(t, s.N.Payload)
			if got.e != *pubE || got.z != *pubZ {
				t.Fatalf("stale start %d sent after lease expiry: (e=%d, z=%d), want published (e=%d, z=%d)", i, got.e, got.z, *pubE, *pubZ)
			}
			if got.w < *pubW || got.ts < *pubW || got.w != got.ts {
				t.Fatalf("stale start %d sent after lease expiry: (w=%d, ts=%d), want w == ts >= published_w (%d)", i, got.w, got.ts, *pubW)
			}
		}
		if len(sentAfter) != 0 {
			t.Fatalf("stale run A sent %d start(s) after job fence was lost, want 0", len(sentAfter))
		}
	})

	t.Run("rereads_published_content_under_publish_lock", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)
		base := e.clk.Now().Unix()

		key := e.insertCountdown(conv, alice, 600, bob)

		runAStalled := make(chan struct{})
		resumeRunA := make(chan struct{})
		var stalled atomic.Bool
		e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(runAStalled)
			select {
			case <-resumeRunA:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		runADone := make(chan onceRes, 1)
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runADone <- onceRes{n: n, err: err}
		}()
		var resumeOnce sync.Once
		resume := func() { resumeOnce.Do(func() { close(resumeRunA) }) }
		runAJoined := false
		defer func() {
			resume()
			if !runAJoined {
				select {
				case <-runADone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-runAStalled:
		case res := <-runADone:
			runAJoined = true
			t.Fatalf("run A finished before stalling: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for run A to stall")
		}

		// Seed a published tuple distinguishable from both the current clock
		// (base+5) and the row's newer, unpublished ends_at (base+1200) while
		// run A's fence is still valid. If sendCountdownStartOne computed a
		// fresh stamp instead of reusing the published tuple, e, z, w,
		// stale-date and the DB columns would differ.
		e.clk.Advance(5 * time.Second)
		rowEndsAt := base + 1200
		wantE := base + 900
		wantZ := int16(1)
		wantW := base + 47
		e.exec(`UPDATE countdowns SET ends_at = $2, extensions = 2, published_e = $3, published_z = $4, published_w = $5 WHERE key = $1`,
			key, time.Unix(rowEndsAt, 0).UTC(), wantE, wantZ, wantW)

		resume()
		var resA onceRes
		select {
		case resA = <-runADone:
			runAJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for run A to finish")
		}
		if resA.err != nil || resA.n != 1 {
			t.Fatalf("run A CountdownOnce: n=%d err=%v", resA.n, resA.err)
		}
		var endsAt time.Time
		var pubE, pubW *int64
		var pubZ *int16
		if err := e.pool.QueryRow(ctx, `SELECT ends_at, published_e, published_z, published_w FROM countdowns WHERE key = $1`, key).
			Scan(&endsAt, &pubE, &pubZ, &pubW); err != nil {
			t.Fatal(err)
		}
		if pubE == nil || pubZ == nil || pubW == nil {
			t.Fatalf("countdowns published columns nil after run A: e=%v z=%v w=%v", pubE, pubZ, pubW)
		}
		if endsAt.Unix() != rowEndsAt || *pubE != wantE || *pubZ != wantZ || *pubW != wantW {
			t.Fatalf("countdowns row = (ends_at=%d, published_e=%d, published_z=%d, published_w=%d), want (ends_at=%d, e=%d, z=%d, w=%d)",
				endsAt.Unix(), *pubE, *pubZ, *pubW, rowEndsAt, wantE, wantZ, wantW)
		}
		sent := e.push.Sent()
		if len(sent) != 1 {
			t.Fatalf("sent = %d pushes, want 1", len(sent))
		}
		for i, s := range sent {
			got := decodeInternalCountdownPush(t, s.N.Payload)
			if got.e != wantE || got.z != wantZ || got.staleDate != wantE || s.N.Expiration.Unix() != wantE {
				t.Fatalf("start %d carried (e=%d, z=%d, stale-date=%d, exp=%d), want published (e=%d, z=%d)",
					i, got.e, got.z, got.staleDate, s.N.Expiration.Unix(), wantE, wantZ)
			}
			if got.w != wantW || got.ts != wantW {
				t.Fatalf("start %d carried (w=%d, ts=%d), want w == ts == %d",
					i, got.w, got.ts, wantW)
			}
		}
	})
}

// L3a test (a): account deletion started while a publisher call is in flight
// waits for that one call only, and no send happens after deletion commits.
func TestCountdownDeletionWaitsForOneCallThenNoSendAfter(t *testing.T) {
	t.Run("start_in_flight", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", true)
		dave := e.user("dave", "production", true)
		conv := e.group(alice, bob, carol, dave)

		key := e.insertCountdown(conv, alice, 600, bob, carol, dave)
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', 'Y2gt00000101', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

		inFlight := make(chan struct{})
		release := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(release) }) }
		var deleted atomic.Bool
		var sentAfterDelete atomic.Int32
		var stalled atomic.Bool
		e.push.SetRespond(func(_ int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
			if stalled.CompareAndSwap(false, true) {
				close(inFlight)
				select {
				case <-release:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			if deleted.Load() {
				sentAfterDelete.Add(1)
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		delDone := make(chan error, 1)
		runJoined, delStarted, delJoined := false, false, false
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
			if delStarted && !delJoined {
				select {
				case <-delDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-inFlight:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before call 1 entered: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for call 1 in flight")
		}

		delStarted = true
		go func() {
			err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				return deleteAccountCountdowns(ctx, tx, alice.acct, e.clk.Now())
			})
			if err == nil {
				deleted.Store(true)
			}
			delDone <- err
		}()

		e.waitForAdvisoryLockWaiter(ctx, db.AdvisoryClassCountdownPublish)
		select {
		case err := <-delDone:
			delJoined = true
			t.Fatalf("deletion completed while call 1 was still in flight: err=%v", err)
		default:
		}

		unlock()
		var delErr error
		select {
		case delErr = <-delDone:
			delJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for deleteAccountCountdowns")
		}
		if delErr != nil {
			t.Fatalf("deleteAccountCountdowns: %v", delErr)
		}
		var runRes onceRes
		select {
		case runRes = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for CountdownOnce")
		}
		if runRes.err != nil || runRes.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", runRes.n, runRes.err)
		}
		if sentAfterDelete.Load() != 0 {
			t.Fatalf("sent %d push(es) after deletion committed, want 0", sentAfterDelete.Load())
		}
		if len(e.push.Sent()) != 1 {
			t.Fatalf("total start pushes = %d, want 1 (the single in-flight call)", len(e.push.Sent()))
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("countdown row still present after deletion: %d", n)
		}
	})

	t.Run("channel_broadcast_in_flight", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key, now)
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at) VALUES
			($1, 'production', 'Y2gt00000102', $2, $3),
			($1, 'sandbox', 'Y2gt00000103', $2, $3)`, key, now, now.Add(countdowns.Life))
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(countdowns.Life))

		inFlight := make(chan struct{})
		release := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(release) }) }
		var deleted atomic.Bool
		var bcCount atomic.Int32
		var sentAfterDelete atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind != "broadcast" {
				return apns.Result{Status: http.StatusOK}, nil
			}
			if bcCount.Add(1) == 1 {
				close(inFlight)
				select {
				case <-release:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			if deleted.Load() {
				sentAfterDelete.Add(1)
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		delDone := make(chan error, 1)
		runJoined, delStarted, delJoined := false, false, false
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
			if delStarted && !delJoined {
				select {
				case <-delDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-inFlight:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before broadcast 1 entered: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for broadcast 1 in flight")
		}

		delStarted = true
		go func() {
			err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				return deleteAccountCountdowns(ctx, tx, alice.acct, e.clk.Now())
			})
			if err == nil {
				deleted.Store(true)
			}
			delDone <- err
		}()

		e.waitForAdvisoryLockWaiter(ctx, db.AdvisoryClassCountdownPublish)
		select {
		case err := <-delDone:
			delJoined = true
			t.Fatalf("deletion completed while broadcast 1 was still in flight: err=%v", err)
		default:
		}

		unlock()
		var delErr error
		select {
		case delErr = <-delDone:
			delJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for deleteAccountCountdowns")
		}
		if delErr != nil {
			t.Fatalf("deleteAccountCountdowns: %v", delErr)
		}
		var runRes onceRes
		select {
		case runRes = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for CountdownOnce")
		}
		if runRes.err != nil || runRes.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", runRes.n, runRes.err)
		}
		if sentAfterDelete.Load() != 0 {
			t.Fatalf("sent %d broadcast(s) after deletion committed, want 0", sentAfterDelete.Load())
		}
		if bcCount.Load() != 1 {
			t.Fatalf("total broadcasts = %d, want 1 (the single in-flight call)", bcCount.Load())
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("countdown row still present after deletion: %d", n)
		}
	})
}

// L3a test (b): expiry (SweepCountdowns, §13.5 row 10) while a publisher call
// is in flight waits for the publish lock, wins the next lock acquisition and
// deletes the countdown while the job's lease stays valid, and the publisher
// sees the missing row ("gone") on its next call and sends nothing more.
func TestCountdownExpiryUnderPublishLock(t *testing.T) {
	t.Run("start_in_flight", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", true)
		conv := e.group(alice, bob, carol)

		key := e.insertCountdown(conv, alice, 600, bob, carol)
		e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000151', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "start" {
			t.Fatalf("claimed %d jobs (%+v), want 1 start job", len(jobs), jobs)
		}
		startJob := jobs[0]

		inFlight := make(chan struct{})
		release := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(release) }) }
		var swept atomic.Bool
		var sentAfterSweep atomic.Int32
		var stalled atomic.Bool
		e.push.SetRespond(func(_ int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
			if stalled.CompareAndSwap(false, true) {
				close(inFlight)
				select {
				case <-release:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			if swept.Load() {
				sentAfterSweep.Add(1)
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type twoStepRes struct {
			s1, s2 startCallStep
			err    error
		}
		runDone := make(chan twoStepRes, 1)
		bobTarget := startTarget{device: bob.dev, token: bob.actTok, tag: bob.actTag, env: bob.env}
		carolTarget := startTarget{device: carol.dev, token: carol.actTok, tag: carol.actTag, env: carol.env}
		go func() {
			s1, err1 := e.svc.sendCountdownStartOne(ctx, startJob, key, bobTarget)
			if err1 != nil || s1.fenceLost || s1.stop != "" {
				runDone <- twoStepRes{s1: s1, err: err1}
				return
			}
			s2, err2 := e.svc.sendCountdownStartOne(ctx, startJob, key, carolTarget)
			runDone <- twoStepRes{s1: s1, s2: s2, err: err2}
		}()
		sweepDone := make(chan error, 1)
		runJoined, sweepStarted, sweepJoined := false, false, false
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
			if sweepStarted && !sweepJoined {
				select {
				case <-sweepDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-inFlight:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("start loop finished before call 1 entered: %+v", res)
		case <-ctx.Done():
			t.Fatal("timed out waiting for call 1 in flight")
		}

		// Expire the countdown and channel rows directly without advancing the
		// clock so the job's 60 s claim lease stays valid.
		expiredAt := e.clk.Now().Add(-time.Second)
		e.exec(`UPDATE countdowns SET expires_at = $2 WHERE key = $1`, key, expiredAt)
		e.exec(`UPDATE countdown_channels SET expires_at = $2 WHERE key = $1`, key, expiredAt)

		sweepStarted = true
		go func() {
			err := e.svc.SweepCountdowns(ctx)
			if err == nil {
				swept.Store(true)
			}
			sweepDone <- err
		}()

		e.waitForAdvisoryLockWaiter(ctx, db.AdvisoryClassCountdownPublish)
		select {
		case err := <-sweepDone:
			sweepJoined = true
			t.Fatalf("SweepCountdowns completed while call 1 was still in flight: err=%v", err)
		default:
		}

		unlock()
		var sweepErr error
		select {
		case sweepErr = <-sweepDone:
			sweepJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for SweepCountdowns")
		}
		if sweepErr != nil {
			t.Fatalf("SweepCountdowns: %v", sweepErr)
		}
		var runRes twoStepRes
		select {
		case runRes = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for publisher calls")
		}
		if runRes.err != nil {
			t.Fatalf("publisher calls: %v", runRes.err)
		}
		if !runRes.s1.pushed || runRes.s1.fenceLost || runRes.s1.stop != "" {
			t.Fatalf("call 1 step = %+v, want pushed=true fenceLost=false stop=\"\" (lease must stay valid)", runRes.s1)
		}
		if runRes.s2.pushed || runRes.s2.fenceLost || runRes.s2.stop != "gone" {
			t.Fatalf("call 2 step = %+v, want pushed=false fenceLost=false stop=\"gone\" (sweep took next lock and deleted row)", runRes.s2)
		}
		if sentAfterSweep.Load() != 0 {
			t.Fatalf("sent %d push(es) after expiry committed, want 0", sentAfterSweep.Load())
		}
		if len(e.push.Sent()) != 1 {
			t.Fatalf("total start pushes = %d, want 1", len(e.push.Sent()))
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("expired countdown row still present: %d", n)
		}
	})

	t.Run("channel_broadcast_in_flight", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key, now)
		var chan1ID, chan2ID int64
		if err := e.pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000152', $2, $3) RETURNING id`, key, now, now.Add(countdowns.Life)).Scan(&chan1ID); err != nil {
			t.Fatal(err)
		}
		if err := e.pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'sandbox', 'Y2gt00000153', $2, $3) RETURNING id`, key, now, now.Add(countdowns.Life)).Scan(&chan2ID); err != nil {
			t.Fatal(err)
		}
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "update" {
			t.Fatalf("claimed %d jobs (%+v), want 1 update job", len(jobs), jobs)
		}
		updateJob := jobs[0]

		inFlight := make(chan struct{})
		release := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(release) }) }
		var swept atomic.Bool
		var bcCount atomic.Int32
		var sentAfterSweep atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "delete" {
				return apns.Result{Status: http.StatusNoContent}, nil
			}
			if op.Kind != "broadcast" {
				return apns.Result{Status: http.StatusOK}, nil
			}
			if bcCount.Add(1) == 1 {
				close(inFlight)
				select {
				case <-release:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			if swept.Load() {
				sentAfterSweep.Add(1)
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type twoStepRes struct {
			s1, s2 channelCallStep
			err    error
		}
		runDone := make(chan twoStepRes, 1)
		go func() {
			s1, err1 := e.svc.sendCountdownChannelOne(ctx, e.push, updateJob, key, chan1ID)
			if err1 != nil || s1.fenceLost || s1.stop != "" {
				runDone <- twoStepRes{s1: s1, err: err1}
				return
			}
			s2, err2 := e.svc.sendCountdownChannelOne(ctx, e.push, updateJob, key, chan2ID)
			runDone <- twoStepRes{s1: s1, s2: s2, err: err2}
		}()
		sweepDone := make(chan error, 1)
		runJoined, sweepStarted, sweepJoined := false, false, false
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
			if sweepStarted && !sweepJoined {
				select {
				case <-sweepDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-inFlight:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("channel loop finished before broadcast 1 entered: %+v", res)
		case <-ctx.Done():
			t.Fatal("timed out waiting for broadcast 1 in flight")
		}

		// Expire the countdown and channel rows directly without advancing the
		// clock so the job's 60 s claim lease stays valid.
		expiredAt := e.clk.Now().Add(-time.Second)
		e.exec(`UPDATE countdowns SET expires_at = $2 WHERE key = $1`, key, expiredAt)
		e.exec(`UPDATE countdown_channels SET expires_at = $2 WHERE key = $1`, key, expiredAt)

		sweepStarted = true
		go func() {
			err := e.svc.SweepCountdowns(ctx)
			if err == nil {
				swept.Store(true)
			}
			sweepDone <- err
		}()

		e.waitForAdvisoryLockWaiter(ctx, db.AdvisoryClassCountdownPublish)
		select {
		case err := <-sweepDone:
			sweepJoined = true
			t.Fatalf("SweepCountdowns completed while broadcast 1 was still in flight: err=%v", err)
		default:
		}

		unlock()
		var sweepErr error
		select {
		case sweepErr = <-sweepDone:
			sweepJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for SweepCountdowns")
		}
		if sweepErr != nil {
			t.Fatalf("SweepCountdowns: %v", sweepErr)
		}
		var runRes twoStepRes
		select {
		case runRes = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for publisher calls")
		}
		if runRes.err != nil {
			t.Fatalf("publisher calls: %v", runRes.err)
		}
		if !runRes.s1.pushed || runRes.s1.fenceLost || runRes.s1.stop != "" {
			t.Fatalf("broadcast 1 step = %+v, want pushed=true fenceLost=false stop=\"\" (lease must stay valid)", runRes.s1)
		}
		if runRes.s2.pushed || runRes.s2.fenceLost || runRes.s2.stop != "gone" {
			t.Fatalf("broadcast 2 step = %+v, want pushed=false fenceLost=false stop=\"gone\" (sweep took next lock and deleted row)", runRes.s2)
		}
		if sentAfterSweep.Load() != 0 {
			t.Fatalf("sent %d broadcast(s) after expiry committed, want 0", sentAfterSweep.Load())
		}
		if bcCount.Load() != 1 {
			t.Fatalf("total broadcasts = %d, want 1", bcCount.Load())
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("expired countdown row still present: %d", n)
		}
	})
}

// L3a test (c): two different concurrent publisher jobs on the same countdown
// key (a push-to-start job and a channel broadcast job) never have two outside
// calls in flight at once (max concurrent calls per key == 1 across both
// Push.Send and Broadcast), and both hold and contend on the countdown's
// publish advisory lock.
func TestCountdownPublishLockOneCallAtATime(t *testing.T) {
	t.Run("channel_blocks_start", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		// Close the initial start job so runCountdownChannel proceeds past its
		// start-pending check and enters sendCountdownChannelOne.
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key, now)
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', 'Y2gt00000201', $2, $3)`, key, now, now.Add(countdowns.Life))
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at)
			VALUES ($1, 'update', $2, $3)`, key, now, now.Add(countdowns.Life))

		updateJobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(updateJobs) != 1 || updateJobs[0].Kind != "update" {
			t.Fatalf("claimed %d jobs (%+v), want 1 update job", len(updateJobs), updateJobs)
		}
		updateJob := updateJobs[0]

		tokToKey := map[string]string{bob.actTok: key}
		chanToKey := map[string]string{"Y2gt00000201": key}
		var mu sync.Mutex
		inFlight := map[string]int{}
		maxInFlight := map[string]int{}
		totalCalls := map[string]int{}
		startCalls := 0
		bcCalls := 0

		bcInFlight := make(chan struct{})
		releaseBC := make(chan struct{})
		startInFlight := make(chan struct{})
		releaseStart := make(chan struct{})
		var releaseBCOnce, releaseStartOnce sync.Once
		unlockBC := func() { releaseBCOnce.Do(func() { close(releaseBC) }) }
		unlockStart := func() { releaseStartOnce.Do(func() { close(releaseStart) }) }
		var bcStalled, startStalled atomic.Bool

		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind != "broadcast" {
				if op.Kind == "create" {
					return apns.Result{Status: http.StatusCreated}, nil
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			k := chanToKey[op.Channel]
			mu.Lock()
			inFlight[k]++
			bcCalls++
			totalCalls[k]++
			if inFlight[k] > maxInFlight[k] {
				maxInFlight[k] = inFlight[k]
			}
			mu.Unlock()
			defer func() {
				mu.Lock()
				inFlight[k]--
				mu.Unlock()
			}()
			if bcStalled.CompareAndSwap(false, true) {
				close(bcInFlight)
				select {
				case <-releaseBC:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		e.push.SetRespond(func(_ int, _ apns.Environment, n apns.Notification) (apns.Result, error) {
			k := tokToKey[n.Token]
			mu.Lock()
			inFlight[k]++
			startCalls++
			totalCalls[k]++
			if inFlight[k] > maxInFlight[k] {
				maxInFlight[k] = inFlight[k]
			}
			mu.Unlock()
			defer func() {
				mu.Lock()
				inFlight[k]--
				mu.Unlock()
			}()
			if startStalled.CompareAndSwap(false, true) {
				close(startInFlight)
				select {
				case <-releaseStart:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		chanDone := make(chan error, 1)
		startDone := make(chan error, 1)
		chanStarted, chanJoined := false, false
		startStarted, startJoined := false, false
		defer func() {
			unlockBC()
			unlockStart()
			if chanStarted && !chanJoined {
				select {
				case <-chanDone:
				case <-ctx.Done():
				}
			}
			if startStarted && !startJoined {
				select {
				case <-startDone:
				case <-ctx.Done():
				}
			}
		}()

		chanStarted = true
		go func() {
			chanDone <- e.svc.runCountdownChannel(ctx, updateJob)
		}()

		select {
		case <-bcInFlight:
		case err := <-chanDone:
			chanJoined = true
			t.Fatalf("runCountdownChannel finished before broadcast entered: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for broadcast in flight")
		}
		if !e.hasAdvisoryLock(ctx, db.AdvisoryClassCountdownPublish) {
			t.Fatal("sendCountdownChannelOne did not hold publish lock during Broadcast")
		}

		// While Broadcast is held under the session publish lock, no countdowns
		// row lock is held: an UPDATE of an unrelated column on countdowns and
		// an INSERT into countdown_jobs (FK -> countdowns) must both complete
		// within 2 s without blocking.
		writeCtx, writeCancel := context.WithTimeout(ctx, 2*time.Second)
		if _, err := e.pool.Exec(writeCtx, `UPDATE countdowns SET pushes = pushes + 1 WHERE key = $1`, key); err != nil {
			writeCancel()
			t.Fatalf("countdowns row UPDATE blocked while Broadcast was in flight: %v", err)
		}
		if _, err := e.pool.Exec(writeCtx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at)
			VALUES ($1, 'start', $2, $3)`, key, now, now.Add(600*time.Second)); err != nil {
			writeCancel()
			t.Fatalf("countdown_jobs INSERT blocked while Broadcast was in flight: %v", err)
		}
		writeCancel()

		// Claim the separate due start job while Broadcast is in flight.
		startJobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(startJobs) != 1 || startJobs[0].Kind != "start" {
			t.Fatalf("claimed %d jobs (%+v), want 1 start job", len(startJobs), startJobs)
		}
		startJob := startJobs[0]

		startStarted = true
		go func() {
			startDone <- e.svc.runCountdownStart(ctx, startJob)
		}()

		e.waitForAdvisoryLockWaiter(ctx, db.AdvisoryClassCountdownPublish)
		select {
		case err := <-startDone:
			startJoined = true
			t.Fatalf("runCountdownStart finished while Broadcast was still in flight: %v", err)
		default:
		}
		mu.Lock()
		gotStartWhileBC := startCalls
		mu.Unlock()
		if gotStartWhileBC != 0 {
			t.Fatalf("Push.Send entered while Broadcast was in flight: startCalls=%d", gotStartWhileBC)
		}

		unlockBC()
		select {
		case <-startInFlight:
		case err := <-startDone:
			startJoined = true
			t.Fatalf("runCountdownStart finished before Push.Send entered: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for Push.Send in flight")
		}
		if !e.hasAdvisoryLock(ctx, db.AdvisoryClassCountdownPublish) {
			t.Fatal("sendCountdownStartOne did not hold publish lock during Push.Send")
		}
		startWriteCtx, startWriteCancel := context.WithTimeout(ctx, 2*time.Second)
		if _, err := e.pool.Exec(startWriteCtx, `UPDATE countdowns SET pushes = pushes + 1 WHERE key = $1`, key); err != nil {
			startWriteCancel()
			t.Fatalf("countdowns row UPDATE blocked while Push.Send was in flight: %v", err)
		}
		startWriteCancel()

		unlockStart()
		select {
		case err := <-chanDone:
			chanJoined = true
			if err != nil {
				t.Fatalf("runCountdownChannel: %v", err)
			}
		case <-ctx.Done():
			t.Fatal("timed out waiting for runCountdownChannel")
		}
		select {
		case err := <-startDone:
			startJoined = true
			if err != nil {
				t.Fatalf("runCountdownStart: %v", err)
			}
		case <-ctx.Done():
			t.Fatal("timed out waiting for runCountdownStart")
		}

		mu.Lock()
		defer mu.Unlock()
		if startCalls != 1 || bcCalls != 1 || totalCalls[key] != 2 {
			t.Fatalf("calls = (start=%d, broadcast=%d, total=%d), want (1, 1, 2)", startCalls, bcCalls, totalCalls[key])
		}
		if maxInFlight[key] != 1 {
			t.Fatalf("max concurrent outside calls for key = %d, want 1", maxInFlight[key])
		}
	})

	t.Run("start_blocks_channel", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		var prodChanID int64
		if err := e.pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', 'Y2gt00000202', $2, $3) RETURNING id`,
			key, now, now.Add(countdowns.Life)).Scan(&prodChanID); err != nil {
			t.Fatal(err)
		}
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at)
			VALUES ($1, 'update', $2, $3)`, key, now, now.Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		var startJob, updateJob countdownJob
		var haveStart, haveUpdate bool
		for _, j := range jobs {
			switch j.Kind {
			case "start":
				startJob, haveStart = j, true
			case "update":
				updateJob, haveUpdate = j, true
			}
		}
		if len(jobs) != 2 || !haveStart || !haveUpdate {
			t.Fatalf("claimed %d jobs (start=%v update=%v), want 2 (1 start, 1 update)", len(jobs), haveStart, haveUpdate)
		}

		tokToKey := map[string]string{bob.actTok: key}
		chanToKey := map[string]string{"Y2gt00000202": key}
		var mu sync.Mutex
		inFlight := map[string]int{}
		maxInFlight := map[string]int{}
		totalCalls := map[string]int{}
		startCalls := 0
		bcCalls := 0

		startInFlight := make(chan struct{})
		releaseStart := make(chan struct{})
		bcInFlight := make(chan struct{})
		releaseBC := make(chan struct{})
		var releaseStartOnce, releaseBCOnce sync.Once
		unlockStart := func() { releaseStartOnce.Do(func() { close(releaseStart) }) }
		unlockBC := func() { releaseBCOnce.Do(func() { close(releaseBC) }) }
		var startStalled, bcStalled atomic.Bool

		e.push.SetRespond(func(_ int, _ apns.Environment, n apns.Notification) (apns.Result, error) {
			k := tokToKey[n.Token]
			mu.Lock()
			inFlight[k]++
			startCalls++
			totalCalls[k]++
			if inFlight[k] > maxInFlight[k] {
				maxInFlight[k] = inFlight[k]
			}
			mu.Unlock()
			defer func() {
				mu.Lock()
				inFlight[k]--
				mu.Unlock()
			}()
			if startStalled.CompareAndSwap(false, true) {
				close(startInFlight)
				select {
				case <-releaseStart:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind != "broadcast" {
				if op.Kind == "create" {
					return apns.Result{Status: http.StatusCreated}, nil
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			k := chanToKey[op.Channel]
			mu.Lock()
			inFlight[k]++
			bcCalls++
			totalCalls[k]++
			if inFlight[k] > maxInFlight[k] {
				maxInFlight[k] = inFlight[k]
			}
			mu.Unlock()
			defer func() {
				mu.Lock()
				inFlight[k]--
				mu.Unlock()
			}()
			if bcStalled.CompareAndSwap(false, true) {
				close(bcInFlight)
				select {
				case <-releaseBC:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		startDone := make(chan error, 1)
		chanDone := make(chan error, 1)
		startStarted, startJoined := false, false
		chanStarted, chanJoined := false, false
		defer func() {
			unlockStart()
			unlockBC()
			if startStarted && !startJoined {
				select {
				case <-startDone:
				case <-ctx.Done():
				}
			}
			if chanStarted && !chanJoined {
				select {
				case <-chanDone:
				case <-ctx.Done():
				}
			}
		}()

		startStarted = true
		go func() {
			startDone <- e.svc.runCountdownStart(ctx, startJob)
		}()

		select {
		case <-startInFlight:
		case err := <-startDone:
			startJoined = true
			t.Fatalf("runCountdownStart finished before Push.Send entered: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for Push.Send in flight")
		}
		if !e.hasAdvisoryLock(ctx, db.AdvisoryClassCountdownPublish) {
			t.Fatal("sendCountdownStartOne did not hold publish lock during Push.Send")
		}

		// While Push.Send is held under the session publish lock, no countdowns
		// row lock is held: an UPDATE of an unrelated column on countdowns and
		// an INSERT into countdown_jobs must both complete within 2 s.
		writeCtx, writeCancel := context.WithTimeout(ctx, 2*time.Second)
		if _, err := e.pool.Exec(writeCtx, `UPDATE countdowns SET pushes = pushes + 1 WHERE key = $1`, key); err != nil {
			writeCancel()
			t.Fatalf("countdowns row UPDATE blocked while Push.Send was in flight: %v", err)
		}
		if _, err := e.pool.Exec(writeCtx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at)
			VALUES ($1, 'update', $2, $3)`, key, now.Add(time.Hour), now.Add(countdowns.Life)); err != nil {
			writeCancel()
			t.Fatalf("countdown_jobs INSERT blocked while Push.Send was in flight: %v", err)
		}
		writeCancel()

		// Run sendCountdownChannelOne directly against the claimed update job
		// so it contends on the publish lock while the start push is in flight.
		chanStarted = true
		go func() {
			step, err := e.svc.sendCountdownChannelOne(ctx, e.push, updateJob, key, prodChanID)
			if err == nil && !step.pushed {
				err = fmt.Errorf("sendCountdownChannelOne did not push: %+v", step)
			}
			chanDone <- err
		}()

		e.waitForAdvisoryLockWaiter(ctx, db.AdvisoryClassCountdownPublish)
		select {
		case err := <-chanDone:
			chanJoined = true
			t.Fatalf("sendCountdownChannelOne finished while Push.Send was still in flight: %v", err)
		default:
		}
		mu.Lock()
		gotBCWhileStart := bcCalls
		mu.Unlock()
		if gotBCWhileStart != 0 {
			t.Fatalf("Broadcast entered while Push.Send was in flight: bcCalls=%d", gotBCWhileStart)
		}

		unlockStart()
		select {
		case <-bcInFlight:
		case err := <-chanDone:
			chanJoined = true
			t.Fatalf("sendCountdownChannelOne finished before Broadcast entered: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for Broadcast in flight")
		}
		if !e.hasAdvisoryLock(ctx, db.AdvisoryClassCountdownPublish) {
			t.Fatal("sendCountdownChannelOne did not hold publish lock during Broadcast")
		}
		bcWriteCtx, bcWriteCancel := context.WithTimeout(ctx, 2*time.Second)
		if _, err := e.pool.Exec(bcWriteCtx, `UPDATE countdowns SET pushes = pushes + 1 WHERE key = $1`, key); err != nil {
			bcWriteCancel()
			t.Fatalf("countdowns row UPDATE blocked while Broadcast was in flight: %v", err)
		}
		bcWriteCancel()

		unlockBC()
		select {
		case err := <-startDone:
			startJoined = true
			if err != nil {
				t.Fatalf("runCountdownStart: %v", err)
			}
		case <-ctx.Done():
			t.Fatal("timed out waiting for runCountdownStart")
		}
		select {
		case err := <-chanDone:
			chanJoined = true
			if err != nil {
				t.Fatalf("sendCountdownChannelOne: %v", err)
			}
		case <-ctx.Done():
			t.Fatal("timed out waiting for sendCountdownChannelOne")
		}

		mu.Lock()
		defer mu.Unlock()
		if startCalls != 1 || bcCalls != 1 || totalCalls[key] != 2 {
			t.Fatalf("calls = (start=%d, broadcast=%d, total=%d), want (1, 1, 2)", startCalls, bcCalls, totalCalls[key])
		}
		if maxInFlight[key] != 1 {
			t.Fatalf("max concurrent outside calls for key = %d, want 1", maxInFlight[key])
		}
	})
}

// L3a test (d): concurrent account deletion, publisher run, channel-lease
// conversion (storeChannel) and expiry on the same countdown keys across 1,000
// iterations never deadlock (no SQLSTATE 40P01) and finish within a 5-minute
// overall deadline.
func TestCountdownLockOrderNoDeadlock(t *testing.T) {
	const (
		iterations = 1000
		timeLimit  = 5 * time.Minute
	)
	ctx, cancel := context.WithTimeout(context.Background(), timeLimit)
	defer cancel()
	e := newCDInternalEnv(t)
	alice := e.user("alice", "production", false)
	bob := e.user("bob", "production", true)
	carol := e.user("carol", "sandbox", true)
	conv := e.group(alice, bob, carol)

	deadlocksBefore := db.Deadlocks()
	for iter := 0; iter < iterations; iter++ {
		if err := ctx.Err(); err != nil {
			t.Fatalf("TestCountdownLockOrderNoDeadlock exceeded %s deadline at iteration %d/%d: %v", timeLimit, iter, iterations, err)
		}
		e.push.Reset()

		now := e.clk.Now()
		end := now.Add(600 * time.Second)
		expires := now.Add(countdowns.Life)
		k2Expires := expires
		if iter%2 == 1 {
			k2Expires = now
		}

		k1 := countdowns.Key(conv, alice.acct, ids.NewV7(now))
		k2 := countdowns.Key(conv, alice.acct, ids.NewV7(now))
		if k2 < k1 {
			k1, k2 = k2, k1
		}
		e.seq += 2
		seq1, seq2 := e.seq-1, e.seq

		// Clean previous iteration and seed both countdowns in one pipelined
		// batch so 1,000 iterations stay cheap under -race.
		//
		// k1 has a live production channel, a pending sandbox reservation, and
		// a due update job; k2 has a pending production reservation and a due
		// start job. On odd iterations k2 is also expired so SweepCountdowns
		// races alongside deletion, publisher and storeChannel.
		var b pgx.Batch
		b.Queue(`DELETE FROM countdown_jobs`)
		b.Queue(`DELETE FROM countdown_channels`)
		b.Queue(`DELETE FROM countdowns`)
		b.Queue(`INSERT INTO countdowns (key, conversation_id, sender, seq, at, duration_s, ends_at, expires_at) VALUES
			($1, $3, $4, $5, $7, 600, $8, $9),
			($2, $3, $4, $6, $7, 600, $8, $10)`,
			k1, k2, conv, alice.acct, seq1, seq2, now, end, expires, k2Expires)
		b.Queue(`INSERT INTO countdown_targets (key, device_id, created_at) VALUES
			($1, $3, $5), ($1, $4, $5), ($2, $3, $5), ($2, $4, $5)`,
			k1, k2, bob.dev, carol.dev, now)
		b.Queue(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at, done_at, outcome) VALUES
			($1, 'start', $3, $4, $3, 'sent'),
			($1, 'zero', $4, $5, NULL, NULL),
			($1, 'end', $6, $5, NULL, NULL),
			($1, 'update', $3, $5, NULL, NULL),
			($2, 'start', $3, $4, NULL, NULL),
			($2, 'zero', $4, $5, NULL, NULL),
			($2, 'end', $6, $5, NULL, NULL)`,
			k1, k2, now, end, expires, end.Add(countdowns.Settle))
		b.Queue(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', $2, $3, $4)`,
			k1, fmt.Sprintf("Y2gtA%07d", iter), now, expires)
		b.Queue(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'sandbox', NULL, $2, $3) RETURNING id`,
			k1, now, expires)
		b.Queue(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', NULL, $2, $3) RETURNING id`,
			k2, now, expires)

		br := e.pool.SendBatch(ctx, &b)
		var intentK1, intentK2 int64
		var setupErr error
		for i := 0; i < 7; i++ {
			if _, err := br.Exec(); err != nil && setupErr == nil {
				setupErr = err
			}
		}
		if err := br.QueryRow().Scan(&intentK1); err != nil && setupErr == nil {
			setupErr = err
		}
		if err := br.QueryRow().Scan(&intentK2); err != nil && setupErr == nil {
			setupErr = err
		}
		if err := br.Close(); err != nil && setupErr == nil {
			setupErr = err
		}
		if setupErr != nil {
			if errors.Is(setupErr, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
				t.Fatalf("TestCountdownLockOrderNoDeadlock exceeded %s deadline during setup at iteration %d/%d: %v", timeLimit, iter, iterations, setupErr)
			}
			t.Fatalf("iteration %d setup failed: %v", iter, setupErr)
		}

		startCh := make(chan struct{})
		type taskErr struct {
			name string
			err  error
		}
		results := make(chan taskErr, 5)
		var wg sync.WaitGroup
		launch := func(name string, fn func() error) {
			wg.Add(1)
			go func() {
				defer wg.Done()
				select {
				case <-startCh:
				case <-ctx.Done():
					results <- taskErr{name: name, err: ctx.Err()}
					return
				}
				results <- taskErr{name: name, err: fn()}
			}()
		}

		launch("delete", func() error {
			return db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				return deleteAccountCountdowns(ctx, tx, alice.acct, now)
			})
		})
		launch("publish", func() error {
			_, err := e.svc.CountdownOnce(ctx)
			return err
		})
		launch("store_k2_prod", func() error {
			_, err := e.svc.storeChannel(ctx, intentK2, k2, string(apns.Production), fmt.Sprintf("Y2gtB%07d", iter))
			return err
		})
		launch("store_k1_sandbox", func() error {
			_, err := e.svc.storeChannel(ctx, intentK1, k1, string(apns.Sandbox), fmt.Sprintf("Y2gtC%07d", iter))
			return err
		})
		if iter%2 == 1 {
			launch("sweep", func() error {
				return e.svc.SweepCountdowns(ctx)
			})
		}

		close(startCh)
		done := make(chan struct{})
		go func() {
			wg.Wait()
			close(done)
		}()
		select {
		case <-done:
		case <-ctx.Done():
			t.Fatalf("TestCountdownLockOrderNoDeadlock exceeded %s deadline at iteration %d/%d: %v", timeLimit, iter, iterations, ctx.Err())
		}
		close(results)

		for r := range results {
			if r.err == nil {
				continue
			}
			var pg interface{ SQLState() string }
			if errors.As(r.err, &pg) && pg.SQLState() == "40P01" {
				t.Fatalf("iteration %d %s hit deadlock (SQLSTATE 40P01): %v", iter, r.name, r.err)
			}
			if errors.Is(r.err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
				t.Fatalf("TestCountdownLockOrderNoDeadlock exceeded %s deadline at iteration %d/%d (%s): %v", timeLimit, iter, iterations, r.name, r.err)
			}
			t.Fatalf("iteration %d %s failed: %v", iter, r.name, r.err)
		}
	}

	if got := db.Deadlocks() - deadlocksBefore; got != 0 {
		t.Fatalf("db.Tx retried %d deadlock(s) (SQLSTATE 40P01), want 0", got)
	}
}

// Trap 1 (session advisory lock leak): cancelling ctx mid-APNs call releases
// the session advisory lock and destroys the pooled connection; a second
// publisher call on the same key acquires the lock immediately (within 2 s)
// and pg_locks shows no leftover advisory lock for the key.
func TestCountdownPublishLockReleasedOnCancel(t *testing.T) {
	t.Run("start", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", true)
		conv := e.group(alice, bob, carol)

		key := e.insertCountdown(conv, alice, 600, bob, carol)
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', 'Y2gt00000301', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "start" {
			t.Fatalf("claimed %d jobs (%+v), want 1 start job", len(jobs), jobs)
		}
		startJob := jobs[0]

		run1Ctx, cancelRun1 := context.WithCancel(ctx)
		defer cancelRun1()
		call1InFlight := make(chan struct{})
		var callCount atomic.Int32
		e.push.SetRespond(func(_ int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
			if callCount.Add(1) == 1 {
				close(call1InFlight)
				select {
				case <-run1Ctx.Done():
					return apns.Result{}, run1Ctx.Err()
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		run1Done := make(chan error, 1)
		run1Joined := false
		go func() {
			run1Done <- e.svc.runCountdownStart(run1Ctx, startJob)
		}()
		defer func() {
			cancelRun1()
			if !run1Joined {
				select {
				case <-run1Done:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-call1InFlight:
		case err := <-run1Done:
			run1Joined = true
			t.Fatalf("run 1 finished before APNs call entered: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for run 1 APNs call in flight")
		}

		heldPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
		if len(heldPIDs) != 1 {
			t.Fatalf("advisory lock pids while call 1 in flight = %v, want 1", heldPIDs)
		}
		firstPID := heldPIDs[0]

		cancelRun1()
		select {
		case <-run1Done:
			run1Joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for run 1 to return after cancel")
		}

		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover advisory lock(s) for key after cancel (first pid %d): %v", firstPID, leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after cancel = %d, want 0", got)
		}
		e.waitBackendGone(ctx, firstPID)

		call2Ctx, cancelCall2 := context.WithTimeout(ctx, 2*time.Second)
		defer cancelCall2()
		if err := e.svc.runCountdownStart(call2Ctx, startJob); err != nil {
			t.Fatalf("second runCountdownStart after cancel: %v", err)
		}
		if got := callCount.Load(); got != 2 {
			t.Fatalf("total start APNs calls = %d, want 2", got)
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover advisory lock(s) after second run: %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after second run = %d, want 0", got)
		}
	})

	t.Run("channel_broadcast", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key, now)
		var chanID int64
		if err := e.pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', 'Y2gt00000302', $2, $3) RETURNING id`,
			key, now, now.Add(countdowns.Life)).Scan(&chanID); err != nil {
			t.Fatal(err)
		}
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "update" {
			t.Fatalf("claimed %d jobs (%+v), want 1 update job", len(jobs), jobs)
		}
		updateJob := jobs[0]

		run1Ctx, cancelRun1 := context.WithCancel(ctx)
		defer cancelRun1()
		bc1InFlight := make(chan struct{})
		var bcCount atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind != "broadcast" {
				return apns.Result{Status: http.StatusOK}, nil
			}
			if bcCount.Add(1) == 1 {
				close(bc1InFlight)
				select {
				case <-run1Ctx.Done():
					return apns.Result{}, run1Ctx.Err()
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		run1Done := make(chan error, 1)
		run1Joined := false
		go func() {
			run1Done <- e.svc.runCountdownChannel(run1Ctx, updateJob)
		}()
		defer func() {
			cancelRun1()
			if !run1Joined {
				select {
				case <-run1Done:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-bc1InFlight:
		case err := <-run1Done:
			run1Joined = true
			t.Fatalf("run 1 finished before Broadcast entered: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for run 1 Broadcast in flight")
		}

		heldPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
		if len(heldPIDs) != 1 {
			t.Fatalf("advisory lock pids while broadcast 1 in flight = %v, want 1", heldPIDs)
		}
		firstPID := heldPIDs[0]

		cancelRun1()
		select {
		case <-run1Done:
			run1Joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for run 1 to return after cancel")
		}

		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover advisory lock(s) for key after cancel (first pid %d): %v", firstPID, leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after cancel = %d, want 0", got)
		}
		e.waitBackendGone(ctx, firstPID)

		call2Ctx, cancelCall2 := context.WithTimeout(ctx, 2*time.Second)
		defer cancelCall2()
		step, err := e.svc.sendCountdownChannelOne(call2Ctx, e.push, updateJob, key, chanID)
		if err != nil {
			t.Fatalf("second sendCountdownChannelOne after cancel: %v", err)
		}
		if !step.pushed || bcCount.Load() != 2 {
			t.Fatalf("second broadcast step=%+v bcCount=%d, want pushed=true bcCount=2", step, bcCount.Load())
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover advisory lock(s) after second broadcast: %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after second broadcast = %d, want 0", got)
		}
	})
}

// Trap 2 (pool exhaustion): concurrent publish calls across distinct keys are
// capped below the pool size by a context-aware semaphore, leaving headroom so
// normal queries (SELECT 1) complete immediately while cap calls are blocked
// inside APNs.
func TestCountdownPublishCapLeavesPoolHeadroom(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	e := newCDInternalEnv(t)

	capN := e.svc.countdownPublishCap()
	poolMax := int(e.pool.Config().MaxConns)
	if capN < 1 || capN > poolMax-2 {
		t.Fatalf("publish cap = %d for pool max = %d, want 1 <= cap <= poolMax-2", capN, poolMax)
	}

	alice := e.user("alice", "production", false)
	bob := e.user("bob", "production", true)
	conv := e.group(alice, bob)

	total := capN + 1
	now := e.clk.Now()
	for i := 0; i < total; i++ {
		key := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', $2, $3, $4)`,
			key, fmt.Sprintf("Y2gt%08d", 400+i), now, now.Add(countdowns.Life))
	}

	var startJobs []countdownJob
	for len(startJobs) < total {
		batch, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(batch) == 0 {
			t.Fatalf("claimed %d start jobs, want %d", len(startJobs), total)
		}
		for _, j := range batch {
			if j.Kind == "start" {
				startJobs = append(startJobs, j)
			}
		}
	}

	var inFlight atomic.Int32
	var maxInFlight atomic.Int32
	entered := make(chan struct{}, total)
	release := make(chan struct{})
	var releaseOnce sync.Once
	unlockAll := func() { releaseOnce.Do(func() { close(release) }) }

	e.push.SetRespond(func(_ int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
		cur := inFlight.Add(1)
		for {
			prev := maxInFlight.Load()
			if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
				break
			}
		}
		entered <- struct{}{}
		defer inFlight.Add(-1)
		select {
		case <-release:
			return apns.Result{Status: http.StatusOK}, nil
		case <-ctx.Done():
			return apns.Result{}, ctx.Err()
		}
	})

	errs := make([]error, total)
	var wg sync.WaitGroup
	for i := 0; i < total; i++ {
		job := startJobs[i]
		wg.Add(1)
		go func() {
			defer wg.Done()
			errs[i] = e.svc.runCountdownStart(ctx, job)
		}()
	}
	allDone := make(chan struct{})
	joined := false
	go func() {
		wg.Wait()
		close(allDone)
	}()
	defer func() {
		unlockAll()
		if !joined {
			select {
			case <-allDone:
			case <-ctx.Done():
			}
		}
	}()

	for i := 0; i < capN; i++ {
		select {
		case <-entered:
		case <-allDone:
			joined = true
			t.Fatalf("all runs finished before %d calls entered APNs (errs=%v)", capN, errs)
		case <-ctx.Done():
			t.Fatalf("timed out waiting for %d/%d calls in flight", i+1, capN)
		}
	}

	// Confirm the (cap+1)th call stays queued behind the semaphore rather than
	// entering APNs or taking another pooled connection.
	timer := time.NewTimer(100 * time.Millisecond)
	select {
	case <-entered:
		timer.Stop()
		t.Fatalf("more than cap (%d) calls entered APNs concurrently (inFlight=%d, max=%d)",
			capN, inFlight.Load(), maxInFlight.Load())
	case <-timer.C:
	case <-ctx.Done():
		timer.Stop()
		t.Fatal(ctx.Err())
	}
	if got := inFlight.Load(); got != int32(capN) {
		t.Fatalf("in-flight calls = %d, want %d", got, capN)
	}
	if got := maxInFlight.Load(); got > int32(capN) {
		t.Fatalf("max in-flight calls = %d, want <= %d", got, capN)
	}

	// Normal pool traffic completes within 2 s while all cap publish calls are
	// blocked inside APNs.
	qctx, qcancel := context.WithTimeout(ctx, 2*time.Second)
	var one int
	err := e.pool.QueryRow(qctx, `SELECT 1`).Scan(&one)
	qcancel()
	if err != nil || one != 1 {
		t.Fatalf("SELECT 1 through pool while %d publish calls blocked: one=%d err=%v", capN, one, err)
	}

	// Waiting for a concurrency slot respects ctx cancellation/timeout.
	waitCtx, waitCancel := context.WithTimeout(ctx, 50*time.Millisecond)
	waitErr := e.svc.withCountdownPublishLock(waitCtx, "cap-wait-cancel-key", func(*pgxpool.Conn) (bool, error) {
		t.Error("publish lock callback ran while concurrency cap was full")
		return false, nil
	})
	waitCancel()
	if !errors.Is(waitErr, context.DeadlineExceeded) {
		t.Fatalf("withCountdownPublishLock while cap full: got %v, want context.DeadlineExceeded", waitErr)
	}

	unlockAll()
	select {
	case <-allDone:
		joined = true
	case <-ctx.Done():
		t.Fatal("timed out waiting for publisher calls to finish after release")
	}
	for i, err := range errs {
		if err != nil {
			t.Fatalf("publisher call %d failed: %v", i, err)
		}
	}
	if got := maxInFlight.Load(); got != int32(capN) {
		t.Fatalf("max concurrent in-flight calls = %d, want %d", got, capN)
	}
	if got := len(e.push.Sent()); got != total {
		t.Fatalf("total sent pushes = %d, want %d", got, total)
	}
	if got := e.pool.Stat().AcquiredConns(); got != 0 {
		t.Fatalf("acquired conns after all calls finished = %d, want 0", got)
	}
}

// J1c item 6 (Finding D): with DBMaxConns=4, the publish cap clamped to its
// maximum (DBMaxConns-2 = 2), one connection held as the scheduler's job lock,
// and all publish calls blocked inside DeleteChannel, a normal pool query
// (SELECT 1) must still complete within 2 s.
func TestCountdownPublishCapWithSchedulerLockLeavesHeadroom(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	pool, err := db.Open(ctx, testpg.URL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()

	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	clk := clock.NewFake(now)
	push := apnstest.New(clk.Now)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))

	const totalChannels = 3
	expiredAt := now.Add(-time.Minute)
	for i := 0; i < totalChannels; i++ {
		if _, err := pool.Exec(ctx, `INSERT INTO countdown_channels
			(key, publish_key, environment, channel_id, created_at, expires_at, final_e, final_z, final_w)
			VALUES (NULL, $1, 'production', $2, $3, $4, $5, 0, $5)`,
			fmt.Sprintf("sched-cap-key-%d", i),
			fmt.Sprintf("Y2gt%08d", 900+i),
			now.Add(-countdowns.Life-time.Minute),
			expiredAt,
			now.Unix()); err != nil {
			t.Fatal(err)
		}
	}

	var inFlight, maxInFlight atomic.Int32
	entered := make(chan struct{}, totalChannels)
	release := make(chan struct{})
	var releaseOnce sync.Once
	unlockAll := func() { releaseOnce.Do(func() { close(release) }) }

	bp := &ctxBlockingPush{
		Fake: push,
		onDeleteChannel: func(callCtx context.Context) (apns.Result, error) {
			cur := inFlight.Add(1)
			for {
				prev := maxInFlight.Load()
				if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
					break
				}
			}
			entered <- struct{}{}
			defer inFlight.Add(-1)
			select {
			case <-release:
				return apns.Result{Status: http.StatusNoContent}, nil
			case <-callCtx.Done():
				return apns.Result{}, callCtx.Err()
			case <-ctx.Done():
				return apns.Result{}, ctx.Err()
			}
		},
	}

	// Pass an override of DBMaxConns-1 (3) so runtime clamping enforces the
	// DBMaxConns-2 (2) maximum even when configured above it.
	svc := &Service{
		Pool:                        pool,
		Clock:                       clk,
		Log:                         log,
		Push:                        bp,
		Broadcast:                   bp,
		PushTopic:                   "com.plainbrowser.app",
		CountdownPublishConcurrency: 3,
	}
	capN := svc.countdownPublishCap()

	runner := jobs.New(pool, clk, log)
	runner.Add(jobs.Job{Name: "countdown_sweep", Interval: 10 * time.Minute, Run: svc.SweepCountdowns})

	sweepDone := make(chan error, 1)
	sweepJoined := false
	go func() {
		sweepDone <- runner.RunNow(ctx, "countdown_sweep")
	}()
	defer func() {
		unlockAll()
		if !sweepJoined {
			select {
			case <-sweepDone:
			case <-ctx.Done():
			}
		}
	}()

	for i := 0; i < capN; i++ {
		select {
		case <-entered:
		case err := <-sweepDone:
			sweepJoined = true
			t.Fatalf("countdown_sweep finished before %d deleteChannel calls entered APNs: %v", capN, err)
		case <-ctx.Done():
			t.Fatalf("timed out waiting for %d/%d deleteChannel calls in flight", i+1, capN)
		}
	}

	timer := time.NewTimer(100 * time.Millisecond)
	select {
	case <-entered:
		timer.Stop()
		t.Fatalf("more than cap (%d) deleteChannel calls entered APNs concurrently (inFlight=%d, max=%d)",
			capN, inFlight.Load(), maxInFlight.Load())
	case err := <-sweepDone:
		timer.Stop()
		sweepJoined = true
		t.Fatalf("countdown_sweep finished while deleteChannel calls were blocked: %v", err)
	case <-timer.C:
	case <-ctx.Done():
		timer.Stop()
		t.Fatal(ctx.Err())
	}

	// One connection is held by jobs.Runner for the countdown_sweep advisory
	// lock and capN connections are held by blocked DeleteChannel calls. A
	// normal pool query must still complete within 2 s.
	qctx, qcancel := context.WithTimeout(ctx, 2*time.Second)
	var one int
	qErr := pool.QueryRow(qctx, `SELECT 1`).Scan(&one)
	qcancel()
	if qErr != nil || one != 1 {
		t.Fatalf("SELECT 1 through 4-conn pool while scheduler lock + %d deleteChannel calls blocked: one=%d err=%v", capN, one, qErr)
	}
	if capN != 2 {
		t.Fatalf("countdownPublishCap() for DBMaxConns=4 = %d, want 2 (DBMaxConns-2)", capN)
	}

	unlockAll()
	select {
	case err = <-sweepDone:
		sweepJoined = true
	case <-ctx.Done():
		t.Fatal("timed out waiting for countdown_sweep to finish after release")
	}
	if err != nil {
		t.Fatalf("countdown_sweep: %v", err)
	}
	if got := maxInFlight.Load(); got != int32(capN) {
		t.Fatalf("max concurrent in-flight deleteChannel calls = %d, want %d", got, capN)
	}
	var remaining int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM countdown_channels`).Scan(&remaining); err != nil {
		t.Fatal(err)
	}
	if remaining != 0 {
		t.Fatalf("countdown_channels remaining after sweep = %d, want 0", remaining)
	}
	if got := pool.Stat().AcquiredConns(); got != 0 {
		t.Fatalf("acquired conns after sweep finished = %d, want 0", got)
	}
}

func (e *cdInternalEnv) waitBlockedByPID(ctx context.Context, lockPID int32) (waiterPID int32, query string) {
	e.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		err := e.pool.QueryRow(ctx, `SELECT pid, query FROM pg_stat_activity
			WHERE datname = current_database() AND $1 = ANY(pg_blocking_pids(pid))
			LIMIT 1`, lockPID).Scan(&waiterPID, &query)
		if err == nil {
			return waiterPID, query
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			e.t.Fatal(err)
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("timed out waiting for a backend blocked by pid %d", lockPID)
		}
		timer := time.NewTimer(5 * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			e.t.Fatalf("context done waiting for backend blocked by pid %d: %v", lockPID, ctx.Err())
		}
	}
}

func (e *cdInternalEnv) waitBackendGone(ctx context.Context, pid int32) {
	e.t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		var alive bool
		if err := e.pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = $1)`, pid).Scan(&alive); err != nil {
			e.t.Fatal(err)
		}
		if !alive {
			return
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("backend pid %d still alive in pg_stat_activity instead of destroyed", pid)
		}
		timer := time.NewTimer(10 * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			e.t.Fatalf("context done waiting for backend pid %d to exit: %v", pid, ctx.Err())
		}
	}
}

// B1 / J1a item 5: synchronize strictly after channel preparation via
// countdownStartBeforeTargets so the held countdowns row lock blocks
// sendCountdownStartOne's start fence itself (holding AdvisoryClassCountdownPublish
// and NOT AdvisoryClassCountdownChannel). A token takeover during that row-lock
// wait must yield no APNs push-to-start to the old token.
func TestCountdownStartTakeoverDuringStampLock(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	e := newCDInternalEnv(t)
	alice := e.user("alice", "production", false)
	bob := e.user("bob", "production", true)
	carol := e.user("carol", "production", false)

	sharedTok := strings.Repeat("51", 32)
	e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, "bobTag_b1")
	conv := e.group(alice, bob)
	key := e.insertCountdown(conv, alice, 600, bob)

	beforeTargets := make(chan struct{})
	releaseTargets := make(chan struct{})
	var releaseOnce sync.Once
	unlockTargets := func() { releaseOnce.Do(func() { close(releaseTargets) }) }
	var stalled atomic.Bool
	e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
		if k != key || !stalled.CompareAndSwap(false, true) {
			return
		}
		close(beforeTargets)
		select {
		case <-releaseTargets:
		case <-hookCtx.Done():
		case <-ctx.Done():
		}
	}

	type runRes struct {
		n   int
		err error
	}
	runCtx, cancelRun := context.WithCancel(ctx)
	defer cancelRun()
	done := make(chan runRes, 1)
	go func() {
		n, err := e.svc.CountdownOnce(runCtx)
		done <- runRes{n: n, err: err}
	}()
	waited := false
	var lockTx pgx.Tx
	defer func() {
		unlockTargets()
		if lockTx != nil {
			_ = lockTx.Rollback(ctx)
		}
		if !waited {
			cancelRun()
			select {
			case <-done:
			case <-ctx.Done():
			}
		}
	}()

	select {
	case <-beforeTargets:
	case res := <-done:
		waited = true
		t.Fatalf("CountdownOnce finished before channel preparation sync point: n=%d err=%v", res.n, res.err)
	case <-ctx.Done():
		t.Fatal("timed out waiting for countdownStartBeforeTargets")
	}

	// Channel preparation (channelFor) has already finished and committed.
	if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND channel_id IS NOT NULL`, key); n != 1 {
		t.Fatalf("prepared channel count = %d, want 1", n)
	}

	// Hold the countdowns row FOR UPDATE before releasing into sendCountdownStartOne.
	var err error
	lockTx, err = e.pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var lockPID int32
	if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
		t.Fatal(err)
	}
	if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdowns WHERE key = $1 FOR UPDATE`, key); err != nil {
		t.Fatal(err)
	}

	unlockTargets()

	waiterPID, query := e.waitBlockedByPID(ctx, lockPID)
	// Confirm the blocked backend is sendCountdownStartOne's start fence:
	// it already holds the session publish lock on key, holds NO channel
	// advisory lock (unlike channelFor), and is waiting on countdowns FOR UPDATE.
	pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
	if len(pubPIDs) != 1 || pubPIDs[0] != waiterPID {
		t.Fatalf("publish lock pids = %v, want [%d] (the start fence waiter)", pubPIDs, waiterPID)
	}
	if e.hasAdvisoryLock(ctx, db.AdvisoryClassCountdownChannel) {
		t.Fatal("blocked waiter holds AdvisoryClassCountdownChannel (blocked in channelFor instead of start fence)")
	}
	if !strings.Contains(query, "FROM countdowns WHERE key = $1 FOR UPDATE") {
		t.Fatalf("blocked waiter query = %q, want countdowns FOR UPDATE", query)
	}

	// While the start fence is blocked on the countdowns row lock, bob's target
	// must not be claimed yet.
	if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "<null>" {
		t.Fatalf("target claimed before start fence row lock acquired: outcome = %s, want <null>", out)
	}

	// Carol takes over Bob's activity_token while the start fence waits on the row.
	if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE devices SET activity_token = $2, activity_token_at = $3, activity_tag = $4 WHERE device_id = $1`,
			carol.dev, sharedTok, e.clk.Now(), "carolTag_b1"); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE devices SET activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
			WHERE activity_token = $2 AND device_id <> $1`, carol.dev, sharedTok)
		return err
	}); err != nil {
		t.Fatalf("carol takeover tx: %v", err)
	}
	if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, bob.dev); got != "<null>" {
		t.Fatalf("bob activity_token after takeover = %s, want <null>", got)
	}

	if err := lockTx.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	lockTx = nil

	var res runRes
	select {
	case res = <-done:
		waited = true
	case <-ctx.Done():
		t.Fatal("timed out waiting for CountdownOnce to finish")
	}
	if res.err != nil || res.n != 1 {
		t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
	}
	if len(e.push.Sent()) != 0 {
		t.Fatalf("expected 0 APNs pushes after takeover during start fence row lock, got %d", len(e.push.Sent()))
	}
	if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "no_token" {
		t.Fatalf("outcome = %s, want no_token", out)
	}
}

// J1a item 1: a purge job produced by real account deletion (DeleteAccountData
// -> deleteAccountCountdowns) retains the anonymous countdown key in
// countdown_channels.publish_key, runs both its end Broadcast and DeleteChannel
// through withCountdownPublishLock (taking the session publish lock and
// concurrency cap), and re-checks the job fence and channel row inside each
// fence transaction.
func TestCountdownPurgeFromDeletionUnderPublishLock(t *testing.T) {
	t.Run("stale_worker_a_suppressed_after_takeover", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		// Produce the purge job through real account deletion.
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, key); n != 0 {
			t.Fatalf("countdown row still exists after deletion: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND publish_key = $1`, key); n != 1 {
			t.Fatalf("detached channel missing retained publish_key: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_jobs WHERE kind = 'purge' AND done_at IS NULL`); n != 1 {
			t.Fatalf("purge job count after deletion = %d, want 1", n)
		}

		workerAStalled := make(chan struct{})
		resumeWorkerA := make(chan struct{})
		var resumeOnce sync.Once
		resume := func() { resumeOnce.Do(func() { close(resumeWorkerA) }) }
		var stalled atomic.Bool
		e.svc.countdownPurgeBeforeSend = func(hookCtx context.Context, _ int64) {
			if !stalled.CompareAndSwap(false, true) {
				return
			}
			close(workerAStalled)
			select {
			case <-resumeWorkerA:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		var workerBActive atomic.Bool
		var bBroadcastLocked, bDeleteLocked atomic.Bool
		var bBroadcastSem, bDeleteSem atomic.Bool
		var aOpsAfterResume atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if workerBActive.Load() {
				held := len(e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)) == 1
				semHeld := len(e.svc.countdownPublishSemaphore()) >= 1
				switch op.Kind {
				case "broadcast":
					bBroadcastLocked.Store(held)
					bBroadcastSem.Store(semHeld)
					return apns.Result{Status: http.StatusOK}, nil
				case "delete":
					bDeleteLocked.Store(held)
					bDeleteSem.Store(semHeld)
					return apns.Result{Status: http.StatusNoContent}, nil
				}
			} else {
				aOpsAfterResume.Add(1)
			}
			if op.Kind == "delete" {
				return apns.Result{Status: http.StatusNoContent}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type onceRes struct {
			n   int
			err error
		}
		workerADone := make(chan onceRes, 1)
		workerAJoined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			workerADone <- onceRes{n: n, err: err}
		}()
		defer func() {
			resume()
			if !workerAJoined {
				select {
				case <-workerADone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-workerAStalled:
		case res := <-workerADone:
			workerAJoined = true
			t.Fatalf("worker A finished before stalling: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for worker A to stall")
		}

		// Expire worker A's 60 s lease; worker B claims, broadcasts the end,
		// and deletes the channel — both under key's publish lock and cap.
		e.clk.Advance(countdownLease + time.Second)
		workerBActive.Store(true)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("worker B CountdownOnce: n=%d err=%v", n, err)
		}
		workerBActive.Store(false)

		if !bBroadcastLocked.Load() || !bBroadcastSem.Load() {
			t.Fatalf("worker B purge Broadcast: publishLock=%v semHeld=%v, want true, true", bBroadcastLocked.Load(), bBroadcastSem.Load())
		}
		if !bDeleteLocked.Load() || !bDeleteSem.Load() {
			t.Fatalf("worker B purge DeleteChannel: publishLock=%v semHeld=%v, want true, true", bDeleteLocked.Load(), bDeleteSem.Load())
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels`); n != 0 {
			t.Fatalf("channel rows left after worker B purge = %d, want 0", n)
		}
		opsBeforeResume := len(e.push.Ops())
		if opsBeforeResume != 2 {
			t.Fatalf("worker B channel ops = %d, want 2 (1 broadcast + 1 delete)", opsBeforeResume)
		}

		// Resume worker A: it must re-check the fence/row under the publish
		// lock and send nothing.
		resume()
		var resA onceRes
		select {
		case resA = <-workerADone:
			workerAJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for worker A to finish")
		}
		if resA.err != nil || resA.n != 1 {
			t.Fatalf("worker A CountdownOnce: n=%d err=%v", resA.n, resA.err)
		}
		if aOpsAfterResume.Load() != 0 || len(e.push.Ops()) != opsBeforeResume {
			t.Fatalf("stale worker A sent %d channel op(s) after takeover (total ops=%d, want %d)",
				aOpsAfterResume.Load(), len(e.push.Ops()), opsBeforeResume)
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover publish advisory lock(s): %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after purge = %d, want 0", got)
		}
	})

	t.Run("purge_respects_publish_concurrency_cap", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.svc.CountdownPublishConcurrency = 1
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND publish_key = $1`, key); n != 1 {
			t.Fatalf("detached channel missing retained publish_key: %d", n)
		}

		// Fill the single publish concurrency slot so purge must wait before
		// making any APNs Broadcast or DeleteChannel call.
		sem := e.svc.countdownPublishSemaphore()
		sem <- struct{}{}
		semReleased := false
		releaseSem := func() {
			if !semReleased {
				semReleased = true
				<-sem
			}
		}
		defer releaseSem()

		entered := make(chan string, 2)
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			entered <- op.Kind
			if op.Kind == "delete" {
				return apns.Result{Status: http.StatusNoContent}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type onceRes struct {
			n   int
			err error
		}
		done := make(chan onceRes, 1)
		joined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			done <- onceRes{n: n, err: err}
		}()
		defer func() {
			releaseSem()
			if !joined {
				select {
				case <-done:
				case <-ctx.Done():
				}
			}
		}()

		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case kind := <-entered:
			timer.Stop()
			t.Fatalf("purge %s bypassed publish concurrency cap while semaphore was full", kind)
		case res := <-done:
			timer.Stop()
			joined = true
			t.Fatalf("purge finished while semaphore was full: n=%d err=%v", res.n, res.err)
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			t.Fatal(ctx.Err())
		}

		releaseSem()
		var res onceRes
		select {
		case res = <-done:
			joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for purge after releasing semaphore")
		}
		if res.err != nil || res.n != 1 {
			t.Fatalf("purge CountdownOnce: n=%d err=%v", res.n, res.err)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels`); n != 0 {
			t.Fatalf("channels left after purge = %d, want 0", n)
		}
		if len(e.push.Ops()) != 2 {
			t.Fatalf("purge channel ops = %d, want 2 (broadcast + delete)", len(e.push.Ops()))
		}
	})
}

// J1c item 3 (Finding A): deleteChannel's own job fence inside its publish-lock
// transaction rejects both an expired lease after waiting on the channel row
// lock and a claim replaced by another worker while the detached ended channel
// remains present.
func TestCountdownPurgeDeleteJobFence(t *testing.T) {
	t.Run("expired_lease_after_channel_row_lock", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		// Leave the detached channel present with ended_at already set so
		// runCountdownPurge skips broadcast and enters deleteChannel directly.
		e.exec(`UPDATE countdown_channels SET ended_at = $1 WHERE key IS NULL AND publish_key = $2`, e.clk.Now(), key)

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "purge" {
			t.Fatalf("claimed %d jobs (%+v), want 1 purge job", len(jobs), jobs)
		}
		purgeJob := jobs[0]

		// 59 s into the 60 s lease: valid before waiting on the channel row.
		e.clk.Advance(countdownLease - time.Second)

		lockTx, err := e.pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
		}()
		var lockPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
			t.Fatal(err)
		}
		if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE id = $1 FOR UPDATE`, *purgeJob.Channel); err != nil {
			t.Fatal(err)
		}

		done := make(chan error, 1)
		joined := false
		go func() {
			done <- e.svc.runCountdownPurge(ctx, purgeJob)
		}()
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
			if !joined {
				select {
				case <-done:
				case <-ctx.Done():
				}
			}
		}()

		waiterPID, query := e.waitBlockedByPID(ctx, lockPID)
		if !strings.Contains(query, "FROM countdown_channels WHERE id = $1 FOR UPDATE") {
			t.Fatalf("blocked query = %q, want countdown_channels FOR UPDATE", query)
		}
		pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
		if len(pubPIDs) != 1 || pubPIDs[0] != waiterPID {
			t.Fatalf("publish lock pids = %v, want [%d]", pubPIDs, waiterPID)
		}

		// Advance 3 s (now 62 s > 60 s lease), then release the channel row.
		e.clk.Advance(3 * time.Second)
		if err := lockTx.Rollback(ctx); err != nil {
			t.Fatal(err)
		}
		lockTx = nil

		var runErr error
		select {
		case runErr = <-done:
			joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for runCountdownPurge")
		}
		if runErr != nil {
			t.Fatalf("runCountdownPurge: %v", runErr)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("purge called APNs (%d op(s): %+v) with expired lease in deleteChannel, want 0", len(e.push.Ops()), e.push.Ops())
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE id = $1 AND ended_at IS NOT NULL`, *purgeJob.Channel); n != 1 {
			t.Fatalf("detached ended channel row count = %d, want 1 (intact)", n)
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover publish advisory lock(s): %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after purge = %d, want 0", got)
		}
	})

	t.Run("claim_replaced_while_channel_present", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		e.exec(`UPDATE countdown_channels SET ended_at = $1 WHERE key IS NULL AND publish_key = $2`, e.clk.Now(), key)

		jobsA, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobsA) != 1 || jobsA[0].Kind != "purge" {
			t.Fatalf("worker A claimed %d jobs (%+v), want 1 purge job", len(jobsA), jobsA)
		}
		jobA := jobsA[0]

		lockTx, err := e.pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
		}()
		var lockPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
			t.Fatal(err)
		}
		if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE id = $1 FOR UPDATE`, *jobA.Channel); err != nil {
			t.Fatal(err)
		}

		doneA := make(chan error, 1)
		joinedA := false
		go func() {
			doneA <- e.svc.runCountdownPurge(ctx, jobA)
		}()
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
			if !joinedA {
				select {
				case <-doneA:
				case <-ctx.Done():
				}
			}
		}()

		waiterPID, query := e.waitBlockedByPID(ctx, lockPID)
		if !strings.Contains(query, "FROM countdown_channels WHERE id = $1 FOR UPDATE") {
			t.Fatalf("blocked query = %q, want countdown_channels FOR UPDATE", query)
		}
		pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
		if len(pubPIDs) != 1 || pubPIDs[0] != waiterPID {
			t.Fatalf("publish lock pids = %v, want [%d]", pubPIDs, waiterPID)
		}

		// Expire A's lease and let worker B reclaim the purge job while the
		// channel row stays present. B's claim refreshes claimed_at (so the
		// lease timestamp is fresh) and replaces claim (so only claim != jobA.Claim
		// fails A's fence).
		e.clk.Advance(countdownLease + time.Second)
		jobsB, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobsB) != 1 || jobsB[0].ID != jobA.ID || jobsB[0].Claim == jobA.Claim {
			t.Fatalf("worker B claim = %+v, want same job %d with distinct claim from %d", jobsB, jobA.ID, jobA.Claim)
		}
		jobB := jobsB[0]

		if err := lockTx.Rollback(ctx); err != nil {
			t.Fatal(err)
		}
		lockTx = nil

		var errA error
		select {
		case errA = <-doneA:
			joinedA = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for worker A runCountdownPurge")
		}
		if errA != nil {
			t.Fatalf("worker A runCountdownPurge: %v", errA)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("worker A called APNs (%d op(s): %+v) after claim replacement, want 0", len(e.push.Ops()), e.push.Ops())
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE id = $1 AND ended_at IS NOT NULL`, *jobA.Channel); n != 1 {
			t.Fatalf("detached ended channel row count after worker A = %d, want 1 (intact)", n)
		}

		// Worker B, holding the current claim, now deletes the channel cleanly.
		if err := e.svc.runCountdownPurge(ctx, jobB); err != nil {
			t.Fatalf("worker B runCountdownPurge: %v", err)
		}
		if ops := e.push.Ops(); len(ops) != 1 || ops[0].Kind != "delete" {
			t.Fatalf("worker B ops = %+v, want 1 delete op", ops)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE id = $1`, *jobA.Channel); n != 0 {
			t.Fatalf("detached channel row count after worker B = %d, want 0", n)
		}
	})
}

// J1a item 2: every call fence reads the authoritative clock (s.now()) AFTER
// acquiring its row lock(s). A job 59 s into its 60 s lease that waits 3 s for
// the row lock (fake clock advanced to 62 s while waiting) must reject the
// expired lease and send nothing.
func TestCountdownFenceUsesClockAfterRowLock(t *testing.T) {
	t.Run("start", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000501', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "start" {
			t.Fatalf("claimed %d jobs, want 1 start job", len(jobs))
		}
		startJob := jobs[0]

		// 59 s into the 60 s lease: valid before the row wait.
		e.clk.Advance(countdownLease - time.Second)

		lockTx, err := e.pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
		}()
		var lockPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
			t.Fatal(err)
		}
		if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdowns WHERE key = $1 FOR UPDATE`, key); err != nil {
			t.Fatal(err)
		}

		type stepRes struct {
			step startCallStep
			err  error
		}
		done := make(chan stepRes, 1)
		joined := false
		go func() {
			st, err := e.svc.sendCountdownStartOne(ctx, startJob, key, startTarget{
				device: bob.dev, token: bob.actTok, tag: bob.actTag, env: bob.env,
			})
			done <- stepRes{step: st, err: err}
		}()
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
			if !joined {
				select {
				case <-done:
				case <-ctx.Done():
				}
			}
		}()

		e.waitBlockedByPID(ctx, lockPID)
		// Advance 3 s while blocked on the countdowns row lock (now 62 s > 60 s lease).
		e.clk.Advance(3 * time.Second)

		if err := lockTx.Rollback(ctx); err != nil {
			t.Fatal(err)
		}
		lockTx = nil

		var res stepRes
		select {
		case res = <-done:
			joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for sendCountdownStartOne")
		}
		if res.err != nil {
			t.Fatalf("sendCountdownStartOne: %v", res.err)
		}
		if !res.step.fenceLost || res.step.pushed {
			t.Fatalf("start step = %+v, want fenceLost=true pushed=false", res.step)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("sent %d push(es) with expired lease after row lock, want 0", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "<null>" {
			t.Fatalf("target outcome = %s, want <null>", out)
		}
	})

	t.Run("start_device_lock", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000503', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "start" {
			t.Fatalf("claimed %d jobs, want 1 start job", len(jobs))
		}
		startJob := jobs[0]

		// 59 s into the 60 s lease: valid when countdowns is locked, before
		// waiting on Bob's devices row lock.
		e.clk.Advance(countdownLease - time.Second)

		lockTx, err := e.pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
		}()
		var lockPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
			t.Fatal(err)
		}
		if _, err := lockTx.Exec(ctx, `SELECT 1 FROM devices WHERE device_id = $1 FOR UPDATE`, bob.dev); err != nil {
			t.Fatal(err)
		}

		type stepRes struct {
			step startCallStep
			err  error
		}
		done := make(chan stepRes, 1)
		joined := false
		go func() {
			st, err := e.svc.sendCountdownStartOne(ctx, startJob, key, startTarget{
				device: bob.dev, account: bob.acct, token: bob.actTok, tag: bob.actTag, env: bob.env,
			})
			done <- stepRes{step: st, err: err}
		}()
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
			if !joined {
				select {
				case <-done:
				case <-ctx.Done():
				}
			}
		}()

		waiterPID, query := e.waitBlockedByPID(ctx, lockPID)
		if !strings.Contains(query, "FROM devices WHERE device_id = $1 FOR SHARE") {
			t.Fatalf("blocked query = %q, want devices FOR SHARE", query)
		}
		pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
		if len(pubPIDs) != 1 || pubPIDs[0] != waiterPID {
			t.Fatalf("publish lock pids = %v, want [%d]", pubPIDs, waiterPID)
		}

		// Advance 3 s while blocked on the devices row lock (now 62 s > 60 s lease).
		e.clk.Advance(3 * time.Second)

		if err := lockTx.Rollback(ctx); err != nil {
			t.Fatal(err)
		}
		lockTx = nil

		var res stepRes
		select {
		case res = <-done:
			joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for sendCountdownStartOne")
		}
		if res.err != nil {
			t.Fatalf("sendCountdownStartOne: %v", res.err)
		}
		if !res.step.fenceLost || res.step.pushed {
			t.Fatalf("start step = %+v, want fenceLost=true pushed=false", res.step)
		}
		if len(e.push.Sent()) != 0 {
			t.Fatalf("sent %d push(es) with expired lease after devices row lock, want 0", len(e.push.Sent()))
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "<null>" {
			t.Fatalf("target outcome = %s, want <null>", out)
		}
	})

	t.Run("channel", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key, now)
		var chanID int64
		if err := e.pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000502', $2, $3) RETURNING id`, key, now, now.Add(countdowns.Life)).Scan(&chanID); err != nil {
			t.Fatal(err)
		}
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "update" {
			t.Fatalf("claimed %d jobs, want 1 update job", len(jobs))
		}
		updateJob := jobs[0]

		e.clk.Advance(countdownLease - time.Second)

		lockTx, err := e.pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
		}()
		var lockPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
			t.Fatal(err)
		}
		if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdowns WHERE key = $1 FOR UPDATE`, key); err != nil {
			t.Fatal(err)
		}

		type stepRes struct {
			step channelCallStep
			err  error
		}
		done := make(chan stepRes, 1)
		joined := false
		go func() {
			st, err := e.svc.sendCountdownChannelOne(ctx, e.push, updateJob, key, chanID)
			done <- stepRes{step: st, err: err}
		}()
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
			if !joined {
				select {
				case <-done:
				case <-ctx.Done():
				}
			}
		}()

		e.waitBlockedByPID(ctx, lockPID)
		e.clk.Advance(3 * time.Second)

		if err := lockTx.Rollback(ctx); err != nil {
			t.Fatal(err)
		}
		lockTx = nil

		var res stepRes
		select {
		case res = <-done:
			joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for sendCountdownChannelOne")
		}
		if res.err != nil {
			t.Fatalf("sendCountdownChannelOne: %v", res.err)
		}
		if !res.step.fenceLost || res.step.pushed {
			t.Fatalf("channel step = %+v, want fenceLost=true pushed=false", res.step)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("sent %d channel op(s) with expired lease after row lock, want 0", len(e.push.Ops()))
		}
	})

	t.Run("purge", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND publish_key = $1`, key); n != 1 {
			t.Fatalf("detached channel missing retained publish_key: %d", n)
		}

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "purge" {
			t.Fatalf("claimed %d jobs, want 1 purge job", len(jobs))
		}
		purgeJob := jobs[0]

		e.clk.Advance(countdownLease - time.Second)

		lockTx, err := e.pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
		}()
		var lockPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
			t.Fatal(err)
		}
		if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE id = $1 FOR UPDATE`, *purgeJob.Channel); err != nil {
			t.Fatal(err)
		}

		done := make(chan error, 1)
		joined := false
		go func() {
			done <- e.svc.runCountdownPurge(ctx, purgeJob)
		}()
		defer func() {
			if lockTx != nil {
				_ = lockTx.Rollback(ctx)
			}
			if !joined {
				select {
				case <-done:
				case <-ctx.Done():
				}
			}
		}()

		e.waitBlockedByPID(ctx, lockPID)
		e.clk.Advance(3 * time.Second)

		if err := lockTx.Rollback(ctx); err != nil {
			t.Fatal(err)
		}
		lockTx = nil

		var runErr error
		select {
		case runErr = <-done:
			joined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for runCountdownPurge")
		}
		if runErr != nil {
			t.Fatalf("runCountdownPurge: %v", runErr)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("purge sent %d op(s) with expired lease after row lock, want 0", len(e.push.Ops()))
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE id = $1 AND ended_at IS NULL`, *purgeJob.Channel); n != 1 {
			t.Fatalf("unended channel row count = %d, want 1", n)
		}
	})
}

type ctxBlockingPush struct {
	*apnstest.Fake
	onSend          func(ctx context.Context) (apns.Result, error)
	onBroadcast     func(ctx context.Context) (apns.Result, error)
	onDeleteChannel func(ctx context.Context) (apns.Result, error)
}

func (p *ctxBlockingPush) Send(ctx context.Context, env apns.Environment, n apns.Notification) (apns.Result, error) {
	if p.onSend != nil {
		return p.onSend(ctx)
	}
	return p.Fake.Send(ctx, env, n)
}

func (p *ctxBlockingPush) Broadcast(ctx context.Context, env apns.Environment, bundle string, b apns.Broadcast) (apns.Result, error) {
	if p.onBroadcast != nil {
		return p.onBroadcast(ctx)
	}
	return p.Fake.Broadcast(ctx, env, bundle, b)
}

func (p *ctxBlockingPush) DeleteChannel(ctx context.Context, env apns.Environment, bundle, channel string) (apns.Result, error) {
	if p.onDeleteChannel != nil {
		return p.onDeleteChannel(ctx)
	}
	return p.Fake.DeleteChannel(ctx, env, bundle, channel)
}

// J1a item 3: when an outside APNs call hits its child timeout while the
// worker's parent context stays healthy, the record transaction's result is
// preserved, the session advisory lock is released, and the dedicated Postgres
// connection is destroyed (its backend pid disappears from pg_stat_activity)
// rather than returned to the pool.
func TestCountdownCallTimeoutDestroysConnection(t *testing.T) {
	const testCallTimeout = 150 * time.Millisecond

	t.Run("start", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.svc.countdownCallTimeoutOverride = testCallTimeout
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000601', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "start" {
			t.Fatalf("claimed %d jobs, want 1 start job", len(jobs))
		}
		startJob := jobs[0]

		var callPID atomic.Int32
		bp := &ctxBlockingPush{
			Fake: e.push,
			onSend: func(callCtx context.Context) (apns.Result, error) {
				pids := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
				if len(pids) == 1 {
					callPID.Store(pids[0])
				}
				select {
				case <-callCtx.Done():
					return apns.Result{}, callCtx.Err()
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			},
		}
		e.svc.Push = bp
		e.svc.Broadcast = bp

		step, err := e.svc.sendCountdownStartOne(ctx, startJob, key, startTarget{
			device: bob.dev, token: bob.actTok, tag: bob.actTag, env: bob.env,
		})
		if err != nil {
			t.Fatalf("sendCountdownStartOne: %v", err)
		}
		if ctx.Err() != nil {
			t.Fatalf("parent ctx unexpectedly done: %v", ctx.Err())
		}
		if step.pushed {
			t.Fatalf("start step unexpectedly pushed: %+v", step)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "no_answer" {
			t.Fatalf("target outcome = %s, want no_answer (record tx result must be preserved)", out)
		}
		pid := callPID.Load()
		if pid == 0 {
			t.Fatal("failed to observe publish advisory lock pid during timed-out start call")
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover publish advisory lock(s) after call timeout: %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after call timeout = %d, want 0", got)
		}
		e.waitBackendGone(ctx, pid)
	})

	t.Run("channel_broadcast", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.svc.countdownCallTimeoutOverride = testCallTimeout
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		now := e.clk.Now()
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key, now)
		var chanID int64
		if err := e.pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000602', $2, $3) RETURNING id`, key, now, now.Add(countdowns.Life)).Scan(&chanID); err != nil {
			t.Fatal(err)
		}
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(countdowns.Life))

		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(jobs) != 1 || jobs[0].Kind != "update" {
			t.Fatalf("claimed %d jobs, want 1 update job", len(jobs))
		}
		updateJob := jobs[0]

		var callPID atomic.Int32
		bp := &ctxBlockingPush{
			Fake: e.push,
			onBroadcast: func(callCtx context.Context) (apns.Result, error) {
				pids := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
				if len(pids) == 1 {
					callPID.Store(pids[0])
				}
				select {
				case <-callCtx.Done():
					return apns.Result{}, callCtx.Err()
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			},
		}
		e.svc.Push = bp
		e.svc.Broadcast = bp

		step, err := e.svc.sendCountdownChannelOne(ctx, bp, updateJob, key, chanID)
		if err != nil {
			t.Fatalf("sendCountdownChannelOne: %v", err)
		}
		if ctx.Err() != nil {
			t.Fatalf("parent ctx unexpectedly done: %v", ctx.Err())
		}
		if !step.retry || step.pushed {
			t.Fatalf("channel step = %+v, want retry=true pushed=false", step)
		}
		pid := callPID.Load()
		if pid == 0 {
			t.Fatal("failed to observe publish advisory lock pid during timed-out broadcast")
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover publish advisory lock(s) after call timeout: %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after call timeout = %d, want 0", got)
		}
		e.waitBackendGone(ctx, pid)
	})

	t.Run("purge_broadcast", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}

		e.svc.countdownCallTimeoutOverride = testCallTimeout
		var callPID atomic.Int32
		bp := &ctxBlockingPush{
			Fake: e.push,
			onBroadcast: func(callCtx context.Context) (apns.Result, error) {
				pids := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
				if len(pids) == 1 {
					callPID.Store(pids[0])
				}
				select {
				case <-callCtx.Done():
					return apns.Result{}, callCtx.Err()
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			},
		}
		e.svc.Push = bp
		e.svc.Broadcast = bp

		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge CountdownOnce: n=%d err=%v", n, err)
		}
		if ctx.Err() != nil {
			t.Fatalf("parent ctx unexpectedly done: %v", ctx.Err())
		}
		if out := e.str(`SELECT outcome FROM countdown_jobs WHERE kind = 'purge'`); out != "retry:end" {
			t.Fatalf("purge job outcome = %s, want retry:end", out)
		}
		pid := callPID.Load()
		if pid == 0 {
			t.Fatal("failed to observe publish advisory lock pid during timed-out purge broadcast")
		}
		if leftover := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key); len(leftover) != 0 {
			t.Fatalf("leftover publish advisory lock(s) after purge timeout: %v", leftover)
		}
		if got := e.pool.Stat().AcquiredConns(); got != 0 {
			t.Fatalf("acquired conns after purge timeout = %d, want 0", got)
		}
		e.waitBackendGone(ctx, pid)
	})
}

func (e *cdInternalEnv) attachAuth() {
	e.t.Helper()
	e.svc.Auth = &auth.Service{
		Pool:  e.pool,
		Clock: e.clk,
		Log:   slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
}

func (e *cdInternalEnv) addSession(u cdInternalUser) string {
	e.t.Helper()
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		e.t.Fatal(err)
	}
	hash := sha256.Sum256(raw)
	now := e.clk.Now()
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`,
		ids.NewV4(), hash[:], u.acct, u.dev, now, now.Add(30*24*time.Hour))
	return b64.EncodeToString(raw)
}

func (e *cdInternalEnv) putPushHTTP(ctx context.Context, bearer, pushTok, env string, extra map[string]any) error {
	body := map[string]any{
		"token":       pushTok,
		"environment": env,
		"push_secret": b64.EncodeToString(bytes.Repeat([]byte{7}, 32)),
		"filtering":   false,
	}
	for k, v := range extra {
		body[k] = v
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return fmt.Errorf("marshal putPush body: %w", err)
	}
	req := httptest.NewRequest(http.MethodPut, "/v1/devices/me/push", bytes.NewReader(raw)).WithContext(ctx)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+bearer)
	rec := httptest.NewRecorder()
	if err := e.svc.HandlePutPush(rec, req); err != nil {
		return err
	}
	if rec.Code != http.StatusNoContent {
		return fmt.Errorf("HandlePutPush status = %d, want 204", rec.Code)
	}
	return nil
}

func (e *cdInternalEnv) waitBlockedQueryContains(ctx context.Context, substr string) (waiterPID int32, blockers []int32, query string) {
	e.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		err := e.pool.QueryRow(ctx, `SELECT pid, pg_blocking_pids(pid), query FROM pg_stat_activity
			WHERE datname = current_database()
			  AND cardinality(pg_blocking_pids(pid)) > 0
			  AND position($1 in query) > 0
			LIMIT 1`, substr).Scan(&waiterPID, &blockers, &query)
		if err == nil {
			return waiterPID, blockers, query
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			e.t.Fatal(err)
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("timed out waiting for blocked query containing %q", substr)
		}
		timer := time.NewTimer(5 * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			e.t.Fatalf("context done waiting for blocked query containing %q: %v", substr, ctx.Err())
		}
	}
}

func extractRawContentState(t *testing.T, payload []byte) []byte {
	t.Helper()
	var top struct {
		APS struct {
			ContentState json.RawMessage `json:"content-state"`
		} `json:"aps"`
	}
	if err := json.Unmarshal(payload, &top); err != nil {
		t.Fatalf("unmarshal payload: %v", err)
	}
	if len(top.APS.ContentState) == 0 {
		t.Fatalf("payload missing content-state: %s", payload)
	}
	return top.APS.ContentState
}

func assertNoStartPushToCarol(t *testing.T, sent []apnstest.Sent, carolTok string) {
	t.Helper()
	for i, s := range sent {
		if s.N.Token == carolTok {
			t.Fatalf("carol's install (token %s) received bob's countdown start push #%d: %s", carolTok, i+1, s.N.Payload)
		}
	}
	if len(sent) != 0 {
		t.Fatalf("sent %d unexpected start push(es) after token moved to carol (first token=%s): %s",
			len(sent), sent[0].N.Token, sent[0].N.Payload)
	}
}

// J1b item 10 (cross-account): token re-registration in HandlePutPush shares
// the start fence's countdowns row lock in ascending key order, and
// claimCountdownTarget locks and re-reads the device's current registration
// inside the fenced transaction. Moving a token from Bob's install to Carol's
// (another account) mid-start — between discovery and the fence, while the
// fence waits on the row lock (HandlePutPush first), or while HandlePutPush
// waits on the row lock (start fence first) — never sends a start to Carol.
func TestCountdownStartNeverReachesTokenMovedToAnotherAccount(t *testing.T) {
	t.Run("between_discovery_and_fence", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.attachAuth()
		e.svc.countdownPutPushSkipUnlockedCheck = true

		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", false)
		carolSess := e.addSession(carol)
		carolPushTok := fmt.Sprintf("%064x", carol.acct[:])
		sharedTok := strings.Repeat("a1", 32)
		e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, "bobTag_j1b10_a")

		conv := e.group(alice, bob)
		key := e.insertCountdown(conv, alice, 600, bob)

		stalledCh := make(chan struct{})
		releaseCh := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(releaseCh) }) }
		var stalled atomic.Bool
		e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(stalledCh)
			select {
			case <-releaseCh:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		runJoined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-stalledCh:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before stalling: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartBeforeTargets")
		}

		// Carol's install registers Bob's activity token mid-start.
		if err := e.putPushHTTP(ctx, carolSess, carolPushTok, "production", map[string]any{
			"activity_token": sharedTok,
			"activity_tag":   "carolTag_j1b10_a",
		}); err != nil {
			t.Fatalf("carol HandlePutPush: %v", err)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, bob.dev); got != "<null>" {
			t.Fatalf("bob activity_token after takeover = %s, want <null>", got)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, carol.dev); got != sharedTok {
			t.Fatalf("carol activity_token after takeover = %s, want %s", got, sharedTok)
		}

		unlock()
		var res onceRes
		select {
		case res = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for CountdownOnce")
		}
		if res.err != nil || res.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
		}
		assertNoStartPushToCarol(t, e.push.Sent(), sharedTok)
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "no_token" {
			t.Fatalf("bob target outcome = %s, want no_token", out)
		}
	})

	t.Run("while_fence_waits_on_row_lock_put_push_first", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.attachAuth()
		// Isolate HandlePutPush's initial lockTargetCountdownsForDevices row lock
		// from its secondary hasUnlockedTargetCountdowns restart check so removing
		// the row lock lets Carol's takeover commit cleanly and exposes any start
		// push delivered to Carol's install.
		e.svc.countdownPutPushSkipUnlockedCheck = true

		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", false)
		carolSess := e.addSession(carol)
		carolPushTok := fmt.Sprintf("%064x", carol.acct[:])
		sharedTok := strings.Repeat("a2", 32)
		e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, "bobTag_j1b10_b")

		conv := e.group(alice, bob)
		key := e.insertCountdown(conv, alice, 600, bob)

		beforeTargets := make(chan struct{})
		releaseTargets := make(chan struct{})
		var releaseTargetsOnce sync.Once
		unlockTargets := func() { releaseTargetsOnce.Do(func() { close(releaseTargets) }) }
		var startStalled atomic.Bool
		e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
			if k != key || !startStalled.CompareAndSwap(false, true) {
				return
			}
			close(beforeTargets)
			select {
			case <-releaseTargets:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		putPushLocked := make(chan []string, 1)
		releasePutPush := make(chan struct{})
		var releasePutPushOnce sync.Once
		unlockPutPush := func() { releasePutPushOnce.Do(func() { close(releasePutPush) }) }
		var putPushStalled atomic.Bool
		e.svc.countdownPutPushAfterRowLock = func(hookCtx context.Context, keys []string) {
			if !putPushStalled.CompareAndSwap(false, true) {
				return
			}
			putPushLocked <- append([]string(nil), keys...)
			select {
			case <-releasePutPush:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		// If HandlePutPush failed to hold the countdowns row lock, the start
		// worker enters Push.Send without waiting; release HandlePutPush so
		// Carol's install owns sharedTok before Push.Send completes and let
		// the test fail by observing Carol's install receiving Bob's start.
		pushAttempted := make(chan struct{})
		putPushCommitted := make(chan struct{})
		var pushStalled atomic.Bool
		e.push.SetRespond(func(_ int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
			if pushStalled.CompareAndSwap(false, true) {
				close(pushAttempted)
				unlockPutPush()
				select {
				case <-putPushCommitted:
				case <-ctx.Done():
					return apns.Result{}, ctx.Err()
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		putPushDone := make(chan error, 1)
		runJoined, putPushStarted, putPushJoined := false, false, false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlockTargets()
			unlockPutPush()
			if putPushStarted && !putPushJoined {
				select {
				case <-putPushDone:
				case <-ctx.Done():
				}
			}
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-beforeTargets:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before target loop: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartBeforeTargets")
		}

		// Start Carol's HandlePutPush first; it must lock countdowns(key) FOR UPDATE.
		putPushStarted = true
		go func() {
			defer close(putPushCommitted)
			putPushDone <- e.putPushHTTP(ctx, carolSess, carolPushTok, "production", map[string]any{
				"activity_token": sharedTok,
				"activity_tag":   "carolTag_j1b10_b",
			})
		}()

		var lockedKeys []string
		select {
		case lockedKeys = <-putPushLocked:
		case err := <-putPushDone:
			putPushJoined = true
			t.Fatalf("HandlePutPush finished before stalling after row lock: %v", err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for HandlePutPush to lock countdowns row")
		}

		// Release start worker into sendCountdownStartOne; its fence must block
		// on HandlePutPush's countdowns row lock instead of sending a push.
		unlockTargets()
		fenceBlocked := false
		pushSeen := false
		var waiterPID int32
		var res onceRes
		deadline := time.Now().Add(5 * time.Second)
		for !fenceBlocked && !pushSeen && !runJoined {
			select {
			case <-pushAttempted:
				pushSeen = true
				continue
			case r := <-runDone:
				runJoined = true
				res = r
				continue
			case <-ctx.Done():
				t.Fatal("timed out waiting for start fence")
			default:
			}
			var pid int32
			err := e.pool.QueryRow(ctx, `SELECT pid FROM pg_stat_activity
				WHERE datname = current_database()
				  AND cardinality(pg_blocking_pids(pid)) > 0
				  AND position('FROM countdowns WHERE key = $1 FOR UPDATE' in query) > 0
				LIMIT 1`).Scan(&pid)
			if err == nil {
				fenceBlocked = true
				waiterPID = pid
				break
			}
			if !errors.Is(err, pgx.ErrNoRows) {
				t.Fatal(err)
			}
			if time.Now().After(deadline) {
				t.Fatal("timed out waiting for start fence to block on HandlePutPush row lock")
			}
			timer := time.NewTimer(5 * time.Millisecond)
			select {
			case <-timer.C:
			case <-pushAttempted:
				timer.Stop()
				pushSeen = true
			case r := <-runDone:
				timer.Stop()
				runJoined = true
				res = r
			case <-ctx.Done():
				timer.Stop()
				t.Fatal("context done waiting for start fence")
			}
		}

		if fenceBlocked {
			pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
			if len(pubPIDs) != 1 || pubPIDs[0] != waiterPID {
				t.Fatalf("publish lock pids = %v, want [%d] (start fence blocked on HandlePutPush)", pubPIDs, waiterPID)
			}
		}

		// Release HandlePutPush to complete moving sharedTok to Carol and commit.
		unlockPutPush()
		select {
		case err := <-putPushDone:
			putPushJoined = true
			if err != nil {
				t.Fatalf("carol HandlePutPush: %v", err)
			}
		case <-ctx.Done():
			t.Fatal("timed out waiting for HandlePutPush")
		}

		if !runJoined {
			select {
			case res = <-runDone:
				runJoined = true
			case <-ctx.Done():
				t.Fatal("timed out waiting for CountdownOnce")
			}
		}
		if res.err != nil || res.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, carol.dev); got != sharedTok {
			t.Fatalf("carol activity_token after takeover = %s, want %s", got, sharedTok)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, bob.dev); got != "<null>" {
			t.Fatalf("bob activity_token after takeover = %s, want <null>", got)
		}
		// Observe actual push delivery first so losing either the handler's row
		// lock or the fence's re-read fails by observing Carol's install receiving
		// Bob's start.
		assertNoStartPushToCarol(t, e.push.Sent(), sharedTok)
		if !fenceBlocked || !slices.Contains(lockedKeys, key) {
			t.Fatalf("start fence did not wait on HandlePutPush row lock: fenceBlocked=%v lockedKeys=%v", fenceBlocked, lockedKeys)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "no_token" {
			t.Fatalf("bob target outcome = %s, want no_token", out)
		}
	})

	t.Run("while_put_push_waits_on_row_lock_fence_first", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.attachAuth()
		e.svc.countdownPutPushSkipUnlockedCheck = true

		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", false)
		carolSess := e.addSession(carol)
		carolPushTok := fmt.Sprintf("%064x", carol.acct[:])
		sharedTok := strings.Repeat("a3", 32)
		const bobTag = "bobTag_j1b10_c"
		const carolTag = "carolTag_j1b10_c"
		e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, bobTag)

		conv := e.group(alice, bob)
		key := e.insertCountdown(conv, alice, 600, bob)

		fenceEntered := make(chan struct{})
		releaseFence := make(chan struct{})
		var releaseFenceOnce sync.Once
		unlockFence := func() { releaseFenceOnce.Do(func() { close(releaseFence) }) }
		var fenceStalled atomic.Bool
		e.svc.countdownStartAfterRowLock = func(hookCtx context.Context, k string) {
			if k != key || !fenceStalled.CompareAndSwap(false, true) {
				return
			}
			close(fenceEntered)
			select {
			case <-releaseFence:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		putPushDone := make(chan error, 1)
		runJoined, putPushStarted, putPushJoined := false, false, false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlockFence()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
			if putPushStarted && !putPushJoined {
				select {
				case <-putPushDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-fenceEntered:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before start fence row lock: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartAfterRowLock")
		}

		pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, key)
		if len(pubPIDs) != 1 {
			t.Fatalf("publish lock pids while fence holds row lock = %v, want 1", pubPIDs)
		}
		fencePID := pubPIDs[0]

		// Launch Carol's HandlePutPush while the start fence holds countdowns(key):
		// HandlePutPush must block on the same countdowns row lock so it cannot
		// clear Bob's registration and commit before the start fence commits.
		putPushStarted = true
		go func() {
			putPushDone <- e.putPushHTTP(ctx, carolSess, carolPushTok, "production", map[string]any{
				"activity_token": sharedTok,
				"activity_tag":   carolTag,
			})
		}()

		var blockers []int32
		var putPushErr error
		putPushBlocked := false
		deadline := time.Now().Add(5 * time.Second)
		for !putPushBlocked && !putPushJoined {
			select {
			case putPushErr = <-putPushDone:
				putPushJoined = true
				continue
			case <-ctx.Done():
				t.Fatal("timed out waiting for HandlePutPush to block on start fence row lock")
			default:
			}
			var pid int32
			err := e.pool.QueryRow(ctx, `SELECT pid, pg_blocking_pids(pid) FROM pg_stat_activity
				WHERE datname = current_database()
				  AND cardinality(pg_blocking_pids(pid)) > 0
				  AND position('ORDER BY key FOR UPDATE' in query) > 0
				LIMIT 1`).Scan(&pid, &blockers)
			if err == nil {
				putPushBlocked = true
				break
			}
			if !errors.Is(err, pgx.ErrNoRows) {
				t.Fatal(err)
			}
			if time.Now().After(deadline) {
				t.Fatal("timed out waiting for HandlePutPush to block on start fence row lock")
			}
			timer := time.NewTimer(5 * time.Millisecond)
			select {
			case <-timer.C:
			case putPushErr = <-putPushDone:
				timer.Stop()
				putPushJoined = true
			case <-ctx.Done():
				timer.Stop()
				t.Fatal("context done waiting for HandlePutPush to block on start fence row lock")
			}
		}
		if putPushJoined {
			unlockFence()
			select {
			case <-runDone:
				runJoined = true
			case <-ctx.Done():
			}
			if putPushErr != nil {
				t.Fatalf("HandlePutPush failed while start fence held countdowns row lock: %v", putPushErr)
			}
			t.Fatalf("HandlePutPush committed while start fence held countdowns row lock (sent=%d)", len(e.push.Sent()))
		}
		if !slices.Contains(blockers, fencePID) {
			t.Fatalf("HandlePutPush blockers = %v, want to include start fence pid %d", blockers, fencePID)
		}
		// Bob still owns sharedTok while the fence is open.
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, bob.dev); got != sharedTok {
			t.Fatalf("bob activity_token changed while fence held row lock: got %s, want %s", got, sharedTok)
		}

		// Release the start fence: it claims Bob's current registration and
		// commits strictly before Carol's HandlePutPush commits.
		unlockFence()
		var res onceRes
		select {
		case res = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for CountdownOnce")
		}
		if res.err != nil || res.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
		}
		select {
		case err := <-putPushDone:
			putPushJoined = true
			if err != nil {
				t.Fatalf("carol HandlePutPush: %v", err)
			}
		case <-ctx.Done():
			t.Fatal("timed out waiting for HandlePutPush")
		}

		sent := e.push.Sent()
		if len(sent) != 1 {
			t.Fatalf("sent = %d pushes, want 1 (fenced strictly before Carol's registration)", len(sent))
		}
		if sent[0].N.Token != sharedTok {
			t.Fatalf("start token = %s, want %s", sent[0].N.Token, sharedTok)
		}
		aps := decodeInternalAPS(t, sent[0].N.Payload)
		attrs := aps["attributes"].(map[string]any)
		if attrs["a"] != bobTag {
			t.Fatalf("start attributes.a = %v, want Bob's tag %q (never Carol's %q)", attrs["a"], bobTag, carolTag)
		}
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "sent" {
			t.Fatalf("bob outcome = %s, want sent", out)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, carol.dev); got != sharedTok {
			t.Fatalf("carol activity_token after takeover = %s, want %s", got, sharedTok)
		}
	})

	// Pins claimCountdownTarget's cross-device token ownership check
	// (movedToOther): even if Bob's row was not cleared when Carol's install
	// received sharedTok (so tok == "" and expected-mismatch checks do not fire),
	// Carol's install must never receive Bob's start push.
	t.Run("token_also_on_carol_device_caught_by_moved_to_other", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)

		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", false)
		sharedTok := strings.Repeat("a4", 32)
		e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, "bobTag_j1b10_d")

		conv := e.group(alice, bob)
		key := e.insertCountdown(conv, alice, 600, bob)

		stalledCh := make(chan struct{})
		releaseCh := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(releaseCh) }) }
		var stalled atomic.Bool
		e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(stalledCh)
			select {
			case <-releaseCh:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		runJoined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-stalledCh:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before stalling: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartBeforeTargets")
		}

		// Carol's install now holds sharedTok without Bob's stale row cleared.
		e.exec(`UPDATE devices SET activity_token = $2, activity_token_at = $3, activity_tag = $4 WHERE device_id = $1`,
			carol.dev, sharedTok, e.clk.Now(), "carolTag_j1b10_d")

		unlock()
		var res onceRes
		select {
		case res = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for CountdownOnce")
		}
		if res.err != nil || res.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
		}
		assertNoStartPushToCarol(t, e.push.Sent(), sharedTok)
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "ineligible" {
			t.Fatalf("bob target outcome = %s, want ineligible", out)
		}
	})

	// Pins claimCountdownTarget's expected-(token,tag,env) mismatch check:
	// Carol takes sharedTok and Bob re-registers a new token/tag before the
	// start fence runs (so tok != "", tag != "", and movedToOther == false);
	// the fence must still reject the target and send no start push.
	t.Run("token_moved_to_carol_and_bob_re_registers_caught_by_expected_mismatch", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		e.attachAuth()
		e.svc.countdownPutPushSkipUnlockedCheck = true

		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", false)
		bobSess := e.addSession(bob)
		carolSess := e.addSession(carol)
		bobPushTok := fmt.Sprintf("%064x", bob.acct[:])
		carolPushTok := fmt.Sprintf("%064x", carol.acct[:])
		sharedTok := strings.Repeat("a5", 32)
		bobNewTok := strings.Repeat("b5", 32)
		e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, "bobTag_j1b10_e_old")

		conv := e.group(alice, bob)
		key := e.insertCountdown(conv, alice, 600, bob)

		stalledCh := make(chan struct{})
		releaseCh := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(releaseCh) }) }
		var stalled atomic.Bool
		e.svc.countdownStartBeforeTargets = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(stalledCh)
			select {
			case <-releaseCh:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		runJoined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlock()
			if !runJoined {
				select {
				case <-runDone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-stalledCh:
		case res := <-runDone:
			runJoined = true
			t.Fatalf("CountdownOnce finished before stalling: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartBeforeTargets")
		}

		// Carol takes over sharedTok, then Bob registers a fresh token/tag on his device.
		if err := e.putPushHTTP(ctx, carolSess, carolPushTok, "production", map[string]any{
			"activity_token": sharedTok,
			"activity_tag":   "carolTag_j1b10_e",
		}); err != nil {
			t.Fatalf("carol HandlePutPush: %v", err)
		}
		if err := e.putPushHTTP(ctx, bobSess, bobPushTok, "production", map[string]any{
			"activity_token": bobNewTok,
			"activity_tag":   "bobTag_j1b10_e_new",
		}); err != nil {
			t.Fatalf("bob HandlePutPush: %v", err)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, carol.dev); got != sharedTok {
			t.Fatalf("carol activity_token = %s, want %s", got, sharedTok)
		}
		if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, bob.dev); got != bobNewTok {
			t.Fatalf("bob activity_token = %s, want %s", got, bobNewTok)
		}

		unlock()
		var res onceRes
		select {
		case res = <-runDone:
			runJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for CountdownOnce")
		}
		if res.err != nil || res.n != 1 {
			t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
		}
		assertNoStartPushToCarol(t, e.push.Sent(), sharedTok)
		if out := e.str(`SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`, key, bob.dev); out != "ineligible" {
			t.Fatalf("bob target outcome = %s, want ineligible", out)
		}
	})
}

// Pins HandlePutPush's secondary hasUnlockedTargetCountdowns restart defence:
// when a new countdown targeting Bob is inserted after HandlePutPush's initial
// lockTargetCountdownsForDevices call and before HandlePutPush commits, the
// transaction restarts and blocks on the new countdown's row lock instead of
// committing unlocked.
func TestCountdownPutPushRestartsOnConcurrentNewTarget(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	e := newCDInternalEnv(t)
	e.attachAuth()

	alice := e.user("alice", "production", false)
	bob := e.user("bob", "production", true)
	carol := e.user("carol", "production", false)
	carolSess := e.addSession(carol)
	carolPushTok := fmt.Sprintf("%064x", carol.acct[:])
	sharedTok := strings.Repeat("a6", 32)
	const bobTag = "bobTag_j1b10_restart"
	const carolTag = "carolTag_j1b10_restart"
	e.exec(`UPDATE devices SET activity_token = $2, activity_tag = $3 WHERE device_id = $1`, bob.dev, sharedTok, bobTag)

	conv := e.group(alice, bob)

	putPushAttempt1 := make(chan struct{})
	releasePutPush := make(chan struct{})
	var releasePutPushOnce sync.Once
	unlockPutPush := func() { releasePutPushOnce.Do(func() { close(releasePutPush) }) }
	var putPushStalled atomic.Bool
	var attemptsMu sync.Mutex
	var attemptKeys [][]string
	e.svc.countdownPutPushAfterRowLock = func(hookCtx context.Context, keys []string) {
		attemptsMu.Lock()
		attemptKeys = append(attemptKeys, append([]string(nil), keys...))
		attemptsMu.Unlock()
		if !putPushStalled.CompareAndSwap(false, true) {
			return
		}
		close(putPushAttempt1)
		select {
		case <-releasePutPush:
		case <-hookCtx.Done():
		case <-ctx.Done():
		}
	}

	fenceEntered := make(chan struct{})
	releaseFence := make(chan struct{})
	var releaseFenceOnce sync.Once
	unlockFence := func() { releaseFenceOnce.Do(func() { close(releaseFence) }) }
	var fenceStalled atomic.Bool
	var targetKey string

	type onceRes struct {
		n   int
		err error
	}
	putPushDone := make(chan error, 1)
	runDone := make(chan onceRes, 1)
	putPushStarted, putPushJoined := false, false
	runStarted, runJoined := false, false
	defer func() {
		unlockPutPush()
		unlockFence()
		if runStarted && !runJoined {
			select {
			case <-runDone:
			case <-ctx.Done():
			}
		}
		if putPushStarted && !putPushJoined {
			select {
			case <-putPushDone:
			case <-ctx.Done():
			}
		}
	}()

	// Attempt 1 runs before any countdown targets Bob, so lockedKeys is empty.
	putPushStarted = true
	go func() {
		putPushDone <- e.putPushHTTP(ctx, carolSess, carolPushTok, "production", map[string]any{
			"activity_token": sharedTok,
			"activity_tag":   carolTag,
		})
	}()

	select {
	case <-putPushAttempt1:
	case err := <-putPushDone:
		putPushJoined = true
		t.Fatalf("HandlePutPush finished before stalling on attempt 1: %v", err)
	case <-ctx.Done():
		t.Fatal("timed out waiting for HandlePutPush attempt 1")
	}

	// Insert a new countdown targeting Bob and hold its start fence row lock
	// before releasing HandlePutPush attempt 1.
	targetKey = e.insertCountdown(conv, alice, 600, bob)
	now := e.clk.Now()
	e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
		VALUES ($1, $1, 'production', 'Y2gt00001099', $2, $3)`, targetKey, now, now.Add(countdowns.Life))
	e.svc.countdownStartAfterRowLock = func(hookCtx context.Context, k string) {
		if k != targetKey || !fenceStalled.CompareAndSwap(false, true) {
			return
		}
		close(fenceEntered)
		select {
		case <-releaseFence:
		case <-hookCtx.Done():
		case <-ctx.Done():
		}
	}

	runStarted = true
	go func() {
		n, err := e.svc.CountdownOnce(ctx)
		runDone <- onceRes{n: n, err: err}
	}()

	select {
	case <-fenceEntered:
	case res := <-runDone:
		runJoined = true
		t.Fatalf("CountdownOnce finished before start fence row lock: n=%d err=%v", res.n, res.err)
	case <-ctx.Done():
		t.Fatal("timed out waiting for countdownStartAfterRowLock")
	}

	pubPIDs := e.advisoryLockPIDs(ctx, db.AdvisoryClassCountdownPublish, targetKey)
	if len(pubPIDs) != 1 {
		t.Fatalf("publish lock pids while fence holds row lock = %v, want 1", pubPIDs)
	}
	fencePID := pubPIDs[0]

	// Release attempt 1: hasUnlockedTargetCountdowns must detect targetKey,
	// return errRestart, and attempt 2 must block on fencePID's row lock.
	unlockPutPush()
	var blockers []int32
	var putPushErr error
	restartedAndBlocked := false
	deadline := time.Now().Add(5 * time.Second)
	for !restartedAndBlocked && !putPushJoined {
		select {
		case putPushErr = <-putPushDone:
			putPushJoined = true
			continue
		case <-ctx.Done():
			t.Fatal("timed out waiting for HandlePutPush retry to block on new target row lock")
		default:
		}
		var pid int32
		err := e.pool.QueryRow(ctx, `SELECT pid, pg_blocking_pids(pid) FROM pg_stat_activity
			WHERE datname = current_database()
			  AND cardinality(pg_blocking_pids(pid)) > 0
			  AND position('ORDER BY key FOR UPDATE' in query) > 0
			LIMIT 1`).Scan(&pid, &blockers)
		if err == nil {
			restartedAndBlocked = true
			break
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			t.Fatal(err)
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for HandlePutPush retry to block on new target row lock")
		}
		timer := time.NewTimer(5 * time.Millisecond)
		select {
		case <-timer.C:
		case putPushErr = <-putPushDone:
			timer.Stop()
			putPushJoined = true
		case <-ctx.Done():
			timer.Stop()
			t.Fatal("context done waiting for HandlePutPush retry to block")
		}
	}
	if putPushJoined {
		unlockFence()
		select {
		case <-runDone:
			runJoined = true
		case <-ctx.Done():
		}
		attemptsMu.Lock()
		nAttempts := len(attemptKeys)
		attemptsMu.Unlock()
		t.Fatalf("HandlePutPush did not restart and block on concurrent new target (err=%v, attempts=%d)", putPushErr, nAttempts)
	}
	if !slices.Contains(blockers, fencePID) {
		t.Fatalf("HandlePutPush retry blockers = %v, want to include start fence pid %d", blockers, fencePID)
	}

	unlockFence()
	var res onceRes
	select {
	case res = <-runDone:
		runJoined = true
	case <-ctx.Done():
		t.Fatal("timed out waiting for CountdownOnce")
	}
	if res.err != nil || res.n != 1 {
		t.Fatalf("CountdownOnce: n=%d err=%v", res.n, res.err)
	}
	select {
	case err := <-putPushDone:
		putPushJoined = true
		if err != nil {
			t.Fatalf("carol HandlePutPush: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for HandlePutPush")
	}

	attemptsMu.Lock()
	gotAttempts := append([][]string(nil), attemptKeys...)
	attemptsMu.Unlock()
	if len(gotAttempts) < 2 || slices.Contains(gotAttempts[0], targetKey) || !slices.Contains(gotAttempts[len(gotAttempts)-1], targetKey) {
		t.Fatalf("HandlePutPush lockedKeys across attempts = %v, want attempt 1 without %q and final attempt with %q", gotAttempts, targetKey, targetKey)
	}
	sent := e.push.Sent()
	if len(sent) != 1 || sent[0].N.Token != sharedTok {
		t.Fatalf("sent = %d pushes, want 1 to Bob before Carol's takeover committed", len(sent))
	}
	attrs := decodeInternalAPS(t, sent[0].N.Payload)["attributes"].(map[string]any)
	if attrs["a"] != bobTag {
		t.Fatalf("start attributes.a = %v, want Bob's tag %q", attrs["a"], bobTag)
	}
	if got := e.str(`SELECT activity_token FROM devices WHERE device_id = $1`, carol.dev); got != sharedTok {
		t.Fatalf("carol activity_token after takeover = %s, want %s", got, sharedTok)
	}
}

// J1b item 7: every call fence rejects an expired job or countdown using the
// post-lock clock, and never extends a channel's original delivery deadline;
// an expired channel proceeds only to cleanup.
func TestCountdownNoPublishAfterExpiry(t *testing.T) {
	t.Run("end_job_delayed_past_expiry_in_same_batch", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		now := e.clk.Now()
		// Countdown 1: earlier due update job in the same batch whose APNs call
		// takes 5 s.
		key1 := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'start'`, key1, now)
		e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000701', $2, $3)`, key1, now, now.Add(countdowns.Life))
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key1, now.Add(-time.Second), now.Add(countdowns.Life))

		// Countdown 2: end job claimed 1 s before expiry (expires_at = now + 1s).
		exp2 := now.Add(time.Second)
		key2 := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`UPDATE countdowns SET ends_at = $2, state = 'ended', expires_at = $3 WHERE key = $1`,
			key2, now.Add(-countdowns.Settle), exp2)
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind IN ('start', 'zero')`, key2, now)
		e.exec(`UPDATE countdown_jobs SET due_at = $2, expires_at = $3 WHERE key = $1 AND kind = 'end'`, key2, now, exp2)
		e.exec(`INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, 'production', 'Y2gt00000702', $2, $3)`, key2, now, exp2)

		var ch1Broadcasts, ch2Broadcasts atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "broadcast" {
				switch op.Channel {
				case "Y2gt00000701":
					ch1Broadcasts.Add(1)
					// Simulate a 5 s call on the earlier job in the same batch:
					// key2 is now 4 s past its expires_at while its 60 s lease
					// is still valid.
					e.clk.Advance(5 * time.Second)
				case "Y2gt00000702":
					ch2Broadcasts.Add(1)
				}
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		n, err := e.svc.CountdownOnce(ctx)
		if err != nil {
			t.Fatalf("CountdownOnce: %v", err)
		}
		if n != 2 {
			t.Fatalf("claimed %d jobs in batch, want 2", n)
		}
		if ch1Broadcasts.Load() != 1 {
			t.Fatalf("earlier job broadcasts = %d, want 1", ch1Broadcasts.Load())
		}
		if ch2Broadcasts.Load() != 0 {
			t.Fatalf("expired end job sent %d broadcast(s) after expires_at, want 0", ch2Broadcasts.Load())
		}
		if out := e.str(`SELECT outcome FROM countdown_jobs WHERE key = $1 AND kind = 'end'`, key2); out != "expired" {
			t.Fatalf("expired end job outcome = %s, want expired", out)
		}
	})

	t.Run("detached_purge_expired_channel_only_cleans_up", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("initial start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		// Advance past the channel's original 8 h expiry, then delete Alice's
		// account (creating a purge job whose job deadline is +1 h for cleanup
		// while the channel's own expires_at is already past).
		e.clk.Advance(countdowns.Life + time.Second)
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND publish_key = $1`, key); n != 1 {
			t.Fatalf("detached expired channel count = %d, want 1", n)
		}

		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge CountdownOnce: n=%d err=%v", n, err)
		}
		var bcs, dels int
		for _, op := range e.push.Ops() {
			switch op.Kind {
			case "broadcast":
				bcs++
			case "delete":
				dels++
			}
		}
		if bcs != 0 {
			t.Fatalf("expired detached channel sent %d broadcast(s), want 0 (must not extend delivery deadline)", bcs)
		}
		if dels != 1 {
			t.Fatalf("expired detached channel delete ops = %d, want 1 (cleanup only)", dels)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels`); n != 0 {
			t.Fatalf("expired channels left after cleanup = %d, want 0", n)
		}
	})
}

// J1b item 8: once an end is stored or accepted (published_end / ended_at),
// every non-end publish is suppressed, and storing the end invalidates pending
// zero/update jobs so a delayed zero retry never broadcasts an update on an
// ended channel.
func TestCountdownNoUpdateAfterAcceptedEnd(t *testing.T) {
	t.Run("zero_retry_invalidated_and_late_non_end_suppressed", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		// 1. Zero runs at ends_at, fails retryably, and schedules a retry.
		e.clk.Advance(600 * time.Second)
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "broadcast" {
				return apns.Result{Status: http.StatusInternalServerError, Reason: "InternalServerError"}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("zero CountdownOnce: n=%d err=%v", n, err)
		}
		if state := e.str(`SELECT state FROM countdowns WHERE key = $1`, key); state != "ended" {
			t.Fatalf("state after failed zero = %s, want ended", state)
		}
		// Keep the zero retry scheduled for 5 s after settle so settle's end
		// runs first (exact interleaving of item 8).
		settleAt := e.clk.Now().Add(countdowns.Settle)
		e.exec(`UPDATE countdown_jobs SET due_at = $2 WHERE key = $1 AND kind = 'zero' AND done_at IS NULL`,
			key, settleAt.Add(5*time.Second))

		// 2. Settle passes: end job succeeds, sets ended_at and published_end,
		// and invalidates the pending zero retry.
		e.push.Reset()
		e.push.SetChannelRespond(nil)
		e.clk.Advance(countdowns.Settle)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("end CountdownOnce: n=%d err=%v", n, err)
		}
		if len(e.push.Ops()) != 1 || decodeInternalAPS(t, e.push.Ops()[0].B.Payload)["event"] != "end" {
			t.Fatalf("end ops = %+v, want 1 end broadcast", e.push.Ops())
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND ended_at IS NOT NULL`, key); n != 1 {
			t.Fatalf("ended_at not recorded: count=%d", n)
		}
		if out := e.str(`SELECT outcome FROM countdown_jobs WHERE key = $1 AND kind = 'zero'`, key); out != "dropped" {
			t.Fatalf("pending zero retry outcome after end = %s, want dropped", out)
		}

		// 3. Advance past the zero retry's original due_at: nothing runs.
		e.push.Reset()
		e.clk.Advance(10 * time.Second)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 0 {
			t.Fatalf("post-end CountdownOnce: n=%d err=%v, want 0", n, err)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("unexpected channel ops after end: %d", len(e.push.Ops()))
		}

		// 4. Even if a fresh zero or update job is queued against the ended
		// channel (passing checkJobFenceTx), the call fence suppresses every
		// non-end broadcast.
		now := e.clk.Now()
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES
			($1, 'zero', $2, $3), ($1, 'update', $2, $3)`, key, now, now.Add(time.Hour))
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 2 {
			t.Fatalf("late non-end CountdownOnce: n=%d err=%v, want 2", n, err)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("sent %d broadcast(s) on already-ended channel, want 0", len(e.push.Ops()))
		}
	})

	t.Run("stored_unaccepted_end_also_suppresses_non_end", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'zero'`, key, e.clk.Now())
		e.push.Reset()

		// Advance to settle and make the end broadcast fail retryably so the
		// end is stored (published_end = true) while ended_at is still NULL.
		e.clk.Advance(600*time.Second + countdowns.Settle)
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "broadcast" {
				return apns.Result{Status: http.StatusInternalServerError, Reason: "InternalServerError"}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("failed end CountdownOnce: n=%d err=%v", n, err)
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND published_end`, key); n != 1 {
			t.Fatalf("published_end not set after storing end: count=%d", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND ended_at IS NULL`, key); n != 1 {
			t.Fatalf("expected ended_at NULL after retryable end failure: count=%d", n)
		}

		// Queue a fresh zero and update job while end is stored (not yet due
		// for its retry): both must be suppressed.
		e.push.Reset()
		e.push.SetChannelRespond(nil)
		now := e.clk.Now()
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES
			($1, 'zero', $2, $3), ($1, 'update', $2, $3)`, key, now, now.Add(time.Hour))
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 2 {
			t.Fatalf("post-stored-end non-end CountdownOnce: n=%d err=%v, want 2", n, err)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("sent %d non-end broadcast(s) after end was stored, want 0", len(e.push.Ops()))
		}
	})

	// Pins sendCountdownChannelOne's `if row.PublishedEnd || anyEnded` check:
	// with two channels ordered by id where the higher-id channel already has
	// ended_at set, the lower-id channel has ended_at IS NULL, and
	// published_end is false, neither the per-channel endedAt check nor
	// buildChannelPayloadTx's row.PublishedEnd check fires — only anyEnded in
	// the send fence suppresses non-end broadcasts on the sibling channel.
	t.Run("any_ended_channel_suppresses_sibling_channel_without_published_end", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "sandbox", true)
		conv := e.group(alice, bob, carol)

		// Case 1: running countdown with update job.
		key1 := e.insertCountdown(conv, alice, 600, bob, carol)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("key1 start CountdownOnce: n=%d err=%v", n, err)
		}
		var maxChan1 int64
		if err := e.pool.QueryRow(ctx, `SELECT max(id) FROM countdown_channels WHERE key = $1`, key1).Scan(&maxChan1); err != nil {
			t.Fatal(err)
		}
		now := e.clk.Now()
		e.exec(`UPDATE countdown_channels SET ended_at = $2 WHERE id = $1`, maxChan1, now)
		e.exec(`UPDATE countdowns SET published_end = false WHERE key = $1`, key1)
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND ended_at IS NULL`, key1); n != 1 {
			t.Fatalf("key1 unended channel count = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND ended_at IS NOT NULL`, key1); n != 1 {
			t.Fatalf("key1 ended channel count = %d, want 1", n)
		}
		e.push.Reset()
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key1, now, now.Add(time.Hour))
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("key1 update CountdownOnce: n=%d err=%v, want 1", n, err)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("update broadcast sent to unended sibling channel when another channel was ended: ops=%d", len(e.push.Ops()))
		}
		if out := e.str(`SELECT outcome FROM countdown_jobs WHERE key = $1 AND kind = 'update'`, key1); out != "superseded" {
			t.Fatalf("key1 update outcome = %s, want superseded", out)
		}
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'dropped' WHERE key = $1 AND done_at IS NULL`, key1, now)

		// Case 2: ended countdown with zero job.
		key2 := e.insertCountdown(conv, alice, 600, bob, carol)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("key2 start CountdownOnce: n=%d err=%v", n, err)
		}
		var maxChan2 int64
		if err := e.pool.QueryRow(ctx, `SELECT max(id) FROM countdown_channels WHERE key = $1`, key2).Scan(&maxChan2); err != nil {
			t.Fatal(err)
		}
		e.clk.Advance(600 * time.Second)
		now = e.clk.Now()
		e.exec(`UPDATE countdown_channels SET ended_at = $2 WHERE id = $1`, maxChan2, now)
		e.exec(`UPDATE countdowns SET state = 'ended', published_end = false WHERE key = $1`, key2)
		e.push.Reset()
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("key2 zero CountdownOnce: n=%d err=%v, want 1", n, err)
		}
		if len(e.push.Ops()) != 0 {
			t.Fatalf("zero broadcast sent to unended sibling channel when another channel was ended: ops=%d", len(e.push.Ops()))
		}
		if out := e.str(`SELECT outcome FROM countdown_jobs WHERE key = $1 AND kind = 'zero'`, key2); out != "dropped" {
			t.Fatalf("key2 zero outcome = %s, want dropped", out)
		}
	})

	// Pins buildChannelPayloadTx's own row.PublishedEnd guards for both update
	// and zero independently of sendCountdownChannelOne's fence check.
	t.Run("build_channel_payload_suppresses_non_end_when_published_end", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		e.exec(`UPDATE countdowns SET published_end = true WHERE key = $1`, key)

		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			row, err := lockCountdown(ctx, tx, key)
			if err != nil {
				return err
			}
			if row == nil || !row.PublishedEnd {
				return fmt.Errorf("unexpected row: %+v", row)
			}
			payload, stop, _, err := buildChannelPayloadTx(ctx, tx, row, "update", e.clk.Now())
			if err != nil {
				return err
			}
			if payload != nil || stop != "superseded" {
				return fmt.Errorf("update with PublishedEnd: payload=%s stop=%q, want nil / superseded", payload, stop)
			}
			row.State = "ended"
			payload, stop, _, err = buildChannelPayloadTx(ctx, tx, row, "zero", row.EndsAt)
			if err != nil {
				return err
			}
			if payload != nil || stop != "dropped" {
				return fmt.Errorf("zero with PublishedEnd: payload=%s stop=%q, want nil / dropped", payload, stop)
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
	})
}

// J1b item 9: detaching/tearing down persists the complete final tuple
// (final_e, final_z, final_w), and every purge retry and environment reuses
// it unchanged so retries send byte-identical content-state.
func TestCountdownDetachedEndRetryReusesExactTuple(t *testing.T) {
	t.Run("timeout_retry_5s_later_byte_identical_across_envs", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "sandbox", true)
		conv := e.group(alice, bob, carol)

		key := e.insertCountdown(conv, alice, 600, bob, carol)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		e.push.Reset()

		// Advance 2 s and delete Alice's account via DeleteAccountData,
		// detaching both production and sandbox channels.
		e.clk.Advance(2 * time.Second)
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE key IS NULL AND publish_key = $1 AND final_e IS NOT NULL AND final_z IS NOT NULL AND final_w IS NOT NULL`, key); n != 2 {
			t.Fatalf("detached channels with complete final tuple = %d, want 2", n)
		}

		// First purge broadcast on each channel times out; retry 5 s later succeeds.
		var mu sync.Mutex
		attemptsByChan := map[string]int{}
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "delete" {
				return apns.Result{Status: http.StatusNoContent}, nil
			}
			if op.Kind == "broadcast" {
				mu.Lock()
				attemptsByChan[op.Channel]++
				n := attemptsByChan[op.Channel]
				mu.Unlock()
				if n == 1 {
					return apns.Result{}, context.DeadlineExceeded
				}
				return apns.Result{Status: http.StatusOK}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		// Attempt 1: both purge broadcasts time out and schedule retries at +5 s.
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 2 {
			t.Fatalf("purge attempt 1 CountdownOnce: n=%d err=%v, want 2", n, err)
		}
		// Retry 5 s later: both succeed and delete their channels.
		e.clk.Advance(5 * time.Second)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 2 {
			t.Fatalf("purge retry CountdownOnce: n=%d err=%v, want 2", n, err)
		}

		byChan := map[string][]apnstest.ChannelOp{}
		for _, op := range e.push.Ops() {
			if op.Kind == "broadcast" {
				byChan[op.Channel] = append(byChan[op.Channel], op)
			}
		}
		if len(byChan) != 2 {
			t.Fatalf("channels broadcast to = %d, want 2 (production + sandbox)", len(byChan))
		}
		var canonicalCS []byte
		for ch, ops := range byChan {
			if len(ops) != 2 {
				t.Fatalf("channel %s broadcasts = %d, want 2 (timeout + 5s retry)", ch, len(ops))
			}
			cs1 := extractRawContentState(t, ops[0].B.Payload)
			cs2 := extractRawContentState(t, ops[1].B.Payload)
			if !bytes.Equal(cs1, cs2) {
				t.Fatalf("channel %s retry content-state differed: first=%s retry=%s", ch, cs1, cs2)
			}
			aps1 := decodeInternalAPS(t, ops[0].B.Payload)
			aps2 := decodeInternalAPS(t, ops[1].B.Payload)
			if aps1["event"] != "end" || aps2["event"] != "end" {
				t.Fatalf("channel %s events = (%v, %v), want (end, end)", ch, aps1["event"], aps2["event"])
			}
			if aps1["timestamp"] != aps2["timestamp"] {
				t.Fatalf("channel %s timestamps differed: first=%v retry=%v", ch, aps1["timestamp"], aps2["timestamp"])
			}
			if canonicalCS == nil {
				canonicalCS = cs1
			} else if !bytes.Equal(canonicalCS, cs1) {
				t.Fatalf("cross-env detached content-state differed: %s vs %s", canonicalCS, cs1)
			}
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels`); n != 0 {
			t.Fatalf("channels left after purge retry = %d, want 0", n)
		}
	})

	t.Run("purge_reuses_previously_stored_end_tuple", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'sent' WHERE key = $1 AND kind = 'zero'`, key, e.clk.Now())
		e.push.Reset()

		// Store an end (z=1) via a retryably failing end job.
		e.clk.Advance(600*time.Second + countdowns.Settle)
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "broadcast" {
				return apns.Result{}, context.DeadlineExceeded
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("end attempt 1 CountdownOnce: n=%d err=%v", n, err)
		}
		ops := e.push.Ops()
		if len(ops) != 1 || ops[0].Kind != "broadcast" {
			t.Fatalf("end attempt 1 ops = %+v, want 1 broadcast", ops)
		}
		storedCS := extractRawContentState(t, ops[0].B.Payload)

		// Delete Alice's account 3 s later, then run purge 5 s after that:
		// purge must reuse the exact stored end content-state unchanged.
		e.clk.Advance(3 * time.Second)
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		e.push.Reset()
		e.push.SetChannelRespond(nil)
		e.clk.Advance(5 * time.Second)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge CountdownOnce: n=%d err=%v", n, err)
		}
		var purgeBCs []apnstest.ChannelOp
		for _, op := range e.push.Ops() {
			if op.Kind == "broadcast" {
				purgeBCs = append(purgeBCs, op)
			}
		}
		if len(purgeBCs) != 1 {
			t.Fatalf("purge broadcasts = %d, want 1", len(purgeBCs))
		}
		gotCS := extractRawContentState(t, purgeBCs[0].B.Payload)
		if !bytes.Equal(storedCS, gotCS) {
			t.Fatalf("purge after stored end sent %s, want exact stored tuple %s", gotCS, storedCS)
		}
	})

	// Pins sendCountdownPurgeBroadcast's `case finalE != nil && finalZ != nil && finalW != nil:`
	// branch: when a channel already stores a complete final tuple and a live
	// countdowns row still exists under publish_key with a different ends_at /
	// zero / clock, purge must reuse (final_e, final_z, final_w) verbatim rather
	// than falling through to `case row != nil:` and minting a new end stamp.
	t.Run("stored_final_tuple_takes_precedence_over_live_countdown_row", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		base := e.clk.Now().Unix()
		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		var chanID int64
		if err := e.pool.QueryRow(ctx, `SELECT id FROM countdown_channels WHERE key = $1`, key).Scan(&chanID); err != nil {
			t.Fatal(err)
		}

		e.clk.Advance(10 * time.Second)
		now := e.clk.Now()
		storedE := base + 600
		storedZ := int16(1)
		storedW := base + 3
		// Diverge the live countdown row (ends_at=base+900, z=0, published_end=false)
		// from the channel's stored final tuple (base+600, z=1, w=base+3).
		e.exec(`UPDATE countdowns SET ends_at = $2, state = 'running', published_end = false WHERE key = $1`,
			key, time.Unix(base+900, 0).UTC())
		e.exec(`UPDATE countdown_channels SET final_e = $2, final_z = $3, final_w = $4 WHERE id = $1`,
			chanID, storedE, storedZ, storedW)
		e.exec(`UPDATE countdown_jobs SET done_at = $2, outcome = 'dropped' WHERE key = $1 AND done_at IS NULL`, key, now)
		e.exec(`INSERT INTO countdown_jobs (channel, kind, due_at, expires_at) VALUES ($1, 'purge', $2, $3)`,
			chanID, now, now.Add(time.Hour))

		e.push.Reset()
		var attempts atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			switch op.Kind {
			case "broadcast":
				if attempts.Add(1) == 1 {
					return apns.Result{}, context.DeadlineExceeded
				}
				return apns.Result{Status: http.StatusOK}, nil
			case "delete":
				return apns.Result{Status: http.StatusNoContent}, nil
			default:
				return apns.Result{Status: http.StatusOK}, nil
			}
		})

		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge attempt 1 CountdownOnce: n=%d err=%v", n, err)
		}
		e.clk.Advance(5 * time.Second)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge retry CountdownOnce: n=%d err=%v", n, err)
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
		cs1 := extractRawContentState(t, bcs[0].B.Payload)
		cs2 := extractRawContentState(t, bcs[1].B.Payload)
		if !bytes.Equal(cs1, cs2) {
			t.Fatalf("purge retry content-state differed: first=%s retry=%s", cs1, cs2)
		}
		for i, op := range bcs {
			aps := decodeInternalAPS(t, op.B.Payload)
			got := decodeInternalCountdownPush(t, op.B.Payload)
			if aps["event"] != "end" || got.e != storedE || got.z != storedZ || got.w != storedW || got.ts != storedW {
				t.Fatalf("broadcast %d = (event=%v e=%d z=%d w=%d ts=%d), want (end, e=%d, z=%d, w=%d, ts=%d)",
					i+1, aps["event"], got.e, got.z, got.w, got.ts, storedE, storedZ, storedW, storedW)
			}
		}
		if n := e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND NOT published_end`, key); n != 1 {
			t.Fatalf("purge mutated live countdown row published_end instead of reusing stored final tuple")
		}
	})

	// Pins sendCountdownPurgeBroadcast's default fallback for legacy detached
	// channels with partial final columns: preserves final_w and persists the
	// completed tuple so retries 5 s later send byte-identical content-state.
	t.Run("legacy_detached_partial_tuple_preserves_and_persists_on_retry", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		base := e.clk.Now().Unix()
		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return e.svc.DeleteAccountData(ctx, tx, alice.acct, e.clk.Now())
		}); err != nil {
			t.Fatalf("DeleteAccountData: %v", err)
		}
		var chanID int64
		if err := e.pool.QueryRow(ctx, `SELECT id FROM countdown_channels WHERE key IS NULL AND publish_key = $1`, key).Scan(&chanID); err != nil {
			t.Fatal(err)
		}

		storedW := base + 42
		e.exec(`UPDATE countdown_channels SET final_e = NULL, final_z = NULL, final_w = $2 WHERE id = $1`, chanID, storedW)
		e.push.Reset()

		var attempts atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			switch op.Kind {
			case "broadcast":
				if attempts.Add(1) == 1 {
					return apns.Result{}, context.DeadlineExceeded
				}
				return apns.Result{Status: http.StatusOK}, nil
			case "delete":
				return apns.Result{Status: http.StatusNoContent}, nil
			default:
				return apns.Result{Status: http.StatusOK}, nil
			}
		})

		e.clk.Advance(2 * time.Second)
		attempt1Sec := e.clk.Now().Unix()
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge attempt 1 CountdownOnce: n=%d err=%v", n, err)
		}
		if n := e.count(`SELECT count(*) FROM countdown_channels WHERE id = $1 AND final_e = $2 AND final_z = 0 AND final_w = $3`,
			chanID, attempt1Sec, storedW); n != 1 {
			t.Fatalf("legacy purge attempt 1 did not persist completed final tuple (e=%d, z=0, w=%d)", attempt1Sec, storedW)
		}
		e.clk.Advance(5 * time.Second)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("purge retry CountdownOnce: n=%d err=%v", n, err)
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
		cs1 := extractRawContentState(t, bcs[0].B.Payload)
		cs2 := extractRawContentState(t, bcs[1].B.Payload)
		if !bytes.Equal(cs1, cs2) {
			t.Fatalf("legacy purge retry content-state differed: first=%s retry=%s", cs1, cs2)
		}
		for i, op := range bcs {
			aps := decodeInternalAPS(t, op.B.Payload)
			got := decodeInternalCountdownPush(t, op.B.Payload)
			if aps["event"] != "end" || got.e != attempt1Sec || got.z != 0 || got.w != storedW || got.ts != storedW {
				t.Fatalf("broadcast %d = (event=%v e=%d z=%d w=%d ts=%d), want (end, e=%d, z=0, w=%d, ts=%d)",
					i+1, aps["event"], got.e, got.z, got.w, got.ts, attempt1Sec, storedW, storedW)
			}
		}
	})
}

// J1b item 11: preliminary target outcome writes run inside a fenced
// transaction and write only to pending targets (sent_at IS NULL and outcome
// NULL or 'retry') under a current job claim, so a stale worker never
// overwrites an accepted start.
func TestCountdownStaleOutcomeNeverOverwritesAcceptedStart(t *testing.T) {
	t.Run("stale_worker_after_lease_expiry_cannot_overwrite_accepted_start", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		carol := e.user("carol", "production", true)
		conv := e.group(alice, bob, carol)

		key := e.insertCountdown(conv, alice, 600, bob, carol)
		// Temporarily make Bob and Carol ineligible (muted) when worker A runs
		// triage so worker A genuinely decides both are ineligible before
		// stalling prior to recording the outcome.
		e.exec(`UPDATE conversation_members SET muted_until = $3 WHERE conversation_id = $1 AND account_id = ANY($2)`,
			conv, []ids.ID{bob.acct, carol.acct}, e.clk.Now().Add(time.Hour).UnixMilli())

		stalledCh := make(chan struct{})
		releaseCh := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(releaseCh) }) }
		var stalled atomic.Bool
		e.svc.countdownStartBeforePreliminaryOutcome = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(stalledCh)
			select {
			case <-releaseCh:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		workerADone := make(chan onceRes, 1)
		workerAJoined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			workerADone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlock()
			if !workerAJoined {
				select {
				case <-workerADone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-stalledCh:
		case res := <-workerADone:
			workerAJoined = true
			t.Fatalf("worker A finished before preliminary-outcome hook: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartBeforePreliminaryOutcome")
		}

		// Worker A has decided Bob and Carol are ineligible and is paused
		// before recording the outcome. Expire A's lease, restore eligibility,
		// and let worker B accept Bob's start (sent) while Carol gets a
		// retryable APNs 503 (outcome='retry', sent_at IS NULL).
		e.clk.Advance(countdownLease + time.Second)
		e.exec(`UPDATE conversation_members SET muted_until = NULL WHERE conversation_id = $1 AND account_id = ANY($2)`,
			conv, []ids.ID{bob.acct, carol.acct})
		e.push.SetRespond(func(_ int, _ apns.Environment, n apns.Notification) (apns.Result, error) {
			if n.Token == carol.actTok {
				return apns.Result{Status: http.StatusServiceUnavailable, Reason: "ServiceUnavailable"}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("worker B CountdownOnce: n=%d err=%v", n, err)
		}
		var sentAtBefore *time.Time
		var bobOutcomeBefore, carolOutcomeBefore string
		if err := e.pool.QueryRow(ctx, `SELECT outcome, sent_at FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, bob.dev).Scan(&bobOutcomeBefore, &sentAtBefore); err != nil {
			t.Fatal(err)
		}
		if bobOutcomeBefore != "sent" || sentAtBefore == nil {
			t.Fatalf("after worker B (bob): outcome=%q sent_at=%v, want sent + non-nil", bobOutcomeBefore, sentAtBefore)
		}
		if err := e.pool.QueryRow(ctx, `SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, carol.dev).Scan(&carolOutcomeBefore); err != nil {
			t.Fatal(err)
		}
		if carolOutcomeBefore != "retry" {
			t.Fatalf("after worker B (carol): outcome=%q, want retry", carolOutcomeBefore)
		}

		// Resume stale worker A with its captured ineligibility decision: its
		// fenced write must observe the lost claim and overwrite neither Bob's
		// accepted start nor Carol's retryable target.
		unlock()
		var resA onceRes
		select {
		case resA = <-workerADone:
			workerAJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for worker A")
		}
		if resA.err != nil || resA.n != 1 {
			t.Fatalf("worker A CountdownOnce: n=%d err=%v", resA.n, resA.err)
		}

		var sentAtAfter *time.Time
		var bobOutcomeAfter, carolOutcomeAfter string
		if err := e.pool.QueryRow(ctx, `SELECT outcome, sent_at FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, bob.dev).Scan(&bobOutcomeAfter, &sentAtAfter); err != nil {
			t.Fatal(err)
		}
		if bobOutcomeAfter != "sent" || sentAtAfter == nil || !sentAtAfter.Equal(*sentAtBefore) {
			t.Fatalf("stale worker A overwrote accepted start: outcome=%q sent_at=%v, want sent @ %v", bobOutcomeAfter, sentAtAfter, sentAtBefore)
		}
		if err := e.pool.QueryRow(ctx, `SELECT outcome FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, carol.dev).Scan(&carolOutcomeAfter); err != nil {
			t.Fatal(err)
		}
		if carolOutcomeAfter != "retry" {
			t.Fatalf("stale worker A overwrote retryable target: outcome=%q, want retry", carolOutcomeAfter)
		}
		if len(e.push.Sent()) != 2 {
			t.Fatalf("total start pushes = %d, want 2 (only worker B)", len(e.push.Sent()))
		}
	})

	t.Run("stale_rejected_channel_outcome_cannot_overwrite_accepted_start", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)

		var createCalls atomic.Int32
		e.push.SetChannelRespond(func(_ int, op apnstest.ChannelOp) (apns.Result, error) {
			if op.Kind == "create" {
				if createCalls.Add(1) == 1 {
					// Non-retryable refusal on worker A's attempt so A enters
					// the rejected:<reason> outcome path.
					return apns.Result{Status: http.StatusBadRequest, Reason: "BadTopic"}, nil
				}
				return apns.Result{Status: http.StatusCreated}, nil
			}
			return apns.Result{Status: http.StatusOK}, nil
		})

		stalledCh := make(chan struct{})
		releaseCh := make(chan struct{})
		var releaseOnce sync.Once
		unlock := func() { releaseOnce.Do(func() { close(releaseCh) }) }
		var stalled atomic.Bool
		e.svc.countdownStartBeforeRejectOutcome = func(hookCtx context.Context, k string) {
			if k != key || !stalled.CompareAndSwap(false, true) {
				return
			}
			close(stalledCh)
			select {
			case <-releaseCh:
			case <-hookCtx.Done():
			case <-ctx.Done():
			}
		}

		type onceRes struct {
			n   int
			err error
		}
		workerADone := make(chan onceRes, 1)
		workerAJoined := false
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			workerADone <- onceRes{n: n, err: err}
		}()
		defer func() {
			unlock()
			if !workerAJoined {
				select {
				case <-workerADone:
				case <-ctx.Done():
				}
			}
		}()

		select {
		case <-stalledCh:
		case res := <-workerADone:
			workerAJoined = true
			t.Fatalf("worker A finished before reject-outcome hook: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for countdownStartBeforeRejectOutcome")
		}

		// Expire worker A's lease; worker B reclaims, creates channel, and
		// sends start to Bob.
		e.clk.Advance(countdownLease + time.Second)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("worker B CountdownOnce: n=%d err=%v", n, err)
		}
		var sentAtBefore *time.Time
		var outcomeBefore string
		if err := e.pool.QueryRow(ctx, `SELECT outcome, sent_at FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, bob.dev).Scan(&outcomeBefore, &sentAtBefore); err != nil {
			t.Fatal(err)
		}
		if outcomeBefore != "sent" || sentAtBefore == nil {
			t.Fatalf("after worker B: outcome=%q sent_at=%v, want sent + non-nil", outcomeBefore, sentAtBefore)
		}

		// Resume stale worker A: its fenced outcome write must see the lost
		// claim and leave Bob's accepted start untouched.
		unlock()
		var resA onceRes
		select {
		case resA = <-workerADone:
			workerAJoined = true
		case <-ctx.Done():
			t.Fatal("timed out waiting for worker A")
		}
		if resA.err != nil || resA.n != 1 {
			t.Fatalf("worker A CountdownOnce: n=%d err=%v", resA.n, resA.err)
		}

		var sentAtAfter *time.Time
		var outcomeAfter string
		if err := e.pool.QueryRow(ctx, `SELECT outcome, sent_at FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, bob.dev).Scan(&outcomeAfter, &sentAtAfter); err != nil {
			t.Fatal(err)
		}
		if outcomeAfter != "sent" || sentAtAfter == nil || !sentAtAfter.Equal(*sentAtBefore) {
			t.Fatalf("stale worker A overwrote accepted start: outcome=%q sent_at=%v, want sent @ %v", outcomeAfter, sentAtAfter, sentAtBefore)
		}
	})

	t.Run("fenced_outcome_write_protects_accepted_target_even_under_live_claim", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		e := newCDInternalEnv(t)
		alice := e.user("alice", "production", false)
		bob := e.user("bob", "production", true)
		conv := e.group(alice, bob)

		key := e.insertCountdown(conv, alice, 600, bob)
		if n, err := e.svc.CountdownOnce(ctx); err != nil || n != 1 {
			t.Fatalf("start CountdownOnce: n=%d err=%v", n, err)
		}
		var sentAtBefore *time.Time
		if err := e.pool.QueryRow(ctx, `SELECT sent_at FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, bob.dev).Scan(&sentAtBefore); err != nil || sentAtBefore == nil {
			t.Fatalf("bob sent_at = %v, err = %v", sentAtBefore, err)
		}

		// Even with a fresh live job claim, writing a preliminary outcome must
		// not overwrite a target that is no longer pending (sent_at IS NOT NULL).
		now := e.clk.Now()
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'start', $2, $3)`,
			key, now, now.Add(time.Hour))
		jobs, err := e.svc.claimCountdownJobs(ctx)
		if err != nil || len(jobs) != 1 {
			t.Fatalf("claimCountdownJobs: len=%d err=%v", len(jobs), err)
		}
		fenceLost, err := e.svc.markCountdownTargetsOutcomeFenced(ctx, jobs[0], key, []ids.ID{bob.dev}, "ineligible")
		if err != nil {
			t.Fatalf("markCountdownTargetsOutcomeFenced: %v", err)
		}
		if fenceLost {
			t.Fatal("live claim unexpectedly reported fenceLost")
		}
		var sentAtAfter *time.Time
		var outcomeAfter string
		if err := e.pool.QueryRow(ctx, `SELECT outcome, sent_at FROM countdown_targets WHERE key = $1 AND device_id = $2`,
			key, bob.dev).Scan(&outcomeAfter, &sentAtAfter); err != nil {
			t.Fatal(err)
		}
		if outcomeAfter != "sent" || sentAtAfter == nil || !sentAtAfter.Equal(*sentAtBefore) {
			t.Fatalf("live-claim outcome write overwrote accepted target: outcome=%q sent_at=%v, want sent @ %v", outcomeAfter, sentAtAfter, sentAtBefore)
		}
	})
}
