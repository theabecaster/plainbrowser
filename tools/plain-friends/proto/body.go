package proto

import (
	"encoding/base64"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// Body is a decoded body (protocol §9). ParseBody fills only the members
// the kind defines; strings are already sanitized (Sanitize). An unknown
// kind keeps only T.
type Body struct {
	T        string
	Text     *string // text, or the caption of a card, media or file, or an edit's new text
	Mentions []ID
	URL      string // card, or an edit's card_data
	Target   *ID    // reaction, edit, unsend
	TAuthor  *ID    // reaction
	Emoji    string // reaction
	Remove   *bool  // reaction
	Mode     string // edit
	TSeq     *uint64
	State    string // receipt
	Targets  []ID   // receipt, resend_request
	Commit   []byte // group_meta
	Name     *string
	On       *bool    // typing
	File     *FileRef // file
}

// FileRef is a `file` body's reference (protocol §9, "File ref").
type FileRef struct {
	ID        ID
	Key       []byte
	SHA256    []byte
	Size      uint64
	ExpiresAt uint64
	Type      string
	Name      string
}

// ParseBody reads a body under §9's JSON rules and its kind's member table,
// as the app's Body.parse does: a body that breaks either is ErrMalformed.
// An unknown kind is not an error (the matrix in §8 decides).
func ParseBody(b []byte) (body *Body, err error) {
	defer func() {
		if r := recover(); r != nil {
			if _, ok := r.(malformed); !ok {
				panic(r)
			}
			body, err = nil, ErrMalformed
		}
	}()
	return parseBody(asObject(parseStrict(b))), nil
}

func ptr[T any](v T) *T { return &v }

func parseBody(o jsonObj) *Body {
	b := &Body{T: o.str("t")}
	caption := func() {
		if o.has("text") {
			b.Text = ptr(o.text("text", 0, 4000))
		}
	}
	switch b.T {
	case "text":
		b.Text = ptr(o.text("text", 1, 4000))
		if o.has("mentions") {
			b.Mentions = o.ids("mentions", 0, 32)
		}
	case "card":
		b.URL = card(o)
		caption()
	case "media":
		items := o.array("items")
		if len(items) < 1 || len(items) > 10 {
			bad()
		}
		for _, v := range items {
			attachmentRef(asObject(v))
		}
		caption()
	case "file":
		b.File = fileRef(o.object("file"))
		caption()
	case "reaction":
		// One grapheme, at most 32 bytes; a recipient shows the first.
		e := Sanitize(o.str("emoji"))
		if e == "" || len(e) > 32 {
			bad()
		}
		b.Emoji = e
		b.Target, b.TAuthor, b.Remove = ptr(o.id("target")), ptr(o.id("target_author")), ptr(o.boolean("remove"))
	case "edit":
		b.Target = ptr(o.id("target"))
		switch b.Mode = o.str("mode"); b.Mode {
		case "text":
			b.Text = ptr(o.text("text", 1, 4000))
		case "card_data":
			b.URL = card(o)
		default:
			bad()
		}
	case "unsend":
		if o.has("previous") {
			p := o.object("previous")
			if len(Sanitize(p.str("text"))) > 500 {
				bad()
			}
			p.integer("seq")
			p.id("sender")
		}
		b.Target, b.TSeq = ptr(o.id("target")), ptr(o.integer("target_seq"))
	case "receipt":
		if b.State = o.str("state"); b.State != "delivered" && b.State != "read" {
			bad()
		}
		// A position is a message's seq, never 0, and only a read has one.
		if o.has("seq") && (o.integer("seq") == 0 || b.State != "read") {
			bad()
		}
		b.Targets = o.ids("targets", 1, 100)
	case "group_meta":
		b.Commit = o.bytes32("commit")
		// A photo is an attachment ref wherever it stands.
		if o.has("photo") {
			attachmentRef(o.object("photo"))
		}
		if o.has("of") && o.integer("of") == 0 {
			bad()
		}
		switch {
		case o.has("name"):
			b.Name = ptr(o.text("name", 0, 64))
		case o.has("no_photo") && o.boolean("no_photo"):
		case o.has("want_photo") && o.boolean("want_photo"):
		case o.has("photo"):
			o.bytes32("photo_hash")
		default:
			bad() // neither a name nor a word about the photo
		}
	case "profile":
		b.Name = ptr(o.text("name", 0, 64))
		if o.has("avatar") {
			attachmentRef(o.object("avatar"))
		} else if o.has("no_avatar") {
			o.boolean("no_avatar")
		}
	case "resend_request":
		b.Targets = o.ids("targets", 1, 20)
	case "resend":
		r := o.object("original")
		if !wireClass(r.str("class")) || !wireNotify(r.str("notify")) {
			bad()
		}
		if r.has("reply") {
			p := r.object("reply")
			p.id("client_id")
			p.id("sender_account")
		}
		body := r.data("body_b64")
		client := r.id("client_id")
		// The original was an envelope: a body of 1 to 15,000 bytes, its
		// time its id's.
		if len(body) < 1 || len(body) > 15000 || !IsV7(client) || V7Millis(client) != r.integer("sender_ts") {
			bad()
		}
		r.integer("membership_version")
	case "sync":
		switch o.str("op") {
		case "delete_conversation":
			o.id("conversation_id")
			o.integer("through_seq")
		case "mark_unread":
			o.id("conversation_id")
			o.boolean("unread")
		case "prefs":
			o.boolean("read_receipts")
		default:
			bad()
		}
	case "typing":
		b.On = ptr(o.boolean("on"))
	}
	return b
}

// card reads a card's members (also an edit's card_data) and returns url.
func card(o jsonObj) string {
	s := o.str("url")
	if len(s) > 2048 || len(s) <= len("https://") || !strings.HasPrefix(s, "https://") || urlHost(s) == "" {
		bad()
	}
	for name, max := range map[string]int{"title": 300, "caption": 1000, "author": 100, "handle": 100} {
		if o.has(name) {
			o.text(name, 0, max)
		}
	}
	if o.has("image") {
		attachmentRef(o.object("image"))
	}
	if o.has("video") {
		o.boolean("video")
	}
	for _, name := range []string{"duration_ms", "pages"} {
		if o.has(name) {
			o.integer(name)
		}
	}
	return s
}

// urlHost is the host of an https URL as URLComponents reads it: the
// authority after "https://" up to the first / ? or #, which must be RFC
// 3986's ([userinfo@]host[:port], a port all digits). An IP literal keeps
// its brackets, as Foundation's host does. "" when the authority is not
// one. Go's url.Parse is not used: it refuses URLs Foundation takes (a
// stray % in the path).
func urlHost(s string) string {
	a := strings.TrimPrefix(s, "https://")
	if i := strings.IndexAny(a, "/?#"); i >= 0 {
		a = a[:i]
	}
	if i := strings.IndexByte(a, '@'); i >= 0 {
		if !uriChars(a[:i], ":") {
			return ""
		}
		a = a[i+1:]
	}
	host, port := a, ""
	if strings.HasPrefix(a, "[") {
		end := strings.IndexByte(a, ']')
		if end < 0 || strings.Trim(a[1:end], "0123456789abcdefABCDEF:.") != "" {
			return ""
		}
		host, port = a[:end+1], a[end+1:]
		if port != "" && port[0] != ':' {
			return ""
		}
		port = strings.TrimPrefix(port, ":")
	} else {
		if i := strings.LastIndexByte(a, ':'); i >= 0 {
			host, port = a[:i], a[i+1:]
		}
		if !uriChars(host, "") {
			return ""
		}
	}
	if strings.Trim(port, "0123456789") != "" {
		return ""
	}
	return host
}

// uriChars: RFC 3986 unreserved, sub-delims, the extra bytes given, and
// whole %XX escapes only.
func uriChars(s, extra string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9', strings.IndexByte("-._~!$&'()*+,;=", c) >= 0,
			strings.IndexByte(extra, c) >= 0:
		case c == '%' && i+2 < len(s) && isHex(s[i+1]) && isHex(s[i+2]):
			i += 2
		default:
			return false
		}
	}
	return true
}

