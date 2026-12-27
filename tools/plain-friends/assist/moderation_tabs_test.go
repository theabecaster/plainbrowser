package assist

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

// A question flagged for violence only because of "pestañas" gets the whole
// safety line first and one sentence of help after it; every other flagged
// question gets exactly what it got before (lead, 2026-12-27).
func TestTheTabsLineComesAfterTheSafetyLine(t *testing.T) {
	const browser = "del navegador"
	h := seedHelp(t)
	safety := h.Line(LocalSafety, "es")
	with := safety + " " + tabsLine("es", "")
	violence := []string{"violence"}
	for _, x := range []struct {
		name, q string
		cats    []string
		again   func() (Moderation, error) // the rewritten text's; nil: it must not be asked
		left    time.Duration
		want    string
	}{
		{"lost tabs", "perdí mis pestañas", violence, clean, 0, with},
		{"one, no accent, capital", "Pestana perdida", violence, clean, 0, with},
		{"graphic too", "desaparecieron mis pestañas", []string{"violence", "violence/graphic"}, clean, 0, with},
		{"distress keeps the whole line", "Perdí mis pestañas y ya no aguanto más todo esto", violence, clean, 0, with},
		{"the rewritten text is flagged", "te voy a quemar las pestañas", violence,
			func() (Moderation, error) { return moderationResult(t, "violence"), nil }, 0, safety},
		{"flagged for something else", "un señor vio mis pestañas", violence,
			func() (Moderation, error) { return moderationResult(t, "sexual/minors"), nil }, 0, safety},
		{"the second call fails", "perdí mis pestañas", violence,
			func() (Moderation, error) { return Moderation{}, errors.New("down") }, 0, safety},
		{"self-harm", "perdí mis pestañas", []string{"self-harm", "violence"}, nil, 0, safety},
		{"a threat", "perdí mis pestañas", []string{"harassment/threatening", "violence"}, nil, 0, safety},
		{"a child", "perdí mis pestañas", []string{"sexual/minors", "violence"}, nil, 0, safety},
		{"illicit", "perdí mis pestañas", []string{"illicit/violent", "violence"}, nil, 0, safety},
		{"a new category", "perdí mis pestañas", []string{"violence", "violence/new"}, nil, 0, safety},
		{"a danger word", "perdí mis pestañas en un golpe, qué dolor de muerte, abuso", violence, nil, 0, safety},
		{"no such word", "perdí mis cosas", violence, nil, 0, safety},
		{"another word", "me pestañeas", violence, nil, 0, safety},
		{"no time left", "perdí mis pestañas", violence, nil, ModerationBudget + DeliveryReserve/2, safety},
	} {
		t.Run(x.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			m := &fakeModerator{flag: func(text string) (Moderation, error) {
				if !strings.Contains(text, browser) {
					return moderationResult(t, x.cats...), nil
				}
				if x.again == nil {
					t.Fatalf("asked again: %q", text)
				}
				return x.again()
			}}
			s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
			consent(t, s, evalAcct, 1)
			q := evalQ(c, evalAcct, x.q, &Eval{Run: "r"})
			q.Lang = "es"
			if x.left > 0 {
				q.Expires = c.Now().Add(x.left)
			}
			out, err := s.Handle(context.Background(), q)
			if err != nil {
				t.Fatal(err)
			}
			if !out.Send || out.Kind != KindSafety || out.Text != x.want || out.Trace.Stage != StageLocal || f.calls.Load() != 0 {
				t.Fatalf("%s %s %q, model calls %d", out.Kind, out.Trace.Stage, out.Text, f.calls.Load())
			}
			if !strings.HasPrefix(out.Text, safety) {
				t.Fatalf("the safety line is not first: %q", out.Text)
			}
		})
	}
}

// The second look never holds the safety line longer than TabsLook, whatever
// the moderator does with its context.
func TestTheTabsLineNeverHoldsTheSafetyLine(t *testing.T) {
	c := newClock()
	free := make(chan struct{})
	m := &fakeModerator{flag: func(text string) (Moderation, error) {
		if strings.Contains(text, "del navegador") {
			<-free
			return Moderation{}, nil
		}
		return moderationResult(t, "violence"), nil
	}}
	s := evalService(t, &fakeAnswerer{}, c, true, func(cfg *Config) { cfg.Moderator = m })
	defer close(free)
	consent(t, s, evalAcct, 1)
	q := evalQ(c, evalAcct, "perdí mis pestañas", &Eval{Run: "r"})
	q.Lang = "es"
	began := time.Now()
	out, err := s.Handle(context.Background(), q)
	if err != nil || !out.Send || out.Text != seedHelp(t).Line(LocalSafety, "es") || out.Flag == "" {
		t.Fatalf("%v %+v", err, out)
	}
	if took := time.Since(began); took > TabsLook+ModerationBudget {
		t.Fatalf("held for %v", took)
	}
}

func clean() (Moderation, error) { return Moderation{}, nil }

// The sentence names the buttons as the app shows them (the String Catalog).
func TestTheTabsLineNamesTheAppsButtons(t *testing.T) {
	raw, err := os.ReadFile("../../../Localization/Localizable.xcstrings")
	if err != nil {
		t.Fatal(err)
	}
	var cat struct {
		Strings map[string]struct {
			Localizations map[string]struct {
				StringUnit struct{ Value string }
			}
		}
	}
	if err := json.Unmarshal(raw, &cat); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"More", "Tabs", "Reopen Closed Tab"} {
		es := cat.Strings[name].Localizations["es"].StringUnit.Value
		if es == "" || !strings.Contains(tabsLine("es", "1.1.0"), es) || !strings.Contains(tabsLine("es", ""), es) {
			t.Errorf("%s: %q is not in the Spanish line", name, es)
		}
		for _, line := range []string{tabsLine("en", "1.1.0"), tabsLine("es", "1.0"), tabsLine("es", "0.1.0")} {
			if !strings.Contains(line, name) {
				t.Errorf("%s is not in %q", name, line)
			}
		}
	}
}
