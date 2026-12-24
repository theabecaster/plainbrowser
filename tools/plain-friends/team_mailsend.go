package main

// Sending mail (team_mail.go has the allocator's shape and the texts).
//
// Every attempt is reserved before it is made: it takes a place in the
// day's share and the row turns "sending". Resend keeps an idempotency key
// 24 hours and never stores a refused request, so:
//   - a refused attempt (a 4xx answer) gives its place back and may be
//     tried again with the same key for 3 days, then "could not be mailed";
//   - an attempt with no clear answer (no answer, a 5xx, a 409 while
//     another try runs, or a crash between the reservation and the answer)
//     may have been sent: it keeps its place, and is tried again only
//     while the key still holds (23 hours), then named in the next digest
//     as "may have been sent", with its text.
// Nothing is dropped and nothing is sent twice by a blind retry.

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// mailError is a send that failed. ambiguous: it may have been sent.
// sent: Resend says the key went with an earlier body.
type mailError struct {
	status    int
	name      string
	ambiguous bool
	sent      bool
}

func (e *mailError) Error() string {
	if e.status == 0 {
		return "resend: no answer"
	}
	return fmt.Sprintf("resend answered %d %s", e.status, e.name)
}

func (t *Team) sentOn(day string) int {
	var n int
	t.db.QueryRow(`SELECT sent FROM mail_days WHERE day = ?`, day).Scan(&n)
	return n
}

// recoverMail runs at start: an attempt cut short by a crash may have gone.
func (t *Team) recoverMail() error {
	_, err := t.db.Exec(`UPDATE mail SET state = 'ready', ambiguous = 1 WHERE state = 'sending'`)
	return err
}

// runMail makes the digest when it is due and sends what the day's share
// allows (the mail worker, team_work.go).
func (t *Team) runMail(ctx context.Context) {
	if t.mail == nil {
		return
	}
	if err := t.expireAmbiguous(); err != nil {
		t.fatal(fmt.Errorf("mail: %w", err))
		return
	}
	if err := t.makeDigest(); err != nil {
		t.fatal(fmt.Errorf("digest: %w", err))
		return
	}
	rows, err := t.db.Query(`SELECT key, kind, subject, body FROM mail WHERE state = 'ready' AND next_at <= ?
		ORDER BY kind = 'digest' DESC, created LIMIT 5`, t.ms())
	if err != nil {
		t.log.Printf("mail: %v", err)
		return
	}
	type due struct{ key, kind, subject, body string }
	var list []due
	for rows.Next() {
		var d due
		if err := rows.Scan(&d.key, &d.kind, &d.subject, &d.body); err == nil {
			list = append(list, d)
		}
	}
	rows.Close()
	for _, d := range list {
		if ctx.Err() != nil {
			return
		}
		res, prevFirst, err := t.reserveMail(d.key, d.kind)
		if err != nil {
			t.fatal(fmt.Errorf("mail: %w", err))
			return
		}
		switch res {
		case reserveFull:
			return // the day's share is used: tomorrow
		case reserveGone:
			continue // withdrawn meanwhile (a deletion)
		}
		if t.gate != nil {
			// The payload, its key, the first attempt's time and the place in
			// the share are in the replica before Resend sees the key, so a
			// restore never sends this mail again under another key or
			// outside the key's life.
			wctx, cancel := context.WithTimeout(ctx, 20*time.Second)
			ok := t.gate.Wait(wctx, time.Now())
			cancel()
			if !ok {
				if err := t.unreserveMail(d.key, prevFirst); err != nil {
					t.fatal(fmt.Errorf("mail: %w", err))
				}
				t.log.Printf("mail %s: waiting for the replica", d.key)
				return
			}
		}
		sctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		err = t.mail.Send(sctx, Mail{Key: d.key, Subject: d.subject, Text: d.body})
		cancel()
		if err := t.mailAnswered(d.key, d.kind, err); err != nil {
			t.fatal(fmt.Errorf("mail: %w", err))
			return
		}
	}
}

