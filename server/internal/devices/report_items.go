package devices

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"strings"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Header is the envelope header H (protocol §8), as far as a report needs
// it.
type Header struct {
	Class, Notify     uint8
	Conversation      ids.ID
	MembershipVersion uint64
	MembershipHash    [32]byte
	SenderAccount     ids.ID
	SenderDevice      ids.ID
	RecipientAccount  ids.ID
	RecipientDevice   ids.ID
	Prekey            [16]byte
	ClientID          ids.ID
	SenderTS          uint64
	BodyLen           uint32
	BodyHash          [32]byte
}

// ParseHeader parses H: 200 bytes, or 232 with a reply target.
func ParseHeader(h []byte) (*Header, bool) {
	if len(h) != 200 && len(h) != 232 {
		return nil, false
	}
	p := 0
	take := func(n int) []byte { out := h[p : p+n]; p += n; return out }
	id := func() (v ids.ID) { copy(v[:], take(16)); return v }
	var out Header
	if take(1)[0] != 1 {
		return nil, false
	}
	out.Class, out.Notify = take(1)[0], take(1)[0]
	out.Conversation = id()
	out.MembershipVersion = binary.BigEndian.Uint64(take(8))
	copy(out.MembershipHash[:], take(32))
	out.SenderAccount, out.SenderDevice = id(), id()
	out.RecipientAccount, out.RecipientDevice = id(), id()
	copy(out.Prekey[:], take(16))
	out.ClientID = id()
	out.SenderTS = binary.BigEndian.Uint64(take(8))
	flag := take(1)[0]
	if flag > 1 || (flag == 1) != (len(h) == 232) {
		return nil, false
	}
	if flag == 1 {
		take(32)
	}
	out.BodyLen = binary.BigEndian.Uint32(take(4))
	copy(out.BodyHash[:], take(32))
	if at, ok := out.ClientID.V7Time(); !ok || uint64(at.UnixMilli()) != out.SenderTS || out.Class < 1 || out.Class > 4 || out.Notify > 4 {
		return nil, false
	}
	return &out, true
}

// ItemView is one report item as the owner sees it (moderation 6.3).
type ItemView struct {
	Role     string
	Verified bool
	// Shown: a `team_shown` item that keeps its rules (verifyShown). It is
	// the reporter's own word about what their app showed, never proof of
	// what anyone sent, so Verified stays false and it supports nothing.
	Shown  bool
	Header *Header        // nil when H does not parse
	Body   map[string]any // nil unless Verified or Shown
}

// ReportOrigin is what the items of one report are checked against: who
// sent it, from which device, about which conversation and accounts, and
// the server's Plain Team account (the nil id: none).
type ReportOrigin struct {
	Reporter, Device, Conversation, Team ids.ID
	Reported                             []ids.ID
}

// VerifyItem runs every check of protocol §12 on one item of a report
// from o: H and the body parse, the body matches
// body_hash, the signature verifies with the sender device's key from the
// sender account's list history, recipient_account is the reporter, and
// conversation_id is the report's. Nothing about it is stored.
func VerifyItem(ctx context.Context, q db.Querier, it ReportItem, o ReportOrigin) ItemView {
	view := ItemView{Role: it.Role}
	h, ok := ParseHeader(it.H)
	if !ok {
		return view
	}
	view.Header = h
	if int(h.BodyLen) != len(it.Body) || sha256.Sum256(it.Body) != h.BodyHash || h.RecipientAccount != o.Reporter || h.Conversation != o.Conversation {
		return view
	}
	var body map[string]any
	if httpx.DecodeJSON(it.Body, &body) != nil {
		return view
	}
	// The body keeps §9's rules for its kind, and the header's class is
	// the one §8's matrix gives that kind (an edit is control, review N20):
	// anything else is never shown as text.
	if kind, _ := body["t"].(string); h.Class != reportClass(kind) || !validBody(body) {
		return view
	}
	switch body["t"] {
	case "team_a":
		// Only Plain Team answers in its chat; the app shows no one else's.
		if o.Team == ids.Nil || h.SenderAccount != o.Team {
			return view
		}
	case "team_shown":
		if shownVerifies(ctx, q, h, it, o) {
			view.Shown, view.Body = true, body
		}
		return view
	}
	// A group's new name or photo names the commit it describes: the
	// envelope's own membership_hash (protocol §9 `group_meta`).
	if commit, isMeta := body["commit"].(string); body["t"] == "group_meta" {
		if raw, err := base64.RawURLEncoding.DecodeString(commit); !isMeta || err != nil || !bytes.Equal(raw, h.MembershipHash[:]) {
			return view
		}
	}
	// The device's key: every device that ever appeared in one of the
	// account's lists, each of which the server verified against the
	// account's key when it was published.
	var key []byte
	if err := q.QueryRow(ctx, `SELECT device_key FROM devices WHERE device_id = $1 AND account_id = $2`, h.SenderDevice, h.SenderAccount).Scan(&key); err != nil {
		return view
	}
	if len(key) != ed25519.PublicKeySize || len(it.Sig) != ed25519.SignatureSize ||
		!ed25519.Verify(key, append(label("plain.envelope.v1"), it.H...), it.Sig) {
		return view
	}
	view.Verified, view.Body = true, body
	return view
}

