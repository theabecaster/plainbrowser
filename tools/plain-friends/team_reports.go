package main

// The Feedback queue (§9): reports and plain text to Abe, their limits,
// suggested and confirmed groups, Abe's replies and "fixed" lines,
// retention and deletion.

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/runes"
	"golang.org/x/text/transform"
	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// legacySubject is the subject of a plain message from an older build.
const legacySubject = "question for you"

// Report is one entry of the Feedback queue.
type Report struct {
	Num         int64    `json:"num"`
	ID          string   `json:"id"`
	Account     proto.ID `json:"account"`
	Device      proto.ID `json:"-"`
	Conv        proto.ID `json:"-"`
	Legacy      bool     `json:"legacy"`
	Subject     string   `json:"subject"`
	Words       string   `json:"words"`
	Version     string   `json:"version"`
	Build       int64    `json:"build"`
	IOS         string   `json:"ios"`
	DeviceClass string   `json:"device"`
	Lang        string   `json:"lang"`
	Contact     bool     `json:"contact"`
	Created     int64    `json:"created_ms"`
	State       string   `json:"state"`
	ClosedAt    int64    `json:"closed_ms,omitempty"`
	FixedIn     int64    `json:"fixed_in,omitempty"`
	Group       int64    `json:"group,omitempty"`
}

