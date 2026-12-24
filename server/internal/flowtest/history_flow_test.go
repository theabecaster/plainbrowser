package flowtest_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/devices"
)

// historyBlob is an opaque sealed record of n bytes: version 1, then fill.
func historyBlob(n int, fill byte) []byte {
	out := bytes.Repeat([]byte{fill}, n)
	out[0] = 1
	return out
}

func recordID() []byte {
	id := make([]byte, 16)
	_, _ = rand.Read(id)
	return id
}

type histRec struct{ id, blob []byte }

func histBody(recs ...histRec) map[string]any {
	list := []map[string]any{}
	for _, r := range recs {
		list = append(list, map[string]any{"id": b(r.id), "blob": b(r.blob)})
	}
	return map[string]any{"records": list}
}

// histPage reads the log after pos and returns the record ids in order, head and floor.
func (e *env) histPage(token string, after int64, limit int) (ids []string, head, floor float64) {
	e.t.Helper()
	path := "/v1/history/records?after=" + itoa(after)
	if limit > 0 {
		path += "&limit=" + itoa(int64(limit))
	}
	r := e.want(e.call("GET", path, token, nil), 200, "")
	for _, v := range r.Body["records"].([]any) {
		ids = append(ids, v.(map[string]any)["id"].(string))
	}
	return ids, r.Body["head"].(float64), r.Body["floor"].(float64)
}

