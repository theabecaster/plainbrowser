package main

import (
	"errors"
	"strings"
	"unicode/utf8"

	"plainbrowser.com/plain-friends/proto"
)

// checkBody runs protocol §8's kind, class and notify matrix and the §9
// members the friend relies on. Unknown kinds follow the matrix's last
// rows.
func checkBody(class, notify uint8, b *proto.Body) error {
	in := func(c uint8, ns ...uint8) bool {
		if class != c {
			return false
		}
		for _, n := range ns {
			if notify == n {
				return true
			}
		}
		return false
	}
	self := in(proto.ClassSelf, proto.NotifyNone)
	var ok bool
	switch b.T {
	case "text", "card", "media", "file":
		ok = in(proto.ClassMessage, proto.NotifyNormal, proto.NotifyPing) || self
	case "reaction":
		ok = in(proto.ClassMessage, proto.NotifyQuiet, proto.NotifyNone) || self
	case "unsend":
		ok = in(proto.ClassControl, proto.NotifyRetract, proto.NotifyNone) || self
	case "edit", "receipt", "group_meta", "profile":
		ok = in(proto.ClassControl, proto.NotifyNone) || self
	case "resend_request", "resend":
		ok = in(proto.ClassControl, proto.NotifyNone)
	case "sync":
		ok = self
	case "typing":
		ok = in(proto.ClassEphemeral, proto.NotifyNone)
	default:
		ok = in(proto.ClassMessage, proto.NotifyNormal, proto.NotifyNone) || in(proto.ClassControl, proto.NotifyNone) || self
	}
	if !ok {
		return errors.New("kind, class and notify outside the matrix")
	}
	scalars := func(s *string, lo, hi int) bool {
		return s != nil && utf8.RuneCountInString(*s) >= lo && utf8.RuneCountInString(*s) <= hi
	}
	switch b.T {
	case "text":
		if !scalars(b.Text, 1, 4000) {
			return errors.New("text")
		}
	case "file":
		if !b.File.Valid() || (b.Text != nil && !scalars(b.Text, 0, 4000)) {
			return errors.New("file")
		}
	case "card":
		if !strings.HasPrefix(b.URL, "https://") || len(b.URL) > 2048 || (b.Text != nil && !scalars(b.Text, 0, 4000)) {
			return errors.New("card")
		}
	case "reaction":
		if b.Target == nil || b.TAuthor == nil || b.Emoji == "" || len(b.Emoji) > 32 || b.Remove == nil {
			return errors.New("reaction")
		}
	case "edit":
		if b.Target == nil || (b.Mode != "text" && b.Mode != "card_data") || (b.Mode == "text" && !scalars(b.Text, 1, 4000)) {
			return errors.New("edit")
		}
	case "unsend":
		if b.Target == nil || b.TSeq == nil {
			return errors.New("unsend")
		}
	case "receipt":
		if (b.State != "delivered" && b.State != "read") || len(b.Targets) < 1 || len(b.Targets) > 100 {
			return errors.New("receipt")
		}
	case "profile":
		if !scalars(b.Name, 0, 64) {
			return errors.New("profile")
		}
	case "group_meta":
		if len(b.Commit) != 32 || !scalars(b.Name, 0, 64) {
			return errors.New("group_meta")
		}
	}
	return nil
}
