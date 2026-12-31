package flowtest_test

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"maps"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// filler is n bytes that look sealed and are the same in every run.
func filler(seed byte, n int) []byte {
	out := make([]byte, 0, n+sha256.Size)
	block := sha256.Sum256([]byte{seed})
	for len(out) < n {
		out = append(out, block[:]...)
		block = sha256.Sum256(block[:])
	}
	return out[:n]
}

func fixedID(t *testing.T, n string) ids.ID {
	t.Helper()
	id, err := ids.Parse("00000000-0000-4000-8000-0000000000" + n)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

// queueEnvelope is an envelope row's body with a ciphertext of n bytes.
func queueEnvelope(t *testing.T, seed byte, n int) map[string]any {
	return map[string]any{"sender_device": fixedID(t, "03"), "client_id": fixedID(t, "04"), "class": "message", "notify": "normal",
		"retract_seq": nil, "prekey_id": b(filler(seed, 16)), "enc": b(filler(seed+1, 32)), "ct": b(filler(seed+2, n))}
}

// queueRow puts one row at the end of the device's queue.
func (e *env) queueRow(device ids.ID, kind string, body map[string]any) {
	e.t.Helper()
	raw, err := json.Marshal(body)
	if err != nil {
		e.t.Fatal(err)
	}
	var conversation, sender, seq any
	if kind == "envelope" {
		conversation, sender, seq = fixedID(e.t, "01"), fixedID(e.t, "02"), 7
	}
	e.exec(`WITH d AS (UPDATE device_queues SET last_q = last_q + 1 WHERE device_id = $1 RETURNING last_q)
		INSERT INTO queue_rows (device_id, q, kind, at, conversation_id, seq, sender_account, body)
		SELECT $1, last_q, $2, $3, $4, $5, $6, $7 FROM d`, device, kind, t0, conversation, seq, sender, raw)
}

// emptyQueue starts the device's queue again, with retired prekeys that are the same in every run.
func (e *env) emptyQueue(account, device ids.ID, retired int) {
	e.t.Helper()
	e.exec(`DELETE FROM queue_rows WHERE device_id = $1`, device)
	e.exec(`UPDATE device_queues SET last_q = 0, acked_through = 0, expired_through = 0 WHERE device_id = $1`, device)
	e.exec(`DELETE FROM prekeys WHERE device_id = $1`, device)
	for i := range retired {
		e.exec(`INSERT INTO prekeys (device_id, prekey_id, account_id, pk, sig, not_before, not_after, retired_at, watermark)
			VALUES ($1, $2, $3, ''::bytea, ''::bytea, $4, $5, $6, $7)`, device, filler(byte(200+i), 16), account,
			t0.Add(time.Duration(i-9)*time.Hour).UnixMilli(), t0.Add(time.Hour).UnixMilli(), t0, i)
	}
}

// raw sends the request as an app does and returns the answer's bytes.
func (e *env) raw(client, method, path, token, body string) (int, http.Header, []byte) {
	e.t.Helper()
	req, err := http.NewRequest(method, e.base+path, strings.NewReader(body))
	if err != nil {
		e.t.Fatal(err)
	}
	req.Header.Set("Plain-Client", client)
	req.Header.Set("Authorization", "Bearer "+token)
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	out, err := io.ReadAll(res.Body)
	if err != nil {
		e.t.Fatal(err)
	}
	return res.StatusCode, res.Header, out
}

// Apps 1.0 and 1.1.0 ask with after and limit=200 only. The sums are of the answers the server
// gave before the bytes parameter existed: a request without it is answered byte for byte so.
func TestPagesWithoutBytesAreUnchanged(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)

	// Two full pages and a part, with a row as large as they come in the second.
	fill := func() {
		e.emptyQueue(ana.account, d.id, 2)
		for i := range 450 {
			switch {
			case i == 249:
				e.queueRow(d.id, "envelope", queueEnvelope(t, 9, 32784))
			case i%50 == 10:
				e.queueRow(d.id, "void", map[string]any{})
			case i%50 == 20:
				e.queueRow(d.id, "commit", map[string]any{"commit": b(filler(byte(i), 700)), "sig": b(filler(1, 64))})
			default:
				e.queueRow(d.id, "envelope", queueEnvelope(t, byte(i), 528+i%3*512))
			}
		}
	}
	check := func(what string, status int, h http.Header, body []byte, want string) {
		t.Helper()
		sum := sha256.Sum256(body)
		if got := hex.EncodeToString(sum[:]); status != 200 || got != want {
			t.Errorf("%s: %d, %d bytes, sum %s, want %s", what, status, len(body), got, want)
		}
		names := slices.Sorted(maps.Keys(h))
		if !slices.Equal(names, []string{"Cache-Control", "Content-Length", "Content-Type", "Date", "Plain-Request-Id"}) ||
			h.Get("Content-Type") != "application/json" || h.Get("Cache-Control") != "no-store" || h.Get("Content-Length") != itoa(int64(len(body))) {
			t.Errorf("%s: headers %v", what, h)
		}
	}
	pages := []string{
		"31930a6068e9ac34f921e1e57cda10b6c048e53006d1ba10b9f95b8dd1fc8da9",
		"a629590211ae2750679ec86f04b0823ae9c5d2d20f8310ec8c3344eac240e8bd",
		"a10bdc531570b3495a65f235db2d4f3248821673e4fa882548fc33b9d7b07d9c",
	}
	for _, client := range []string{"ios/2612212143/1", "ios/2612290901/1"} {
		fill()
		var after, seen int64
		for i, want := range pages {
			status, h, body := e.raw(client, "GET", "/v1/queue?after="+itoa(after)+"&limit=200", d.token, "")
			check("queue page "+itoa(int64(i+1)), status, h, body, want)
			var page struct {
				Rows []struct {
					Q int64 `json:"q"`
				} `json:"rows"`
				Head int64 `json:"head"`
			}
			if err := json.Unmarshal(body, &page); err != nil || len(page.Rows) == 0 {
				t.Fatalf("page %d: %v, %d rows", i+1, err, len(page.Rows))
			}
			after = page.Rows[len(page.Rows)-1].Q
			seen += int64(len(page.Rows))
			_, _, ack := e.raw(client, "POST", "/v1/queue/ack", d.token, `{"through":`+itoa(after)+`}`)
			if string(ack) != `{"acked_through":`+itoa(after)+`}` {
				t.Fatalf("ack: %s", ack)
			}
			if last := after >= page.Head; last != (i == len(pages)-1) {
				t.Fatalf("page %d ends at %d of %d", i+1, after, page.Head)
			}
		}
		if seen != 450 {
			t.Fatalf("%d rows", seen)
		}
	}

	for i := range 3 {
		recs := []histRec{}
		for j := range 100 {
			n := i*100 + j
			blob := filler(byte(n), 600+n%3*512)
			blob[0] = 1
			recs = append(recs, histRec{filler(byte(n), 16), blob})
			copy(recs[j].id, itoa(int64(1000+n)))
		}
		e.want(e.call("POST", "/v1/history/records", d.token, histBody(recs...)), 200, "")
	}
	for _, c := range []struct{ after, want string }{
		{"0", "322d6681f03818946496e8eff868e0ae585c202fdfc7bcafcf9cc838d0480319"},
		{"200", "2a162818da05cd73f0d79522362e30d1a9452c7733968d111cc9432af7967501"},
	} {
		status, h, body := e.raw("ios/2612290901/1", "GET", "/v1/history/records?after="+c.after+"&limit=200", d.token, "")
		check("history after "+c.after, status, h, body, c.want)
	}
}