// Wire §4C: the history log. Records are numbered per account, kept once per id, paged, cut
// oldest-first at the account's cap, forgotten for good, and seen only by the account's own
// bound devices. A write tells the account's other streams.
func TestHistoryLog(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	a1 := ana.first(tok)
	a2, r := ana.enroll(pk)
	e.want(r, 200, "")
	ben, _, btok := e.signUp("ben")
	ben.first(btok)

	// An unbound session cannot read or write.
	unbound, sr := e.passkeySignIn(pk)
	e.want(sr, 200, "")
	e.want(e.call("GET", "/v1/history/records", unbound, nil), 403, "device_required")

	// Empty log.
	got, head, floor := e.histPage(a1.token, 0, 0)
	if len(got) != 0 || head != 0 || floor != 0 {
		t.Fatalf("empty: %v %v %v", got, head, floor)
	}

	// a2's stream hears a1's write.
	s := e.open(a2.token, 0, false)
	s.want("meta")
	one, two, three := histRec{recordID(), historyBlob(300, 0xA1)}, histRec{recordID(), historyBlob(600, 0xA2)}, histRec{recordID(), historyBlob(45, 0xA3)}
	r = e.want(e.call("POST", "/v1/history/records", a1.token, histBody(one, two)), 200, "")
	if r.Body["head"] != float64(2) || r.Body["stored"] != float64(2) {
		t.Fatalf("first write: %v", r.Body)
	}
	if ev := s.want("history"); ev.json(t)["head"] != float64(2) {
		t.Fatalf("event: %v", ev.json(t))
	}
	// The same ids from the other device: nothing new, no event.
	r = e.want(e.call("POST", "/v1/history/records", a2.token, histBody(two, one, three)), 200, "")
	if r.Body["head"] != float64(3) || r.Body["stored"] != float64(1) {
		t.Fatalf("second write: %v", r.Body)
	}
	got, head, _ = e.histPage(a2.token, 0, 0)
	if len(got) != 3 || got[0] != b(one.id) || got[1] != b(two.id) || got[2] != b(three.id) || head != 3 {
		t.Fatalf("read: %v %v", got, head)
	}
	// The first copy stays: a2's blob for "two" did not replace a1's.
	if n := e.count(`SELECT count(*) FROM history_records WHERE record_id = $1 AND blob = $2`, two.id, two.blob); n != 1 {
		t.Fatalf("first copy replaced")
	}
	// Paging.
	got, _, _ = e.histPage(a2.token, 1, 1)
	if len(got) != 1 || got[0] != b(two.id) {
		t.Fatalf("page: %v", got)
	}

	// Another account sees only its own log.
	got, head, _ = e.histPage(btok, 0, 0)
	if len(got) != 0 || head != 0 {
		t.Fatalf("ben sees ana's log: %v", got)
	}

	// Forget: the record goes, and its id is never stored again.
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(two.id), b(recordID())}}), 204, "")
	got, _, _ = e.histPage(a1.token, 0, 0)
	if len(got) != 2 || got[0] != b(one.id) || got[1] != b(three.id) {
		t.Fatalf("after forget: %v", got)
	}
	r = e.want(e.call("POST", "/v1/history/records", a2.token, histBody(two)), 200, "")
	if r.Body["stored"] != float64(0) {
		t.Fatalf("a forgotten id came back: %v", r.Body)
	}

	// Malformed: none, too many, a short id, a blob too short or too long or of another version.
	many := []histRec{}
	for i := 0; i < 101; i++ {
		many = append(many, histRec{recordID(), historyBlob(45, 1)})
	}
	bad := historyBlob(100, 7)
	bad[0] = 2
	for name, body := range map[string]any{
		"none":     map[string]any{"records": []any{}},
		"too many": histBody(many...),
		"short id": histBody(histRec{[]byte{1, 2}, historyBlob(45, 1)}),
		"short":    histBody(histRec{recordID(), historyBlob(44, 1)}),
		"long":     histBody(histRec{recordID(), historyBlob(32830, 1)}),
		"version":  histBody(histRec{recordID(), bad}),
	} {
		if r := e.call("POST", "/v1/history/records", a1.token, body); r.Status != 400 {
			t.Errorf("%s: %d", name, r.Status)
		}
	}
	e.want(e.call("GET", "/v1/history/records?limit=501", a1.token, nil), 400, "malformed")

	// The caps charge each record its blob plus 256 bytes for its row (review round 2): the
	// stored bytes and the server's running total say the same.
	e.spaceAgrees(ana.account, 300+45+2*256)

	// The account's cap: just enough of the oldest records go (here "one", at pos 1), and floor
	// says where the log starts. 2768 = the three records left after it, with their rows.
	e.app.Devs.History = devices.HistoryCaps{Account: 2768}
	big := []histRec{{recordID(), historyBlob(900, 1)}, {recordID(), historyBlob(900, 2)}}
	r = e.want(e.call("POST", "/v1/history/records", a1.token, histBody(big...)), 200, "")
	got, head, floor = e.histPage(a1.token, 0, 0)
	if head != 5 || floor != 1 || len(got) != 3 || got[0] != b(three.id) || got[2] != b(big[1].id) {
		t.Fatalf("cap: %v head %v floor %v", got, head, floor)
	}
	if n := e.count(`SELECT coalesce(sum(octet_length(blob) + 256), 0) FROM history_records WHERE account_id = $1`, ana.account); n > 2768 {
		t.Fatalf("over the cap: %d", n)
	}
	e.spaceAgrees(ana.account, 45+900+900+3*256)
	// The whole server's cap: 507 history_full, nothing stored.
	e.app.Devs.History = devices.HistoryCaps{Total: 1}
	e.want(e.call("POST", "/v1/history/records", a1.token, histBody(histRec{recordID(), historyBlob(45, 9)})), 507, "history_full")
	// At the cap, records already stored cost nothing: a retry is taken (it was 507 before the
	// caps counted after removing duplicates).
	r = e.want(e.call("POST", "/v1/history/records", a2.token, histBody(big...)), 200, "")
	if r.Body["stored"] != float64(0) {
		t.Fatalf("retry at the cap: %v", r.Body)
	}
	e.app.Devs.History = devices.HistoryCaps{}
	e.spaceAgrees(ana.account, 45+900+900+3*256)

	// Deleting the account takes its log.
	e.passkeyReauth(pk, tok)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	for _, table := range []string{"history_records", "history_logs", "history_forgotten"} {
		if n := e.count(`SELECT count(*) FROM `+table+` WHERE account_id = $1`, ana.account); n != 0 {
			t.Errorf("%s kept %d rows", table, n)
		}
	}
	// The running total follows the deletion.
	if n := e.count(`SELECT coalesce(sum(bytes), 0) FROM history_space`); n != 0 {
		t.Errorf("history_space after the deletion: %d", n)
	}
}

