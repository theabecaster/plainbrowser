package devices

import (
	"encoding/base64"
	"math"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/server/internal/ids"
)

// Body validation for report items (protocol §9, §12). Only the kinds a
// report can show are accepted: text, card, media, file, edit, reaction, a
// group's new name or photo (group_meta) and Plain Team's answers (team_a,
// team_shown). Every other
// kind, and every body that breaks a rule of its kind, is "Could not be
// verified": it is never shown as text and never supports a ban.

// teamTextMax is the longest answer of Plain Team's the app shows, in
// scalars (TeamAnswer.parse).
const teamTextMax = 1000

type bodyCheck struct {
	m  map[string]any
	ok bool
}

// str reads a string member of min to max scalars. Controls and bidi
// controls are not an error (a recipient strips them); the owner's output
// escapes them.
func (c *bodyCheck) str(name string, required bool, min, max int) string {
	v, has := c.m[name]
	if !has {
		c.ok = c.ok && !required
		return ""
	}
	s, isString := v.(string)
	if !isString || !utf8.ValidString(s) {
		c.ok = false
		return ""
	}
	// Limits count scalars after the controls a recipient strips.
	n := 0
	for _, r := range s {
		if r == '\n' || !Escaped(r) {
			n++
		}
	}
	if n < min || n > max {
		c.ok = false
	}
	return s
}

// integer reads an integer member in 0 to 2^53 − 1.
func (c *bodyCheck) integer(name string, required bool) {
	v, has := c.m[name]
	if !has {
		c.ok = c.ok && !required
		return
	}
	f, isNumber := v.(float64)
	if !isNumber || f < 0 || f > 9007199254740991 || f != math.Trunc(f) {
		c.ok = false
	}
}

func (c *bodyCheck) boolean(name string) {
	if v, has := c.m[name]; has {
		if _, isBool := v.(bool); !isBool {
			c.ok = false
		}
	}
}

func isID(v any) bool {
	s, isString := v.(string)
	if !isString || s != strings.ToLower(s) {
		return false
	}
	_, err := ids.Parse(s)
	return err == nil
}

func b64Len(v any, n int) bool {
	s, isString := v.(string)
	if !isString {
		return false
	}
	raw, err := base64.RawURLEncoding.DecodeString(s)
	return err == nil && len(raw) == n
}

// attachmentRef checks one attachment ref.
func attachmentRef(v any) bool {
	m, isObject := v.(map[string]any)
	if !isObject {
		return false
	}
	c := bodyCheck{m: m, ok: true}
	for _, name := range []string{"size", "w", "h", "expires_at"} {
		c.integer(name, true)
	}
	typ, _ := m["type"].(string)
	switch typ {
	case "image/heic", "image/jpeg", "image/png":
		c.integer("duration_ms", false)
	case "video/mp4":
		c.integer("duration_ms", true)
	default:
		return false
	}
	if thumb, has := m["thumb"]; has {
		s, isString := thumb.(string)
		if !isString {
			return false
		}
		raw, err := base64.StdEncoding.DecodeString(s)
		if err != nil {
			raw, err = base64.RawStdEncoding.DecodeString(s)
		}
		if err != nil || len(raw) > 2048 {
			return false
		}
	}
	return c.ok && isID(m["id"]) && b64Len(m["key"], 32) && b64Len(m["sha256"], 32)
}

// groupPhotoMax is the sealed size of the largest group photo: a JPEG or
// PNG of at most 65,536 bytes (protocol §9 group_meta), one chunk, plus its
// 16-byte tag.
const groupPhotoMax = 65536 + 16

// groupPhotoRef is an attachment ref that can be a group's photo: a JPEG
// or PNG of at most 64 KiB, never a video.
func groupPhotoRef(v any) bool {
	m, isObject := v.(map[string]any)
	if !isObject || !attachmentRef(v) {
		return false
	}
	typ, _ := m["type"].(string)
	size, _ := m["size"].(float64)
	_, timed := m["duration_ms"]
	return (typ == "image/jpeg" || typ == "image/png") && size <= groupPhotoMax && !timed
}

