package flowtest_test

import (
	"encoding/json"
	"reflect"
	"slices"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Long keeping (wire §6 "Long keeping"): a device that asks keeps its queue for
// 26 weeks. Every other device keeps what it has.

const (
	day  = 24 * time.Hour
	week = 7 * day
)

// storedKeys are the device's prekeys as the server holds them, oldest first.
func (e *env) storedKeys(d *device) []map[string]any {
	e.t.Helper()
	rows, err := e.app.Pool.Query(e.t.Context(), `SELECT pk, sig FROM prekeys WHERE device_id = $1 ORDER BY not_before`, d.id)
	if err != nil {
		e.t.Fatal(err)
	}
	defer rows.Close()
	var out []map[string]any
	for rows.Next() {
		var pk, sig []byte
		if err := rows.Scan(&pk, &sig); err != nil {
			e.t.Fatal(err)
		}
		out = append(out, map[string]any{"pk": b(pk), "sig": b(sig)})
	}
	return out
}

// uploadLong uploads prekeys and asks for long keeping.
func (e *env) uploadLong(d *device, prekeys []map[string]any) resp {
	e.t.Helper()
	return e.call("POST", "/v1/devices/me/prekeys", d.token, map[string]any{"prekeys": prekeys, "keep_long": true})
}

// askLong asks for a device whose first window started at start, and fills its
// 27 windows, 10 an upload.
func (p *person) askLong(d *device, start time.Time) {
	p.e.t.Helper()
	keys := p.prekeys(d, 1, start.Add(5*week), 22)
	for round := range slices.Chunk(keys, 10) {
		p.e.want(p.e.uploadLong(d, round), 200, "")
	}
}

// longPerson is a person whose one device keeps long.
func (e *env) longPerson(handle string) (*person, *device, *passkey) {
	e.t.Helper()
	start := e.clock.Now()
	p, pk, tok := e.signUp(handle)
	d := p.first(tok)
	p.askLong(d, start)
	return p, d, pk
}

func (e *env) expire() {
	e.t.Helper()
	for _, job := range []string{"retire_prekeys", "expire_queue", "trim_long_queues", "expire_auth", "expire_keys"} {
		e.run(job)
	}
}

func queueNumbers(r resp) []int {
	var out []int
	for _, row := range rowsOf(r) {
		out = append(out, int(row["q"].(float64)))
	}
	return out
}

// A released app says nothing and is answered byte for byte as before.
func TestLongKeepIsAnsweredOnlyWhenAsked(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	key, _ := json.Marshal(e.storedKeys(d)[0])
	for _, c := range []struct{ body, want string }{
		{`{"prekeys":[` + string(key) + `]}`, `{"windows_ahead":5}`},
		{`{"keep_long":true,"prekeys":[` + string(key) + `]}`, `{"row_life_s":15724800,"windows_ahead":5}`},
		{`{"keep_long":false,"prekeys":[` + string(key) + `]}`, `{"windows_ahead":5}`},
		{`{"prekeys":[` + string(key) + `]}`, `{"windows_ahead":5}`},
	} {
		if status, _, got := e.raw("ios/2612290901/1", "POST", "/v1/devices/me/prekeys", tok, c.body); status != 200 || string(got) != c.want {
			t.Errorf("%d %s, want %s", status, got, c.want)
		}
	}
	e.want(e.call("POST", "/v1/devices/me/prekeys", tok, map[string]any{"prekeys": e.storedKeys(d)[:1], "keep_long": "yes"}), 400, "malformed")
}

// A friend writes every week while the phone is off. After 100 days all of it
// is there, each text with the key it was sealed to still named; a phone that
// never asked is signed out as before.
func TestLongKeepPhoneBackAfterMonths(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, ad, _ := e.longPerson("ana")
	ben, bd, _ := e.longPerson("ben")
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	e.friends(ana, ben)
	c := e.dmChat(ben, bd, ana)
	began := e.clock.Now()
	sent := map[float64]time.Time{}
	for range 14 {
		sent[float64(c.say(ben, bd.token, protocol.NotifyNormal))] = e.clock.Now()
		e.put(cd.id, 1)
		e.clock.Advance(week)
		e.expire()
	}
	e.clock.Advance(2 * day)
	e.expire()
	e.want(e.call("GET", "/v1/queue", ctok, nil), 401, "session_invalid")

	page := e.queue(ad.token, 0)
	if page.Body["expired_through"] != float64(0) {
		t.Fatalf("expired_through %v", page.Body["expired_through"])
	}
	marks := map[string]float64{}
	for _, raw := range page.Body["retired_prekeys"].([]any) {
		m := raw.(map[string]any)
		marks[m["prekey_id"].(string)] = m["watermark"].(float64)
	}
	current := e.targets(bd.token, ana.account)
	got, sealedTo := 0, map[string]bool{}
	for _, row := range rowsOf(page) {
		if row["kind"] != "envelope" {
			continue
		}
		got++
		if _, ok := sent[row["seq"].(float64)]; !ok {
			t.Fatalf("a row nobody sent: %v", row["seq"])
		}
		id := row["prekey_id"].(string)
		sealedTo[id] = true
		if mark, retired := marks[id]; retired && mark < row["q"].(float64) {
			t.Fatalf("row %v is above the watermark %v of its key", row["q"], mark)
		} else if !retired && id != b(current[0].prekey[:]) {
			t.Fatalf("the key of row %v, sent on day %v, is not listed", row["q"], sent[row["seq"].(float64)].Sub(began)/day)
		}
	}
	if got != 14 || len(sealedTo) < 14 {
		t.Fatalf("%d of 14 texts, sealed to %d keys", got, len(sealedTo))
	}
	// The stream names the same keys.
	s := e.open(ad.token, int64(page.Body["head"].(float64)), true)
	if meta := s.want("meta").json(t); !reflect.DeepEqual(meta["retired_prekeys"], page.Body["retired_prekeys"]) {
		t.Fatalf("the stream's retired keys differ from the page's: %v", meta["retired_prekeys"])
	}
	// Once read, the list is as short as any phone's.
	e.want(e.call("POST", "/v1/queue/ack", ad.token, map[string]any{"through": page.Body["head"]}), 200, "")
	if n := len(e.queue(ad.token, 0).Body["retired_prekeys"].([]any)); n < 4 || n > 5 {
		t.Fatalf("%d retired keys listed for a phone that read everything", n)
	}
}

// The rows of one device expire in order, 182 days after they came.
func TestLongKeepRowsExpireInOrder(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	_, d, _ := e.longPerson("ana")
	e.put(d.id, 2) // 1, 2
	e.clock.Advance(100 * day)
	e.put(d.id, 2) // 3, 4
	e.clock.Advance(81 * day)
	e.run("expire_queue")
	if got := queueNumbers(e.queue(d.token, 0)); !slices.Equal(got, []int{1, 2, 3, 4}) {
		t.Fatalf("on day 181: %v", got)
	}
	e.clock.Advance(day + time.Minute)
	e.run("expire_queue")
	page := e.queue(d.token, 0)
	if got := queueNumbers(page); !slices.Equal(got, []int{3, 4}) || page.Body["expired_through"] != float64(2) {
		t.Fatalf("on day 182: %v, expired_through %v", got, page.Body["expired_through"])
	}
}

// The life belongs to the device, not to the row: rows already waiting get it
// when the device asks and lose it when an upload no longer asks.
func TestLongKeepTurnedOnAndOff(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	e.put(d.id, 1) // 1
	e.clock.Advance(29 * day)
	e.put(d.id, 1) // 2
	e.want(e.uploadLong(d, e.storedKeys(d)[:1]), 200, "")
	e.clock.Advance(50 * day)
	e.put(d.id, 1) // 3
	e.run("expire_queue")
	if got := queueNumbers(e.queue(tok, 0)); !slices.Equal(got, []int{1, 2, 3}) {
		t.Fatalf("after asking: %v", got)
	}
	e.want(e.call("POST", "/v1/devices/me/prekeys", tok, map[string]any{"prekeys": e.storedKeys(d)[:1]}), 200, "")
	e.run("expire_queue")
	page := e.queue(tok, 0)
	if got := queueNumbers(page); !slices.Equal(got, []int{3}) || page.Body["expired_through"] != float64(2) {
		t.Fatalf("after an upload that does not ask: %v, expired_through %v", got, page.Body["expired_through"])
	}
	e.clock.Advance(91 * day)
	e.want(e.call("GET", "/v1/queue", tok, nil), 401, "session_invalid")
}

// A device that asked stays signed in for 365 days without use, from the
// moment it asks.
func TestLongKeepSession(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	e.want(e.uploadLong(d, e.storedKeys(d)[:1]), 200, "")
	for range 2 { // a use slides it
		e.clock.Advance(364 * day)
		e.run("expire_auth")
		e.queue(tok, 0)
	}
	// Each time it asks, the session has the long life again.
	e.exec(`UPDATE sessions SET expires_at = $2 WHERE device_id = $1`, d.id, e.clock.Now().Add(90*day))
	e.want(e.uploadLong(d, e.storedKeys(d)[:1]), 200, "")
	e.clock.Advance(364 * day)
	e.queue(tok, 0)
	e.clock.Advance(365*day + time.Second)
	e.want(e.call("GET", "/v1/queue", tok, nil), 401, "session_invalid")
	e.run("expire_auth")
	if e.count(`SELECT count(*) FROM device_queues`) != 0 {
		t.Fatal("the device outlived its session")
	}
}

// A device that asked replaces its own keys for windows more than two weeks
// ahead, and holds at most 27 windows.
func TestLongKeepReplacesFarKeys(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	start := e.clock.Now()
	ana, d, _ := e.longPerson("ana")
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ben, bd, ana)
	window := func(i, n int) []map[string]any { return ana.prekeys(d, 1, start.Add(time.Duration(i)*week), n) }
	check := func(what string, r resp, status int, code string) {
		t.Helper()
		if r.Status != status || r.code() != code {
			t.Errorf("%s: %d %q, want %d %q", what, r.Status, r.code(), status, code)
		}
	}
	first := e.storedKeys(d)
	if len(first) != 27 {
		t.Fatalf("%d windows", len(first))
	}
	check("28th window", e.uploadLong(d, window(27, 1)), 400, "bad_window")
	check("stored a moment ago", e.uploadLong(d, window(10, 1)), 400, "bad_window")
	e.clock.Advance(25 * time.Hour)
	check("a window 13 days ahead", e.uploadLong(d, window(2, 1)), 400, "bad_window")
	check("another window", e.uploadLong(d, ana.prekeys(d, 1, start.Add(10*week+time.Hour), 1)), 400, "bad_window")
	check("one bad key in the upload", e.uploadLong(d, append(window(10, 1), window(2, 1)...)), 400, "bad_window")
	check("without asking", e.call("POST", "/v1/devices/me/prekeys", d.token, map[string]any{"prekeys": window(10, 1)}), 400, "bad_window")
	forged := newDevice()
	forged.id = d.id
	check("another key's signature", e.uploadLong(d, ana.prekeys(forged, 1, start.Add(10*week), 1)), 400, "bad_signature")
	if !reflect.DeepEqual(e.storedKeys(d), first) {
		t.Fatal("a refused upload changed a key")
	}

	fresh := window(3, 10)
	r := e.want(e.uploadLong(d, fresh), 200, "")
	if r.Body["windows_ahead"] != float64(27) {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.uploadLong(d, fresh), 200, "") // its answer was lost
	want := slices.Concat(first[:3], fresh, first[13:])
	if got := e.storedKeys(d); !reflect.DeepEqual(got, want) {
		t.Fatal("not exactly windows 3 to 12 were replaced")
	}
	// A late copy of the older upload does not bring a replaced key back.
	check("a replaced key", e.uploadLong(d, first[3:13]), 400, "bad_window")
	// In that window, a text sealed to the replaced key is refused, and one
	// sealed to the new key goes.
	e.clock.Advance(5*week - 24*time.Hour)
	raw, _ := enc.DecodeString(first[5]["pk"].(string))
	old, _ := protocol.ParsePrekey(raw)
	to := append(e.targets(btok, ben.account), target{account: ana.account, device: d.id, prekey: old.ID()})
	e.want(e.call("POST", "/v1/bundles", btok, e.newDraft(ben.account, c.id, 1, c.hash, protocol.ClassMessage, protocol.NotifyNormal, to).wire()), 409, "prekey_stale")
	c.say(ben, btok, protocol.NotifyNormal)
	// Five windows have ended: there is room for five more, and no sixth.
	check("a 28th window later", e.uploadLong(d, window(27, 6)), 400, "bad_window")
	r = e.want(e.uploadLong(d, window(27, 5)), 200, "")
	if r.Body["windows_ahead"] != float64(27) {
		t.Fatalf("%v", r.Body)
	}
}

