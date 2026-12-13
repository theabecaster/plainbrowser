package devices

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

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
