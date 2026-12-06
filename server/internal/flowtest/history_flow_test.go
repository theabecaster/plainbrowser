package flowtest_test

import (
	"bytes"
	"crypto/rand"
	"testing"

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
// 0018's trigger) equals the sum of every account's.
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
func TestHistoryForgetCap(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	a1 := ana.first(tok)
	e.exec(`INSERT INTO history_logs (account_id, forgotten) VALUES ($1, 199999)`, ana.account)
	last := b(recordID())
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{last}}), 204, "")
	// A retry of ids already forgotten adds nothing and is taken at the cap.
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{last}}), 204, "")
	e.want(e.call("POST", "/v1/history/forget", a1.token, map[string]any{"ids": []string{b(recordID())}}), 507, "history_full")
	if n := e.count(`SELECT count(*) FROM history_forgotten WHERE account_id = $1`, ana.account); n != 1 {
		t.Fatalf("forgotten rows: %d", n)
	}
}