// A queue holds so many rows and bytes past 30 days; the oldest go first.
// Younger rows neither go nor take their place.
func TestLongKeepQueueCaps(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	_, ad, _ := e.longPerson("ana")

	put := func(d *device, n int) {
		e.put(d.id, n)
		e.exec(`UPDATE queue_rows SET kind = 'envelope' WHERE device_id = $1`, d.id)
	}
	e.app.Devs.Queue = devices.QueueCaps{Rows: 10}
	put(ad, 8)
	e.clock.Advance(10 * day)
	put(ad, 8)
	e.clock.Advance(20*day - time.Minute)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); len(got) != 16 {
		t.Fatalf("a row younger than 30 days went: %v", got)
	}
	e.clock.Advance(2 * time.Minute)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); len(got) != 16 {
		t.Fatalf("8 rows past 30 days, 8 younger: %v", got)
	}
	e.clock.Advance(10 * day)
	e.run("trim_long_queues")
	page := e.queue(ad.token, 0)
	if got := queueNumbers(page); len(got) != 10 || got[0] != 7 || page.Body["expired_through"] != float64(6) {
		t.Fatalf("past 10 rows: %v, expired_through %v", got, page.Body["expired_through"])
	}
	e.clock.Advance(30 * day)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); len(got) != 10 {
		t.Fatalf("10 rows within the cap: %v", got)
	}

	// Bytes: what a row takes, 100 more for each row; what was read no longer
	// counts.
	e.want(e.call("POST", "/v1/queue/ack", ad.token, map[string]any{"through": 16}), 200, "")
	put(ad, 3) // 17 to 19
	size := e.count(`SELECT pg_column_size(body) + 100 FROM queue_rows WHERE device_id = $1 AND q = 17`, ad.id)
	e.app.Devs.Queue = devices.QueueCaps{Bytes: int64(3 * size)}
	e.clock.Advance(31 * day)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); !slices.Equal(got, []int{17, 18, 19}) {
		t.Fatalf("3 rows in 3 rows' bytes: %v", got)
	}
	put(ad, 1)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); !slices.Equal(got, []int{17, 18, 19, 20}) {
		t.Fatalf("a young row took an old one's place: %v", got)
	}
	e.clock.Advance(31 * day)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); !slices.Equal(got, []int{18, 19, 20}) {
		t.Fatalf("one row more than the bytes: %v", got)
	}
	// Other rows take no message's place until all rows pass twice the bytes.
	e.put(ad.id, 3) // 21 to 23
	e.clock.Advance(31 * day)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); !slices.Equal(got, []int{18, 19, 20, 21, 22, 23}) {
		t.Fatalf("3 messages and 3 other rows: %v", got)
	}
	e.put(ad.id, 1)
	e.clock.Advance(31 * day)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(ad.token, 0)); !slices.Equal(got, []int{19, 20, 21, 22, 23, 24}) {
		t.Fatalf("7 rows in 6 rows' bytes: %v", got)
	}

	// A device that did not ask is not trimmed.
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.app.Devs.Queue = devices.QueueCaps{Rows: 1}
	put(bd, 3)
	e.clock.Advance(31 * day)
	e.run("trim_long_queues")
	if got := queueNumbers(e.queue(btok, 0)); len(got) != 3 {
		t.Fatalf("trimmed a device that did not ask: %v", got)
	}
}

