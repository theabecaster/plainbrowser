package flowtest_test

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Wire §6 attachment_ready: once, with nothing but the id and no cursor, to
// every device that may download the object at that moment, and to no other.
func TestAttachmentReady(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	ben.first(btok)
	carol, _, ctok := e.signUp("carol")
	carol.first(ctok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	e.friends(ana, ben)
	p := &partsEnv{env: e, conv: e.dmChat(ana, ad, ben).id, ana: ana, atok: atok, btok: btok}
	open := func(tok string) *sse {
		s := e.open(tok, 0, false)
		for { // past the rows that wait
			select {
			case <-s.events:
			case <-time.After(300 * time.Millisecond):
				return s
			}
		}
	}
	streams := map[string]*sse{"sender": open(atok), "recipient": open(btok), "second device": open(b2.token)}
	stranger := open(ctok)
	defer stranger.cancel()
	for _, s := range streams {
		defer s.cancel()
	}
	object := noise(64*kib, 100)
	id := p.sendAll(object, 32*kib)
	for _, s := range streams {
		s.quiet(100 * time.Millisecond) // not before the object is there
	}
	e.run("assemble")
	for who, s := range streams {
		if ev := s.want("attachment_ready"); ev.ID != "" || ev.Data != `{"attachment_id":"`+id+`"}` {
			t.Fatalf("%s: %+v", who, ev)
		}
	}
	e.want(e.call("GET", "/v1/attachments/"+id, btok, nil), 200, "")
	e.want(e.call("GET", "/v1/attachments/"+id, ctok, nil), 404, "not_found")
	e.run("assemble") // once
	stranger.quiet(200 * time.Millisecond)

	// A direct upload and one that fails say nothing.
	bl := newBlob(p.conv, "image", 4*kib, 5)
	direct, url, headers := e.reserve(atok, bl)
	e.want(direct, 200, "")
	if err := e.bucket.Upload(url, headers, bl.body); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+direct.Body["attachment_id"].(string)+"/finalize", atok, nil), 200, "")
	wrong := p.reserveParts(object, "image")
	other := noise(64*kib, 101)
	e.want(p.part(wrong, other, 0, 64*kib), 200, "")
	e.run("assemble")
	if p.state(wrong) != "failed" {
		t.Fatal(p.state(wrong))
	}
	for _, s := range streams {
		s.quiet(200 * time.Millisecond)
	}

	// Across a block nothing goes; the sender's own devices hear it.
	e.exec(`INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)`, ben.account, ana.account, e.clock.Now())
	id = p.sendAll(noise(64*kib, 102), 64*kib)
	e.run("assemble")
	streams["sender"].want("attachment_ready")
	streams["recipient"].quiet(200 * time.Millisecond)
	e.exec(`DELETE FROM blocks`)

	// Whoever left before the end hears nothing and may not download.
	id = p.sendAll(noise(64*kib, 103), 64*kib)
	e.app.Devs.Bucket = &orderHook{Store: e.bucket, before: func() {
		e.exec(`DELETE FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`, p.conv, ben.account)
	}}
	e.run("assemble")
	streams["sender"].want("attachment_ready")
	streams["recipient"].quiet(200 * time.Millisecond)
	e.want(e.call("GET", "/v1/attachments/"+id, btok, nil), 404, "not_found")
}

// afterQuery runs then once, when the first statement that holds part ends.
type afterQuery struct {
	part string
	then func()
	once sync.Once
}

type matched struct{}

func (q *afterQuery) TraceQueryStart(ctx context.Context, _ *pgx.Conn, d pgx.TraceQueryStartData) context.Context {
	return context.WithValue(ctx, matched{}, strings.Contains(d.SQL, q.part))
}

func (q *afterQuery) TraceQueryEnd(ctx context.Context, _ *pgx.Conn, _ pgx.TraceQueryEndData) {
	if hit, _ := ctx.Value(matched{}).(bool); hit {
		q.once.Do(q.then)
	}
}

// Nothing comes between choosing who hears attachment_ready and sending it:
// a block right after the choice comes after the event.
func TestAttachmentReadyBeforeALaterBlock(t *testing.T) {
	e := newPartsEnv(t)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ear, err := pgx.ConnectConfig(ctx, e.app.Pool.Config().ConnConfig.Copy())
	if err != nil {
		t.Fatal(err)
	}
	defer ear.Close(context.Background())
	if _, err := ear.Exec(ctx, `LISTEN ephemeral`); err != nil {
		t.Fatal(err)
	}
	id := e.sendAll(noise(64*kib, 104), 32*kib)
	ben := e.text(`SELECT account_id::text FROM conversation_members WHERE conversation_id = $1 AND account_id <> $2`, e.conv, e.ana.account)
	device := e.text(`SELECT device_id::text FROM device_queues WHERE account_id = $1`, ben)
	cfg := e.app.Pool.Config()
	cfg.ConnConfig.Tracer = &afterQuery{part: "JOIN conversation_members m ON m.conversation_id = a.conversation_id AND m.state <> 'deleted'", then: func() {
		if _, err := e.app.Pool.Exec(ctx, `WITH b AS (INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)) SELECT pg_notify('ephemeral', 'blocked')`,
			ben, e.ana.account, e.clock.Now()); err != nil {
			t.Error(err)
		}
	}}
	traced, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer traced.Close()
	pool := e.app.Devs.Pool
	e.app.Devs.Pool = traced
	err = e.app.Devs.Assemble(ctx)
	e.app.Devs.Pool = pool
	if err != nil {
		t.Fatal(err)
	}
	e.exec(`SELECT pg_notify('ephemeral', 'end')`)
	var order []string
	for {
		n, err := ear.WaitForNotification(ctx)
		if err != nil {
			t.Fatalf("%v after %v", err, order)
		}
		switch n.Payload {
		case device + ` attachment_ready {"attachment_id":"` + id + `"}`:
			order = append(order, "ready")
		case "blocked":
			order = append(order, "blocked")
		case "end":
			if got := strings.Join(order, " "); got != "ready blocked" {
				t.Fatalf("the recipient's device saw %q", got)
			}
			return
		}
	}
}