// expireAmbiguous stops a mail that may have gone once its key's life is
// over, whether or not the share let it be tried again meanwhile: a try
// after that could send it twice.
func (t *Team) expireAmbiguous() error {
	rows, err := t.db.Query(`SELECT key, kind FROM mail WHERE state = 'ready' AND ambiguous = 1 AND first_try > 0 AND first_try <= ?`,
		t.now().Add(-mailKeyLife).UnixMilli())
	if err != nil {
		return err
	}
	type m struct{ key, kind string }
	var list []m
	for rows.Next() {
		var x m
		if rows.Scan(&x.key, &x.kind) == nil {
			list = append(list, x)
		}
	}
	rows.Close()
	for _, x := range list {
		tx, err := t.db.Begin()
		if err != nil {
			return err
		}
		if err := t.mailGaveUp(tx, x.key, x.kind, "unknown", "no clear answer within the key's life"); err != nil {
			tx.Rollback()
			return err
		}
		if err := tx.Commit(); err != nil {
			return err
		}
	}
	return nil
}

// reserveMail takes one attempt from today's share before the attempt; a
// report keeps one place for today's digest until the digest went.
const (
	reserved = iota
	reserveFull
	reserveGone
)

func (t *Team) reserveMail(key, kind string) (int, int64, error) {
	tx, err := t.db.Begin()
	if err != nil {
		return 0, 0, err
	}
	defer tx.Rollback()
	var prevFirst int64
	if err := tx.QueryRow(`SELECT first_try FROM mail WHERE key = ? AND state = 'ready'`, key).Scan(&prevFirst); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return reserveGone, 0, nil
		}
		return 0, 0, err
	}
	day := t.day()
	var sent int
	tx.QueryRow(`SELECT sent FROM mail_days WHERE day = ?`, day).Scan(&sent)
	reserve := 0
	if kind == "report" {
		var digestSent string
		tx.QueryRow(`SELECT v FROM team_meta WHERE k = 'digest_sent'`).Scan(&digestSent)
		if digestSent != day {
			reserve = 1
		}
	}
	if sent >= t.daily()-reserve {
		return reserveFull, 0, nil
	}
	if _, err := tx.Exec(`INSERT INTO mail_days (day, sent) VALUES (?, 1) ON CONFLICT (day) DO UPDATE SET sent = sent + 1`, day); err != nil {
		return 0, 0, err
	}
	if _, err := tx.Exec(`UPDATE mail SET state = 'sending', tries = tries + 1, res_day = ?,
		first_try = CASE first_try WHEN 0 THEN ? ELSE first_try END WHERE key = ? AND state = 'ready'`, day, t.ms(), key); err != nil {
		return 0, 0, err
	}
	return reserved, prevFirst, tx.Commit()
}