// In a group the account has not accepted, texts keep today's 30 days; the
// rows around them stay. A direct request is one text: it waits.
func TestLongKeepGroupOfStrangers(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, ad, _ := e.longPerson("ana")
	ben, bd, _ := e.longPerson("ben")
	dot, dd, _ := e.longPerson("dot")
	e.friends(ana, ben)
	friends := e.dmChat(ben, bd, ana)
	friends.say(ben, bd.token, protocol.NotifyNormal)
	request := e.dmChat(dot, dd, ana)
	request.say(dot, dd.token, protocol.NotifyNormal)
	group, r := e.group(dd, dot, ana)
	e.want(r, 200, "")
	for range 3 {
		group.say(dot, dd.token, protocol.NotifyNormal)
	}
	before := e.kinds(ad.token, 0)
	e.clock.Advance(29 * day)
	e.expire()
	if got := e.kinds(ad.token, 0); !slices.Equal(got, before) {
		t.Fatalf("on day 29: %v", got)
	}
	e.clock.Advance(2 * day)
	group.say(dot, dd.token, protocol.NotifyNormal)
	e.expire()
	rows := rowsOf(e.queue(ad.token, 0))
	void, kept := 0, map[string]int{}
	for i, row := range rows {
		if row["q"] != float64(i+1) {
			t.Fatalf("a queue number is missing: %v", row)
		}
		switch row["kind"] {
		case "void":
			if void++; len(row) != 3 {
				t.Fatalf("a void row kept something: %v", row)
			}
		case "envelope":
			kept[row["conversation_id"].(string)]++
		default:
			if row["kind"] != before[i] {
				t.Fatalf("row %d changed", i+1)
			}
		}
	}
	if void != 3 || kept[friends.id.String()] != 1 || kept[request.id.String()] != 1 || kept[group.id.String()] != 1 {
		t.Fatalf("%d void, kept %v", void, kept)
	}
	// Nothing else takes a friend's place: no void row, no commit, no young text
	// of the strangers'.
	old := len(rows) - 1
	e.app.Devs.Queue = devices.QueueCaps{Rows: 2}
	e.run("trim_long_queues")
	if got := rowsOf(e.queue(ad.token, 0)); len(got) != len(rows) {
		t.Fatalf("%d of %d rows after the trim", len(got), len(rows))
	}
	// All rows past 30 days have a limit too, void ones included.
	e.app.Devs.Queue = devices.QueueCaps{All: int64(old - 1)}
	e.run("trim_long_queues")
	if got := rowsOf(e.queue(ad.token, 0)); len(got) != len(rows)-1 {
		t.Fatalf("%d of %d rows after the trim of all", len(got), len(rows))
	}
}

