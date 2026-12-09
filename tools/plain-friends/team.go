package main

// Team mode: Plain Team in production (docs/research/team-friend-design.md
// §7 to §9 and §18), built as its own binary, plain-team (team_main.go).
// One friend, "team", on the production server, with SQLite state on a
// volume (store.go, team tables in the same file):
//
//   - team_greet rows: one welcome per new account, written to the outbox
//     before it is sent, at most 20 a minute, after answers and replies;
//   - team_report bodies and plain text from older builds: the Feedback
//     queue, mailed to the owner (team_mail.go), answered by the operator
//     commands (team_cli.go);
//   - team_q bodies: the assistant's answer as a team_a control body to the
//     asking device; team_consent bodies: passed to the assistant;
//   - account_deleted rows and a daily check: everything held for a
//     deleted account is purged;
//   - groups are left at once; requests are never accepted; everything
//     else is ignored.
//
// Rows are processed in order and acknowledged only after their work and
// the cursor are saved (and, with replication, only once the save is
// ackLag old); every handler is idempotent, so a row that comes again
// after a crash changes nothing.

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// TeamConfig is team mode's configuration (host variables, team_main.go).
type TeamConfig struct {
	Server    string
	DBPath    string
	AccountID proto.ID
	Secret    string // PLAIN_TEAM_SECRET, 32 bytes base64url
	Keys      *teamKeys
	Mail      MailConfig
	AIOff     bool          // PLAIN_TEAM_AI=off: the assistant is never called
	AckLag    time.Duration // how old a save must be before its rows are acknowledged
}

// The fixed lines (§2.2, §9.6). The welcome is the owner's own words.
const (
	teamWelcome   = "Hi, I'm Abe, I made Plain. Questions here get an automatic answer. If something's broken, tap Send to Abe and I'll read it myself."
	linePerPerson = "You've sent a lot today. Try again tomorrow."
	lineTotal     = "Abe has a lot to read today. Try again tomorrow."
	lineFixed     = "That bug is fixed in Plain %s."
)

// Limits (§7.2, §9.6).
const (
	greetPerMinute   = 20
	reportsPerPerson = 5
	reportsPerDay    = 100
	reportsOpenMax   = 1000
	subjectMax       = 80
	wordsMax         = 2000
	questionMax      = 500
)

// Assistant is what team mode needs of the AI layer (package assist; the
// adapter is team_assist_real.go). Nil: no assistant (questions dropped,
// the app answers from its own help).
type Assistant interface {
	Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error)
	SetConsent(ctx context.Context, account string, c AssistConsent) error
	ForgetAccount(ctx context.Context, account string) error
}

// AssistStatus is optional: the assistant's own status (spend) for
// plain-team status.
type AssistStatus interface {
	Status(ctx context.Context) (any, error)
}

// AssistQuestion mirrors assist.Question.
type AssistQuestion struct {
	Account, Device, ID, Text, Lang, Provider string
	Build, Epoch                              int64
	Expires                                   time.Time
	Received                                  time.Time // the server's time on the queue row
}

// AssistOutcome mirrors assist.Outcome.
type AssistOutcome struct {
	Send                     bool
	Kind, Text, Place, Offer string
	Deadline                 time.Time // deliver only before this
}

// AssistMaintainer is optional: the assistant's retention work (the AI
// thread's 24 hours), run at start and hourly whether or not AI is on.
type AssistMaintainer interface {
	Maintain(ctx context.Context) error
}

// AssistConsent mirrors assist.Consent.
type AssistConsent struct {
	Provider, State string
	CardV, Epoch    int64
}

// Team is team mode's state beside the friend's.
type Team struct {
	cfg  TeamConfig
	db   *sql.DB
	ai   Assistant
	mail Mailer
	now  func() time.Time

	greetSent    []time.Time // welcomes sent in the last minute
	ackTried     time.Time
	sweep        []proto.ID // accounts the deletion check still has to look up
	sweepAt      time.Time
	aiMaintained time.Time // the assistant's last retention run (AssistMaintainer)
	swept        bool      // this process ran the deletion check once
	outboxAt     time.Time // the next outbox pass (a failure backs off the whole pass)
}

func newTeam(cfg TeamConfig, db *sql.DB, ai Assistant, mail Mailer, now func() time.Time) *Team {
	if now == nil {
		now = time.Now
	}
	return &Team{cfg: cfg, db: db, ai: ai, mail: mail, now: now}
}

