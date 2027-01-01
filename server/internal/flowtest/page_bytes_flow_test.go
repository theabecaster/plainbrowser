package flowtest_test

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

// bytesPage is one page of the queue or the history log, with each row's own bytes.
type bytesPage struct {
	size int64
	head int64
	rows []json.RawMessage
	at   []int64
}

func (e *env) bytesPage(path, token string, after, limit, maxBytes int64) bytesPage {
	e.t.Helper()
	path += "?after=" + itoa(after) + "&limit=" + itoa(limit)
	if maxBytes > 0 {
		path += "&bytes=" + itoa(maxBytes)
	}
	status, _, body := e.raw("ios/412/1", "GET", path, token, "")
	var got struct {
		Rows    []json.RawMessage `json:"rows"`
		Records []json.RawMessage `json:"records"`
		Head    int64             `json:"head"`
	}
	if err := json.Unmarshal(body, &got); status != 200 || err != nil {
		e.t.Fatalf("%s: %d %v", path, status, err)
	}
	p := bytesPage{size: int64(len(body)), head: got.Head, rows: append(got.Rows, got.Records...)}
	for _, row := range p.rows {
		var n struct{ Q, Pos int64 }
		if err := json.Unmarshal(row, &n); err != nil {
			e.t.Fatal(err)
		}
		p.at = append(p.at, n.Q+n.Pos)
	}
	return p
}

// walk reads to the head as the apps do: from the last row's number, until a page has no row or
// ends at the head. Every page is whole, within maxBytes or one row, and as full as it can be.
// head is the number the last row has now.
func (e *env) walk(path, token string, maxBytes, rows int64, head func() int64, between func(page int, through int64)) (pages int) {
	e.t.Helper()
	all := e.bytesPage(path, token, 0, 500, 0)
	if int64(len(all.rows)) != rows {
		e.t.Fatalf("%d rows, want %d", len(all.rows), rows)
	}
	var after int64
	for {
		want := head()
		p := e.bytesPage(path, token, after, 200, maxBytes)
		if p.head != want {
			e.t.Fatalf("bytes %d: head %d after %d, want %d", maxBytes, p.head, after, want)
		}
		if len(p.rows) == 0 {
			e.t.Fatalf("bytes %d: an empty page after %d, head %d", maxBytes, after, p.head)
		}
		if p.size > maxBytes && len(p.rows) > 1 {
			e.t.Fatalf("bytes %d: %d bytes in %d rows", maxBytes, p.size, len(p.rows))
		}
		for i, row := range p.rows {
			after++
			if p.at[i] != after || after <= rows && string(row) != string(all.rows[after-1]) {
				e.t.Fatalf("bytes %d: row %d came as %d or changed", maxBytes, after, p.at[i])
			}
		}
		if after < rows && len(p.rows) < 200 && p.size+1+int64(len(all.rows[after])) <= maxBytes {
			e.t.Fatalf("bytes %d: row %d still fits after %d bytes", maxBytes, after+1, p.size)
		}
		pages++
		if between != nil {
			between(pages, after)
		}
		if after >= p.head {
			if after != want {
				e.t.Fatalf("bytes %d: ended at %d of %d", maxBytes, after, want)
			}
			return pages
		}
	}
}