// spaceAgrees checks an account's charged bytes and that the server's running total (migration
// 0020's trigger) equals the sum of every account's.
func (e *env) spaceAgrees(account any, want int) {
	e.t.Helper()
	if n := e.count(`SELECT bytes FROM history_logs WHERE account_id = $1`, account); n != want {
		e.t.Fatalf("history_logs.bytes = %d, want %d", n, want)
	}
	if total, sum := e.count(`SELECT coalesce(sum(bytes), 0) FROM history_space`), e.count(`SELECT coalesce(sum(bytes), 0) FROM history_logs`); total != sum {
		e.t.Fatalf("history_space %d, history_logs %d", total, sum)
	}
}

// Wire §4B: the settings record, by revision; a write tells the account's other streams.
func TestAccountSettings(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	a1 := ana.first(tok)
	a2, r := ana.enroll(pk)
	e.want(r, 200, "")

	r = e.want(e.call("GET", "/v1/account/settings", a1.token, nil), 200, "")
	if r.Body["revision"] != float64(0) || r.Body["blob"] != nil {
		t.Fatalf("none: %v", r.Body)
	}
	s := e.open(a2.token, 0, false)
	s.want("meta")
	one := historyBlob(1024, 0x51)
	r = e.want(e.call("PUT", "/v1/account/settings", a1.token, map[string]any{"base": 0, "blob": b(one)}), 200, "")
	if r.Body["revision"] != float64(1) {
		t.Fatalf("first: %v", r.Body)
	}
	if ev := s.want("settings"); ev.json(t)["revision"] != float64(1) {
		t.Fatalf("event: %v", ev.json(t))
	}
	r = e.want(e.call("GET", "/v1/account/settings", a2.token, nil), 200, "")
	if r.Body["revision"] != float64(1) || r.str("blob") != b(one) {
		t.Fatalf("read: %v", r.Body)
	}
	// A repeat answers the same revision; a write on an old base is a conflict naming the current.
	e.want(e.call("PUT", "/v1/account/settings", a1.token, map[string]any{"base": 0, "blob": b(one)}), 200, "")
	two := historyBlob(2048, 0x52)
	r = e.want(e.call("PUT", "/v1/account/settings", a2.token, map[string]any{"base": 0, "blob": b(two)}), 409, "revision_conflict")
	if r.Body["revision"] != float64(1) {
		t.Fatalf("conflict: %v", r.Body)
	}
	e.want(e.call("PUT", "/v1/account/settings", a2.token, map[string]any{"base": 1, "blob": b(two)}), 200, "")
	e.want(e.call("PUT", "/v1/account/settings", a2.token, map[string]any{"base": 2, "blob": b(historyBlob(65537, 1))}), 400, "malformed")
	e.want(e.call("PUT", "/v1/account/settings", a2.token, map[string]any{"base": 2}), 400, "malformed")
	// Another account reads its own (none).
	_, _, btok := e.signUp("ben")
	e.want(e.call("GET", "/v1/account/settings", btok, nil), 403, "device_required")
}

