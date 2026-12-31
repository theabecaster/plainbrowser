package flowtest_test

import (
	"context"
	"net/http"
	"testing"
	"time"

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

	// The client leaves once the page is read. The account's count is held meanwhile, so that the
	// read ends while the unused part is still to be given back.
	ctx := t.Context()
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
	letRead := hold(`LOCK TABLE history_logs IN ACCESS EXCLUSIVE MODE`)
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
	e.eventually("the read is charged", func() bool { return e.readCounted(ana.account) > page })
	letSettle := hold(`SELECT 1 FROM rate_counters WHERE kind = 'history_read_kib' AND account_id = $1 FOR UPDATE`, ana.account)
	letRead()
	settling := func() bool {
		return e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND wait_event_type = 'Lock' AND query LIKE 'UPDATE rate_counters%'`) > 0
	}
	e.eventually("the page is read", settling)
	leave()
	if err := <-left; err == nil {
		t.Fatal("the client had its answer")
	}
	// The server hears of it at once; half a second is ample.
	for end := time.Now().Add(500 * time.Millisecond); settling() && time.Now().Before(end); {
		time.Sleep(5 * time.Millisecond)
	}
	letSettle()
	for end := time.Now().Add(5 * time.Second); e.readCounted(ana.account) != 2*page && time.Now().Before(end); {
		time.Sleep(5 * time.Millisecond)
	}
	counted(2 * page)
}