// file takes a report or legacy text into the queue (§9.6): a repeat id is
// dropped; past 5 today from this person, 100 today in all, or 1,000 open,
// it is refused with a fixed line and never mailed.
func (t *Team) file(ctx context.Context, f *Friend, r Report) error {
	day := t.day()
	tx, err := t.db.Begin()
	if err != nil {
		return t.fail(f, "report", err)
	}
	defer tx.Rollback()
	var seen int
	if err := tx.QueryRow(`SELECT (SELECT count(*) FROM reports WHERE id = ?) + (SELECT count(*) FROM report_ids WHERE id = ?)`,
		r.ID, r.ID).Scan(&seen); err != nil {
		return t.fail(f, "report", err)
	}
	if seen > 0 {
		return nil // a repeat of the same id
	}
	// The flag log (team_flags.go): Send to Abe soon after an AI answer flags it.
	if err := t.flagAbe(tx, r.Account.String()); err != nil {
		return t.fail(f, "report", err)
	}
	var mine, today, open int
	if err := tx.QueryRow(`SELECT
		(SELECT count(*) FROM reports WHERE account = ? AND day = ?),
		(SELECT count(*) FROM reports WHERE day = ?),
		(SELECT count(*) FROM reports WHERE state = 'open')`, r.Account.String(), day, day).Scan(&mine, &today, &open); err != nil {
		return t.fail(f, "report", err)
	}
	refusal := ""
	switch {
	case mine >= reportsPerPerson:
		refusal = inLang(r.Lang, linePerPerson, linePerPersonES)
	case today >= reportsPerDay, open >= reportsOpenMax:
		refusal = inLang(r.Lang, lineTotal, lineTotalES)
	}
	if refusal != "" {
		if _, err := tx.Exec(`INSERT INTO report_ids (id, account, at) VALUES (?, ?, ?)`, r.ID, r.Account.String(), t.ms()); err != nil {
			return t.fail(f, "report", err)
		}
		body := mustJSON(map[string]any{"t": "text", "text": refusal,
			"team": map[string]any{"v": 1, "by": "assistant", "kind": "notice", "in_reply_to": r.ID}})
		if _, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
			VALUES (?, ?, ?, '', 'notice', ?, ?, 'pending', ?, 0, ?) ON CONFLICT (key) DO NOTHING`,
			"notice-"+r.ID, proto.NewV7(t.now()).String(), r.Account.String(), laneNow, body, t.ms(), time.Now().UnixMilli()); err != nil {
			return t.fail(f, "report", err)
		}
		if err := tx.Commit(); err != nil {
			return t.fail(f, "report", err)
		}
		f.logf("report %s refused: %s", r.ID, refusal)
		return nil
	}
	res, err := tx.Exec(`INSERT INTO reports (id, account, device, conv, legacy, subject, words, version, build, ios, device_class, lang,
		contact, created, day, state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'open')`,
		r.ID, r.Account.String(), r.Device.String(), r.Conv.String(), b2i(r.Legacy), r.Subject, r.Words, r.Version, r.Build, r.IOS,
		r.DeviceClass, r.Lang, b2i(r.Contact), t.ms(), day)
	if err != nil {
		return t.fail(f, "report", err)
	}
	num, _ := res.LastInsertId()
	r.Num = num
	if err := t.queueReportMail(tx, r); err != nil {
		return t.fail(f, "report", err)
	}
	if err := tx.Commit(); err != nil {
		return t.fail(f, "report", err)
	}
	f.logf("report %d filed", num)
	return nil
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

const reportCols = `num, id, account, device, conv, legacy, subject, words, version, build, ios, device_class, lang, contact,
	created, state, closed_at, fixed_in, group_id`

func scanReport(sc interface{ Scan(...any) error }) (Report, error) {
	var r Report
	var account, dev, conv string
	var legacy, contact int
	err := sc.Scan(&r.Num, &r.ID, &account, &dev, &conv, &legacy, &r.Subject, &r.Words, &r.Version, &r.Build, &r.IOS,
		&r.DeviceClass, &r.Lang, &contact, &r.Created, &r.State, &r.ClosedAt, &r.FixedIn, &r.Group)
	r.Account, _ = proto.ParseID(account)
	r.Device, _ = proto.ParseID(dev)
	r.Conv, _ = proto.ParseID(conv)
	r.Legacy, r.Contact = legacy == 1, contact == 1
	return r, err
}

func (t *Team) reports(where string, args ...any) ([]Report, error) {
	rows, err := t.db.Query(`SELECT `+reportCols+` FROM reports `+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Report
	for rows.Next() {
		r, err := scanReport(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func (t *Team) report(num int64) (Report, error) {
	r, err := scanReport(t.db.QueryRow(`SELECT `+reportCols+` FROM reports WHERE num = ?`, num))
	if errors.Is(err, sql.ErrNoRows) {
		return r, fmt.Errorf("no report %d", num)
	}
	return r, err
}

// ---- Suggested groups (§9.3) ----

var stopWords = map[string]bool{}

func init() {
	for _, w := range strings.Fields(`a an the and or but of to in on at for with from by is are was were be been it its this that
		these those i me my we our you your he she they them it's i'm can't cannot doesn't don't won't not no when after before
		while if then so as up down out into over all any some every just very too also again there here what which who how why
		el la los las un una y o de del en con por para que es no se mi mis lo le`) {
		stopWords[w] = true
	}
}

// fold lowercases and strips accents.
func fold(s string) string {
	t := transform.Chain(norm.NFD, runes.Remove(runes.In(unicode.Mn)), norm.NFC)
	out, _, err := transform.String(t, strings.ToLower(s))
	if err != nil {
		return strings.ToLower(s)
	}
	return out
}

// subjectWords is a subject's words for grouping: folded, stop words out,
// a trailing "s" trimmed on words over 3 letters.
func subjectWords(s string) map[string]bool {
	out := map[string]bool{}
	for _, w := range strings.FieldsFunc(fold(s), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '\'' }) {
		w = strings.Trim(w, "'")
		if w == "" || stopWords[w] {
			continue
		}
		if len([]rune(w)) > 3 && strings.HasSuffix(w, "s") {
			w = strings.TrimSuffix(w, "s")
		}
		out[w] = true
	}
	return out
}

// similar: the two subjects share at least 60 % of the longer one's words.
func similar(a, b map[string]bool) bool {
	if len(a) == 0 || len(b) == 0 {
		return false
	}
	shared := 0
	for w := range a {
		if b[w] {
			shared++
		}
	}
	return float64(shared) >= 0.6*float64(max(len(a), len(b)))
}

// suggestGroups links open reports not in a confirmed group whose
// subjects are similar and were filed within 14 days of each other; each
// suggestion has at least two reports, by number. Only the operator
// confirms one.
func suggestGroups(rs []Report) [][]int64 {
	var open []Report
	for _, r := range rs {
		if r.State == "open" && r.Group == 0 {
			open = append(open, r)
		}
	}
	sort.Slice(open, func(i, j int) bool { return open[i].Num < open[j].Num })
	words := make([]map[string]bool, len(open))
	for i, r := range open {
		words[i] = subjectWords(r.Subject)
	}
	parent := make([]int, len(open))
	for i := range parent {
		parent[i] = i
	}
	var find func(int) int
	find = func(i int) int {
		for parent[i] != i {
			parent[i] = parent[parent[i]]
			i = parent[i]
		}
		return i
	}
	const window = 14 * 24 * time.Hour
	for i := range open {
		for j := i + 1; j < len(open); j++ {
			d := open[j].Created - open[i].Created
			if d < 0 {
				d = -d
			}
			if d <= window.Milliseconds() && similar(words[i], words[j]) {
				parent[find(j)] = find(i)
			}
		}
	}
	byRoot := map[int][]int64{}
	var roots []int
	for i := range open {
		r := find(i)
		if _, ok := byRoot[r]; !ok {
			roots = append(roots, r)
		}
		byRoot[r] = append(byRoot[r], open[i].Num)
	}
	var out [][]int64
	for _, r := range roots {
		if len(byRoot[r]) > 1 {
			out = append(out, byRoot[r])
		}
	}
	return out
}

// confirmGroup puts open reports in one confirmed group (the operator's
// "group confirm"), with an optional public-safe title (groupTitle). A report
// already in a group moves.
func (t *Team) confirmGroup(nums []int64, title string) (int64, error) {
	if len(nums) < 2 {
		return 0, errors.New("a group needs at least two reports")
	}
	title, err := groupTitle(title)
	if err != nil {
		return 0, err
	}
	tx, err := t.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`INSERT INTO report_groups (created, title) VALUES (?, ?)`, t.ms(), title)
	if err != nil {
		return 0, err
	}
	id, _ := res.LastInsertId()
	for _, n := range nums {
		res, err := tx.Exec(`UPDATE reports SET group_id = ? WHERE num = ? AND state = 'open'`, id, n)
		if err != nil {
			return 0, err
		}
		if k, _ := res.RowsAffected(); k != 1 {
			return 0, fmt.Errorf("report %d is not open", n)
		}
	}
	return id, tx.Commit()
}

// groupTitle checks a group's title: the owner's public-safe words for the
// problem, one line, at most assist.MaxKnownChars, told to people as a
// problem the team knows about while the group is open (team_known.go). ""
// is no title.
func groupTitle(title string) (string, error) {
	if !utf8.ValidString(title) {
		return "", errors.New("the title is not valid UTF-8")
	}
	title = proto.Clean(title)
	if strings.TrimSpace(title) == "" {
		return "", nil
	}
	t := assist.KnownTitle(title)
	if t == "" {
		return "", fmt.Errorf("the title must be one line of at most %d characters, with no address, link, handle or long number", assist.MaxKnownChars)
	}
	return t, nil
}

// setGroupTitle gives confirmed group id its title ("" takes it away).
func (t *Team) setGroupTitle(id int64, title string) error {
	title, err := groupTitle(title)
	if err != nil {
		return err
	}
	res, err := t.db.Exec(`UPDATE report_groups SET title = ? WHERE id = ?`, title, id)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return fmt.Errorf("no group %d", id)
	}
	return nil
}

// reportGroup is one confirmed group as the operator lists it.
type reportGroup struct {
	ID      int64  `json:"id"`
	Title   string `json:"title"`
	Open    int    `json:"open"`     // its reports still open
	FixedIn int64  `json:"fixed_in"` // the build it was fixed in, 0 for none
	Known   bool   `json:"known"`    // its title is told as a known problem (team_known.go)
}

// groups lists the confirmed groups, newest first.
func (t *Team) groups() ([]reportGroup, error) {
	rows, err := t.db.Query(`SELECT g.id, g.title, g.fixed_in,
		(SELECT COUNT(*) FROM reports r WHERE r.group_id = g.id AND r.state = 'open')
		FROM report_groups g ORDER BY g.id DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []reportGroup{}
	for rows.Next() {
		var g reportGroup
		if err := rows.Scan(&g.ID, &g.Title, &g.FixedIn, &g.Open); err != nil {
			return nil, err
		}
		g.Known = g.Title != "" && g.FixedIn == 0 && g.Open > 0
		out = append(out, g)
	}
	return out, rows.Err()
}

// ---- Abe's replies and "fixed" lines (§9.4) ----

// reply queues Abe's words to the person who filed report num, as
// `by: owner`, kind reply, with an optional place.
func (t *Team) reply(num int64, text, place string) (key string, err error) {
	if !utf8.ValidString(text) {
		return "", errors.New("the reply is not valid UTF-8")
	}
	r, err := t.report(num)
	if err != nil {
		return "", err
	}
	text = strings.TrimSpace(proto.Clean(norm.NFC.String(text)))
	if scalars(text) < 1 || scalars(text) > 4000 {
		return "", errors.New("the reply must be 1 to 4,000 characters")
	}
	if place != "" && !t.knownPlace(place) {
		return "", fmt.Errorf("%q is not a place in the help catalog", place)
	}
	tx, err := t.db.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`INSERT INTO replies (report_num, account, kind, text, place, outbox_key, created) VALUES (?, ?, 'reply', ?, ?, '', ?)`,
		num, r.Account.String(), text, place, t.ms())
	if err != nil {
		return "", err
	}
	id, _ := res.LastInsertId()
	key = fmt.Sprintf("reply-%d", id)
	team := map[string]any{"v": 1, "by": "owner", "kind": "reply", "in_reply_to": r.ID}
	if place != "" {
		team["place"] = place
	}
	body := mustJSON(map[string]any{"t": "text", "text": text, "team": team})
	if _, err := tx.Exec(`UPDATE replies SET outbox_key = ? WHERE id = ?`, key, id); err != nil {
		return "", err
	}
	if _, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, '', 'reply', ?, ?, 'pending', ?, 0, ?)`, key, proto.NewV7(t.now()).String(), r.Account.String(), laneNow, body,
		t.ms(), time.Now().UnixMilli()); err != nil {
		return "", err
	}
	return key, tx.Commit()
}

// validPlace is a catalog id's shape (the app checks the catalog itself).
func validPlace(p string) bool {
	if len(p) > 64 {
		return false
	}
	for _, part := range strings.Split(p, ".") {
		if part == "" || !(part[0] >= 'a' && part[0] <= 'z') {
			return false
		}
		for _, c := range part {
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
				return false
			}
		}
	}
	return true
}

// versionOf is the "<version>" a "fixed" line names for a build.
func versionOf(build int64, version string) string {
	if version != "" {
		return version
	}
	return fmt.Sprint(build)
}

// closeReport closes report num. With fixedIn, it closes the report's
// confirmed group too, and queues one "fixed" line for each person in it
// who agreed to be contacted (contact: true), once per person.
func (t *Team) closeReport(num, fixedIn int64, version string) (closed []int64, fixed []string, err error) {
	r, err := t.report(num)
	if err != nil {
		return nil, nil, err
	}
	tx, err := t.db.Begin()
	if err != nil {
		return nil, nil, err
	}
	defer tx.Rollback()
	var members []Report
	if r.Group != 0 {
		rows, err := tx.Query(`SELECT `+reportCols+` FROM reports WHERE group_id = ? ORDER BY num`, r.Group)
		if err != nil {
			return nil, nil, err
		}
		for rows.Next() {
			m, err := scanReport(rows)
			if err != nil {
				rows.Close()
				return nil, nil, err
			}
			members = append(members, m)
		}
		rows.Close()
	} else {
		members = []Report{r}
	}
	if fixedIn == 0 {
		members = []Report{r} // closing without a fix closes only this one
	}
	for _, m := range members {
		if _, err := tx.Exec(`UPDATE reports SET state = 'closed', closed_at = CASE WHEN state = 'open' THEN ? ELSE closed_at END,
			fixed_in = ? WHERE num = ?`, t.ms(), fixedIn, m.Num); err != nil {
			return nil, nil, err
		}
		closed = append(closed, m.Num)
	}
	if fixedIn > 0 {
		grp := r.Group
		if grp != 0 {
			if _, err := tx.Exec(`UPDATE report_groups SET fixed_in = ? WHERE id = ?`, fixedIn, grp); err != nil {
				return nil, nil, err
			}
		}
		done := map[proto.ID]bool{}
		for _, m := range members {
			if !m.Contact || done[m.Account] {
				continue
			}
			done[m.Account] = true
			key := fmt.Sprintf("fixed-%d-%s", fixedIn, m.Account)
			if grp == 0 {
				key = fmt.Sprintf("fixed-r%d", m.Num)
			}
			text := fmt.Sprintf(inLang(m.Lang, lineFixed, lineFixedES), versionOf(fixedIn, version))
			body := mustJSON(map[string]any{"t": "text", "text": text,
				"team": map[string]any{"v": 1, "by": "owner", "kind": "fixed", "in_reply_to": m.ID, "fixed_in": fixedIn}})
			res, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
				VALUES (?, ?, ?, '', 'fixed', ?, ?, 'pending', ?, 0, ?) ON CONFLICT (key) DO NOTHING`,
				key, proto.NewV7(t.now()).String(), m.Account.String(), laneNow, body, t.ms(), time.Now().UnixMilli())
			if err != nil {
				return nil, nil, err
			}
			if n, _ := res.RowsAffected(); n == 1 {
				if _, err := tx.Exec(`INSERT INTO replies (report_num, account, kind, text, place, outbox_key, created) VALUES (?, ?, 'fixed', ?, '', ?, ?)`,
					m.Num, m.Account.String(), text, key, t.ms()); err != nil {
					return nil, nil, err
				}
				fixed = append(fixed, key)
			}
		}
	}
	return closed, fixed, tx.Commit()
}