func isHex(c byte) bool { return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F' }

// attachmentRef checks one attachment ref (§9).
func attachmentRef(o jsonObj) {
	o.id("id")
	o.bytes32("key")
	o.bytes32("sha256")
	o.integer("size")
	switch o.str("type") {
	case "video/mp4":
		o.integer("duration_ms")
	case "image/heic", "image/jpeg", "image/png":
		if o.has("duration_ms") {
			o.integer("duration_ms")
		}
	default:
		bad()
	}
	o.integer("w")
	o.integer("h")
	o.integer("expires_at")
	if o.has("thumb") {
		// Standard base64 here: the spec says "base64", not base64url. Go
		// skips line breaks; Foundation does not.
		s := o.str("thumb")
		t, err := base64.StdEncoding.DecodeString(s)
		if err != nil || len(t) > 2048 || strings.ContainsAny(s, "\r\n") {
			bad()
		}
	}
}

// fileRef reads §9's file ref: an attachment ref's id, key, sha256, size
// and expires_at; a lowercase RFC 6838 type/subtype of 3 to 127 bytes; a
// name of 1 to 255 scalars after the text rules, with no / \ : or line
// break, no leading dot and no leading or trailing space.
func fileRef(o jsonObj) *FileRef {
	r := &FileRef{ID: o.id("id"), Key: o.bytes32("key"), SHA256: o.bytes32("sha256"), Size: o.integer("size"),
		Type: o.str("type"), Name: Sanitize(o.str("name")), ExpiresAt: o.integer("expires_at")}
	if !mimeType(r.Type) || !fileName(r.Name) {
		bad()
	}
	return r
}

func wireClass(s string) bool {
	return s == "message" || s == "control" || s == "self" || s == "ephemeral"
}
func wireNotify(s string) bool {
	return s == "none" || s == "normal" || s == "quiet" || s == "ping" || s == "retract"
}

func mimeType(s string) bool {
	if len(s) < 3 || len(s) > 127 || strings.Count(s, "/") != 1 || s[0] == '/' || s[len(s)-1] == '/' {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || strings.IndexByte("/!#$&-^_.+", c) >= 0) {
			return false
		}
	}
	return true
}