// shownVerifies checks a `team_shown` item: a line of Plain Team's that the
// reporter's app made itself (from Plain's help, with no message behind it),
// or one whose envelope the app no longer has. It is taken only as the word
// of the reporter's own device (the one that signed the report), under a
// label no envelope is ever signed with, in the DM with Plain Team, in a
// report about Plain Team alone.
func shownVerifies(ctx context.Context, q db.Querier, h *Header, it ReportItem, o ReportOrigin) bool {
	if o.Team == ids.Nil || h.SenderAccount != o.Reporter || h.SenderDevice != o.Device ||
		len(o.Reported) != 1 || o.Reported[0] != o.Team {
		return false
	}
	// It belongs to no membership, answers nothing and was sealed to no key.
	if h.Notify != protocol.NotifyNone || h.MembershipVersion != 0 || h.MembershipHash != [32]byte{} || h.Prekey != [16]byte{} || len(it.H) != 200 {
		return false
	}
	var key []byte
	if err := q.QueryRow(ctx, `SELECT d.device_key FROM devices d WHERE d.device_id = $1 AND d.account_id = $2
		AND EXISTS (SELECT 1 FROM conversations c JOIN conversation_members m ON m.conversation_id = c.id
			WHERE c.id = $3 AND c.kind = 'dm' AND m.account_id = $2)
		AND EXISTS (SELECT 1 FROM conversation_members m WHERE m.conversation_id = $3 AND m.account_id = $4)`,
		o.Device, o.Reporter, o.Conversation, o.Team).Scan(&key); err != nil {
		return false
	}
	return len(key) == ed25519.PublicKeySize && len(it.Sig) == ed25519.SignatureSize &&
		ed25519.Verify(key, append(label("plain.shown.v1"), it.H...), it.Sig)
}

// reportClass is the class protocol §8's matrix gives a kind a report may
// show: text, card, media, file and reaction are messages, an edit, a
// group's new name or photo (`group_meta`) and Plain Team's answers
// (`team_a`, and `team_shown` for one the app shows by itself) are control. Any other kind gets
// 0, which no header carries.
func reportClass(kind string) uint8 {
	switch kind {
	case "text", "card", "media", "file", "reaction":
		return protocol.ClassMessage
	case "edit", "group_meta", "team_a", "team_shown":
		return protocol.ClassControl
	}
	return 0
}