// ---- Deletion and retention (§9.5) ----

// errForget: the assistant could not forget the account; nothing was
// deleted, and the purge runs again.
var errForget = errors.New("assistant: forget account")

// purge erases everything held for an account: reports, refused ids,
// replies, mail, outbox rows, the DM's state and pin, and the assistant's
// thread (first, so a failure there leaves everything for the next try).
func (t *Team) purge(ctx context.Context, f *Friend, account proto.ID) error {
	if t.ai != nil {
		if err := t.ai.ForgetAccount(ctx, account.String()); err != nil {
			return fmt.Errorf("%w: %v", errForget, err)
		}
	}
	a := account.String()
	t.recent.forget(a) // the flag log's memory of its last AI answer
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := t.dropFromDigests(tx, a); err != nil {
		return err
	}
	for _, q := range []string{
		`DELETE FROM questions WHERE account = ?`,
		`DELETE FROM eval_grades WHERE account = ?`,
		`DELETE FROM reports WHERE account = ?`,
		`DELETE FROM report_ids WHERE account = ?`,
		`DELETE FROM replies WHERE account = ?`,
		`DELETE FROM mail WHERE account = ? AND state NOT IN ('sent', 'digested')`,
		`UPDATE mail SET body = '', subject = '', account = '' WHERE account = ?`,
		`DELETE FROM outbox WHERE account = ?`,
		`DELETE FROM wrote WHERE account = ?`,
		`DELETE FROM allow_backfill WHERE account = ?`,
	} {
		if _, err := tx.Exec(q, a); err != nil {
			return err
		}
	}
	if err := purgeChats(tx, a); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	if f != nil && f.st != nil {
		dm := proto.DMConversationID(f.st.AccountID, account)
		if f.st.Convs[dm] != nil {
			f.st.dropConv(dm)
		}
		if f.st.Pins[account] != nil {
			delete(f.st.Pins, account)
			f.st.touchPin(account)
		}
		prefix := a + "/"
		for k := range f.st.Keys {
			if strings.HasPrefix(k, prefix) {
				delete(f.st.Keys, k)
				f.st.touchKey(k)
			}
		}
		for k := range f.st.Replay {
			if strings.HasPrefix(k, a+"|") {
				delete(f.st.Replay, k)
				f.st.touchReplay(k)
			}
		}
		if err := f.st.save(); err != nil {
			return err
		}
	}
	if f != nil {
		f.logf("purged everything held for deleted account %s", account)
	}
	return nil
}