// fileRef checks a file ref (protocol §9 "File ref"): an attachment ref's
// id, key, sha256, size and expires_at; a lowercase RFC 6838 type; a name
// a recipient can show. The rules are the app's FileRef (MessagesCore).
func fileRef(v any) bool {
	m, isObject := v.(map[string]any)
	if !isObject {
		return false
	}
	c := bodyCheck{m: m, ok: true}
	c.integer("size", true)
	c.integer("expires_at", true)
	typ, _ := m["type"].(string)
	name, isString := m["name"].(string)
	return c.ok && isID(m["id"]) && b64Len(m["key"], 32) && b64Len(m["sha256"], 32) &&
		mimeType(typ) && isString && fileName(name)
}

// mimeType: type/subtype, 3 to 127 bytes, one slash with something on
// each side, RFC 6838 restricted-name characters, lowercase.
func mimeType(s string) bool {
	if len(s) < 3 || len(s) > 127 || strings.Count(s, "/") != 1 || s[0] == '/' || s[len(s)-1] == '/' {
		return false
	}
	for i := 0; i < len(s); i++ {
		b := s[i]
		if !(b >= 'a' && b <= 'z' || b >= '0' && b <= '9' || strings.IndexByte("/!#$&-^_.+", b) >= 0) {
			return false
		}
	}
	return true
}

// fileName: after the app's MessageText.sanitized (C0 and C1 controls
// but U+000A, and the bidi controls, removed; then NFC), 1 to 255 scalars,
// no '/', '\\', ':' or line feed, no leading '.', and no space or tab at
// either end. U+007F and U+FEFF stay, as in the app; the terminal output
// escapes them separately (Safe).
func fileName(s string) bool {
	if !utf8.ValidString(s) {
		return false
	}
	var b strings.Builder
	for _, r := range s {
		if !strippedByApp(r) {
			b.WriteRune(r)
		}
	}
	name := []rune(norm.NFC.String(b.String()))
	if len(name) < 1 || len(name) > 255 || name[0] == '.' {
		return false
	}
	space := func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) }
	if space(name[0]) || space(name[len(name)-1]) {
		return false
	}
	for _, r := range name {
		if r == '/' || r == '\\' || r == ':' || r == '\n' {
			return false
		}
	}
	return true
}

// strippedByApp is MessageText.isStripped (protocol §9 text rules).
func strippedByApp(r rune) bool {
	switch {
	case r == '\n':
		return false
	case r <= 0x1f, r >= 0x80 && r <= 0x9f:
		return true
	case r == 0x061c, r == 0x200e, r == 0x200f, r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069:
		return true
	}
	return false
}

// card checks a card's members (also an edit's card_data).
func (c *bodyCheck) card() {
	url := c.str("url", true, 1, 2048)
	if !strings.HasPrefix(url, "https://") || len(url) > 2048 {
		c.ok = false
	}
	c.str("title", false, 0, 300)
	c.str("caption", false, 0, 1000)
	c.str("author", false, 0, 100)
	c.str("handle", false, 0, 100)
	c.boolean("video")
	c.integer("duration_ms", false)
	c.integer("pages", false)
	if image, has := c.m["image"]; has && !attachmentRef(image) {
		c.ok = false
	}
}