// teamName is the friend's name in the state (and its profile, talk.go).
const teamName = "team"

// newTeamFriend makes the one friend of team mode on db.
func newTeamFriend(t *Team) (*Friend, error) {
	st, err := loadStateDB(t.db, teamName)
	if err != nil {
		return nil, err
	}
	k := t.cfg.Keys
	if st.AccountKeySeed != nil && string(st.AccountKeySeed) != string(k.accountSeed) {
		return nil, errors.New("the stored state holds another account key than PLAIN_TEAM_ACCOUNT_KEY_SEED's: refusing to start")
	}
	if !st.AccountID.IsZero() && st.AccountID != t.cfg.AccountID {
		return nil, errors.New("the stored state is another account than PLAIN_TEAM_ACCOUNT_ID: refusing to start")
	}
	st.AccountKeySeed, st.AccountID = k.accountSeed, t.cfg.AccountID
	cfg := &Config{Server: t.cfg.Server, Names: []string{teamName}, Host: teamName}
	f := &Friend{cfg: cfg, st: st, handles: map[string]proto.ID{}, friends: map[proto.ID]bool{},
		c:   &api.Client{Base: cfg.Server, Token: st.Session, HTTP: httpClient()},
		log: newLogger(teamName), tm: defaultTiming, team: t, keys: k, ackLag: t.cfg.AckLag,
		beatCounts: []beatCount{{at: time.Now()}}}
	if t.cfg.DBPath != "" {
		f.heartbeatPath = t.cfg.DBPath + ".heartbeat.json"
	}
	return f, nil
}

// fail is a row whose work could not be saved: FATAL (the process stops
// and restarts from the disk), and the row is not counted as processed.
func (t *Team) fail(f *Friend, what string, err error) error {
	err = fmt.Errorf("%s: %w", what, err)
	f.saveFailed(err)
	return errRowLater{err}
}

// later is a row to take again (a transient failure while reading the
// server).
func later(err error) error { return errRowLater{err} }

func (t *Team) day() string { return t.now().UTC().Format("2006-01-02") }

func (t *Team) ms() int64 { return t.now().UnixMilli() }

// ---- Rows ----

// onGreet is a team_greet row (§7.1 step 3).
func (t *Team) onGreet(ctx context.Context, f *Friend, account proto.ID) error {
	if account.IsZero() || account == f.st.AccountID {
		return skip("team_greet: no account")
	}
	key := "welcome-" + account.String()
	var n int
	if err := t.db.QueryRow(`SELECT count(*) FROM outbox WHERE key = ?`, key).Scan(&n); err != nil {
		return t.fail(f, "team_greet", err)
	}
	if n > 0 {
		return nil // a row again: the welcome is already written
	}
	if t.wrote(account) {
		f.logf("team_greet %s: they already wrote; no welcome", account)
		return nil
	}
	devs, err := f.c.Devices(ctx, account)
	switch {
	case err != nil && api.Transient(err):
		return later(err)
	case err != nil:
		return skip("team_greet: devices: " + err.Error())
	case devs.Deleted:
		return nil
	}
	body := mustJSON(map[string]any{"t": "text", "text": teamWelcome,
		"team": map[string]any{"v": 1, "by": "owner", "kind": "welcome"}})
	if err := t.enqueue(outboxRow{Key: key, Account: account, Kind: "welcome", Lane: laneGreet, Body: body}); err != nil {
		return t.fail(f, "team_greet", err)
	}
	return nil
}

// onAccountDeleted is an account_deleted row: purge at once.
func (t *Team) onAccountDeleted(ctx context.Context, f *Friend, account proto.ID) error {
	if account.IsZero() {
		return nil
	}
	if err := t.purge(ctx, f, account); err != nil {
		if errors.Is(err, errForget) {
			return later(err)
		}
		return t.fail(f, "account_deleted", err)
	}
	return nil
}

// onCommit leaves a group the bot finds itself in (§11). A DM needs
// nothing: the bot never accepts a request.
func (t *Team) onCommit(ctx context.Context, f *Friend, conv proto.ID) {
	head := f.conv(conv).Head()
	if head == nil || head.Kind != proto.KindGroup || !head.IsMember(f.st.AccountID) {
		return
	}
	if err := f.leaveGroup(ctx, conv); err != nil {
		f.logf("leave group %s: %v", conv, err)
	}
}