// heldAccounts are the accounts the bot holds anything for (the daily
// deletion check): the team tables, the assistant's tables (any assist_
// table with an account column), and the protocol state (pins, device
// keys, replay records). The bot's own account is left out.
func (t *Team) heldAccounts(f *Friend) ([]proto.ID, error) {
	q := `SELECT account FROM reports UNION SELECT account FROM report_ids UNION SELECT account FROM replies
		UNION SELECT account FROM mail WHERE account != '' UNION SELECT account FROM outbox UNION SELECT account FROM wrote
		UNION SELECT account FROM questions UNION SELECT account FROM digest_members` + chatHeldAccounts
	tables, err := t.db.Query(`SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'assist\_%' ESCAPE '\'`)
	if err != nil {
		return nil, err
	}
	var assist []string
	for tables.Next() {
		var n string
		if tables.Scan(&n) == nil {
			assist = append(assist, n)
		}
	}
	tables.Close()
	for _, n := range assist {
		cols, err := t.db.Query(`SELECT name FROM pragma_table_info(?)`, n)
		if err != nil {
			return nil, err
		}
		has := false
		for cols.Next() {
			var c string
			if cols.Scan(&c) == nil && c == "account" {
				has = true
			}
		}
		cols.Close()
		if has {
			q += ` UNION SELECT account FROM "` + strings.ReplaceAll(n, `"`, ``) + `"`
		}
	}
	rows, err := t.db.Query(q)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	seen := map[proto.ID]bool{}
	var out []proto.ID
	add := func(s string) {
		if id, err := proto.ParseID(s); err == nil && !seen[id] && (f == nil || id != f.st.AccountID) {
			seen[id] = true
			out = append(out, id)
		}
	}
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, err
		}
		add(s)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if f != nil {
		for a := range f.st.Pins {
			add(a.String())
		}
		for k := range f.st.Keys {
			a, _, _ := strings.Cut(k, "/")
			add(a)
		}
		for k := range f.st.Replay {
			a, _, _ := strings.Cut(k, "|")
			add(a)
		}
	}
	return out, nil
}

