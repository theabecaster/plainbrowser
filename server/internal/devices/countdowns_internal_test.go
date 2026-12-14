package devices

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/countdowns"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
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
	return decodedCountdownPush{
		e:         getNum(cs, "e"),
		z:         int16(getNum(cs, "z")),
		w:         getNum(cs, "w"),
		ts:        getNum(aps, "timestamp"),
		staleDate: getNum(aps, "stale-date"),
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

		// Advance published content while run A's fence is still valid.
		e.clk.Advance(10 * time.Second)
		wantE := base + 900
		wantZ := int16(0)
		wantW := base + 10
		e.exec(`UPDATE countdowns SET ends_at = $2, extensions = 1, published_e = $3, published_z = $4, published_w = $5 WHERE key = $1`,
			key, time.Unix(wantE, 0).UTC(), wantE, wantZ, wantW)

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
		if endsAt.Unix() != wantE || *pubE != wantE || *pubZ != wantZ || *pubW != wantW {
			t.Fatalf("countdowns row = (ends_at=%d, published_e=%d, published_z=%d, published_w=%d), want (e=%d, z=%d, w=%d)",
				endsAt.Unix(), *pubE, *pubZ, *pubW, wantE, wantZ, wantW)
		}
		sent := e.push.Sent()
		if len(sent) != 1 {
			t.Fatalf("sent = %d pushes, want 1", len(sent))
		}
		for i, s := range sent {
			got := decodeInternalCountdownPush(t, s.N.Payload)
			if got.e != *pubE || got.z != *pubZ || got.staleDate != *pubE {
				t.Fatalf("start %d carried (e=%d, z=%d, stale-date=%d), want published (e=%d, z=%d)",
					i, got.e, got.z, got.staleDate, *pubE, *pubZ)
			}
			if got.w < *pubW || got.ts < *pubW || got.w != got.ts {
				t.Fatalf("start %d carried (w=%d, ts=%d), want w == ts >= published_w (%d)",
					i, got.w, got.ts, *pubW)
			}
			if got.w != wantW {
				t.Fatalf("start %d carried w=%d, want %d", i, got.w, wantW)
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
// is in flight waits for the publish lock, then deletes the countdown; no send
// happens afterwards.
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
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES ($1, 'production', 'Y2gt00000151', $2, $3)`, key, e.clk.Now(), e.clk.Now().Add(countdowns.Life))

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

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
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
			t.Fatalf("CountdownOnce finished before call 1 entered: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for call 1 in flight")
		}

		e.clk.Advance(countdowns.Life)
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
		e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at) VALUES
			($1, 'production', 'Y2gt00000152', $2, $3),
			($1, 'sandbox', 'Y2gt00000153', $2, $3)`, key, now, now.Add(countdowns.Life))
		e.exec(`INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			key, now, now.Add(countdowns.Life))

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

		type onceRes struct {
			n   int
			err error
		}
		runDone := make(chan onceRes, 1)
		go func() {
			n, err := e.svc.CountdownOnce(ctx)
			runDone <- onceRes{n: n, err: err}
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
			t.Fatalf("CountdownOnce finished before broadcast 1 entered: n=%d err=%v", res.n, res.err)
		case <-ctx.Done():
			t.Fatal("timed out waiting for broadcast 1 in flight")
		}

		e.clk.Advance(countdowns.Life)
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
			_, err := e.svc.storeChannel(ctx, intentK2, k2, string(apns.Production), fmt.Sprintf("Y2gtB%07d", iter), now)
			return err
		})
		launch("store_k1_sandbox", func() error {
			_, err := e.svc.storeChannel(ctx, intentK1, k1, string(apns.Sandbox), fmt.Sprintf("Y2gtC%07d", iter), now)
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
	if capN < 1 || capN >= poolMax {
		t.Fatalf("publish cap = %d for pool max = %d, want 1 <= cap < poolMax", capN, poolMax)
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
	waitErr := e.svc.withCountdownPublishLock(waitCtx, "cap-wait-cancel-key", func(*pgxpool.Conn) error {
		t.Error("publish lock callback ran while concurrency cap was full")
		return nil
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
