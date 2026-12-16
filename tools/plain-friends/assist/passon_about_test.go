package assist

import "testing"

// A question about the Send to Abe card is answered from the help, never
// taken for a request to send (GEN-245); a request still goes to Abe.
func TestAQuestionAboutSendToAbeIsNotAPassOn(t *testing.T) {
	h := devHelp(t)
	for q, want := range map[string]bool{
		"what does send to abe send exactly":                         false,
		"whats send to abe":                                          false,
		"que envia send to abe":                                      false,
		"send to abe: the reader crashes on long pages":              true,
		"tell abe the share sheet is slow":                           true,
		"please tell abe what does the share button do is confusing": true,
		"I want to talk to a real person":                            true,
	} {
		if got := h.Classify(q) == LocalPassOn; got != want {
			t.Errorf("%q: passed on %v, want %v", q, got, want)
		}
	}
	// With no bundle, the built-in lists say the same.
	if (&Help{}).Classify("what does send to abe send exactly") == LocalPassOn {
		t.Error("the built-in lists pass a question about the card on")
	}
}
