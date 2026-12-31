package devices

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

func testHub() *Hub { return NewHub(nil, slog.New(slog.NewTextHandler(io.Discard, nil))) }

func testStream(device, session ids.ID, gen int64) *stream {
	return &stream{device: device, session: session, gen: gen, kick: make(chan struct{}, 1), events: make(chan streamEvent, streamBuffer),
		hints: make(chan streamEvent, hintBuffer)}
}

func kicked(st *stream) bool {
	select {
	case <-st.kick:
		return true
	default:
		return false
	}
}

// The hub wakes only the streams a notification names, never blocks, and
// marks a stream whose buffer is full a slow consumer (wire §6 rule 2).
func TestHubDispatch(t *testing.T) {
	h := testHub()
	dev, other, sess := ids.NewV4(), ids.NewV4(), ids.NewV4()
	a, b := testStream(dev, sess, 3), testStream(other, ids.NewV4(), 1)
	if !h.reserve(2) || !h.reserve(2) || h.reserve(2) || h.Streams() != 2 {
		t.Fatal("reserve does not hold the cap")
	}
	h.add(a)
	h.add(b)
	h.dispatch(chanQueue, dev.String())
	if !kicked(a) || kicked(b) {
		t.Fatal("queue: wrong stream woken")
	}
	// A second wake-up while one is pending is the same wake-up.
	h.dispatch(chanQueue, dev.String())
	h.dispatch(chanQueue, dev.String())
	if !kicked(a) || kicked(a) {
		t.Fatal("wake-ups did not coalesce")
	}
	// Generations: only a higher one wakes the stream.
	h.dispatch(chanStream, dev.String()+":3")
	h.dispatch(chanStream, dev.String()+":2")
	if kicked(a) {
		t.Fatal("an older generation woke a newer stream")
	}
	h.dispatch(chanStream, dev.String()+":4")
	if !kicked(a) {
		t.Fatal("a newer generation did not wake the stream")
	}
	h.dispatch(chanRevoked, sess.String())
	if !kicked(a) || kicked(b) {
		t.Fatal("session_revoked: wrong stream woken")
	}
	// Events: delivered in order; the 257th overflows.
	for i := 0; i < streamBuffer; i++ {
		h.dispatch(chanEphemeral, dev.String()+" typing {\"n\":"+strconv.Itoa(i)+"}")
	}
	if a.overflow.Load() || kicked(a) {
		t.Fatal("overflow before the buffer was full")
	}
	h.dispatch(chanEphemeral, dev.String()+" read {}")
	if !a.overflow.Load() || !kicked(a) {
		t.Fatal("a full buffer did not mark the stream")
	}
	if ev := <-a.events; ev.name != "typing" || string(ev.data) != `{"n":0}` {
		t.Fatalf("%+v", ev)
	}
	if len(b.events) != 0 {
		t.Fatal("an event reached another device")
	}
	// Unknown shapes are ignored.
	for _, p := range []string{"", "x", dev.String(), dev.String() + " nope {}", dev.String() + " typing", dev.String() + ":x", ":1"} {
		for _, c := range []string{chanQueue, chanStream, chanRevoked, chanEphemeral, "other"} {
			h.dispatch(c, p)
		}
	}
	h.wakeAll()
	if !kicked(a) || !kicked(b) {
		t.Fatal("wakeAll")
	}
	h.remove(a)
	h.remove(b)
	h.release()
	h.release()
	if h.Streams() != 0 || len(h.byDevice) != 0 || len(h.bySession) != 0 {
		t.Fatal("remove left state behind")
	}
	if h.Listening() || len(h.HealthCheck()(nil)) != 1 {
		t.Fatal("a hub that never listened reports healthy")
	}
}

