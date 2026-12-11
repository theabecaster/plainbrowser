package notices_test

import "testing"

// The fixes after code reviews 82 and 83: each test failed before its fix.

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
		// Review 83: marks in a label, IPv6, the ideographic full stop.
		"See example.भारत",
		"See cafe\u0301.com",
		"See [2001:db8::1]/path",
		"The address was 2001:db8::1234",
	} {
		e.refused("link", "appeals", "uphold", ev.ID, "--account", "@ben", "--rev", itoa(ev.Rev), "--note", note)
	}
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ben", "--rev", itoa(ev.Rev), "--note", "The comment broke rule 6, e.g. repeated posts.")
}

// Review 83-2: plain sentences an operator writes are not links: a word
// before a colon, a sentence in another script that ends with its own full
// stop, a word that ends like a scheme, a time of day.
func TestAPlainNoteInAnyScriptGoes(t *testing.T) {
	e := newEnv(t)
	for i, note := range []string{
		"Please remove personal data: names and addresses.",
		"We reviewed the file: no change.",
		"请勿重复发布。请遵守规则。",
		// Review 85-2: a short sentence after the full stop, and code.
		"请勿刷屏。谢谢。",
		"The code uses std::vector.",
		"The hôtel: comment broke rule 6.",
		"Posted at 10:30:00, twice.",
	} {
		// One person each: an account's appeals are limited.
		name := "ben" + itoa(i)
		u := e.user(name)
		c := e.post(u, "removed, appealed")
		e.mustOps("comments", "remove", c.String(), "--account", "@"+name, "--rule", "6")
		ev := e.commentEvent(c)
		e.seen(u, ev.ID, ev.Rev)
		e.want(e.appeal(u, ev.ID, "removed", ev.Rev, "This was not spam at all."), 200, "")
		e.mustOps("appeals", "uphold", ev.ID, "--account", "@"+name, "--rev", itoa(ev.Rev), "--note", note)
	}
}