// onEnvelope acts on an opened envelope.
func (t *Team) onEnvelope(ctx context.Context, f *Friend, in *Incoming) error {
	h, b := in.Header, in.Body
	from := h.SenderAccount
	if from == f.st.AccountID {
		return nil
	}
	head := f.conv(h.ConversationID).Head()
	if head == nil {
		return nil
	}
	if head.Kind == proto.KindGroup {
		if head.IsMember(f.st.AccountID) {
			if err := f.leaveGroup(ctx, h.ConversationID); err != nil {
				f.logf("leave group %s: %v", h.ConversationID, err)
			}
		}
		return nil
	}
	if h.ConversationID != proto.DMConversationID(f.st.AccountID, from) || h.Class != proto.ClassMessage {
		return nil // receipts, typing, profiles, edits: nothing to do
	}
	if err := t.markWrote(from); err != nil {
		return t.fail(f, "wrote", err)
	}
	switch b.T {
	case "team_report":
		return t.onReport(ctx, f, in)
	case "team_q":
		return t.onQuestion(ctx, f, in)
	case "team_consent":
		return t.onConsent(ctx, f, in)
	case "text":
		if h.Reply != nil || len(b.Mentions) > 0 || b.Text == nil {
			return nil // a quote: not a plain message to Abe
		}
		return t.onLegacyText(ctx, f, in)
	}
	return nil // cards, photos, reactions and the rest: ignored
}

func (t *Team) markWrote(a proto.ID) error {
	_, err := t.db.Exec(`INSERT INTO wrote (account, at) VALUES (?, ?) ON CONFLICT (account) DO NOTHING`, a.String(), t.ms())
	return err
}

func (t *Team) wrote(a proto.ID) bool {
	var n int
	t.db.QueryRow(`SELECT count(*) FROM wrote WHERE account = ?`, a.String()).Scan(&n)
	return n > 0
}

// ---- Typed bodies (§18) ----

type teamReportBody struct {
	V       *int64  `json:"v"`
	ID      string  `json:"id"`
	Subject *string `json:"subject"`
	Words   *string `json:"words"`
	Version string  `json:"version"`
	Build   *int64  `json:"build"`
	IOS     string  `json:"ios"`
	Device  string  `json:"device"`
	Lang    string  `json:"lang"`
	Contact *bool   `json:"contact"`
}

type teamQBody struct {
	V        *int64  `json:"v"`
	ID       string  `json:"id"`
	Text     *string `json:"text"`
	Build    *int64  `json:"build"`
	Lang     string  `json:"lang"`
	Provider string  `json:"provider"`
	Epoch    *int64  `json:"epoch"`
	Expires  *int64  `json:"expires"`
}

type teamConsentBody struct {
	V        *int64 `json:"v"`
	Provider string `json:"provider"`
	CardV    *int64 `json:"card_v"`
	State    string `json:"state"`
	Epoch    *int64 `json:"epoch"`
}

// scalars counts Unicode scalars after the display cleaning (protocol §9).
func scalars(s string) int { return utf8.RuneCountInString(s) }

func isUUID(s string) bool {
	id, err := proto.ParseID(s)
	return err == nil && id.String() == s
}

func shortOK(s string, max int) bool { return scalars(s) <= max }

func parseReport(raw []byte) (*teamReportBody, error) {
	var r teamReportBody
	if err := json.Unmarshal(raw, &r); err != nil {
		return nil, err
	}
	switch {
	case r.V == nil || *r.V != 1:
		return nil, errors.New("v")
	case !isUUID(r.ID):
		return nil, errors.New("id")
	case r.Subject == nil || scalars(proto.Clean(*r.Subject)) < 1 || scalars(proto.Clean(*r.Subject)) > subjectMax:
		return nil, errors.New("subject")
	case r.Words == nil || scalars(proto.Clean(*r.Words)) < 1 || scalars(proto.Clean(*r.Words)) > wordsMax:
		return nil, errors.New("words")
	case r.Build == nil || !shortOK(r.Version, 32) || !shortOK(r.IOS, 32) || !shortOK(r.Lang, 16):
		return nil, errors.New("version")
	case r.Device != "phone-small" && r.Device != "phone-large" && r.Device != "tablet":
		return nil, errors.New("device")
	case r.Contact == nil:
		return nil, errors.New("contact")
	}
	return &r, nil
}

