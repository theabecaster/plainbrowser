// Package countdowns holds the pure parts of countdowns: the countdown key, the
// bundle members `countdown` and `countdown_change`, the fixed limits, and the
// Live Activity payloads. The database side is devices/countdowns.go.
//
// Apple sources, on developer.apple.com:
//
//   - [PUSH]
//     /documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications
//   - [CHAN]
//     /documentation/usernotifications/sending-channel-management-requests-to-apns
//
// Nothing here logs. A key, a token or an account id never appears in an error.
package countdowns

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// The app's FixedChoices carries the same numbers where the phone needs them.
const (
	// MinDuration and MaxDuration bound duration_s: 1 minute to 4 hours, so
	// with three extensions and the 15-minute settle a countdown ends well
	// inside a Live Activity's 8 hours.
	MinDuration = 60
	MaxDuration = 14400
	// ExtendStep is the one extension (+5 Min); MaxExtensions caps them.
	ExtendStep    = 300
	MaxExtensions = 3
	// Settle is how long after zero the end push goes (HIG: "15 to 30 minutes
	// is adequate").
	Settle = 15 * time.Minute
	// Life is a row's and a channel's life: a Live Activity's longest active
	// life and APNs's longest storage for a channel's message [CHAN].
	Life = 8 * time.Hour
	// MinLead: a push-to-start is not sent with less than this left; a phone
	// needs 30 s for an activity too.
	MinLead = 30 * time.Second
	// The quotas: 2 running carded countdowns at once per sender, 6 starts an
	// hour per recipient device (what bounds a start/Cancel/start loop on a
	// friend's Lock Screen), and a breaker at 8,000 live channels, below
	// Apple's 10,000 per environment [CHAN]. No daily or hourly cap per sender:
	// these already bound what anyone receives.
	RunningPerSender    = 2
	DeviceStartsPerHour = 6
	ChannelBreaker      = 8000
	// RedrawAfterStart: one update push this long after a card's push-to-start,
	// the same content with a new stamp, so a card drawn before the phone wrote
	// its words draws them. The notification extension lives at most 30 s, so
	// the words are written by then.
	RedrawAfterStart = 30 * time.Second
	// UnsendWindow is the wire's retract window (§5 check 9).
	UnsendWindow = 24 * time.Hour
	// StoragePolicy 1 is "Most Recent Message Stored": an offline phone gets
	// the last message on the channel when it returns, up to 8 h [CHAN].
	StoragePolicy = 1
	// AttributesType is the Swift type name of the app's ActivityAttributes
	// (the push's "attributes-type" [PUSH]). Attributes carry {"c","a","o"} and
	// content-state {"e","z","w"}. e is Unix seconds, and the app must not
	// declare it as a Date: the system decodes content-state with a default
	// JSONDecoder [PUSH], whose Date is seconds since 2001.
	AttributesType = "CountdownActivityAttributes"
	// OriginPushed marks a Live Activity started by the server's push-to-start
	// in attributes.o ("p", or "l" for a local start).
	OriginPushed = "p"
	// AlertLocKey names the start alert's text in the app's strings
	// ("Countdown"). UNVERIFIED that a push-to-start alert resolves a loc-key;
	// Apple's own start sample uses title and body objects with loc-key [PUSH].
	AlertLocKey = "COUNTDOWN"
)

// Key is the countdown's key: base64url(SHA-256(label ("plain.countdown.v1") ‖
// conversation id ‖ sender account ‖ client id) [0:16]), each id its 16 bytes
// and the label its length byte then its ASCII, as MessagesCore's
// CountdownBody.key computes it.
func Key(conversation, sender, clientID ids.ID) string {
	const label = "plain.countdown.v1"
	var b bytes.Buffer
	b.WriteByte(byte(len(label)))
	b.WriteString(label)
	b.Write(conversation[:])
	b.Write(sender[:])
	b.Write(clientID[:])
	sum := sha256.Sum256(b.Bytes())
	return base64.RawURLEncoding.EncodeToString(sum[:16])
}

// validKey reports a key's shape: 22 base64url characters for 16 bytes.
func validKey(s string) bool {
	if len(s) != 22 {
		return false
	}
	raw, err := base64.RawURLEncoding.Strict().DecodeString(s)
	return err == nil && len(raw) == 16
}

// Start is a valid `countdown` member: {"key", "duration_s"}.
type Start struct {
	Key      string
	Duration int
}

// Change is a valid `countdown_change` member: {"key"} with exactly one of
// "add_s": 300, "cancel": true, "unsend": true.
type Change struct {
	Key    string
	Add    bool
	Cancel bool
	Unsend bool
}

// members reads a JSON object's members; ok false for anything else.
func members(raw []byte) (map[string]json.RawMessage, bool) {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || raw[0] != '{' {
		return nil, false
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil {
		return nil, false
	}
	return m, true
}

func keyOf(m map[string]json.RawMessage) (string, bool) {
	var k string
	if raw, ok := m["key"]; !ok || json.Unmarshal(raw, &k) != nil || !validKey(k) {
		return "", false
	}
	return k, true
}

// integer reads a JSON number that is a plain non-negative integer (no
// fraction, exponent or sign) of at most 6 digits.
func integer(raw json.RawMessage) (int, bool) {
	s := string(bytes.TrimSpace(raw))
	if len(s) < 1 || len(s) > 6 {
		return 0, false
	}
	n := 0
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		n = n*10 + int(s[i]-'0')
	}
	return n, true
}

