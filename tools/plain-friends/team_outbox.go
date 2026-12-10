package main

// The outbox (§7.1 step 3, §8.3): every message Plain Team sends is a row
// with a fixed dedup key and client id, written before the first try. The
// sealed bundle is saved before it is posted, so a retry after a crash
// posts the same bytes and the server answers `duplicate`; a bundle the
// server refused (it then wrote nothing) is sealed again under the same
// client id. An `id_reused` answer means an earlier try landed.
//
// Lane 0 (answers, Abe's replies, "fixed" lines) always goes before lane 1
// (welcomes), and at most 20 welcomes go a minute (§7.2).

import (
	"time"

	"plainbrowser.com/plain-friends/proto"
)

const (
	laneNow   = 0
	laneGreet = 1
)

// outboxRow is one message to send.
type outboxRow struct {
	Key      string
	ClientID proto.ID
	Account  proto.ID
	Device   proto.ID // set: only this device (team_a)
	Kind     string   // welcome, answer, reply, fixed, notice, chat (team_chats.go), notice2
	Lane     int
	Body     []byte
	Bundle   []byte
	Expires  int64 // unix ms, 0: none
	Tries    int
	Created  int64
	Wall     int64 // the real clock when written (the replica gate)
}

// enqueue writes a row; a row with the same key is kept as it is.
func (t *Team) enqueue(r outboxRow) error {
	if r.ClientID.IsZero() {
		r.ClientID = proto.NewV7(t.now())
	}
	dev := ""
	if !r.Device.IsZero() {
		dev = r.Device.String()
	}
	_, err := t.db.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
		r.Key, r.ClientID.String(), r.Account.String(), dev, r.Kind, r.Lane, r.Body, t.ms(), r.Expires, time.Now().UnixMilli())
	return err
}

func (t *Team) hasOutbox(key string) bool {
	var n int
	t.db.QueryRow(`SELECT count(*) FROM outbox WHERE key = ?`, key).Scan(&n)
	return n > 0
}

func (t *Team) loadOutbox(where string, args ...any) ([]outboxRow, error) {
	rows, err := t.db.Query(`SELECT key, client_id, account, device, kind, lane, body, bundle, expires, tries, created, wall FROM outbox `+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []outboxRow
	for rows.Next() {
		var r outboxRow
		var client, account, dev string
		var bundle []byte
		if err := rows.Scan(&r.Key, &client, &account, &dev, &r.Kind, &r.Lane, &r.Body, &bundle, &r.Expires, &r.Tries, &r.Created, &r.Wall); err != nil {
			return nil, err
		}
		r.ClientID, _ = proto.ParseID(client)
		r.Account, _ = proto.ParseID(account)
		if dev != "" {
			r.Device, _ = proto.ParseID(dev)
		}
		r.Bundle = bundle
		out = append(out, r)
	}
	return out, rows.Err()
}