// Whether a group's text is a stranger's is decided when it comes: one from a
// group the account was in stays after strangers add it again, and removing the
// account does not save a stranger's. Accepting the group does.
func TestLongKeepGroupMembershipChanges(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, ad, _ := e.longPerson("ana")
	ben, bd, _ := e.longPerson("ben")
	dot, dd, _ := e.longPerson("dot")
	e.friends(ana, ben)
	text := func(by *person, d *device) ids.ID {
		t.Helper()
		g, r := e.group(d, by, ana)
		e.want(r, 200, "")
		g.say(by, d.token, protocol.NotifyNormal)
		return g.id
	}
	again, left := text(ben, bd), text(ben, bd)
	removed, accepted := text(dot, dd), text(dot, dd)
	state := `UPDATE conversation_members SET state = $3 WHERE conversation_id = $1 AND account_id = $2`
	gone := `DELETE FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`
	e.exec(state, again, ana.account, "request")
	e.exec(gone, left, ana.account)
	e.exec(gone, removed, ana.account)
	e.exec(state, accepted, ana.account, "accepted")
	e.clock.Advance(31 * day)
	e.run("trim_long_queues")
	kept := map[string]bool{}
	for _, row := range rowsOf(e.queue(ad.token, 0)) {
		if row["kind"] == "envelope" {
			kept[row["conversation_id"].(string)] = true
		}
	}
	if len(kept) != 3 || kept[removed.String()] {
		t.Fatalf("kept %v; want %s, %s and %s", kept, again, left, accepted)
	}
}