// validBody reports whether body, already parsed with the strict JSON
// rules, is a text, card, media, file, edit, reaction, group_meta change or
// Plain Team answer that keeps every rule of its kind.
func validBody(body map[string]any) bool {
	c := bodyCheck{m: body, ok: true}
	switch kind, _ := body["t"].(string); kind {
	case "text":
		c.str("text", true, 1, 4000)
		if mentions, has := body["mentions"]; has {
			list, isList := mentions.([]any)
			if !isList || len(list) > 32 {
				return false
			}
			for _, v := range list {
				if !isID(v) {
					return false
				}
			}
		}
	case "card":
		c.card()
		c.str("text", false, 0, 4000)
	case "media":
		items, isList := body["items"].([]any)
		if !isList || len(items) < 1 || len(items) > 10 {
			return false
		}
		for _, v := range items {
			if !attachmentRef(v) {
				return false
			}
		}
		c.str("text", false, 0, 4000)
	case "file":
		if !fileRef(body["file"]) {
			return false
		}
		c.str("text", false, 0, 4000)
	case "reaction":
		// A reaction can be reported (App Review 1.2): one emoji, at most 32
		// bytes (protocol §9), on a message named by its client id and author.
		if !isID(body["target"]) || !isID(body["target_author"]) {
			return false
		}
		if emoji := c.str("emoji", true, 1, 32); len(emoji) > 32 || !emojiOnly(emoji) {
			return false
		}
		if remove, isBool := body["remove"].(bool); !isBool || remove {
			return false
		}
		if answer, has := body["answer"]; has {
			switch answer {
			case "in", "late", "out":
			default:
				return false
			}
		}
	case "group_meta":
		// A group's new name or photo can be reported (report-gaps, 2026-12-20):
		// a change only, as the group's line showed it. A repeat (`of`) and an
		// ask (`want_photo`) are never a line, so never reported.
		if !b64Len(body["commit"], 32) {
			return false
		}
		if _, has := body["of"]; has {
			return false
		}
		if _, has := body["want_photo"]; has {
			return false
		}
		// A photo beside a name or a removal is still an attachment ref
		// (the app refuses the body otherwise); only a photo change's is read.
		if photo, has := body["photo"]; has && !attachmentRef(photo) {
			return false
		}
		switch {
		case body["name"] != nil:
			c.str("name", true, 0, 64)
		case body["no_photo"] != nil:
			if body["no_photo"] != true {
				return false
			}
		default:
			if !groupPhotoRef(body["photo"]) || !b64Len(body["photo_hash"], 32) {
				return false
			}
		}
	case "team_a":
		// Plain Team's answer, by the app's own rules (TeamAnswer.parse): what
		// the app would not show is not an answer. The account's AI choice
		// (`consent`) travels as one and is never shown, so never reported.
		if body["v"] != float64(1) {
			return false
		}
		c.str("in_reply_to", true, 1, 64)
		c.str("text", true, 1, teamTextMax)
		c.boolean("ai")
		switch c.str("kind", true, 1, 16) {
		case "consent":
			return false
		case "device":
			switch body["reason"] {
			case "version", "screen", "problem":
			default:
				return false
			}
		}
	case "team_shown":
		// Exactly these members: nothing travels here that the reporter's
		// sheet did not show.
		if _, has := body["ai"]; !has || len(body) != 4 || body["v"] != float64(1) {
			return false
		}
		c.str("text", true, 1, teamTextMax)
		c.boolean("ai")
	case "edit":
		if !isID(body["target"]) {
			return false
		}
		switch mode, _ := body["mode"].(string); mode {
		case "text":
			c.str("text", true, 1, 4000)
		case "card_data":
			c.card()
		default:
			return false
		}
	default:
		return false
	}
	return c.ok
}

// emojiOnly reports whether s carries no words: no letter, space or control,
// and a digit, # or * only as a keycap's base. The app shows a reaction's
// first emoji only, so a report must not carry words its reporter never saw.
func emojiOnly(s string) bool {
	runes := []rune(s)
	for i, r := range runes {
		switch {
		case r == 0x200D || r == 0xFE0F || r == 0xFE0E || (r >= 0xE0020 && r <= 0xE007F):
			// Joiner, variation selectors and tags: parts of an emoji.
		case unicode.IsLetter(r) || unicode.IsSpace(r) || unicode.IsControl(r):
			return false
		case unicode.IsDigit(r) || r == '#' || r == '*':
			rest := runes[i+1:]
			if len(rest) > 0 && rest[0] == 0xFE0F {
				rest = rest[1:]
			}
			if len(rest) == 0 || rest[0] != 0x20E3 {
				return false
			}
		}
	}
	return true
}