// Forgotten ids are capped per account: a stream of made-up ids cannot grow the server for free.
// The cap is never a dead end (migration 0027): at it, ids forgotten more than 90 days ago make
// room, and with none that old the records still go, answered 204, and only the new ids are not
// remembered (so a late copy could be stored again; the app forgets it again when it sees it).
func TestHistoryForgetCap(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	a1 := ana.first(tok)
	// One id forgotten 100 days ago (relative to the harness clock), and the count at the cap.
	old := recordID()
	e.exec(`INSERT INTO history_logs (account_id, forgotten) VALUES ($1, 200000)`, ana.account)
	e.exec(`INSERT INTO history_forgotten (account_id, record_id, forgotten_at) VALUES ($1, $2, $3)`, ana.account, old, e.clock.Now().Add(-100*24*time.Hour))
	// A stored record to forget at the cap.
	kept, gone := recordID(), recordID()
	e.want(e.call("POST", "/v1/history/records", a1.token, histBody(histRec{kept, historyBlob(45, 1)}, histRec{gone, historyBlob(45, 2)})), 200, "")

	// The old id makes room: the new one is remembered.
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(gone)}}), 204, "")
	if n := e.count(`SELECT count(*) FROM history_forgotten WHERE account_id = $1 AND record_id = $2`, ana.account, old); n != 0 {
		t.Fatalf("the old id stayed")
	}
	if n := e.count(`SELECT forgotten FROM history_logs WHERE account_id = $1`, ana.account); n != 200000 {
		t.Fatalf("count after making room: %d", n)
	}
	e.want(e.call("POST", "/v1/history/records", a1.token, histBody(histRec{gone, historyBlob(45, 3)})), 200, "")
	if n := e.count(`SELECT count(*) FROM history_records WHERE account_id = $1 AND record_id = $2`, ana.account, gone); n != 0 {
		t.Fatalf("a forgotten id was stored again")
	}
	// A retry of an id already forgotten adds nothing and is taken at the cap.
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(gone)}}), 204, "")

	// One free slot, asked for an id already remembered and a new one: the slot goes to the new one.
	e.exec(`UPDATE history_logs SET forgotten = 199999 WHERE account_id = $1`, ana.account)
	fresh := recordID()
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(gone), b(fresh), b(fresh)}}), 204, "")
	if n := e.count(`SELECT count(*) FROM history_forgotten WHERE account_id = $1 AND record_id = $2`, ana.account, fresh); n != 1 {
		t.Fatalf("the new id was not remembered")
	}
	if n := e.count(`SELECT forgotten FROM history_logs WHERE account_id = $1`, ana.account); n != 200000 {
		t.Fatalf("count after the last slot: %d", n)
	}

	// Full, with nothing old enough: the record still goes, the id is not remembered.
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(kept)}}), 204, "")
	if n := e.count(`SELECT count(*) FROM history_records WHERE account_id = $1 AND record_id = $2`, ana.account, kept); n != 0 {
		t.Fatalf("the record stayed at the cap")
	}
	if n := e.count(`SELECT forgotten FROM history_logs WHERE account_id = $1`, ana.account); n != 200000 {
		t.Fatalf("count past the cap: %d", n)
	}
	if n := e.count(`SELECT count(*) FROM history_forgotten WHERE account_id = $1`, ana.account); n != 2 {
		t.Fatalf("forgotten rows: %d", n)
	}
}

