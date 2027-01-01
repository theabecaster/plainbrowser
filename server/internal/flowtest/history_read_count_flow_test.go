package flowtest_test

import (
	"context"
	"net/http"
	"testing"
	"time"

	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

// readCounted is the KiB of history the day's count holds for an account; the zero id is the service.
func (e *env) readCounted(account ids.ID) int {
	e.t.Helper()
	return e.count(`SELECT coalesce(max(n), 0) FROM rate_counters WHERE kind = 'history_read_kib' AND account_id = $1`, account)
}

func (e *env) eventually(what string, ok func() bool) {
	e.t.Helper()
	for deadline := time.Now().Add(20 * time.Second); !ok(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatalf("not in time: %s", what)
		}
	}
}

// Wire §4C: the day's read budgets count what a page holds, no more and no less, for the account
// and for the service.
func TestHistoryReadCountsItsPage(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	recs := []histRec{}
	for i := range 20 {
		recs = append(recs, histRec{recordID(), historyBlob(3000, byte(i))})
	}
	const path = "/v1/history/records"
	e.want(e.call("POST", path, d.token, histBody(recs...)), 200, "")
	const page = (64 + 20*3000/3*4 + 20*80 + 1023) / 1024
	counted := func(want int) {
		t.Helper()
		if mine, all := e.readCounted(ana.account), e.readCounted(ids.ID{}); mine != want || all != want {
			t.Fatalf("counted %d and %d KiB, want %d", mine, all, want)
		}
	}

	if got, _, _ := e.histPage(d.token, 0, 200); len(got) != 20 {
		t.Fatalf("%d records", len(got))
	}
	counted(page)

	// A page without records is not charged, and its list is empty, not null. The records are not
	// looked at: another transaction holds their table.
	ctx := t.Context()
	records, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = records.Rollback(context.Background()) }()
	if _, err := records.Exec(ctx, `LOCK TABLE history_records IN ACCESS EXCLUSIVE MODE`); err != nil {
		t.Fatal(err)
	}
	for _, query := range []string{"?after=20&limit=200", "?after=21&limit=200&bytes=1024"} {
		r := e.want(e.call("GET", path+query, d.token, nil), 200, "")
		if got, ok := r.Body["records"].([]any); !ok || len(got) != 0 || r.Body["head"] != float64(20) || r.Body["floor"] != float64(0) || len(r.Body) != 3 {
			t.Fatalf("past the last record: %v", r.Body)
		}
	}
	if err := records.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	counted(page)

	// The client leaves once the page is read, while its count waits for the account's row.
	hold := func(sql string, args ...any) (release func()) {
		t.Helper()
		tx, err := e.app.Pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = tx.Rollback(context.Background()) })
		if _, err := tx.Exec(ctx, sql, args...); err != nil {
			t.Fatal(err)
		}
		return func() {
			if err := tx.Rollback(ctx); err != nil {
				t.Fatal(err)
			}
		}
	}
	letCount := hold(`SELECT 1 FROM rate_counters WHERE kind = 'history_read_kib' AND account_id = $1 FOR UPDATE`, ana.account)
	reqCtx, leave := context.WithCancel(ctx)
	defer leave()
	req, err := http.NewRequestWithContext(reqCtx, "GET", e.base+path+"?after=0&limit=200", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("Authorization", "Bearer "+d.token)
	left := make(chan error, 1)
	go func() {
		res, err := http.DefaultClient.Do(req)
		if err == nil {
			_ = res.Body.Close()
		}
		left <- err
	}()
	counting := func() bool {
		return e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND wait_event_type = 'Lock' AND query LIKE 'INSERT INTO rate_counters%'`) > 0
	}
	e.eventually("the page is read", counting)
	leave()
	if err := <-left; err == nil {
		t.Fatal("the client had its answer")
	}
	// The server hears of it at once; half a second is ample.
	for end := time.Now().Add(500 * time.Millisecond); counting() && time.Now().Before(end); {
		time.Sleep(5 * time.Millisecond)
	}
	letCount()
	for end := time.Now().Add(5 * time.Second); e.readCounted(ana.account) != 2*page && time.Now().Before(end); {
		time.Sleep(5 * time.Millisecond)
	}
	counted(2 * page)
}

// Wire §4C: a page is charged with what it holds, between the read and the answer. While reads are
// under way the day's count stays as it is.
func TestHistoryReadIsChargedAfterTheRead(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	ben, _, btok := e.signUp("ben")
	a, b := ana.first(tok), ben.first(btok)
	const path = "/v1/history/records"
	e.want(e.call("POST", path, a.token, histBody(histRec{recordID(), historyBlob(3000, 1)})), 200, "")
	e.app.Devs.History = devices.HistoryCaps{ReadTotal: 8 << 20}
	t.Cleanup(func() { e.app.Devs.History = devices.HistoryCaps{} })

	tx, err := e.app.Pool.Begin(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(context.Background()) }()
	if _, err := tx.Exec(t.Context(), `LOCK TABLE history_logs IN ACCESS EXCLUSIVE MODE`); err != nil {
		t.Fatal(err)
	}
	status := make(chan int, 2)
	for _, token := range []string{a.token, b.token} {
		go func() {
			got := 0
			defer func() { status <- got }() // also when the call fails the test and ends this goroutine
			got = e.call("GET", path+"?after=0&limit=200", token, nil).Status
		}()
	}
	e.eventually("both reads are under way or answered", func() bool {
		return len(status)+e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND wait_event_type = 'Lock' AND query LIKE '%FROM history_logs%' AND pid <> pg_backend_pid()`) >= 2
	})
	if n := e.readCounted(ids.ID{}); n != 0 {
		t.Errorf("counted %d KiB before a page was read", n)
	}
	if err := tx.Rollback(t.Context()); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if got := <-status; got != 200 {
			t.Errorf("status %d", got)
		}
	}
	if n := e.readCounted(ids.ID{}); n != (64+3000/3*4+80+1023)/1024 {
		t.Errorf("counted %d KiB for one record", n)
	}
}
