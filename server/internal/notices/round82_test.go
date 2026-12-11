package notices_test

import "testing"

// The fix after code review 82: the test failed before it.

// Review 82-1: an operator's note never carries a link or a way to reach
// someone, in any script: an internationalized domain, a full-width dot,
// an IP address, or a scheme such as tel: are refused like an ASCII link,
// and change nothing. A plain note still goes.
func TestANoteWithAnyLinkIsRefused(t *testing.T) {
	e := newEnv(t)
	ben := e.user("ben")
	c := e.post(ben, "removed, appealed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ben", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ben, ev.ID, ev.Rev)
	e.want(e.appeal(ben, ev.ID, "removed", ev.Rev, "This was not spam at all."), 200, "")
	for _, note := range []string{
		"See 例子.中国 for the rules",
		"See example。com for the rules",
		"See 192.0.2.1/path",
		"Call tel:+15551234567",
		"Write to mailto:someone",
	} {
		e.refused("link", "appeals", "uphold", ev.ID, "--account", "@ben", "--rev", itoa(ev.Rev), "--note", note)
	}
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ben", "--rev", itoa(ev.Rev), "--note", "The comment broke rule 6, e.g. repeated posts.")
}