// onReport files a team_report (§9.2, §9.6).
func (t *Team) onReport(ctx context.Context, f *Friend, in *Incoming) error {
	r, err := parseReport(in.Raw)
	if err != nil {
		return skip("team_report: malformed " + err.Error())
	}
	rep := Report{ID: r.ID, Account: in.Header.SenderAccount, Device: in.Header.SenderDevice, Conv: in.Header.ConversationID,
		Subject: proto.Clean(*r.Subject), Words: proto.Clean(*r.Words), Version: proto.Clean(r.Version), Build: *r.Build,
		IOS: proto.Clean(r.IOS), DeviceClass: r.Device, Lang: proto.Clean(r.Lang), Contact: *r.Contact}
	return t.file(ctx, f, rep)
}

// onLegacyText files plain text from a build without the help design as a
// message to Abe (§9.7): never to a provider, same limits as reports.
func (t *Team) onLegacyText(ctx context.Context, f *Friend, in *Incoming) error {
	words := strings.TrimSpace(proto.Clean(*in.Body.Text))
	if words == "" {
		return nil
	}
	if scalars(words) > wordsMax {
		words = string([]rune(words)[:wordsMax-1]) + "…"
	}
	rep := Report{ID: in.Header.ClientID.String(), Account: in.Header.SenderAccount, Device: in.Header.SenderDevice,
		Conv: in.Header.ConversationID, Legacy: true, Subject: legacySubject, Words: words}
	return t.file(ctx, f, rep)
}

// onQuestion answers a team_q through the assistant (§4.5, §18): a team_a
// control body to the asking device only.
func (t *Team) onQuestion(ctx context.Context, f *Friend, in *Incoming) error {
	var q teamQBody
	if err := json.Unmarshal(in.Raw, &q); err != nil {
		return skip("team_q: malformed")
	}
	if q.V == nil || *q.V != 1 || !isUUID(q.ID) || q.Text == nil || scalars(proto.Clean(*q.Text)) < 1 ||
		scalars(proto.Clean(*q.Text)) > questionMax || q.Build == nil || q.Epoch == nil || q.Expires == nil ||
		q.Provider == "" || !shortOK(q.Provider, 64) || !shortOK(q.Lang, 16) {
		return skip("team_q: malformed")
	}
	if t.cfg.AIOff || t.ai == nil {
		return nil // the app answers from its own help
	}
	key := "answer-" + q.ID
	if t.hasOutbox(key) {
		return nil // answered before a restart: never twice
	}
	expires := time.Unix(*q.Expires, 0)
	if !t.now().Before(expires) {
		return nil // too late: the app has shown its own answer
	}
	actx, cancel := context.WithDeadline(ctx, expires)
	defer cancel()
	var received time.Time
	if in.Row.At > 0 {
		received = time.UnixMilli(in.Row.At)
	}
	out, err := t.ai.Handle(actx, AssistQuestion{Account: in.Header.SenderAccount.String(), Device: in.Header.SenderDevice.String(),
		ID: q.ID, Text: proto.Clean(*q.Text), Lang: q.Lang, Provider: q.Provider, Build: *q.Build, Epoch: *q.Epoch, Expires: expires,
		Received: received})
	if err != nil {
		f.logf("team_q: %v", err)
		return nil
	}
	if !out.Deadline.IsZero() && out.Deadline.Before(expires) {
		expires = out.Deadline // the assistant's one deadline (§4.5) also bounds delivery
	}
	if !out.Send || strings.TrimSpace(out.Text) == "" || !t.now().Before(expires) {
		return nil
	}
	a := map[string]any{"t": "team_a", "v": 1, "in_reply_to": q.ID, "kind": out.Kind, "text": clip(proto.Clean(out.Text), 4000)}
	if out.Place != "" {
		a["place"] = out.Place
	}
	if out.Offer != "" {
		a["offer"] = out.Offer
	}
	row := outboxRow{Key: key, Account: in.Header.SenderAccount, Device: in.Header.SenderDevice, Kind: "answer", Lane: laneNow,
		Body: mustJSON(a), Expires: expires.UnixMilli()}
	if err := t.enqueue(row); err != nil {
		return t.fail(f, "team_q", err)
	}
	t.sendKey(ctx, f, key)
	return nil
}