// isTrue reports the JSON literal true.
func isTrue(raw json.RawMessage) bool { return string(bytes.TrimSpace(raw)) == "true" }

// ParseStart reads a `countdown` member defensively: anything out of shape is
// ok false, and the bundle is still taken. Unknown members are ignored.
func ParseStart(raw []byte) (Start, bool) {
	m, ok := members(raw)
	if !ok {
		return Start{}, false
	}
	k, ok := keyOf(m)
	if !ok {
		return Start{}, false
	}
	d, ok := m["duration_s"]
	if !ok {
		return Start{}, false
	}
	n, ok := integer(d)
	if !ok || n < MinDuration || n > MaxDuration {
		return Start{}, false
	}
	return Start{Key: k, Duration: n}, true
}

// ParseChange reads a `countdown_change` member defensively.
func ParseChange(raw []byte) (Change, bool) {
	m, ok := members(raw)
	if !ok {
		return Change{}, false
	}
	k, ok := keyOf(m)
	if !ok {
		return Change{}, false
	}
	c := Change{Key: k}
	seen := 0
	if v, ok := m["add_s"]; ok {
		n, ok := integer(v)
		if !ok || n != ExtendStep {
			return Change{}, false
		}
		c.Add, seen = true, seen+1
	}
	if v, ok := m["cancel"]; ok {
		if !isTrue(v) {
			return Change{}, false
		}
		c.Cancel, seen = true, seen+1
	}
	if v, ok := m["unsend"]; ok {
		if !isTrue(v) {
			return Change{}, false
		}
		c.Unsend, seen = true, seen+1
	}
	if seen != 1 {
		return Change{}, false
	}
	return c, true
}

// The payloads. Member order is fixed by the structs.

type state struct {
	E int64 `json:"e"` // the end, Unix seconds (server time)
	Z int   `json:"z"` // 0: running, 1: zero was reached ("Now"); always present
	W int64 `json:"w"` // publisher's stamp, whole Unix seconds; equals aps.timestamp
	// K is the countdown the card shows when a sender's replace handed it the
	// channel: set on every push of a countdown that inherited a channel,
	// absent otherwise.
	K string `json:"k,omitempty"`
}

type startAttributes struct {
	C string `json:"c"` // countdownKey (§5.1)
	A string `json:"a"` // recipient device's opaque per-install activity_tag
	O string `json:"o"` // origin: OriginPushed ("p")
}

type locKey struct {
	LocKey string `json:"loc-key"`
}

type alert struct {
	Title locKey `json:"title"`
	Body  locKey `json:"body"`
}

type startAPS struct {
	Timestamp      int64           `json:"timestamp"`
	Event          string          `json:"event"`
	ContentState   state           `json:"content-state"`
	StaleDate      int64           `json:"stale-date"`
	AttributesType string          `json:"attributes-type"`
	Attributes     startAttributes `json:"attributes"`
	Alert          alert           `json:"alert"`
	Channel        string          `json:"input-push-channel"`
}

type channelAPS struct {
	Timestamp    int64  `json:"timestamp"`
	Event        string `json:"event"`
	ContentState state  `json:"content-state"`
	StaleDate    int64  `json:"stale-date,omitempty"`
	Dismissal    *int64 `json:"dismissal-date,omitempty"`
}

// StartPayload is the push-to-start [PUSH]. The "alert" is required and has no
// "sound" key; "input-push-channel" makes later updates come on the channel.
//
// w is the publisher's monotonic content stamp: one per published (e, z),
// max(now, last + 1) when content changes, reused on retries and starts.
// aps.timestamp equals w in every push.
func StartPayload(key, tag string, end time.Time, zero bool, w int64, channel string) []byte {
	s := state{E: end.Unix(), W: w}
	if zero {
		s.Z = 1
	}
	b, _ := json.Marshal(struct {
		APS startAPS `json:"aps"`
	}{startAPS{
		Timestamp: w, Event: "start", ContentState: s, StaleDate: end.Unix(),
		AttributesType: AttributesType, Attributes: startAttributes{C: key, A: tag, O: OriginPushed},
		Alert:   alert{Title: locKey{AlertLocKey}, Body: locKey{AlertLocKey}},
		Channel: channel,
	}})
	return b
}

// UpdatePayload is a channel update [PUSH], without an alert; w as in
// StartPayload.
//
// shown is the countdown key for "k": non-empty only for a countdown that
// inherited a replaced one's channel, so its cards started for the old key show
// this one.
func UpdatePayload(end time.Time, zero bool, w int64, shown string) []byte {
	s := state{E: end.Unix(), W: w, K: shown}
	if zero {
		s.Z = 1
	}
	b, _ := json.Marshal(struct {
		APS channelAPS `json:"aps"`
	}{channelAPS{Timestamp: w, Event: "update", ContentState: s, StaleDate: end.Unix()}})
	return b
}

// EndPayload is a channel end [PUSH]: the final content state and a
// "dismissal-date" of now, which removes the card from the Lock Screen at once.
// No alert; w as in StartPayload.
func EndPayload(now, end time.Time, zero bool, w int64, shown string) []byte {
	dismissal := now.Unix()
	s := state{E: end.Unix(), W: w, K: shown}
	if zero {
		s.Z = 1
	}
	b, _ := json.Marshal(struct {
		APS channelAPS `json:"aps"`
	}{channelAPS{Timestamp: w, Event: "end", ContentState: s, Dismissal: &dismissal}})
	return b
}
