package main

// The problems the team knows about (assist/known.go): the owner gives a
// confirmed report group a public-safe title (feedback group confirm
// --title, feedback group title). An open group's title, while one of its
// reports is still open and it was not closed as fixed, goes to the AI as
// <known>; nothing else of the group does (no reporter, no words, no count).

import (
	"context"
	"database/sql"

	"plainbrowser.com/plain-friends/assist"
)

// knownTitles lists the open, confirmed, titled groups' titles, newest first,
// at most assist.MaxKnown. A read error lists none: the answer goes on.
func knownTitles(ctx context.Context, db *sql.DB) []string {
	rows, err := db.QueryContext(ctx, `SELECT g.title FROM report_groups g
		WHERE g.title != '' AND g.fixed_in = 0
		AND EXISTS (SELECT 1 FROM reports r WHERE r.group_id = g.id AND r.state = 'open')
		ORDER BY g.id DESC LIMIT ?`, assist.MaxKnown)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var t string
		if rows.Scan(&t) != nil {
			return nil
		}
		out = append(out, t)
	}
	if rows.Err() != nil {
		return nil
	}
	return out
}