// retention applies §9.5: open reports close themselves after 180 days;
// closed ones go 90 days after closing, with their replies; sent rows and
// refused ids are dropped once they no longer guard against a repeat.
func (t *Team) retention() error {
	now := t.ms()
	day := (24 * time.Hour).Milliseconds()
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	stmts := []struct {
		q    string
		args []any
	}{
		{`UPDATE reports SET state = 'closed', closed_at = ? WHERE state = 'open' AND created < ?`, []any{now, now - 180*day}},
		{`DELETE FROM replies WHERE report_num IN (SELECT num FROM reports WHERE state = 'closed' AND closed_at < ?)`, []any{now - 90*day}},
		// Every copy of a report's words goes with the report, whatever its
		// mail's state. A sent mail keeps only its number and time (Monday's
		// list of emails to delete) and goes at 100 days; a mail never sent
		// (failed, may-have-been-sent, waiting) goes with its report.
		{`UPDATE mail SET body = '', subject = '', account = '' WHERE kind = 'report' AND report_num IN
			(SELECT num FROM reports WHERE state = 'closed' AND closed_at < ?)`, []any{now - 90*day}},
		{`DELETE FROM mail WHERE kind = 'report' AND state != 'sent' AND report_num IN
			(SELECT num FROM reports WHERE state = 'closed' AND closed_at < ?)`, []any{now - 90*day}},
		{`DELETE FROM mail WHERE kind = 'report' AND state = 'sent' AND sent_at < ?`, []any{now - 100*day}},
		{`DELETE FROM reports WHERE state = 'closed' AND closed_at < ?`, []any{now - 90*day}},
		{`DELETE FROM report_groups WHERE id NOT IN (SELECT group_id FROM reports)`, nil},
		{`DELETE FROM digest_members WHERE digest_key NOT IN (SELECT key FROM mail)`, nil},
		{`DELETE FROM report_ids WHERE at < ?`, []any{now - 31*day}},
		// Sent answers and notices hold words for a day; replies and fixed
		// lines as long as their report; welcomes stay (they keep a greeting
		// from ever going twice; they hold no words of the person's).
		{`DELETE FROM outbox WHERE kind IN ('answer', 'notice') AND state != 'pending' AND done_at < ?`, []any{now - day}},
		{`DELETE FROM outbox WHERE kind IN ('reply', 'fixed') AND state != 'pending' AND key NOT IN (SELECT outbox_key FROM replies)`, nil},
		{`UPDATE outbox SET bundle = NULL WHERE state != 'pending'`, nil},
		{`DELETE FROM mail WHERE kind = 'digest' AND state = 'sent' AND sent_at < ?`, []any{now - 90*day}},
		{`DELETE FROM mail_days WHERE day < ?`, []any{time.UnixMilli(now - 400*day).UTC().Format("2006-01-02")}},
	}
	for _, s := range stmts {
		if _, err := tx.Exec(s.q, s.args...); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// runDaily runs the retention and the deletion check: at start, then once
// a UTC day, in a worker (team_work.go). Its devices reads run without the
// state lock; a deleted account is purged under it.
func (t *Team) runDaily(ctx context.Context, f *Friend) {
	f.mu.Lock()
	bound, c := f.st.Bound, f.netClient()
	f.mu.Unlock()
	if !bound {
		return
	}
	day := t.day()
	// At start (a restore can predate a deletion), then once a UTC day.
	if (t.meta("daily") != day || !t.swept) && t.sweep == nil {
		t.swept = true
		if err := t.retention(); err != nil {
			t.log.Printf("retention: %v", err)
			return
		}
		f.mu.Lock()
		held, err := t.heldAccounts(f)
		f.mu.Unlock()
		if err != nil {
			t.log.Printf("deletion check: %v", err)
			return
		}
		t.sweep = append([]proto.ID{}, held...)
		if len(t.sweep) == 0 {
			t.sweep = nil
			if err := t.setMeta("daily", day); err != nil {
				t.fatal(err)
			}
		}
		return
	}
	for i := 0; i < 5 && len(t.sweep) > 0; i++ {
		a := t.sweep[0]
		devs, err := c.Devices(ctx, a) // without the lock
		if err != nil && api.Transient(err) {
			return // again on a later pass
		}
		t.sweep = t.sweep[1:]
		if err == nil && devs.Deleted || api.Code(err) == "not_found" {
			f.mu.Lock()
			err := t.purge(ctx, f, a)
			f.mu.Unlock()
			if err != nil {
				t.log.Printf("deletion check %s: %v", a, err)
				if !errors.Is(err, errForget) {
					t.fatal(err)
				}
			}
		}
	}
	if len(t.sweep) == 0 {
		t.sweep = nil
		if err := t.setMeta("daily", day); err != nil {
			t.fatal(err)
		}
	}
}