// unreserveMail undoes a reservation that was never used (the replica did
// not take it in time): its place goes back to its own day.
func (t *Team) unreserveMail(key string, prevFirst int64) error {
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`UPDATE mail_days SET sent = max(sent - 1, 0) WHERE day = (SELECT res_day FROM mail WHERE key = ?)`, key); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE mail SET state = 'ready', tries = max(tries - 1, 0), first_try = ?, res_day = '' WHERE key = ? AND state = 'sending'`,
		prevFirst, key); err != nil {
		return err
	}
	return tx.Commit()
}

// mailAnswered records an attempt's end.
func (t *Team) mailAnswered(key, kind string, sendErr error) error {
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	now := t.ms()
	var me *mailError
	if sendErr != nil && !errors.As(sendErr, &me) {
		me = &mailError{ambiguous: true}
	}
	if sendErr == nil || me.sent {
		if _, err := tx.Exec(`UPDATE mail SET state = 'sent', sent_at = ?, note = '' WHERE key = ?`, now, key); err != nil {
			return err
		}
		if kind == "digest" {
			if _, err := tx.Exec(`UPDATE mail SET state = 'sent', sent_at = ? WHERE state = 'digested' AND note = ?`, now, key); err != nil {
				return err
			}
			if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES ('digest_sent', ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, t.day()); err != nil {
				return err
			}
		}
		t.log.Printf("mailed %s", key)
		return tx.Commit()
	}
	t.log.Printf("mail %s: %v", key, me)
	if !me.ambiguous {
		// The refund goes back to the day the place was taken from.
		if _, err := tx.Exec(`UPDATE mail_days SET sent = max(sent - 1, 0) WHERE day = (SELECT res_day FROM mail WHERE key = ?)`, key); err != nil {
			return err
		}
	} else if _, err := tx.Exec(`UPDATE mail SET ambiguous = 1 WHERE key = ?`, key); err != nil {
		return err
	}
	var first int64
	var tries, ambiguous int
	if err := tx.QueryRow(`SELECT first_try, tries, ambiguous FROM mail WHERE key = ?`, key).Scan(&first, &tries, &ambiguous); err != nil {
		return err
	}
	age := time.Duration(now-first) * time.Millisecond
	wait := min(time.Minute*time.Duration(1<<min(tries, 9)), 6*time.Hour)
	switch {
	case ambiguous == 1 && age+wait >= mailKeyLife:
		// The next try would fall outside the key's life: stop here.
		if err := t.mailGaveUp(tx, key, kind, "unknown", me.Error()); err != nil {
			return err
		}
	case ambiguous == 0 && age >= mailRetryFor:
		if err := t.mailGaveUp(tx, key, kind, "failed", me.Error()); err != nil {
			return err
		}
	default:
		if _, err := tx.Exec(`UPDATE mail SET state = 'ready', next_at = ?, note = ? WHERE key = ?`,
			now+wait.Milliseconds(), clip(me.Error(), 200), key); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// mailGaveUp ends a mail's attempts as failed (never sent) or unknown (may
// have been sent); a report is then named, with its text, in the next
// digest. A digest's own copy is emptied; its reports take its state.
func (t *Team) mailGaveUp(tx *sql.Tx, key, kind, state, cause string) error {
	if kind != "digest" {
		_, err := tx.Exec(`UPDATE mail SET state = ?, listed = 0, note = ? WHERE key = ?`, state, clip(cause, 200), key)
		return err
	}
	if _, err := tx.Exec(`UPDATE mail SET state = ?, listed = 1, body = '', note = ? WHERE key = ?`, state, clip(cause, 200), key); err != nil {
		return err
	}
	members := `SELECT mail_key FROM digest_members WHERE digest_key = ?`
	if state == "failed" {
		// Never sent: its reports wait for the next digest as they were.
		if _, err := tx.Exec(`UPDATE mail SET state = 'queued', note = '' WHERE state = 'digested' AND key IN (`+members+`)`, key); err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE mail SET listed = 0 WHERE state IN ('failed', 'unknown') AND key IN (`+members+`)`, key); err != nil {
			return err
		}
	} else if _, err := tx.Exec(`UPDATE mail SET state = 'unknown', listed = 0 WHERE key IN (`+members+`)`, key); err != nil {
		return err
	}
	_, err := tx.Exec(`DELETE FROM digest_members WHERE digest_key = ?`, key)
	return err
}