// attachment_ready is a hint: a slow stream loses it, and never its place or
// another event's.
func TestReadyNeverOverflows(t *testing.T) {
	h := NewHub(nil, slog.New(slog.DiscardHandler))
	dev := ids.NewV4()
	st := testStream(dev, ids.NewV4(), 1)
	h.add(st)
	send := func(n int, event string) {
		for range n {
			h.dispatch(chanEphemeral, dev.String()+event)
		}
	}
	send(128, ` attachment_ready {"attachment_id":"x"}`)
	send(129, " typing {}")
	if len(st.events) != 129 || st.overflow.Load() {
		t.Fatalf("%d of 129 ordinary events after 128 hints, overflow %v", len(st.events), st.overflow.Load())
	}
	send(streamBuffer-129, " typing {}")
	send(1, ` attachment_ready {"attachment_id":"x"}`)
	if len(st.events) != streamBuffer || len(st.hints) != hintBuffer || st.overflow.Load() || kicked(st) {
		t.Fatalf("%d events, %d hints, overflow %v", len(st.events), len(st.hints), st.overflow.Load())
	}
}

func TestParseCursor(t *testing.T) {
	for _, c := range []struct {
		header, query string
		want          int64
		ok            bool
	}{
		{"", "", 0, true}, {"7", "", 7, true}, {"", "9", 9, true}, {"7", "9", 7, true}, {"0", "", 0, true},
		{"9007199254740991", "", 9007199254740991, true}, {"9007199254740992", "", 0, false},
		{"-1", "", 0, false}, {"+1", "", 0, false}, {"1.0", "", 0, false}, {" 1", "", 0, false}, {"", "x", 0, false},
	} {
		r, _ := http.NewRequest("GET", "/v1/events?after="+c.query, nil)
		if c.query == "" {
			r, _ = http.NewRequest("GET", "/v1/events", nil)
		}
		if c.header != "" {
			r.Header.Set("Last-Event-ID", c.header)
		}
		if got, ok := parseCursor(r); got != c.want || ok != c.ok {
			t.Errorf("%q %q: %d %v", c.header, c.query, got, ok)
		}
	}
}

func FuzzHubDispatch(f *testing.F) {
	dev := ids.NewV4()
	f.Add(chanQueue, dev.String())
	f.Add(chanStream, dev.String()+":5")
	f.Add(chanEphemeral, dev.String()+" typing {}")
	f.Add(chanRevoked, "x")
	f.Fuzz(func(t *testing.T, channel, payload string) {
		h := testHub()
		st := testStream(dev, dev, 1)
		h.add(st)
		h.dispatch(channel, payload)
		select {
		case ev := <-st.events:
			if ev.name != "typing" && ev.name != "read" {
				t.Fatalf("event %q", ev.name)
			}
		default:
		}
	})
}

func FuzzTypingRequest(f *testing.F) {
	f.Add([]byte(`{"membership_version":1,"envelopes":[{"device_id":"06dfb466-6e95-8bc3-a0ab-bee80129ff95","prekey_id":"IEV9Sx9HQ37PteT63RXL6g","class":"ephemeral","enc":"Eb_YINy55I7vywS9rkg1d2z8QwHVGWUqG_P-k09WIyU","ct":""}]}`))
	f.Add([]byte(`{"envelopes":[]}`))
	f.Fuzz(func(t *testing.T, raw []byte) {
		var req typingRequest
		if httpx.DecodeJSON(raw, &req) != nil {
			return
		}
		if req.check() != nil {
			return
		}
		if len(req.Envelopes) < 1 || len(req.Envelopes) > 160 {
			t.Fatalf("%d envelopes accepted", len(req.Envelopes))
		}
		for _, e := range req.Envelopes {
			if e.Class != "ephemeral" || len(e.CT) != 528 || len(e.Enc) != 32 || len(e.PrekeyID) != 16 {
				t.Fatalf("accepted %+v", e)
			}
		}
	})
}