func TestQueuePageBytes(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	const path = "/v1/queue"
	head := func() int64 { return int64(e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, d.id)) }
	put := func(sizes ...int) {
		for i, n := range sizes {
			if n == 0 {
				e.queueRow(d.id, "void", map[string]any{})
			} else {
				e.queueRow(d.id, "envelope", queueEnvelope(t, byte(i), n))
			}
		}
	}
	ack := func(through int64) {
		e.want(e.call("POST", "/v1/queue/ack", d.token, map[string]any{"through": through}), 200, "")
	}

	// Mixed sizes, one row larger than most budgets in the middle.
	e.emptyQueue(ana.account, d.id, 2)
	for range 12 {
		put(528, 0, 1040, 2064, 528)
	}
	put(32784)
	for range 12 {
		put(528, 0, 0, 4112, 528)
	}
	for _, n := range []int64{1024, 1500, 4096, 8192, 16384, 65536, 1 << 20} {
		pages := e.walk(path, d.token, n, 121, head, nil)
		t.Logf("bytes %d: %d pages", n, pages)
		if (n == 1<<20) != (pages == 1) {
			t.Fatalf("bytes %d: %d pages", n, pages)
		}
	}

	// The exact size of the answer holds its rows; one byte less, one row fewer.
	three := e.bytesPage(path, d.token, 0, 3, 0)
	if got := e.bytesPage(path, d.token, 0, 200, three.size); len(got.rows) != 3 || got.size != three.size {
		t.Fatalf("at the size: %d rows, %d bytes of %d", len(got.rows), got.size, three.size)
	}
	if got := e.bytesPage(path, d.token, 0, 200, three.size-1); len(got.rows) != 2 {
		t.Fatalf("a byte under: %d rows", len(got.rows))
	}
	// limit still holds.
	if got := e.bytesPage(path, d.token, 0, 2, 1<<20); len(got.rows) != 2 {
		t.Fatalf("limit 2: %d rows", len(got.rows))
	}

	// Acknowledged between pages, while new rows arrive: each once, in order.
	e.walk(path, d.token, 4096, 121, head, func(page int, through int64) {
		ack(through)
		if page <= 5 {
			put(528, 2064)
		}
	})
	if n := e.count(`SELECT count(*) FROM queue_rows WHERE device_id = $1`, d.id); n != 0 {
		t.Fatalf("%d rows left", n)
	}

	// One oversized row alone, and at the head of others.
	e.emptyQueue(ana.account, d.id, 0)
	put(32784)
	if got := e.bytesPage(path, d.token, 0, 200, 1024); len(got.rows) != 1 || got.head != 1 {
		t.Fatalf("alone: %d rows, head %d", len(got.rows), got.head)
	}
	put(528)
	if got := e.bytesPage(path, d.token, 0, 200, 8192); len(got.rows) != 1 || got.head != 2 {
		t.Fatalf("first: %d rows, head %d", len(got.rows), got.head)
	}
	// Nothing waiting.
	ack(2)
	if got := e.bytesPage(path, d.token, 2, 200, 1024); len(got.rows) != 0 || got.head != 2 {
		t.Fatalf("empty: %d rows, head %d", len(got.rows), got.head)
	}
}

// Postgres stores repetitive bodies far smaller than they are sent. The page still keeps to its
// bytes, and no row past them is built: one that cannot be built would fail the request.
func TestQueuePageBytesOfCompressedRows(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	e.emptyQueue(ana.account, d.id, 1)
	for range 20 {
		body := queueEnvelope(t, 1, 16)
		body["ct"] = strings.Repeat("A", 43712)
		e.queueRow(d.id, "envelope", body)
	}
	if n := e.count(`SELECT sum(pg_column_size(body)) FROM queue_rows WHERE device_id = $1`, d.id); n >= 65536 {
		t.Fatalf("stored in %d bytes: not compressed", n)
	}
	head := func() int64 { return 20 }
	for _, n := range []int64{1024, 65536, 100_000, 1 << 20} {
		e.walk("/v1/queue", d.token, n, 20, head, nil)
	}
	e.exec(`UPDATE queue_rows SET body = '[]' WHERE device_id = $1 AND q = 5`, d.id)
	if got := e.bytesPage("/v1/queue", d.token, 0, 200, 100_000); len(got.rows) != 2 {
		t.Fatalf("%d rows", len(got.rows))
	}
	e.want(e.call("GET", "/v1/queue?after=0", d.token, nil), 500, "internal")
}