// onConsent passes a team_consent to the assistant (§4.5).
func (t *Team) onConsent(ctx context.Context, f *Friend, in *Incoming) error {
	var c teamConsentBody
	if err := json.Unmarshal(in.Raw, &c); err != nil {
		return skip("team_consent: malformed")
	}
	if c.V == nil || *c.V != 1 || c.Provider == "" || !shortOK(c.Provider, 64) || c.CardV == nil || c.Epoch == nil ||
		(c.State != "yes" && c.State != "no" && c.State != "off") {
		return skip("team_consent: malformed")
	}
	if t.ai == nil {
		return nil
	}
	if err := t.ai.SetConsent(ctx, in.Header.SenderAccount.String(),
		AssistConsent{Provider: c.Provider, State: c.State, CardV: *c.CardV, Epoch: *c.Epoch}); err != nil {
		// The assistant's own table could not be written: take the row again.
		return later(fmt.Errorf("team_consent: %w", err))
	}
	return nil
}

func clip(s string, n int) string {
	if scalars(s) <= n {
		return s
	}
	return string([]rune(s)[:n])
}

// ---- Groups ----

// leaveGroup signs a leave commit (protocol §10) and posts it.
func (f *Friend) leaveGroup(ctx context.Context, conv proto.ID) error {
	cs := f.conv(conv)
	head := cs.Head()
	if head == nil || !head.IsMember(f.st.AccountID) {
		return nil
	}
	var members []proto.Member
	wasAdmin, admins := false, 0
	for _, m := range head.Members {
		if m.Account == f.st.AccountID {
			wasAdmin = m.Role == proto.RoleAdmin
			continue
		}
		if m.Role == proto.RoleAdmin {
			admins++
		}
		members = append(members, m)
	}
	if wasAdmin && admins == 0 && len(members) > 0 {
		low := 0
		for i := range members {
			if members[i].Account.Less(members[low].Account) {
				low = i
			}
		}
		members[low].Role = proto.RoleAdmin
	}
	proto.SortMembers(members)
	c := &proto.Commit{ConversationID: conv, Kind: proto.KindGroup, PredVersion: head.Version, PredHash: head.Hash,
		NewVersion: head.Version + 1, Op: proto.OpLeave, ActorAccount: f.st.AccountID, ActorDevice: f.st.DeviceID,
		IssuedAt: uint64(time.Now().UnixMilli()), Targets: []proto.ID{f.st.AccountID}, Members: members}
	cb, sig := proto.SignCommit(c, f.st.deviceKey())
	if _, err := proto.Next(head, c, cb, sig); err != nil {
		return err
	}
	if _, err := f.c.PostCommit(ctx, conv, cb, sig, nil); err != nil {
		if api.Code(err) == "membership_stale" {
			if err := f.catchUp(ctx, conv, err); err != nil {
				return err
			}
			return f.leaveGroup(ctx, conv)
		}
		return err
	}
	f.logf("left group %s", conv)
	return nil // the commit comes back as a row and moves the chain
}

// ---- Tick ----

// tick runs on each pass of the receive loop: the outbox, the mail, the
// daily work, and the acknowledgement held back by ackLag.
func (t *Team) tick(ctx context.Context, f *Friend) error {
	if fatal.isStopping() {
		return nil
	}
	t.runOutbox(ctx, f)
	t.runMail(ctx, f)
	t.runDaily(ctx, f)
	if m, ok := t.ai.(AssistMaintainer); ok && time.Since(t.aiMaintained) >= time.Hour {
		t.aiMaintained = time.Now()
		if err := m.Maintain(ctx); err != nil {
			f.logf("assistant upkeep: %v", err)
		}
	}
	if f.ackLag > 0 && time.Since(t.ackTried) >= time.Second {
		t.ackTried = time.Now()
		if err := f.ackPending(ctx); err != nil {
			return err
		}
	}
	return nil
}

// meta reads a team_meta value ("" if none).
func (t *Team) meta(k string) string {
	var v string
	t.db.QueryRow(`SELECT v FROM team_meta WHERE k = ?`, k).Scan(&v)
	return v
}

func (t *Team) setMeta(k, v string) error {
	_, err := t.db.Exec(`INSERT INTO team_meta (k, v) VALUES (?, ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, k, v)
	return err
}

func itoa(n int64) string { return strconv.FormatInt(n, 10) }

func httpClient() *http.Client { return &http.Client{Timeout: 40 * time.Second} }

func newLogger(name string) *log.Logger {
	return log.New(os.Stderr, fmt.Sprintf("[%s] ", name), log.LstdFlags)
}