// The bundle parser: whatever it accepts is canonical, has the hash it
// names, and never carries an ephemeral envelope (wire §5 checks 1 and 2).
func FuzzParseBundle(f *testing.F) {
	for _, name := range []string{"bundle-request.json", "commit-create-request.json", "report-request.json"} {
		if raw, err := os.ReadFile("../../../docs/messages-fixtures/" + name); err == nil {
			f.Add(raw)
		}
	}
	f.Add([]byte(`{"client_id":"01a23e59-d788-77ed-85e7-19a7d552df44","envelopes":[{}]}`))
	f.Fuzz(func(t *testing.T, raw []byte) {
		var w wireBundle
		if httpx.DecodeJSON(raw, &w) != nil {
			return
		}
		b, err := parseBundle(&w)
		if err != nil {
			if b != nil {
				t.Fatal("a refused bundle was returned")
			}
			return
		}
		if n := len(b.Envelopes); n < 1 || n > 160 {
			t.Fatalf("%d envelopes accepted", n)
		}
		if !b.Canonical() || b.Hash() != b.hash || string(b.hash[:]) != string(w.Hash) {
			t.Fatal("accepted bundle is not canonical or its hash differs")
		}
		for _, e := range b.Envelopes {
			if e.Class < 1 || e.Class > 3 {
				t.Fatalf("class %d accepted", e.Class)
			}
		}
		// It encodes again as JSON.
		if _, err := json.Marshal(w); err != nil {
			t.Fatal(err)
		}
	})
}