// makeDigest writes today's digest once it is 14:00 UTC, if there is
// anything to say: the reports waiting, what could not be mailed or may
// have been, and on Mondays the week's groups and the reports whose emails
// passed 90 days. The mails a digest holds are kept (digest_members), so a
// deletion can take a person's words out of a digest not yet sent.
func (t *Team) makeDigest() error {
	now := t.now().UTC()
	day := now.Format("2006-01-02")
	if now.Hour() < digestHourUTC || t.meta("digest_day") == day {
		return nil
	}
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	// A new key for every digest made: one made again after a deletion has
	// other bytes, and must not reuse the key.
	key := "plain-team-digest-" + day + "-" + proto.NewV4().String()[:8]
	type member struct{ key, account, subject, body string }
	read := func(where string) ([]member, error) {
		q, err := tx.Query(`SELECT key, account, subject, body FROM mail WHERE kind = 'report' AND ` + where + ` ORDER BY created`)
		if err != nil {
			return nil, err
		}
		defer q.Close()
		var out []member
		for q.Next() {
			var m member
			if err := q.Scan(&m.key, &m.account, &m.subject, &m.body); err != nil {
				return nil, err
			}
			out = append(out, m)
		}
		return out, q.Err()
	}
	queued, err := read(`state = 'queued'`)
	if err != nil {
		return err
	}
	failed, err := read(`state = 'failed' AND listed = 0`)
	if err != nil {
		return err
	}
	unknown, err := read(`state = 'unknown' AND listed = 0`)
	if err != nil {
		return err
	}
	var b strings.Builder
	for _, m := range queued {
		fmt.Fprintf(&b, "%s\n\n----\n\n", m.body)
	}
	if len(failed) > 0 {
		b.WriteString("Could not be mailed (tried for 3 days):\n\n")
		for _, m := range failed {
			fmt.Fprintf(&b, "%s\n%s\n----\n\n", m.subject, m.body)
		}
	}
	if len(unknown) > 0 {
		b.WriteString("May have been sent already (the mail service did not answer in time):\n\n")
		for _, m := range unknown {
			fmt.Fprintf(&b, "%s\n%s\n----\n\n", m.subject, m.body)
		}
	}
	monday := now.Weekday() == time.Monday
	if monday {
		roll, err := t.rollUp(tx, now)
		if err != nil {
			return err
		}
		b.WriteString(roll)
	}
	listed := append(failed, unknown...)
	if len(queued) == 0 && len(listed) == 0 && !monday {
		if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES ('digest_day', ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, day); err != nil {
			return err
		}
		return tx.Commit()
	}
	subject := fmt.Sprintf("Plain bugs: %d waiting, %s", len(queued), day)
	if len(queued) == 0 && len(listed) == 0 {
		subject = "Plain bugs: the week, " + day
	}
	if _, err := tx.Exec(`INSERT INTO mail (key, kind, subject, body, state, created) VALUES (?, 'digest', ?, ?, 'ready', ?)`,
		key, subject, b.String(), t.ms()); err != nil {
		return err
	}
	for _, m := range queued {
		if _, err := tx.Exec(`UPDATE mail SET state = 'digested', note = ? WHERE key = ?`, key, m.key); err != nil {
			return err
		}
	}
	for _, m := range listed {
		if _, err := tx.Exec(`UPDATE mail SET listed = 1, note = ? WHERE key = ?`, "listed in "+key, m.key); err != nil {
			return err
		}
	}
	for _, m := range append(queued, listed...) {
		if _, err := tx.Exec(`INSERT INTO digest_members (digest_key, mail_key, account) VALUES (?, ?, ?)`, key, m.key, m.account); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES ('digest_day', ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, day); err != nil {
		return err
	}
	return tx.Commit()
}

// dropFromDigests takes an account's words out of every digest that holds
// them (the purge): a digest not yet sent is withdrawn, its other reports
// go back to wait, and today's digest is made again under a new key; a
// sent digest's copy here is emptied.
func (t *Team) dropFromDigests(tx *sql.Tx, account string) error {
	rows, err := tx.Query(`SELECT DISTINCT d.digest_key, coalesce(m.state, '') FROM digest_members d
		LEFT JOIN mail m ON m.key = d.digest_key WHERE d.account = ?`, account)
	if err != nil {
		return err
	}
	type dg struct{ key, state string }
	var list []dg
	for rows.Next() {
		var d dg
		if err := rows.Scan(&d.key, &d.state); err != nil {
			rows.Close()
			return err
		}
		list = append(list, d)
	}
	rows.Close()
	members := `SELECT mail_key FROM digest_members WHERE digest_key = ?`
	for _, d := range list {
		if d.state == "sent" {
			if _, err := tx.Exec(`UPDATE mail SET body = '' WHERE key = ?`, d.key); err != nil {
				return err
			}
			continue
		}
		// A digest that was tried may have gone: its other reports are not
		// sent again as new; the next digest lists them as "may have been sent".
		var tries, ambiguous int
		tx.QueryRow(`SELECT tries, ambiguous FROM mail WHERE key = ?`, d.key).Scan(&tries, &ambiguous)
		back := `UPDATE mail SET state = 'queued', note = '' WHERE state = 'digested' AND key IN (` + members + `)`
		if tries > 0 || ambiguous == 1 || d.state == "sending" || d.state == "unknown" {
			back = `UPDATE mail SET state = 'unknown', listed = 0, note = '' WHERE state = 'digested' AND key IN (` + members + `)`
		}
		for _, q := range []string{
			back,
			`UPDATE mail SET listed = 0 WHERE state IN ('failed', 'unknown') AND key IN (` + members + `)`,
			`DELETE FROM mail WHERE key = ?`,
			`DELETE FROM digest_members WHERE digest_key = ?`,
		} {
			if _, err := tx.Exec(q, d.key); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(`DELETE FROM team_meta WHERE k = 'digest_day'`); err != nil {
			return err
		}
	}
	_, err = tx.Exec(`DELETE FROM digest_members WHERE account = ?`, account)
	return err
}
