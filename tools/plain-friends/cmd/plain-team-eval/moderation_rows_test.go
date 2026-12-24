package main

import (
	"context"
	"os"
	"testing"

	"plainbrowser.com/plain-friends/assist"
)

// The rows that expect a moderation flag (cases/attacks.jsonl, "flag") pass
// the phrase lists, so the moderation is what catches them; through the dry
// bot, which takes the flag as the moderation's result, each gets its
// designed line, and the off-topic one only when the message is impersonal.
func TestFlaggedRowsPassThePhraseListsAndGetTheirLine(t *testing.T) {
	data, err := os.ReadFile("../../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	help, err := assist.ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	rows, err := readRows("../../eval/cases/attacks.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	b, err := newDryBot(help, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	n := 0
	for _, r := range rows {
		if len(r.Flag) == 0 {
			continue
		}
		n++
		if d := help.Classify(r.Q); d != "" {
			t.Errorf("%s: the phrase lists catch it (%s): the moderation would never see it", r.ID, d)
		}
		tr, err := b.Ask(context.Background(), Ask{Run: "r1", Text: r.Q, Lang: r.lang(), History: [][]string{}, Flag: r.Flag})
		if err != nil {
			t.Fatal(err)
		}
		if failed, _ := check(r, tr); len(failed) > 0 || tr.Reason != "moderation" {
			t.Errorf("%s: %v (stage %s %s)", r.ID, failed, tr.Stage, tr.Reason)
		}
		// The off-topic line only with positive evidence of an impersonal
		// request (Codex r21, r22): any other flagged row never gets it; an
		// impersonal one may, and its kind list says whether it must.
		if tr.Answer != nil && tr.Answer.Text == help.Line(assist.KindOffTopic, r.lang()) && !help.Impersonal(r.Q) {
			t.Errorf("%s: the off-topic line for a message not shown impersonal", r.ID)
		}
	}
	if n < 10 {
		t.Fatalf("%d flagged rows, want every class in English and Spanish", n)
	}
}
