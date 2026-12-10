package main

import (
	"errors"

	"plainbrowser.com/plain-friends/proto"
)

// checkBody runs protocol §8's kind, class and notify matrix. Unknown kinds
// follow the matrix's last rows. Each kind's members were checked when the
// body was parsed (proto.ParseBody, §9).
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
	return nil
}