// N17: history reads have a daily byte budget per account and one for the whole service. Past
// either, a read answers 429 quota with the wait until the UTC day ends (the app keeps its
// cursor and reads on later); other accounts read on; the next day reads again. /readyz shows
// history_reads at 80 % of the service's budget and history_space at 90 % of the stored cap.
func TestHistoryReadBudget(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	a1 := ana.first(tok)
	ben, _, btok := e.signUp("ben")
	b1 := ben.first(btok)
	// About 1 MiB of history each: 32 records of 32 KiB.
	for _, d := range []string{a1.token, b1.token} {
		recs := []histRec{}
		for i := 0; i < 32; i++ {
			recs = append(recs, histRec{recordID(), historyBlob(32<<10, byte(i))})
		}
		e.want(e.call("POST", "/v1/history/records", d, histBody(recs...)), 200, "")
	}

	// Per account: 2 MiB a day. A whole read is about 1.4 MiB on the wire, so the first passes,
	// the second passes too (the budget is checked before a read), and the third is refused.
	e.app.Devs.History = devices.HistoryCaps{ReadAccount: 2 << 20}
	for i := 0; i < 2; i++ {
		if got, _, _ := e.histPage(a1.token, 0, 500); len(got) != 32 {
			t.Fatalf("read %d: %d records", i, len(got))
		}
	}
	r := e.want(e.call("GET", "/v1/history/records?after=0&limit=500", a1.token, nil), 429, "quota")
	now := e.clock.Now()
	midnight := now.UTC().Truncate(24 * time.Hour).Add(24 * time.Hour)
	if r.Body["retry_after_s"] != float64(int(midnight.Sub(now)/time.Second)+1) || r.Header.Get("Retry-After") == "" {
		t.Fatalf("retry after: %v %q", r.Body["retry_after_s"], r.Header.Get("Retry-After"))
	}
	// Writes and other calls go on; another account reads on.
	e.want(e.call("POST", "/v1/history/records", a1.token, histBody(histRec{recordID(), historyBlob(45, 1)})), 200, "")
	if got, _, _ := e.histPage(b1.token, 0, 500); len(got) != 32 {
		t.Fatalf("ben: %d", len(got))
	}
	// The next UTC day reads again.
	e.clock.Set(midnight)
	if got, _, _ := e.histPage(a1.token, 0, 500); len(got) != 33 {
		t.Fatalf("next day: %d", len(got))
	}

	// The whole service: 5 MiB a day, shared by everyone; the alert comes at 80 %. Today so far:
	// ana's one read, about 1.3 MiB.
	ctx := context.Background()
	e.app.Devs.History = devices.HistoryCaps{ReadTotal: 5 << 20}
	alert := func() bool {
		e.app.Health.Evaluate(ctx)
		return slices.Contains(e.app.Health.Codes(), "history_reads")
	}
	e.histPage(b1.token, 0, 500) // about 2.7 MiB
	if alert() {
		t.Fatalf("an alert at about half the budget: %v", e.app.Health.Codes())
	}
	e.histPage(a1.token, 0, 500) // about 4 MiB: past 80 %
	if !alert() {
		t.Fatalf("no alert near the service's budget: %v", e.app.Health.Codes())
	}
	e.histPage(b1.token, 0, 500) // still under: past 100 % after it
	e.want(e.call("GET", "/v1/history/records?after=0", b1.token, nil), 429, "quota")
	e.want(e.call("GET", "/v1/history/records?after=0", a1.token, nil), 429, "quota")

	// Concurrent reads cannot pass the budget by more than one page: each charges its page's
	// largest size before reading. 20 at once against a fresh 2 MiB day, about 1.3 MiB a page.
	e.clock.Advance(24 * time.Hour)
	e.app.Devs.History = devices.HistoryCaps{ReadAccount: 2 << 20}
	var wg sync.WaitGroup
	var passed atomic.Int32
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if e.call("GET", "/v1/history/records?after=0&limit=33", a1.token, nil).Status == 200 {
				passed.Add(1)
			}
		}()
	}
	wg.Wait()
	if n := passed.Load(); n < 1 || n > 2 {
		t.Fatalf("%d concurrent reads passed a 2 MiB budget", n)
	}

	// The stored history near the server-wide cap: history_space.
	e.app.Devs.History = devices.HistoryCaps{Total: 2 << 20}
	e.app.Health.Evaluate(ctx)
	if !slices.Contains(e.app.Health.Codes(), "history_space") {
		t.Fatalf("no alert near the space cap: %v", e.app.Health.Codes())
	}
	e.app.Devs.History = devices.HistoryCaps{}
	e.app.Health.Evaluate(ctx)
	if c := e.app.Health.Codes(); slices.Contains(c, "history_space") || slices.Contains(c, "history_reads") {
		t.Fatalf("alerts stayed at the defaults: %v", c)
	}
}

