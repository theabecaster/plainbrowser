package devices

import (
	"context"
	"crypto/sha256"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// limitTx answers replaceAllowed's reads from memory and records each
// statement it ran (auth §7.8).
type limitTx struct {
	pgx.Tx
	window []time.Time
	extra  []bool
	held   [][]byte
	ran    []string
}

type limitRow struct{ scan func(dest ...any) error }

func (r limitRow) Scan(dest ...any) error { return r.scan(dest...) }

type limitRows struct {
	pgx.Rows
	n    int
	next int
	scan func(i int, dest ...any) error
}

func (r *limitRows) Close()     {}
func (r *limitRows) Err() error { return nil }
func (r *limitRows) Next() bool { r.next++; return r.next <= r.n }
func (r *limitRows) Scan(dest ...any) error {
	return r.scan(r.next-1, dest...)
}

func (t *limitTx) QueryRow(_ context.Context, sql string, _ ...any) pgx.Row {
	t.ran = append(t.ran, sql)
	switch {
	case strings.Contains(sql, "email_identities"):
		return limitRow{func(dest ...any) error { *dest[0].(*bool) = false; return nil }}
	case strings.Contains(sql, "lag(retired_at)"):
		return limitRow{func(dest ...any) error {
			if len(t.window) > 0 {
				start := t.window[0]
				*dest[0].(**time.Time) = &start
			}
			return nil
		}}
	}
	return limitRow{func(...any) error { return errors.New("unexpected query: " + sql) }}
}

func (t *limitTx) Query(_ context.Context, sql string, _ ...any) (pgx.Rows, error) {
	t.ran = append(t.ran, sql)
	switch {
	case strings.Contains(sql, "FROM retired_account_keys"):
		return &limitRows{n: len(t.window), scan: func(i int, dest ...any) error {
			*dest[0].(*time.Time) = t.window[i]
			*dest[1].(*bool) = t.extra[i]
			return nil
		}}, nil
	case strings.Contains(sql, "token_hash"):
		return &limitRows{n: len(t.held), scan: func(i int, dest ...any) error {
			*dest[0].(*[]byte) = t.held[i]
			return nil
		}}, nil
	}
	return nil, errors.New("unexpected query: " + sql)
}

// A refusal at the limit takes the same statements whichever check refused
// it (spent, past the limit, no list, a wrong token), and the same as an
// allowed one more: its time does not tell which (rx-adv3 minor 7).
func TestEveryRefusalAtTheLimitTakesTheSameWork(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	token := make([]byte, 32)
	token[0] = 7
	sum := sha256.Sum256(token)
	wrong := make([]byte, 32)
	three := []time.Time{now.Add(-3 * time.Hour), now.Add(-2 * time.Hour), now.Add(-time.Hour)}
	four := append([]time.Time{now.Add(-4 * time.Hour)}, three...)
	pad := func(n int) []string {
		out := make([]string, n+1)
		for i := 0; i < n; i++ {
			out[i] = b64.EncodeToString(wrong)
		}
		out[n] = b64.EncodeToString(token)
		return out
	}
	cases := []struct {
		name    string
		window  []time.Time
		extra   []bool
		ended   []string
		allowed bool
	}{
		{"spent", three, []bool{false, true, false}, []string{b64.EncodeToString(token)}, false},
		{"past the limit", four, []bool{false, false, false, false}, []string{b64.EncodeToString(token)}, false},
		{"no list", three, []bool{false, false, false}, nil, false},
		{"a wrong token", three, []bool{false, false, false}, []string{b64.EncodeToString(wrong)}, false},
		{"the proof", three, []bool{false, false, false}, []string{b64.EncodeToString(token)}, true},
		{"proof at 16", three, []bool{false, false, false}, pad(15), true},
		{"proof at 17", three, []bool{false, false, false}, pad(16), false},
	}
	var first []string
	for _, c := range cases {
		tx := &limitTx{window: c.window, extra: c.extra, held: [][]byte{sum[:]}}
		extra, err := replaceAllowed(context.Background(), tx, ids.ID{}, c.ended, now)
		if c.allowed {
			if err != nil || !extra {
				t.Fatalf("%s: got %v %v, want one more", c.name, extra, err)
			}
		} else {
			var he *httpx.Error
			if !errors.As(err, &he) || he.Code != "rate_limited" || extra {
				t.Fatalf("%s: got %v %v, want rate_limited", c.name, extra, err)
			}
		}
		if first == nil {
			first = tx.ran
		} else if !slices.Equal(first, tx.ran) {
			t.Fatalf("%s ran %d statements, spent ran %d: the work tells which check refused", c.name, len(tx.ran), len(first))
		}
	}
	if !slices.ContainsFunc(first, func(s string) bool { return strings.Contains(s, "token_hash") }) {
		t.Fatal("the proof was not checked")
	}
}

// Under the daily limit, replaceAllowed returns before provesRunStart: neither
// the run-anchor query nor the ended-token query executes (review round 30).
func TestUnderTheLimitSkipsProofLookup(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	token := make([]byte, 32)
	token[0] = 7
	sum := sha256.Sum256(token)
	encoded := b64.EncodeToString(token)
	cases := []struct {
		name   string
		window []time.Time
		extra  []bool
		ended  []string
	}{
		{"none in window", nil, nil, []string{encoded}},
		{"one in window", []time.Time{now.Add(-time.Hour)}, []bool{false}, []string{encoded}},
		{"two in window", []time.Time{now.Add(-2 * time.Hour), now.Add(-time.Hour)}, []bool{false, false}, []string{encoded}},
	}
	for _, c := range cases {
		tx := &limitTx{window: c.window, extra: c.extra, held: [][]byte{sum[:]}}
		extra, err := replaceAllowed(context.Background(), tx, ids.ID{}, c.ended, now)
		if err != nil || extra {
			t.Fatalf("%s: got extra=%v err=%v, want false nil", c.name, extra, err)
		}
		for _, sql := range tx.ran {
			if strings.Contains(sql, "lag(retired_at)") {
				t.Fatalf("%s: ran the run-anchor query under the limit: %s", c.name, sql)
			}
			if strings.Contains(sql, "token_hash") || strings.Contains(sql, "ended_sessions") {
				t.Fatalf("%s: ran the ended-token query under the limit: %s", c.name, sql)
			}
		}
		if len(tx.ran) != 2 {
			t.Fatalf("%s: ran %d statements, want 2 (review check and window count)", c.name, len(tx.ran))
		}
	}
}