func TestHistoryPageBytes(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	const path = "/v1/history/records"
	head := func() int64 {
		return int64(e.count(`SELECT head FROM history_logs WHERE account_id = $1`, ana.account))
	}
	recs := []histRec{}
	for i := range 60 {
		n := 301 + i%4*512
		if i == 30 {
			n = 32829
		}
		recs = append(recs, histRec{recordID(), historyBlob(n, byte(i))})
	}
	e.want(e.call("POST", path, d.token, histBody(recs...)), 200, "")
	for _, n := range []int64{1024, 4096, 16384, 65536, 1 << 20} {
		e.walk(path, d.token, n, 60, head, nil)
	}
	three := e.bytesPage(path, d.token, 0, 3, 0)
	if got := e.bytesPage(path, d.token, 0, 200, three.size); len(got.rows) != 3 || got.size != three.size {
		t.Fatalf("at the size: %d rows, %d bytes of %d", len(got.rows), got.size, three.size)
	}
	if got := e.bytesPage(path, d.token, 0, 200, three.size-1); len(got.rows) != 2 {
		t.Fatalf("a byte under: %d rows", len(got.rows))
	}
	// The day's read budget is charged with what was sent, not with what was left out.
	e.exec(`DELETE FROM rate_counters WHERE kind = 'history_read_kib'`)
	e.bytesPage(path, d.token, 0, 200, 4096)
	if n := e.count(`SELECT n FROM rate_counters WHERE kind = 'history_read_kib' AND account_id = $1`, ana.account); n < 1 || n > 5 {
		t.Fatalf("charged %d KiB for a page of 4", n)
	}

	// While it reads, nothing is counted yet.
	charged := func() int {
		return e.count(`SELECT coalesce(max(n), 0) FROM rate_counters WHERE kind = 'history_read_kib' AND account_id = $1`, ana.account)
	}
	before := charged()
	tx, err := e.app.Pool.Begin(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(context.Background()) }()
	if _, err := tx.Exec(t.Context(), `LOCK TABLE history_logs IN ACCESS EXCLUSIVE MODE`); err != nil {
		t.Fatal(err)
	}
	done := make(chan int, 1)
	go func() {
		defer close(done) // also when the call fails the test and ends this goroutine
		done <- e.call("GET", path+"?after=0&limit=500&bytes=1024", d.token, nil).Status
	}()
	e.eventually("the page is being read", func() bool {
		return e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND wait_event_type = 'Lock' AND query LIKE '%FROM history_logs%' AND pid <> pg_backend_pid()`) > 0
	})
	early := charged() - before
	if err := tx.Rollback(t.Context()); err != nil {
		t.Fatal(err)
	}
	if status := <-done; status != 200 || early != 0 {
		t.Fatalf("%d, %d KiB counted before the page was read", status, early)
	}
	if n := charged() - before; n < 1 || n > 2 {
		t.Fatalf("charged %d KiB for a page of 1", n)
	}

	// The newest records forgotten: head stays, and the read ends with an empty page below it.
	forget := []string{b(recs[58].id), b(recs[59].id)}
	e.want(e.call("POST", "/v1/history/forget", d.token, map[string]any{"ids": forget}), 204, "")
	for _, n := range []int64{0, 1024, 65536} {
		if got := e.bytesPage(path, d.token, 57, 200, n); len(got.rows) != 1 || got.at[0] != 58 || got.head != 60 {
			t.Fatalf("bytes %d: %d rows, head %d", n, len(got.rows), got.head)
		}
		if got := e.bytesPage(path, d.token, 58, 200, n); len(got.rows) != 0 || got.head != 60 {
			t.Fatalf("bytes %d, past the last: %d rows, head %d", n, len(got.rows), got.head)
		}
	}
}

func TestPageBytesBounds(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	for _, path := range []string{"/v1/queue", "/v1/history/records"} {
		for _, bad := range []string{"0", "1023", "1048577", "-1", "01024", "1e4", "8k", "9223372036854775808", "", "&bytes=1024", "1024&bytes=", "1024&bytes=x", "1024&bytes=1024"} {
			e.want(e.call("GET", path+"?after=0&bytes="+bad, d.token, nil), 400, "malformed")
		}
		for _, good := range []string{"1024", "1048576"} {
			e.want(e.call("GET", path+"?after=0&bytes="+good, d.token, nil), 200, "")
		}
	}
}
