package countdowns

import (
	"encoding/json"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

func mustID(s string) ids.ID {
	id, err := ids.Parse(s)
	if err != nil {
		panic(err)
	}
	return id
}

// The key is MessagesCore's CountdownBody.key: an independent computation
// (Python's hashlib, base64) of label ‖ conversation ‖ sender ‖ client id.
func TestKeyVector(t *testing.T) {
	k := Key(mustID("11111111-2222-4333-8444-555555555555"), mustID("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"),
		mustID("019af000-0000-7000-8000-000000000001"))
	if k != "2IjN394M6ZDurAcUIrF4gA" {
		t.Fatalf("key %s", k)
	}
	if !validKey(k) || validKey(k+"A") || validKey("2IjN394M6ZDurAcUIrF4g=") {
		t.Fatal("key shape")
	}
}

// R13 and T6: anything out of shape is skipped, never an error.
func TestMemberShapes(t *testing.T) {
	const k = `"2IjN394M6ZDurAcUIrF4gA"`
	good := map[string]Start{
		`{"key":` + k + `,"duration_s":60}`:                 {Key: "2IjN394M6ZDurAcUIrF4gA", Duration: 60},
		`{"key":` + k + `,"duration_s":14400,"extra":true}`: {Key: "2IjN394M6ZDurAcUIrF4gA", Duration: 14400},
	}
	for raw, want := range good {
		if got, ok := ParseStart([]byte(raw)); !ok || got != want {
			t.Errorf("%s: %+v %v", raw, got, ok)
		}
	}
	for _, raw := range []string{`null`, `[]`, `"x"`, `{}`, `{"key":` + k + `}`, `{"key":` + k + `,"duration_s":59}`,
		`{"key":` + k + `,"duration_s":14401}`, `{"key":` + k + `,"duration_s":600.0}`, `{"key":` + k + `,"duration_s":-600}`,
		`{"key":` + k + `,"duration_s":"600"}`, `{"key":` + k + `,"duration_s":6e2}`, `{"key":"abc","duration_s":600}`,
		`{"key":5,"duration_s":600}`, `{"duration_s":600}`} {
		if _, ok := ParseStart([]byte(raw)); ok {
			t.Errorf("start %s taken", raw)
		}
	}
	for raw, want := range map[string]Change{
		`{"key":` + k + `,"add_s":300}`:   {Key: "2IjN394M6ZDurAcUIrF4gA", Add: true},
		`{"key":` + k + `,"cancel":true}`: {Key: "2IjN394M6ZDurAcUIrF4gA", Cancel: true},
		`{"key":` + k + `,"unsend":true}`: {Key: "2IjN394M6ZDurAcUIrF4gA", Unsend: true},
	} {
		if got, ok := ParseChange([]byte(raw)); !ok || got != want {
			t.Errorf("%s: %+v %v", raw, got, ok)
		}
	}
	for _, raw := range []string{`{"key":` + k + `}`, `{"key":` + k + `,"add_s":600}`, `{"key":` + k + `,"add_s":300.5}`,
		`{"key":` + k + `,"cancel":false}`, `{"key":` + k + `,"cancel":1}`, `{"key":` + k + `,"add_s":300,"cancel":true}`,
		`{"key":` + k + `,"cancel":true,"unsend":true}`, `{"add_s":300}`, `true`} {
		if _, ok := ParseChange([]byte(raw)); ok {
			t.Errorf("change %s taken", raw)
		}
	}
}

// The payloads, member by member ([PUSH]; plan §5.3, §13.4, §13.5).
// Golden JSON pins exact key sets, z always present (0 or 1), w == aps.timestamp,
// and attributes {"c","a","o"} with o = "p".
func TestPayloads(t *testing.T) {
	now := time.Unix(1796400000, 0)
	end := now.Add(20 * time.Minute)
	w := now.Unix()
	bumpedW := now.Unix() + 1
	reusedW := now.Unix() - 5
	const (
		key     = "2IjN394M6ZDurAcUIrF4gA"
		tag     = "acctTag_0123456789abcd"
		channel = "dHN0LXNyY2gtY2hubA=="
	)
	cases := []struct {
		name      string
		got       []byte
		want      string
		wantZ     float64
		wantW     float64
		wantStart bool
	}{
		{
			name: "start",
			got:  StartPayload(key, tag, end, false, w, channel),
			want: `{"aps":{"timestamp":1796400000,"event":"start","content-state":{"e":1796401200,"z":0,"w":1796400000},"stale-date":1796401200,` +
				`"attributes-type":"CountdownActivityAttributes","attributes":{"c":"2IjN394M6ZDurAcUIrF4gA","a":"acctTag_0123456789abcd","o":"p"},` +
				`"alert":{"title":{"loc-key":"COUNTDOWN"},"body":{"loc-key":"COUNTDOWN"}},"input-push-channel":"dHN0LXNyY2gtY2hubA=="}}`,
			wantZ:     0,
			wantW:     float64(w),
			wantStart: true,
		},
		{
			name: "start_after_update_zero",
			got:  StartPayload(key, tag, end, true, bumpedW, channel),
			want: `{"aps":{"timestamp":1796400001,"event":"start","content-state":{"e":1796401200,"z":1,"w":1796400001},"stale-date":1796401200,` +
				`"attributes-type":"CountdownActivityAttributes","attributes":{"c":"2IjN394M6ZDurAcUIrF4gA","a":"acctTag_0123456789abcd","o":"p"},` +
				`"alert":{"title":{"loc-key":"COUNTDOWN"},"body":{"loc-key":"COUNTDOWN"}},"input-push-channel":"dHN0LXNyY2gtY2hubA=="}}`,
			wantZ:     1,
			wantW:     float64(bumpedW),
			wantStart: true,
		},
		{
			name:  "update_running",
			got:   UpdatePayload(end, false, w, ""),
			want:  `{"aps":{"timestamp":1796400000,"event":"update","content-state":{"e":1796401200,"z":0,"w":1796400000},"stale-date":1796401200}}`,
			wantZ: 0,
			wantW: float64(w),
		},
		{
			// A countdown that inherited a replaced one's channel names itself
			// in "k" (owner, 2026-12-15: the card changes in place).
			name:  "update_handed",
			got:   UpdatePayload(end, false, w, key),
			want:  `{"aps":{"timestamp":1796400000,"event":"update","content-state":{"e":1796401200,"z":0,"w":1796400000,"k":"2IjN394M6ZDurAcUIrF4gA"},"stale-date":1796401200}}`,
			wantZ: 0,
			wantW: float64(w),
		},
		{
			name:  "end_handed",
			got:   EndPayload(now, end, true, reusedW, key),
			want:  `{"aps":{"timestamp":1796399995,"event":"end","content-state":{"e":1796401200,"z":1,"w":1796399995,"k":"2IjN394M6ZDurAcUIrF4gA"},"dismissal-date":1796400000}}`,
			wantZ: 1,
			wantW: float64(reusedW),
		},
		{
			name:  "update_zero",
			got:   UpdatePayload(end, true, bumpedW, ""),
			want:  `{"aps":{"timestamp":1796400001,"event":"update","content-state":{"e":1796401200,"z":1,"w":1796400001},"stale-date":1796401200}}`,
			wantZ: 1,
			wantW: float64(bumpedW),
		},
		{
			name:  "end_cancelled",
			got:   EndPayload(now, end, false, bumpedW, ""),
			want:  `{"aps":{"timestamp":1796400001,"event":"end","content-state":{"e":1796401200,"z":0,"w":1796400001},"dismissal-date":1796400000}}`,
			wantZ: 0,
			wantW: float64(bumpedW),
		},
		{
			name:  "end_zero_reused_stamp",
			got:   EndPayload(now, end, true, reusedW, ""),
			want:  `{"aps":{"timestamp":1796399995,"event":"end","content-state":{"e":1796401200,"z":1,"w":1796399995},"dismissal-date":1796400000}}`,
			wantZ: 1,
			wantW: float64(reusedW),
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if string(tc.got) != tc.want {
				t.Fatalf("got\n%s\nwant\n%s", tc.got, tc.want)
			}
			if len(tc.got) > 4096 {
				t.Fatalf("oversized payload: %d", len(tc.got))
			}
			var top map[string]any
			if err := json.Unmarshal(tc.got, &top); err != nil {
				t.Fatal(err)
			}
			aps := top["aps"].(map[string]any)
			cs := aps["content-state"].(map[string]any)
			wantKeys := 3
			if _, ok := cs["k"]; ok {
				wantKeys = 4
				if cs["k"] != key {
					t.Fatalf("k = %#v", cs["k"])
				}
			}
			if len(cs) != wantKeys {
				t.Fatalf("content-state keys: %v", cs)
			}
			if _, ok := cs["e"]; !ok {
				t.Fatal("missing e")
			}
			if z, ok := cs["z"].(float64); !ok || z != tc.wantZ {
				t.Fatalf("z = %#v, want %v", cs["z"], tc.wantZ)
			}
			if gotW, ok := cs["w"].(float64); !ok || gotW != tc.wantW || gotW != aps["timestamp"].(float64) {
				t.Fatalf("w = %#v, timestamp = %#v, want %v", cs["w"], aps["timestamp"], tc.wantW)
			}
			if tc.wantStart {
				attrs := aps["attributes"].(map[string]any)
				if len(attrs) != 3 || attrs["c"] != key || attrs["a"] != tag || attrs["o"] != OriginPushed {
					t.Fatalf("attributes = %#v", attrs)
				}
				// No sound key anywhere: the start asks for no sound (C3 checks what iOS does).
				if contains(string(tc.got), "sound") {
					t.Fatal("unexpected sound key")
				}
			}
		})
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}

// S10: the longest countdown, extended three times, settles inside 8 h.
func TestLifetimeInsideEightHours(t *testing.T) {
	longest := time.Duration(MaxDuration+MaxExtensions*ExtendStep)*time.Second + Settle
	if longest >= Life {
		t.Fatalf("%v", longest)
	}
}