// What ends a queue or a text today ends it also after 100 days.
func TestLongKeepDeletes(t *testing.T) {
	setup := func(t *testing.T) (e *env, ana, ben *person, ad, bd *device, apk, bpk *passkey) {
		e = newDeviceEnv(t)
		e.gateOff()
		ana, ad, apk = e.longPerson("ana")
		ben, bd, bpk = e.longPerson("ben")
		e.friends(ana, ben)
		c := e.dmChat(ben, bd, ana)
		c.say(ben, bd.token, protocol.NotifyNormal)
		e.clock.Advance(100 * day)
		e.expire()
		if got := e.kinds(ad.token, 0); !slices.Equal(got, []string{"commit", "envelope"}) {
			t.Fatalf("before: %v", got)
		}
		return
	}
	gone := func(t *testing.T, e *env, d *device) {
		t.Helper()
		if n := e.count(`SELECT (SELECT count(*) FROM queue_rows WHERE device_id = $1) + (SELECT count(*) FROM device_queues WHERE device_id = $1)
			+ (SELECT count(*) FROM sessions WHERE device_id = $1) + (SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NULL)`, d.id); n != 0 {
			t.Fatalf("%d rows left of the device", n)
		}
		e.want(e.call("GET", "/v1/queue", d.token, nil), 401, "session_invalid")
	}
	voided := func(t *testing.T, e *env, d *device) {
		t.Helper()
		if got := e.kinds(d.token, 0); len(got) < 2 || got[1] != "void" {
			t.Fatalf("%v", got)
		}
	}
	t.Run("block", func(t *testing.T) {
		e, _, ben, ad, _, _, _ := setup(t)
		e.want(e.call("PUT", "/v1/blocks/"+ben.account.String(), ad.token, nil), 204, "")
		voided(t, e, ad)
	})
	t.Run("sender deletes the account", func(t *testing.T) {
		e, _, _, ad, bd, _, bpk := setup(t)
		e.passkeyReauth(bpk, bd.token)
		e.want(e.call("POST", "/v1/account/delete", bd.token, map[string]any{}), 200, "")
		voided(t, e, ad)
	})
	t.Run("delete account", func(t *testing.T) {
		e, _, _, ad, _, apk, _ := setup(t)
		e.passkeyReauth(apk, ad.token)
		e.want(e.call("POST", "/v1/account/delete", ad.token, map[string]any{}), 200, "")
		gone(t, e, ad)
	})
	t.Run("sign out", func(t *testing.T) {
		e, _, _, ad, _, _, _ := setup(t)
		e.want(e.call("POST", "/v1/auth/sign-out", ad.token, map[string]any{}), 204, "")
		gone(t, e, ad)
	})
	t.Run("removed device", func(t *testing.T) {
		e, ana, _, ad, _, apk, _ := setup(t)
		d2, r := ana.enroll(apk, ad.id)
		e.want(r, 200, "")
		gone(t, e, ad)
		// The new device has not asked.
		e.put(d2.id, 1)
		e.clock.Advance(31 * day)
		e.run("expire_queue")
		if got := e.kinds(d2.token, 0); len(got) != 0 {
			t.Fatalf("the new device kept %v", got)
		}
	})
	t.Run("restore", func(t *testing.T) {
		e, _, _, ad, _, _, _ := setup(t)
		e.run("tick")
		e.restart(func(c *config.Config) { c.RestoreID = ids.NewV4().String() })
		gone(t, e, ad)
	})
}

// An id forgotten from the history is remembered longer than a row that could
// bring its record back may wait.
func TestLongKeepForgottenHistoryIDs(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, d, _ := e.longPerson("ana")
	young, old := recordID(), recordID()
	e.exec(`INSERT INTO history_logs (account_id, forgotten) VALUES ($1, 200000)`, ana.account)
	e.exec(`INSERT INTO history_forgotten (account_id, record_id, forgotten_at) VALUES ($1, $2, $3), ($1, $4, $5)`, ana.account,
		young, e.clock.Now().Add(-216*day), old, e.clock.Now().Add(-218*day))
	e.want(e.call("POST", "/v1/history/forget", d.token, map[string]any{"ids": []string{b(recordID())}}), 204, "")
	if e.count(`SELECT count(*) FROM history_forgotten WHERE record_id = $1`, young) != 1 ||
		e.count(`SELECT count(*) FROM history_forgotten WHERE record_id = $1`, old) != 0 {
		t.Fatal("not exactly the ids past every waiting row made room")
	}
}
