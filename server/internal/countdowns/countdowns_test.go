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

// The payloads, member by member ([PUSH]).
func TestPayloads(t *testing.T) {
	now := time.Unix(1796400000, 0)
	end := now.Add(20 * time.Minute)
	got := string(StartPayload(now, "2IjN394M6ZDurAcUIrF4gA", end, "dHN0LXNyY2gtY2hubA=="))
	want := `{"aps":{"timestamp":1796400000,"event":"start","content-state":{"e":1796401200},"stale-date":1796401200,` +
		`"attributes-type":"CountdownActivityAttributes","attributes":{"c":"2IjN394M6ZDurAcUIrF4gA"},` +
		`"alert":{"title":{"loc-key":"COUNTDOWN"},"body":{"loc-key":"COUNTDOWN"}},"input-push-channel":"dHN0LXNyY2gtY2hubA=="}}`
	if got != want {
		t.Fatalf("start\n%s\n%s", got, want)
	}
	if got := string(UpdatePayload(now, end, false)); got != `{"aps":{"timestamp":1796400000,"event":"update","content-state":{"e":1796401200},"stale-date":1796401200}}` {
		t.Fatalf("update %s", got)
	}
	if got := string(UpdatePayload(now, end, true)); got != `{"aps":{"timestamp":1796400000,"event":"update","content-state":{"e":1796401200,"z":1},"stale-date":1796401200}}` {
		t.Fatalf("zero %s", got)
	}
	if got := string(EndPayload(now, end, true)); got != `{"aps":{"timestamp":1796400000,"event":"end","content-state":{"e":1796401200,"z":1},"dismissal-date":1796400000}}` {
		t.Fatalf("end %s", got)
	}
	var v map[string]any
	if json.Unmarshal([]byte(got), &v) != nil || len(got) > 4096 {
		t.Fatal("payload")
	}
	// No sound key anywhere: the start asks for no sound (C3 checks what iOS does).
	if json.Valid([]byte(want)) == false || contains(want, "sound") {
		t.Fatal("sound")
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
