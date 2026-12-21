// Package countdowns holds the pure parts of tier B of countdowns
// (docs/research/chat-timer-plan.md §5.3, §14.7, §14.8): the countdown key,
// the bundle members `countdown` and `countdown_change`, the fixed limits,
// and the Live Activity payloads. The database side is devices/countdowns.go.
//
// Apple sources, read on developer.apple.com on 2026-12-09:
//
//   - [PUSH] /documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications
//   - [CHAN] /documentation/usernotifications/sending-channel-management-requests-to-apns
//   - [BCAST] /documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns
//   - [APNS] /documentation/usernotifications/sending-notification-requests-to-apns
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

// The fixed values (plan §4.5, §5.3; the app's FixedChoices carries the same
// numbers where the phone needs them).
const (
	// MinDuration and MaxDuration bound duration_s: 1 minute to 4 hours, so
	// with three extensions and the 15-minute settle a countdown ends well
	// inside a Live Activity's 8 hours (§5.1).
	MinDuration = 60
	MaxDuration = 14400
	// ExtendStep is the one extension (+5 Min); MaxExtensions caps them (§13.1).
	ExtendStep    = 300
	MaxExtensions = 3
	// Settle is how long after zero the end push goes (HIG: "15 to 30
	// minutes is adequate"; plan §5.3).
	Settle = 15 * time.Minute
	// Life is a row's and a channel's life: the start + 8 h, a Live
	// Activity's longest active life and APNs's longest storage for a
	// channel's message [CHAN].
	Life = 8 * time.Hour
	// MinLead: a push-to-start is not sent with less than this left; a
	// phone needs 30 s for an activity too (plan §14 T8).
	MinLead = 30 * time.Second
	// The quotas (§5.3): 2 running carded countdowns at once per sender, 6
	// starts an hour per recipient device (what bounds a start/Cancel/start or
	// replace loop on a friend's Lock Screen), and a breaker at 8,000 live
	// channels, far below Apple's 10,000 per environment [CHAN]. No daily or
	// hourly cap per sender (owner, 2026-12-15: "remove the daily limit", "the
	// 4 an hour per chat needs to be removed too"): one running per chat and
	// the per-device cap already bound what anyone receives.
	RunningPerSender    = 2
	DeviceStartsPerHour = 6
	ChannelBreaker      = 8000
	// RedrawAfterStart: one update push this long after a card's push-to-start
	// (countdown-card-closed, 2026-12-15), the same content with a new stamp,
	// so a card drawn before the phone wrote its words draws them. On the
	// test iPhone the notification extension wrote them within a second of
	// its push and a background-woken Plain within a second of the card; the
	// extension lives at most 30 s, so 30 s after the start covers it.
	RedrawAfterStart = 30 * time.Second
	// UnsendWindow is the wire's retract window (§5 check 9).
	UnsendWindow = 24 * time.Hour
	// StoragePolicy 1 is "Most Recent Message Stored": an offline phone gets
	// the last message on the channel when it returns, up to 8 h [CHAN].
	StoragePolicy = 1
	// AttributesType is the Swift type name of the app's ActivityAttributes
	// (the push's "attributes-type" [PUSH]). Attributes carry {"c","a","o"}
	// and content-state carries {"e","z","w"} (plan §5.3, §13.5). Older
	// clients decoding only {c} and {e, z?} ignore unknown keys. e is Unix
	// seconds: the system decodes content-state with a default JSONDecoder
	// [PUSH], whose Date is seconds since 2001, so the state must not declare
	// e as a Date.
	AttributesType = "CountdownActivityAttributes"
	// OriginPushed marks a Live Activity started by the server's push-to-start
	// in attributes.o ("p" vs "l" for a local start; plan §13.4, §13.5).
	OriginPushed = "p"
	// AlertLocKey names the start alert's text in the app's strings
	// ("Countdown"). UNVERIFIED that a push-to-start alert resolves a
	// loc-key on iOS 27 (plan §9 P5); Apple's own start sample uses
	// title and body objects with loc-key [PUSH].
	AlertLocKey = "COUNTDOWN"
)

// Key is the countdown's key (plan §5.1): base64url(SHA-256(label
// ("plain.countdown.v1") ‖ conversation id ‖ sender account ‖ client id)
// [0:16]), each id its 16 bytes and the label its length byte then its
// ASCII, as MessagesCore's CountdownBody.key computes it.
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

// ParseStart reads a `countdown` member defensively: anything out of shape
// is ok false (the bundle is still taken, R13). Unknown members are ignored.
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
	// K is the countdown the card shows when the channel was handed to it by a
	// sender's replace (owner, 2026-12-15): set on every push of a countdown
	// that inherited a channel, absent otherwise. Phones before b77 ignore it.
	K string `json:"k,omitempty"`
}

type startAttributes struct {
	C string `json:"c"` // countdownKey (§5.1)
	A string `json:"a"` // recipient device's opaque per-install activity_tag (§5.3, §13.3)
	O string `json:"o"` // origin: OriginPushed ("p") (§13.4, §13.5)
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

// StartPayload is the push-to-start [PUSH]: event "start", "attributes-type",
// "attributes" ({"c": key, "a": tag, "o": "p"}), "content-state"
// ({"e": end, "z": 0|1, "w": w}), "stale-date" (the end), a required "alert"
// (loc-key, no "sound" key, so no sound is asked for; whether iOS then plays
// its default is device check C3), and "input-push-channel" (iOS 18) so later
// updates come on the channel.
//
// Per docs/research/chat-timer-plan.md §13.4 and §13.5 (The publisher), w is
// the monotonic content stamp owned by the publisher (one stamp per published
// (e, z), max(now, last + 1) when content changes, reused on retries and
// starts) and aps.timestamp equals w in every push.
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

// UpdatePayload is a channel update [PUSH]: event "update", "content-state"
// {"e": end, "z": 0|1, "w": w}, "stale-date" the end. No alert (§5.3).
// Per docs/research/chat-timer-plan.md §13.4 and §13.5, w is the publisher's
// monotonic content stamp and aps.timestamp equals w.
//
// shown is the countdown key for "k": non-empty only for a countdown that
// inherited a replaced one's channel, so its cards started for the old key
// show this one.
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

// EndPayload is a channel end [PUSH]: event "end" with the final content
// state ({"e": end, "z": 0|1, "w": w}) and a "dismissal-date" of now,
// which removes it from the Lock Screen at once ("provide a date ... that's
// in the past"). No alert. Per docs/research/chat-timer-plan.md §13.4 and
// §13.5, w is the publisher's monotonic content stamp and aps.timestamp
// equals w.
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