// fileName is the app's FileRef.isFileName on a sanitized name; "space" is
// Foundation's .whitespaces: a tab, any Zs character, and U+200B.
func fileName(s string) bool {
	n := utf8.RuneCountInString(s)
	if n < 1 || n > 255 || strings.HasPrefix(s, ".") || strings.ContainsAny(s, "/\\:\n") {
		return false
	}
	space := func(r rune) bool { return r == '\t' || r == 0x200b || unicode.Is(unicode.Zs, r) }
	first, _ := utf8.DecodeRuneInString(s)
	last, _ := utf8.DecodeLastRuneInString(s)
	return !space(first) && !space(last)
}

// stripped is the app's MessageText.isStripped (§9 text rules): C0 and C1
// controls but U+000A, and the bidi controls. U+007F stays.
func stripped(r rune) bool {
	switch {
	case r == '\n':
		return false
	case r <= 0x1f, r >= 0x80 && r <= 0x9f, r == 0x061c, r == 0x200e, r == 0x200f,
		r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069:
		return true
	}
	return false
}

// Sanitize is the app's MessageText.sanitized: the stripped controls
// removed, then NFC. Length limits count scalars after it.
func Sanitize(s string) string {
	return nfc(strings.Map(func(r rune) rune {
		if stripped(r) {
			return -1
		}
		return r
	}, s))
}

const cgj = "\u034f"

// nfc is NFC as Foundation computes it. x/text applies the Stream-Safe Text
// Format: after 30 nonstarters it inserts U+034F, which Foundation does
// not. Only then, the bot composes by the book (nfcFull).
func nfc(s string) string {
	if out := norm.NFC.String(s); strings.Count(out, cgj) == strings.Count(s, cgj) {
		return out
	}
	return nfcFull(s)
}

func ccc(r rune) uint8 { return norm.NFD.PropertiesString(string(r)).CCC() }

// nfcFull is UAX #15's NFC with no limit on nonstarters: full canonical
// decomposition, canonical ordering, then canonical composition.
func nfcFull(s string) string {
	var d []rune
	for _, r := range s {
		d = append(d, []rune(norm.NFD.String(string(r)))...)
	}
	for i := 0; i < len(d); {
		j := i
		for j < len(d) && ccc(d[j]) != 0 {
			j++
		}
		if j > i {
			run := d[i:j]
			sort.SliceStable(run, func(a, b int) bool { return ccc(run[a]) < ccc(run[b]) })
			i = j
		} else {
			i++
		}
	}
	out := make([]rune, 0, len(d))
	starter := -1
	for _, c := range d {
		cc := ccc(c)
		if starter >= 0 {
			last := len(out) - 1
			if lc := ccc(out[last]); last == starter || lc != 0 && lc < cc {
				// Not blocked: compose when the pair has a primary composite.
				if p := []rune(norm.NFC.String(string([]rune{out[starter], c}))); len(p) == 1 {
					out[starter] = p[0]
					continue
				}
			}
		}
		if cc == 0 {
			starter = len(out)
		}
		out = append(out, c)
	}
	return string(out)
}

// Clean strips the controls a recipient strips before display (§9), and
// U+007F, for the bot's own logs and names.
func Clean(s string) string {
	return strings.Map(func(r rune) rune {
		if stripped(r) || r == 0x7f {
			return -1
		}
		return r
	}, s)
}
