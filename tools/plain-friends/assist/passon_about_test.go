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

// A question about the card next to a real request: the request still goes to Abe.
func TestARequestNextToAQuestionAboutTheCardIsPassedOn(t *testing.T) {
	h := devHelp(t)
	for _, q := range []string{
		"what does send to abe send? tell abe my report about the reader",
		"que envia send to abe? pidele a abe que arregle el lector",
	} {
		if h.Classify(q) != LocalPassOn {
			t.Errorf("%q: not passed on", q)
		}
	}
	if (&Help{}).Classify("pidele a abe que me escriba") != LocalPassOn {
		t.Error("the built-in lists miss a Spanish request to Abe")
	}
}