// Wire §13: the ref of protocol vector push_ref, and the push fixtures
// decode into the server's payload and encode again to the same members.
func TestPushRefAndFixtures(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/messages-fixtures/protocol-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		PushRef struct {
			Conversation string `json:"conversation_id"`
			Secret       string `json:"push_secret"`
			Ref          string `json:"ref_base64url"`
		} `json:"push_ref"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	secret, _ := hex.DecodeString(v.PushRef.Secret)
	convBytes, _ := hex.DecodeString(v.PushRef.Conversation)
	var conv ids.ID
	copy(conv[:], convBytes)
	if got := PushRef(secret, conv); got != v.PushRef.Ref || len(secret) != 32 || len(convBytes) != 16 {
		t.Fatalf("push ref %s, want %s", got, v.PushRef.Ref)
	}
	for _, name := range []string{"push-message", "push-fetch-hint", "push-mention", "push-clear", "push-unsend"} {
		raw, err := os.ReadFile("../../../docs/messages-fixtures/" + name + ".json")
		if err != nil {
			t.Fatal(err)
		}
		var fixture map[string]any
		if err := httpx.DecodeJSON(raw, &fixture, "relevance-score"); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		for k := range fixture {
			if k[0] == '_' {
				delete(fixture, k)
			}
		}
		want, _ := json.Marshal(fixture)
		var p pushPayload
		if err := json.Unmarshal(want, &p); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		got, _ := json.Marshal(p)
		var again any
		_ = json.Unmarshal(got, &again)
		got, _ = json.Marshal(again)
		if string(got) != string(want) {
			t.Fatalf("%s:\n%s\n%s", name, got, want)
		}
	}
}

// Protocol §12 and wire §16: the report fixture's manifest is rebuilt byte
// for byte from the request, and its signature verifies.
func TestReportFixture(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/messages-fixtures/report-request.json")
	if err != nil {
		t.Fatal(err)
	}
	var req Report
	if err := httpx.DecodeJSON(raw, &req); err != nil {
		t.Fatal(err)
	}
	var notes struct {
		Manifest string `json:"_manifest_hex"`
		Seed     string `json:"_reporter_device_key_seed_hex"`
	}
	_ = json.Unmarshal(raw, &notes)
	want, _ := hex.DecodeString(notes.Manifest)
	// The manifest names the reporter and its device after the label and
	// the report id.
	var reporter, device ids.ID
	copy(reporter[:], want[16+16:])
	copy(device[:], want[16+32:])
	if !req.Check(reporter) {
		t.Fatal("the fixture fails the shape check")
	}
	got := req.Manifest(reporter, device)
	if hex.EncodeToString(got) != notes.Manifest {
		t.Fatalf("manifest\n%x\n%s", got, notes.Manifest)
	}
	seed, _ := hex.DecodeString(notes.Seed)
	key := ed25519.NewKeyFromSeed(seed)
	if !ed25519.Verify(key.Public().(ed25519.PublicKey), got, req.ManifestSig) {
		t.Fatal("the fixture's manifest signature does not verify")
	}
	// The item's header parses and its body matches body_hash.
	h, ok := ParseHeader(req.Items[0].H)
	if !ok || int(h.BodyLen) != len(req.Items[0].Body) || h.Conversation != req.ConversationID || h.RecipientAccount != reporter {
		t.Fatalf("%+v %v", h, ok)
	}
}

func FuzzParseHeader(f *testing.F) {
	f.Add(make([]byte, 200))
	f.Add(make([]byte, 232))
	f.Add([]byte{1})
	f.Fuzz(func(t *testing.T, raw []byte) {
		h, ok := ParseHeader(raw)
		if ok && (h == nil || (len(raw) != 200 && len(raw) != 232)) {
			t.Fatal("accepted a header of another length")
		}
	})
}

func FuzzReport(f *testing.F) {
	if raw, err := os.ReadFile("../../../docs/messages-fixtures/report-request.json"); err == nil {
		f.Add(raw)
	}
	f.Add([]byte(`{"items":[{}]}`))
	f.Fuzz(func(t *testing.T, raw []byte) {
		var req Report
		if httpx.DecodeJSON(raw, &req) != nil {
			return
		}
		if !req.Check(ids.ID{}) {
			return
		}
		if n := len(req.Items); n < 1 || n > 50 || len(req.Reported) < 1 || len(req.Reported) > 5 {
			t.Fatalf("accepted %d items, %d accounts", n, len(req.Reported))
		}
		_ = req.Manifest(ids.ID{}, ids.ID{})
		for _, it := range req.Items {
			ParseHeader(it.H)
			_ = it.ItemHash()
		}
	})
}

// Protocol §12: a report item's body keeps §9's rules for its kind, or the
// item is "Could not be verified".
func TestReportBodyRules(t *testing.T) {
	ref := `{"id":"018f2f6e-0000-7000-8000-000000000001","key":"` + strings.Repeat("A", 43) + `","sha256":"` + strings.Repeat("A", 43) +
		`","size":10,"type":"image/jpeg","w":1,"h":1,"expires_at":5}`
	// The app's file fixture (docs/messages-fixtures/body-file.json) and
	// variants with one member replaced.
	fileWith := func(member string) string {
		m := map[string]string{"id": `"018f2f6e-0000-7000-8000-000000000001"`, "key": `"` + strings.Repeat("A", 43) + `"`,
			"sha256": `"` + strings.Repeat("A", 43) + `"`, "size": "10", "type": `"application/pdf"`, "name": `"Q3 report.pdf"`,
			"expires_at": "5"}
		k, v, _ := strings.Cut(member, ":")
		m[strings.Trim(k, `"`)] = v
		parts := []string{}
		for _, k := range []string{"id", "key", "sha256", "size", "type", "name", "expires_at"} {
			parts = append(parts, `"`+k+`":`+m[k])
		}
		return "{" + strings.Join(parts, ",") + "}"
	}
	file := fileWith(`"name":"Q3 report.pdf"`)
	fixture, err := os.ReadFile("../../../docs/messages-fixtures/body-file.json")
	if err != nil {
		t.Fatal(err)
	}
	for body, want := range map[string]bool{
		string(fixture):                                                                 true,
		`{"t":"text","text":"hi"}`:                                                      true,
		`{"t":"text","text":"hi","extra":1}`:                                            true,
		`{"t":"text","text":""}`:                                                        false,
		`{"t":"text"}`:                                                                  false,
		`{"t":"text","text":5}`:                                                         false,
		"{\"t\":\"text\",\"text\":\"a\\u202eb\"}":                                       true,
		"{\"t\":\"text\",\"text\":\"\\u202e\"}":                                         false,
		`{"t":"text","text":"hi","mentions":["x"]}`:                                     false,
		`{"t":"text","text":"` + strings.Repeat("x", 4001) + `"}`:                       false,
		`{"t":"card","url":"https://example.com/a"}`:                                    true,
		`{"t":"card","url":"http://example.com/a"}`:                                     false,
		`{"t":"card","url":"https://example.com","title":7}`:                            false,
		`{"t":"card","url":"https://example.com","image":` + ref + `}`:                  true,
		`{"t":"card","url":"https://example.com","image":{}}`:                           false,
		`{"t":"media","items":[` + ref + `]}`:                                           true,
		`{"t":"media","items":[]}`:                                                      false,
		`{"t":"media","items":[{"id":"x"}]}`:                                            false,
		`{"t":"file","file":` + file + `}`:                                              true,
		`{"t":"file","file":` + file + `,"text":"numbers"}`:                             true,
		`{"t":"file"}`:                                                                  false,
		`{"t":"file","file":` + ref + `}`:                                               false,
		`{"t":"file","file":` + fileWith(`"type":"Application/PDF"`) + `}`:              false,
		`{"t":"file","file":` + fileWith(`"type":"application"`) + `}`:                  false,
		`{"t":"file","file":` + fileWith(`"type":"a/b/c"`) + `}`:                        false,
		`{"t":"file","file":` + fileWith(`"type":"text/x;y"`) + `}`:                     false,
		`{"t":"file","file":` + fileWith(`"name":".profile"`) + `}`:                     false,
		`{"t":"file","file":` + fileWith(`"name":"a/b.txt"`) + `}`:                      false,
		`{"t":"file","file":` + fileWith(`"name":"c:d.txt"`) + `}`:                      false,
		`{"t":"file","file":` + fileWith(`"name":" x.txt"`) + `}`:                       false,
		`{"t":"file","file":` + fileWith(`"name":""`) + `}`:                             false,
		`{"t":"file","file":` + fileWith(`"name":"`+strings.Repeat("n", 256)+`"`) + `}`: false,
		`{"t":"file","file":` + fileWith(`"name":"`+strings.Repeat("n", 255)+`"`) + `}`: true,
		"{\"t\":\"file\",\"file\":" + fileWith(`"name":"a\u202eb.txt"`) + "}":           true,
		// 255 scalars once NFC: 255 decomposed e-acute pairs (510 before).
		`{"t":"file","file":` + fileWith(`"name":"`+strings.Repeat(`e\u0301`, 255)+`"`) + `}`: true,
		`{"t":"file","file":` + fileWith(`"name":"`+strings.Repeat(`e\u0301`, 256)+`"`) + `}`: false,
		// U+007F and U+FEFF count, as in the app.
		`{"t":"file","file":` + fileWith(`"name":"`+strings.Repeat("n", 254)+`\u007f"`) + `}`:                                                                              true,
		`{"t":"file","file":` + fileWith(`"name":"`+strings.Repeat("n", 255)+`\ufeff"`) + `}`:                                                                              false,
		`{"t":"file","file":` + fileWith(`"size":"10"`) + `}`:                                                                                                              false,
		`{"t":"file","file":` + file + `,"text":7}`:                                                                                                                        false,
		`{"t":"edit","text":"new"}`:                                                                                                                                        false,
		`{"t":"edit","target":"018f2f6e-0000-7000-8000-000000000001","mode":"text","text":"new"}`:                                                                          true,
		`{"t":"edit","target":"018f2f6e-0000-7000-8000-000000000001","mode":"other","text":"new"}`:                                                                         false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001"}`:                                                                                                 false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍","remove":false}`:               true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍","remove":false,"answer":"in"}`: true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍","remove":false,"answer":"x"}`:  false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍","remove":true}`:                false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍"}`:                              false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"","remove":false}`:                false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","emoji":"👍","remove":false}`:                                                                      false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍hidden text","remove":false}`:    false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👍 ","remove":false}`:              false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"a","remove":false}`:               false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"1","remove":false}`:               false,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"1️⃣","remove":false}`:             true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"#⃣","remove":false}`:              true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"👩🏽‍🚀","remove":false}`:            true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"🏴󠁧󠁢󠁳󠁣󠁴󠁿","remove":false}`:         true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"🇺🇸","remove":false}`:              true,
		`{"t":"reaction","target":"018f2f6e-0000-7000-8000-000000000001","target_author":"018f2f6e-0000-7000-8000-000000000002","emoji":"❤️","remove":false}`:              true,
		// A group's new name or photo (report-gaps): a change only.
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","name":"Rude name"}`:                                                                                                  true,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","name":""}`:                                                                                                           true,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","photo":` + ref + `,"photo_hash":"` + strings.Repeat("A", 43) + `"}`:                                                  true,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","no_photo":true}`:                                                                                                     true,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","no_photo":false}`:                                                                                                    false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","name":"Rude name","of":3}`:                                                                                           false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","want_photo":true}`:                                                                                                   false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","photo":` + ref + `}`:                                                                                                 false,
		`{"t":"group_meta","commit":"AAAA","name":"Rude name"}`:                                                                                                                             false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","name":"` + strings.Repeat("x", 65) + `"}`:                                                                            false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","photo":` + strings.Replace(ref, "image/jpeg", "video/mp4", 1) + `,"photo_hash":"` + strings.Repeat("A", 43) + `"}`:   false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","photo":` + strings.Replace(ref, "image/jpeg", "image/heic", 1) + `,"photo_hash":"` + strings.Repeat("A", 43) + `"}`:  false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","photo":` + strings.Replace(ref, `"size":10`, `"size":65553`, 1) + `,"photo_hash":"` + strings.Repeat("A", 43) + `"}`: false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","photo":` + strings.Replace(ref, "image/jpeg", "image/png", 1) + `,"photo_hash":"` + strings.Repeat("A", 43) + `"}`:   true,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `","no_photo":true,"photo":{"id":"x"}}`:                                                                                  false,
		`{"t":"group_meta","commit":"` + strings.Repeat("A", 43) + `"}`:                                                                                                                     false,
		// Plain Team's answers (team-report): what the app shows, by the
		// app's own rules; the account's AI choice is never shown.
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"Open Settings.","place":"settings","ai":true}`: true,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"unknown","text":"` + strings.Repeat("x", 1000) + `"}`:          true,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"unknown","text":"` + strings.Repeat("x", 1001) + `"}`:          false,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":""}`:                                            false,
		`{"t":"team_a","v":2,"in_reply_to":"q1","kind":"answer","text":"x"}`:                                           false,
		`{"t":"team_a","v":1,"kind":"answer","text":"x"}`:                                                              false,
		`{"t":"team_a","v":1,"in_reply_to":"q1","text":"x"}`:                                                           false,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"consent","text":"yes","epoch":3}`:                              false,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"device","text":"x"}`:                                           false,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"device","text":"x","reason":"screen"}`:                         true,
		`{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"x","ai":"yes"}`:                                false,
		// What the reporter's app showed: these members and no other.
		`{"t":"team_shown","v":1,"text":"Open Settings.","ai":false}`:                   true,
		`{"t":"team_shown","v":1,"text":"` + strings.Repeat("x", 1000) + `","ai":true}`: true,
		`{"t":"team_shown","v":1,"text":"` + strings.Repeat("x", 1001) + `","ai":true}`: false,
		`{"t":"team_shown","v":1,"text":"","ai":true}`:                                  false,
		`{"t":"team_shown","v":1,"text":"x"}`:                                           false,
		`{"t":"team_shown","v":2,"text":"x","ai":true}`:                                 false,
		`{"t":"team_shown","v":1,"text":"x","ai":"no"}`:                                 false,
		`{"t":"team_shown","v":1,"text":"x","ai":true,"question":"my own words"}`:       false,
		`{"t":"team_q","v":1,"id":"q1","text":"my own words"}`:                          false,
		`{"t":"later"}`: false,
		`{"t":7}`:       false,
	} {
		var m map[string]any
		if err := httpx.DecodeJSON([]byte(body), &m); err != nil {
			t.Fatalf("%s: %v", body, err)
		}
		if got := validBody(m); got != want {
			t.Errorf("%s: %v, want %v", body, got, want)
		}
	}
}

// A reported reaction prints its emoji and checks as a message-class item
// (App Review 1.2, ugc-report-block).
func TestReportReactionLines(t *testing.T) {
	if got := reportClass("reaction"); got != protocol.ClassMessage {
		t.Fatalf("reaction class %d", got)
	}
	view := ItemView{Verified: true, Body: map[string]any{"t": "reaction", "emoji": "👍", "remove": false}}
	if got := view.Lines(); len(got) != 1 || got[0] != "Reaction: 👍" {
		t.Fatalf("lines %q", got)
	}
}

// Plain Team's answers are control items. A verified one prints who wrote
// it; one the reporter's app showed says first that nothing proves it
// (team-report).
func TestReportTeamAnswerLines(t *testing.T) {
	if reportClass("team_a") != protocol.ClassControl || reportClass("team_shown") != protocol.ClassControl || reportClass("team_q") != 0 {
		t.Fatal("class")
	}
	for _, c := range []struct {
		view ItemView
		want []string
	}{
		{ItemView{Verified: true, Body: map[string]any{"t": "team_a", "text": "Open\u202eit", "ai": true}}, []string{`AI answer: Open\u{202E}it`}},
		{ItemView{Verified: true, Body: map[string]any{"t": "team_a", "text": "x"}}, []string{"Automatic answer: x"}},
		{ItemView{Shown: true, Body: map[string]any{"t": "team_shown", "text": "x", "ai": false}},
			[]string{"What the reporter's app showed as Plain Team's answer (not proven)", "Automatic answer: x"}},
	} {
		if got := c.view.Lines(); strings.Join(got, "|") != strings.Join(c.want, "|") {
			t.Errorf("%q, want %q", got, c.want)
		}
	}
}

// A group's new name or photo is a control item and prints what the group
// showed; a photo is never fetched (report-gaps, 2026-12-20).
func TestReportGroupMetaLines(t *testing.T) {
	if got := reportClass("group_meta"); got != protocol.ClassControl {
		t.Fatalf("group_meta class %d", got)
	}
	for body, want := range map[string]string{
		`{"t":"group_meta","name":"Rude\u202ename"}`:     `Group name: Rude\u{202E}name`,
		`{"t":"group_meta","name":""}`:                   "Group name removed",
		`{"t":"group_meta","no_photo":true}`:             "Group photo removed",
		`{"t":"group_meta","photo":{},"photo_hash":"x"}`: "Attachment (not shown): group photo",
	} {
		var m map[string]any
		if err := httpx.DecodeJSON([]byte(body), &m); err != nil {
			t.Fatal(err)
		}
		if got := (ItemView{Verified: true, Body: m}).Lines(); len(got) != 1 || got[0] != want {
			t.Errorf("%s: %q, want %q", body, got, want)
		}
	}
}

// A profile report (People Nearby, report-gaps): one reported account, a
// handle of the handle rules' shape, a name of at most 64 scalars, and no
// message needed; its manifest is v2 and covers the profile.
func TestReportProfileShape(t *testing.T) {
	reporter, ana, leo := ids.NewV7(time.Now()), ids.NewV7(time.Now()), ids.NewV7(time.Now().Add(time.Millisecond))
	base := func() Report {
		return Report{ReportID: ids.NewV7(time.Now()), Category: 2, Reported: []ids.ID{ana}, ManifestSig: make(B64, 64),
			Profile: &ReportProfile{Handle: "ana", Name: "Ana"}}
	}
	if r := base(); !r.Check(reporter) {
		t.Fatal("a profile with no item is refused")
	}
	for name, edit := range map[string]func(*Report){
		"two accounts":   func(r *Report) { r.Reported = []ids.ID{ana, leo}; sortIDs(r.Reported) },
		"capital handle": func(r *Report) { r.Profile.Handle = "Ana" },
		"short handle":   func(r *Report) { r.Profile.Handle = "an" },
		"at handle":      func(r *Report) { r.Profile.Handle = "@ana" },
		"long name":      func(r *Report) { r.Profile.Name = strings.Repeat("x", 65) },
		"bad utf8":       func(r *Report) { r.Profile.Name = "\xff" },
	} {
		r := base()
		edit(&r)
		if r.Check(reporter) {
			t.Errorf("%s: accepted", name)
		}
	}
	// Without a profile a chosen item is still required.
	if r := base(); func() bool { r.Profile = nil; return r.Check(reporter) }() {
		t.Fatal("no profile and no item accepted")
	}
	// The manifest: v2 with the profile, v1 without; the profile is signed.
	r := base()
	v2 := r.Manifest(reporter, leo)
	if !bytes.HasPrefix(v2, append([]byte{15}, "plain.report.v2"...)) {
		t.Fatalf("manifest %x", v2[:16])
	}
	r.Profile.Name = "Someone else"
	if bytes.Equal(v2, r.Manifest(reporter, leo)) {
		t.Fatal("the name is not signed")
	}
	r.Profile = nil
	if !bytes.HasPrefix(r.Manifest(reporter, leo), append([]byte{15}, "plain.report.v1"...)) {
		t.Fatal("a report without a profile is not v1")
	}
	// What the owner reads.
	p := ReportProfile{Handle: "ana", Name: "Ana\u202e"}
	same, other := "ana", "ana2"
	if got := p.Lines(&same); len(got) != 3 || got[1] != "Username: @ana (the account's handle)" || got[2] != `Name: Ana\u{202E} (as the reporter saw it)` {
		t.Fatalf("%q", got)
	}
	if got := p.Lines(&other); got[1] != "Username: @ana (the account's handle is now @ana2)" {
		t.Fatalf("%q", got)
	}
	if got := p.Lines(nil); got[1] != "Username: @ana (the account is deleted)" {
		t.Fatalf("%q", got)
	}
}

// The profile manifest's vector, shared with the app (MessagesCoreTests
// reportManifestWithAProfile, same constants).
func TestReportProfileVector(t *testing.T) {
	id := func(s string) ids.ID {
		v, err := ids.Parse(s)
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
	p := ReportProfile{Handle: "ana", Name: "Ana Ñ"}
	if h := p.ProfileHash(); hex.EncodeToString(h[:]) != "b8d492a73a8a4c09cbb694e38d349ad22b9022e43daed809a61b79a5d8678624" {
		t.Fatalf("profile hash %x", h)
	}
	r := Report{ReportID: id("018f2f6e-0000-7000-8000-000000000001"), Category: 4, Reported: []ids.ID{id("018f2f6e-0000-7000-8000-000000000004")},
		Profile: &p, CreatedAt: 1796342400000}
	sum := sha256.Sum256(r.Manifest(id("018f2f6e-0000-7000-8000-000000000002"), id("018f2f6e-0000-7000-8000-000000000003")))
	if hex.EncodeToString(sum[:]) != "5d9112da93cbffd08696790b70b77b788ece6ae55215339d618eb7c6385edaab" {
		t.Fatalf("manifest %x", sum)
	}
}