// Safe renders text for the terminal: every C0 and C1 control, every bidi
// control and U+FEFF prints as \u{XXXX} (moderation 6.3).
func Safe(s string) string {
	var b strings.Builder
	for _, r := range strings.ToValidUTF8(s, "�") {
		if Escaped(r) {
			fmt.Fprintf(&b, `\u{%04X}`, r)
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

// shownLine opens a `team_shown` item: the text under it is not proven.
const shownLine = "What the reporter's app showed as Plain Team's answer (not proven)"

// Lines is the text a verified (or shown) item prints: the text, a card's text
// fields, and "Attachment (not shown)" for an attachment. Nothing is
// fetched from the bucket or the web.
func (v ItemView) Lines() []string {
	if !v.Verified && !v.Shown {
		return []string{"Could not be verified"}
	}
	str := func(k string) string { s, _ := v.Body[k].(string); return s }
	var out []string
	add := func(name, value string) {
		if value != "" {
			out = append(out, name+Safe(value))
		}
	}
	switch str("t") {
	case "text":
		add("", str("text"))
	case "team_a", "team_shown":
		// Plain Team's answer in its help chat, as the app marked it.
		if str("t") == "team_shown" {
			out = append(out, shownLine)
		}
		if v.Body["ai"] == true {
			add("AI answer: ", str("text"))
		} else {
			add("Automatic answer: ", str("text"))
		}
	case "reaction":
		// The emoji someone reacted with, as words: the message it was on is
		// not in the item (the reporter may send it as context).
		add("Reaction: ", str("emoji"))
	case "group_meta":
		// A group's new name or photo, as the reporter's group showed it. The
		// photo is never fetched (no image review in phase 1, 15).
		switch {
		case v.Body["name"] != nil && str("name") == "":
			out = append(out, "Group name removed")
		case v.Body["name"] != nil:
			add("Group name: ", str("name"))
		case v.Body["no_photo"] == true:
			out = append(out, "Group photo removed")
		default:
			out = append(out, "Attachment (not shown): group photo")
		}
	case "edit":
		add("Edit: ", str("text"))
		for _, k := range []string{"title", "author", "handle", "caption", "url"} {
			add("Edit "+k+": ", str(k))
		}
	case "card":
		for _, k := range []string{"title", "author", "handle", "caption", "url"} {
			add(k+": ", str(k))
		}
		add("", str("text"))
		if _, has := v.Body["image"]; has {
			out = append(out, "Attachment (not shown): card image")
		}
	case "media":
		items, _ := v.Body["items"].([]any)
		for range items {
			out = append(out, "Attachment (not shown): media")
		}
		add("", str("text"))
	case "file":
		// The name is words the sender chose, so it prints like text; the
		// file itself is never fetched.
		file, _ := v.Body["file"].(map[string]any)
		name, _ := file["name"].(string)
		typ, _ := file["type"].(string)
		out = append(out, "Attachment (not shown): file "+Safe(typ))
		add("File name: ", name)
		add("", str("text"))
	}
	if len(out) == 0 {
		out = []string{"(empty)"}
	}
	return out
}

// SupportsBan reports whether the report holds at least one chosen item
// that verifies and whose sender_account is account, with account among
// its reported_account_ids (moderation 7.1). A `team_shown` item never does:
// it is not verified.
func SupportsBan(ctx context.Context, q db.Querier, req *Report, o ReportOrigin, account ids.ID) bool {
	named := false
	for _, a := range req.Reported {
		named = named || bytes.Equal(a[:], account[:])
	}
	if !named {
		return false
	}
	for _, it := range req.Items {
		if it.Role != "chosen" {
			continue
		}
		if v := VerifyItem(ctx, q, it, o); v.Verified && v.Header.SenderAccount == account {
			return true
		}
	}
	return false
}

// Lines is what a profile item prints (moderation 6.3): the username, with
// whether it is the reported account's handle now (current, nil for a
// deleted account), and the name as the reporter saw it. Neither supports a
// ban: only a verified message does (7.1).
func (p *ReportProfile) Lines(current *string) []string {
	user := "Username: @" + Safe(p.Handle)
	switch {
	case current == nil:
		user += " (the account is deleted)"
	case *current == p.Handle:
		user += " (the account's handle)"
	default:
		user += " (the account's handle is now @" + Safe(*current) + ")"
	}
	out := []string{"Profile shown in People Nearby", user}
	if p.Name != "" {
		out = append(out, "Name: "+Safe(p.Name)+" (as the reporter saw it)")
	}
	return out
}
