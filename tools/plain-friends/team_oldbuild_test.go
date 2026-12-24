package main

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// The old-build line: plain text from a build without the anchor is filed for
// the owner and answered once a UTC day with the fixed line, in Spanish only
// when the words surely are; never for a device that sent a team_* body.
func TestOldBuildLine(t *testing.T) {
	fx := newTeamFixture(t)
	lines := func(p *testPerson) (en, es int) {
		t.Helper()
		bodies, _ := fx.fs.opened(t, p)
		for _, b := range bodies {
			switch b["text"] {
			case oldBuildEN:
				en++
			case oldBuildES:
				es++
			}
		}
		return
	}
	p := fx.fs.person()
	for _, text := range []string{"how do i close all tabs", "hello?"} {
		if err := fx.deliver(p, `{"t":"text","text":"`+text+`"}`); err != nil {
			t.Fatal(err)
		}
		fx.team.runOutbox(fx.ctx, fx.f)
	}
	if en, es := lines(p); en != 1 || es != 0 {
		t.Fatalf("one a day: en %d es %d", en, es)
	}
	if n := fx.count(`SELECT count(*) FROM reports WHERE legacy = 1 AND account = ?`, p.id.String()); n != 2 {
		t.Fatalf("filed %d", n)
	}
	fx.clock.add(24 * time.Hour)
	fx.deliver(p, `{"t":"text","text":"¿cómo cierro todas las pestañas?"}`)
	fx.team.runOutbox(fx.ctx, fx.f)
	if en, es := lines(p); en != 1 || es != 1 {
		t.Fatalf("next day in Spanish: en %d es %d", en, es)
	}
	// Mixed or unsure words: English.
	q := fx.fs.person()
	fx.deliver(q, `{"t":"text","text":"Plain no"}`)
	fx.team.runOutbox(fx.ctx, fx.f)
	if en, es := lines(q); en != 1 || es != 0 {
		t.Fatalf("unsure: en %d es %d", en, es)
	}
	// A device with the anchor (it sent a team_* body) never gets it.
	r := fx.fs.person()
	fx.deliver(r, reportBody("6d8a3c2e-6c38-4a8e-9a3b-6f3a2b1c0d9e", "x", "y", false))
	fx.deliver(r, `{"t":"text","text":"how do i close all tabs"}`)
	fx.team.runOutbox(fx.ctx, fx.f)
	if en, es := lines(r); en != 0 || es != 0 {
		t.Fatalf("anchored device got the line: en %d es %d", en, es)
	}
}

func TestPersonLang(t *testing.T) {
	for text, want := range map[string]string{
		"¿dónde están mis favoritos?":           "es",
		"cómo puedo cambiar el buscador":        "es",
		"how do i change the search engine":     "en",
		"hola":                                  "en",
		"no sé":                                 "en",
		"Plain":                                 "en",
		"la app no funciona con mi sitio web":   "es",
		"the app es muy lenta and i want to go": "en",
	} {
		if got := personLang(text); got != want {
			t.Errorf("%q: %s, want %s", text, got, want)
		}
	}
}

// A report from an app in Spanish gets the limits and the "fixed" line in
// Spanish (lead, 2026-12-16); one in English, in English.
func TestReportLinesInSpanish(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	es := func(id string) string {
		return strings.Replace(reportBody(id, "Página en blanco", "Se queda en blanco.", true), `"lang":"en"`, `"lang":"es"`, 1)
	}
	var ids []string
	for range 6 {
		id := proto.NewV4().String()
		ids = append(ids, id)
		if err := fx.deliver(p, es(id)); err != nil {
			t.Fatal(err)
		}
	}
	var body []byte
	fx.team.db.QueryRow(`SELECT body FROM outbox WHERE key = ?`, "notice-"+ids[5]).Scan(&body)
	if !strings.Contains(string(body), linePerPersonES) {
		t.Fatalf("refusal %s", body)
	}
	var num int64
	fx.team.db.QueryRow(`SELECT num FROM reports WHERE id = ?`, ids[0]).Scan(&num)
	if _, fixed, err := fx.team.closeReport(num, 2612161112, "0.1.0"); err != nil || len(fixed) != 1 {
		t.Fatalf("close: %v %v", fixed, err)
	}
	fx.team.db.QueryRow(`SELECT body FROM outbox WHERE key = ?`, fmt.Sprintf("fixed-r%d", num)).Scan(&body)
	if !strings.Contains(string(body), "Ese error ya está arreglado en Plain") {
		t.Fatalf("fixed %s", body)
	}
}