// Regression: a single POST /v1/history/records batch mixing already-stored,
// forgotten, in-batch duplicate, and fresh record IDs keeps first-occurrence
// order, assigns contiguous positions without gaps, and matches byte accounting.
func TestHistoryBatchDuplicateAndForgotten(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	a1 := ana.first(tok)

	existing := histRec{recordID(), historyBlob(80, 0x10)}
	forgotten := histRec{recordID(), historyBlob(90, 0x20)}
	dupID := recordID()
	dupFirst := histRec{dupID, historyBlob(100, 0x31)}
	dupSecond := histRec{dupID, historyBlob(220, 0x32)}
	fresh := histRec{recordID(), historyBlob(150, 0x40)}

	// Seed one existing record and forget another beforehand.
	r := e.want(e.call("POST", "/v1/history/records", a1.token, histBody(existing)), 200, "")
	if r.Body["head"] != float64(1) || r.Body["stored"] != float64(1) {
		t.Fatalf("seed write: %v", r.Body)
	}
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(forgotten.id)}}), 204, "")

	// Single mixed batch: existing + forgotten + duplicate (two different blobs) + fresh.
	r = e.want(e.call("POST", "/v1/history/records", a1.token, histBody(existing, forgotten, dupFirst, dupSecond, fresh)), 200, "")
	if r.Body["head"] != float64(3) || r.Body["stored"] != float64(2) {
		t.Fatalf("mixed batch: %v", r.Body)
	}

	// Exact positions (1, 2, 3) with no gaps and no forgotten row.
	if pos := e.count(`SELECT pos FROM history_records WHERE account_id = $1 AND record_id = $2`, ana.account, existing.id); pos != 1 {
		t.Fatalf("existing pos = %d, want 1", pos)
	}
	if pos := e.count(`SELECT pos FROM history_records WHERE account_id = $1 AND record_id = $2`, ana.account, dupID); pos != 2 {
		t.Fatalf("dup pos = %d, want 2", pos)
	}
	if pos := e.count(`SELECT pos FROM history_records WHERE account_id = $1 AND record_id = $2`, ana.account, fresh.id); pos != 3 {
		t.Fatalf("fresh pos = %d, want 3", pos)
	}
	if n := e.count(`SELECT count(*) FROM history_records WHERE account_id = $1 AND record_id = $2`, ana.account, forgotten.id); n != 0 {
		t.Fatalf("forgotten record stored: %d", n)
	}
	// First occurrence of the duplicate ID won; the second blob did not overwrite it.
	if n := e.count(`SELECT count(*) FROM history_records WHERE account_id = $1 AND record_id = $2 AND blob = $3`, ana.account, dupID, dupFirst.blob); n != 1 {
		t.Fatalf("first occurrence of duplicate ID was not kept")
	}
	// Exact byte accounting (80 + 100 + 150 + 3*256 row overhead).
	e.spaceAgrees(ana.account, 80+100+150+3*256)

	// Log read returns records in exact order with head=3, floor=0.
	got, head, floor := e.histPage(a1.token, 0, 0)
	if head != 3 || floor != 0 || len(got) != 3 || got[0] != b(existing.id) || got[1] != b(dupID) || got[2] != b(fresh.id) {
		t.Fatalf("page: %v head=%v floor=%v", got, head, floor)
	}

	// Re-submitting only existing + forgotten + duplicate IDs stores nothing and keeps head/bytes.
	r = e.want(e.call("POST", "/v1/history/records", a1.token, histBody(existing, forgotten, dupSecond, dupFirst)), 200, "")
	if r.Body["head"] != float64(3) || r.Body["stored"] != float64(0) {
		t.Fatalf("noop batch: %v", r.Body)
	}
	e.spaceAgrees(ana.account, 80+100+150+3*256)
}
