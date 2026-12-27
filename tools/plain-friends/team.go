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
//   - team_device bodies: Share or Not Now on a device ask the bot sent
//     (docs/research/team-assistant-next.md §2), checked and passed to the
//     assistant, then one more answer to the question the ask was for;
//   - team_forget bodies: the person deleted the chat; the bot's copy of it
//     goes at once (team_forget.go);
//   - account_deleted rows and a daily check: everything held for a
//     deleted account is purged;
//   - groups are left at once; requests are never accepted; everything
//     else is ignored.
//
// Rows are processed in order and acknowledged only after their work and
// the cursor are saved (and, with replication, only once the replica holds
// that save: team_replica.go); every handler is idempotent, so a row that
// comes again after a crash changes nothing. Network work that is not the
// queue's own runs beside it (team_work.go): the assistant's calls and the
// mail in workers, the outbox on the receive loop between rows.

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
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
	AIOff     bool // the production AI gate is shut (team_aigate.go): the assistant is never called
	// NoteAllowed: the release notes the gate lets answers tell (team_aigate.go); nil: all.
	NoteAllowed func(build int64, hash string) bool
	// KnownAllowed: the known problem titles the gate lets answers tell (team_aigate.go); nil: all.
	KnownAllowed func(title string) bool
	// ReplicaMetrics is Litestream's metrics URL (PLAIN_TEAM_REPLICA_METRICS,
	// set by deploy/start.sh); "" when the state is not replicated.
	ReplicaMetrics string
	// HelpDir holds the shipped help bundles (PLAIN_TEAM_HELP_DIR): place
	// ids newer than the built-in catalog.
	HelpDir string
}

// The fixed lines (§2.2, §9.6), in Plain Team's casual voice (owner, 2026-12-10); the
// welcome and the limits are the same words as docs/help/lines.json.
const (
	teamWelcome   = "Hey, this is Plain Team. Ask anything about Plain."
	linePerPerson = "That's a lot for today. Try again tomorrow?"
	linePerMinute = "One sec, ask me that again in a minute."
	lineTotal     = "The team's got a lot to read today. Try again tomorrow?"
	lineFixed     = "That bug's fixed in Plain %s. Thanks for the report."
	// The same in Spanish, for a report whose app was in Spanish (lead,
	// 2026-12-16); the limits are docs/help/lines.json's es words.
	linePerPersonES = "Eso es mucho por hoy. ¿Lo intentas mañana?"
	linePerMinuteES = "Un momento, pregúntamelo otra vez en un minuto."
	lineTotalES     = "El equipo tiene mucho que leer hoy. ¿Lo intentas mañana?"
	lineFixedES     = "Ese error ya está arreglado en Plain %s. Gracias por avisar."
	// A question the AI could not answer (owner, 2026-12-17: no automatic
	// stand-in answers): the gate shut, the provider down, the budget out, or
	// no answer in time; the app shows Send to the Team under it. The same
	// words as docs/help/lines.json's unavailable and notSure.
	lineUnavailable   = "Can't answer right now, sorry. You can still send it to the team:"
	lineUnavailableES = "Ahora no puedo responder, perdona. Aún puedes mandárselo al equipo:"
	// A question from a build of 2026-12-17 to 12-20 (provider "auto", no
	// consent card) from an account with no yes (team-ai-consent): it cannot
	// ask, so it says how to get AI answers, and Send to the Team still works.
	// Plain text, no link: it never opens TestFlight or the App Store.
	lineUpdateForAI   = "Update Plain to get answers from Plain's AI. You can still send this to the team:"
	lineUpdateForAIES = "Actualiza Plain para tener respuestas de la IA de Plain. Aún puedes mandárselo al equipo:"
	lineNotSure       = `Not sure on that one. Try asking how to do something, like "how do I reopen a closed tab?" or "where's Reader?" Or I can share it with the team.`
	lineNotSureES     = `No lo tengo claro. Prueba a preguntarme cómo hacer algo, como "¿cómo reabro una pestaña cerrada?" o "¿dónde está Reader?" O lo comparto con el equipo.`
)

// autoProvider is a team_q's and a team_consent's provider from a build that
// never knows the provider (since 2026-12-17): the bot answers with its own
// provider, and only under the account's current yes (AssistImplied; it was
// implied from 2026-12-17 to 12-20, never since team-ai-consent).
const autoProvider = "auto"

// ConsentCardCapability is what a team_q's "can" says when the build shows
// the consent card (team-ai-consent): without a yes, the bot answers its
// question with a team_a of kind "consent" (the account's state) and the
// phone shows the card or the "goes to the team" line. An older build gets
// lineUpdateForAI.
const ConsentCardCapability = "consent"

// ConsentOffCapability is what a team_q's "can" says when the build can turn
// Plain's AI off after a yes (2026-12-27): told "no", it gives its automatic
// answers. An older build with a yes would send that yes again instead, so
// it gets lineUpdateForAI.
const ConsentOffCapability = "consent-off"

// consentKind is the team_a kind that carries the account's AI choice
// ("yes", "no" or "none" as its text, the record's epoch in "epoch"): the
// answer to a team_consent "ask" or to a question with no yes, and, sent to
// every device of the account, the news of a change.
const consentKind = "consent"

// errNoConsent is assist.ErrNoConsent as the bot core sees it.
var errNoConsent = errors.New("no consent")

// inLang is es when the report's app was in Spanish, else en.
func inLang(lang, en, es string) string {
	if strings.HasPrefix(strings.ToLower(strings.TrimSpace(lang)), "es") {
		return es
	}
	return en
}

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

// AssistImplied is optional: a question with provider "auto" is asked with
// the assistant's own provider under the account's current yes. It returns
// that provider and the consent epoch, or errNoConsent without a yes. It never
// records a yes. ConsentState is the account's choice ("yes", "no", "off": a
// no from a build that can turn it off, "none") and its epoch; the phone hears "off" as "no".
type AssistImplied interface {
	ImplyConsent(ctx context.Context, account string) (provider string, epoch int64, err error)
	ConsentState(ctx context.Context, account string) (state string, epoch int64, err error)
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
	// Expires is the question's one deadline (questionDeadline: the client's expiry, the
	// server row's time + 5 s, now + 5 s, whichever is first). Received is the server row's
	// time when known; zero leaves the assistant to Expires alone.
	Expires, Received time.Time
	// Auto is a question with provider "auto" (AssistImplied): when nothing
	// is sent for it, a fixed line goes instead (answerOne, unanswered).
	Auto bool
	// Eval is the question's validated eval object (team_eval.go), nil for
	// every question that is not from an eval account on the dev server.
	Eval []byte
	// Abe is the owner's replies the assistant may see (team_chats.go, ownerTurns).
	Abe []string
	// CanDevice: the asking build can show the device card (team_q "can").
	CanDevice bool
	// FollowUp is the device ask this question follows (onDevice); "" for a
	// question the person asked.
	FollowUp string
	// Gen is the account's chat generation when the question was taken
	// (team_forget.go): a delete since makes everything of it stale.
	Gen int64
}

// AssistOutcome mirrors assist.Outcome.
type AssistOutcome struct {
	Send                     bool
	Kind, Text, Place, Offer string
	// Reason is a device ask's reason (kind device): the team_a carries it.
	Reason string
	// Deadline, when set, is the assistant's own (§4.5); delivery never passes it.
	Deadline time.Time
	// AI is true only for the model's own words: the team_a gets "ai": true.
	AI bool
	// Trace is the eval trace's members (team_eval.go), only for an eval question.
	Trace map[string]any
	// Flag is why the model's reply was refused, or a flagged question's line
	// (assist.Outcome.Flag); Meta the answer's metadata (team_flags.go).
	Flag string
	Meta *AssistFlagMeta
	// Stop is where a question stopped (assist.Outcome.Stop), for the line
	// when nothing is sent.
	Stop string
}

// AssistDevice is optional: device details on request (assist/device.go).
// ChooseDevice records Share or Not Now on an ask the assistant made for this
// account and device; errDeviceRefused when there is no such ask, it was
// chosen already, or a field is outside the closed formats. DeviceInvalid
// counts a body dropped before it reached the assistant.
type AssistDevice interface {
	ChooseDevice(ctx context.Context, c DeviceChoice) (DeviceAsked, error)
	DeviceInvalid(ctx context.Context)
}

// DeviceChoice is a team_device body, parsed (parseDevice).
type DeviceChoice struct {
	Account, Device, AskID string
	Declined               bool
	Version, IOS, Model    string
	Lang                   string
	Build                  int64
}

// DeviceAsked is what the follow-up is asked with: the ask's own provider,
// consent epoch, build and language.
type DeviceAsked struct {
	Provider string
	Epoch    int64
	Build    int64
	Lang     string
}

// errDeviceRefused is a team_device the assistant did not take.
var errDeviceRefused = errors.New("team_device: refused")

// AssistConsent mirrors assist.Consent.
type AssistConsent struct {
	Provider, State string
	CardV, Epoch    int64
}

// Team is team mode's state beside the friend's.
type Team struct {
	// workers are the loops startWorkers runs; a stop by a signal waits for
	// them (stopWorkers) before the state closes.
	workers sync.WaitGroup

	cfg  TeamConfig
	db   *sql.DB
	ai   Assistant
	mail Mailer
	now  func() time.Time

	greetSent  []time.Time // welcomes sent in the last minute
	ackTried   time.Time
	gate       *replicaGate
	log        *log.Logger
	fatalCh    chan error    // a worker's failed save: the loop stops the process
	asked      chan struct{} // a question is waiting for the assistant
	sendWake   chan struct{} // an answer is waiting for the sender
	graded     chan struct{} // an eval grade request is waiting
	maintained time.Time
	sweep      []proto.ID // accounts the deletion check still has to look up
	sweepAt    time.Time
	swept      bool          // this process ran the deletion check once
	outboxAt   time.Time     // the next outbox pass (a failure backs off the whole pass)
	recent     recentAnswers // each account's last AI answer, for the flag log (team_flags.go)
	sending    sendsOnTheWay // outbox sends under way, by account (team_forget.go)
}

func newTeam(cfg TeamConfig, db *sql.DB, ai Assistant, mail Mailer, now func() time.Time) *Team {
	if now == nil {
		now = time.Now
	}
	t := &Team{cfg: cfg, db: db, ai: ai, mail: mail, now: now, log: newLogger(teamName),
		fatalCh: make(chan error, 1), asked: make(chan struct{}, 1), sendWake: make(chan struct{}, 1),
		graded: make(chan struct{}, 1)}
	if cfg.ReplicaMetrics != "" {
		t.gate = newReplicaGate(cfg.ReplicaMetrics, cfg.DBPath, db)
	}
	return t
}

// teamName is the friend's name in the state (and its profile, talk.go).
const teamName = "team"

// DeviceCardCapability is what a team_q's "can" says when the build shows the
// device card whose Share sends its rows alone (the app's
// TeamAnswer.deviceCardCapability).
const DeviceCardCapability = "device-rows"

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
		log: t.log, tm: defaultTiming, team: t, keys: k, gate: t.gate,
		beatCounts: []beatCount{{at: time.Now()}}}
	if t.gate != nil {
		// Saved before this start: acknowledged only once the replica has it.
		f.saved = []savedQ{{prev: 0, q: st.LastQ, at: time.Now()}}
	}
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
	var state, note string
	err := t.db.QueryRow(`SELECT state, coalesce(note, '') FROM outbox WHERE key = ?`, key).Scan(&state, &note)
	switch {
	case errors.Is(err, sql.ErrNoRows):
	case err != nil:
		return t.fail(f, "team_greet", err)
	case welcomeAgain(state, note):
		// Sent again (owner, 2026-12-16: every account has the chat). A
		// failed send may still have landed (its answer lost, then three days
		// of errors), and a team_greet row queued before it lands can come
		// later, so the welcome keeps its client id: the server answers a
		// landed one as a duplicate, and nothing goes twice. Only a welcome
		// that was never posted (nobody to send to) or whose id the server
		// let expire (30 days: a landing that old ended the greeting, and the
		// rows queued before it are gone) gets a new one.
		if t.wrote(account) {
			f.logf("team_greet %s: they already wrote; no welcome", account)
			return nil
		}
		var client string
		if err := t.db.QueryRow(`SELECT client_id FROM outbox WHERE key = ?`, key).Scan(&client); err != nil {
			return t.fail(f, "team_greet", err)
		}
		if state == "skipped" || strings.Contains(note, "expired") {
			client = proto.NewV7(t.now()).String()
		}
		if _, err := t.db.Exec(`UPDATE outbox SET state = 'pending', client_id = ?, tries = 0, next_at = 0, note = '', bundle = NULL,
			created = ?, wall = ?, done_at = 0, seq = 0 WHERE key = ? AND state = ?`,
			client, t.ms(), time.Now().UnixMilli(), key, state); err != nil {
			return t.fail(f, "team_greet", err)
		}
		f.logf("team_greet %s: the welcome is tried again (it ended %s)", account, state)
		return nil
	default:
		return nil // a row again: the welcome is already written, sent or on its way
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
	if err := t.enqueue(outboxRow{Key: key, Account: account, Kind: "welcome", Lane: laneGreet, Body: t.welcomeBody()}); err != nil {
		return t.fail(f, "team_greet", err)
	}
	if err := t.noteWelcomed(account); err != nil {
		return t.fail(f, "team_greet", err)
	}
	return nil
}

// welcomeAgain reports whether a welcome that ended so may be sent again
// when the server greets again: one that failed for good, or that went to
// nobody (every device signed out). Not one sent, still pending, skipped
// because the person wrote first, or refused because the server cancelled
// the greeting (a ban, a block, a deletion).
func welcomeAgain(state, note string) bool {
	return state == "failed" || state == "skipped" && note == errNoAudience.Error()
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
	// A team_* body never goes without a line that says why (lead, batch 5: four
	// questions left no trace). Row and body type only: never words or accounts.
	dropped := func(why string) {
		if strings.HasPrefix(b.T, "team_") {
			t.log.Printf("row %d %s: dropped: %s", in.Row.Q, b.T, why)
		}
	}
	head := f.conv(h.ConversationID).Head()
	if head == nil {
		dropped("no conversation")
		return nil
	}
	if head.Kind == proto.KindGroup {
		dropped("a group")
		if head.IsMember(f.st.AccountID) {
			if err := f.leaveGroup(ctx, h.ConversationID); err != nil {
				f.logf("leave group %s: %v", h.ConversationID, err)
			}
		}
		return nil
	}
	// The app sends its team_* bodies as class control (MessagesEngine+PlainTeam.swift),
	// the design said message: both are read.
	if h.ConversationID != proto.DMConversationID(f.st.AccountID, from) ||
		h.Class != proto.ClassMessage && !(h.Class == proto.ClassControl && strings.HasPrefix(b.T, "team_")) {
		dropped("not the direct chat or not a message")
		return nil // receipts, typing, profiles, edits: nothing to do
	}
	if err := t.markWrote(from); err != nil {
		return t.fail(f, "wrote", err)
	}
	if strings.HasPrefix(b.T, "team_") {
		if err := t.markAnchored(h.SenderDevice); err != nil {
			return t.fail(f, "team_devices", err)
		}
	}
	switch b.T {
	case "team_report":
		return t.onReport(ctx, f, in)
	case "team_q":
		return t.onQuestion(ctx, f, in)
	case "team_consent":
		return t.onConsent(ctx, f, in)
	case "team_log":
		return t.onLog(f, in)
	case "team_device":
		return t.onDevice(ctx, f, in)
	case "team_forget":
		return t.onForget(ctx, f, in)
	case "team_eval_grade":
		return t.onEvalGrade(ctx, f, in)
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
	// Log is true once this device has shown the welcome that says Abe can
	// read the chat (notice 2): the question and its answer are kept for him.
	Log *bool `json:"log"`
	// Eval is the eval object (team_eval.go): read only for an eval account
	// on the dev server, dropped for anyone else before anything is stored.
	Eval json.RawMessage `json:"eval"`
	// Can lists the cards the asking build can show: DeviceCardCapability.
	// An older build's "device" (its Share also sent the kind of device, in
	// neither the card nor the policy) is not asked (Codex r40).
	Can []string `json:"can"`
}

// teamDeviceBody is Share (every detail) or Not Now (declined) on a device
// ask (docs/research/team-assistant-next.md §2).
type teamDeviceBody struct {
	T         string  `json:"t"`
	V         *int64  `json:"v"`
	InReplyTo string  `json:"in_reply_to"`
	Declined  *bool   `json:"declined"`
	Version   *string `json:"version"`
	Build     *int64  `json:"build"`
	IOS       *string `json:"ios"`
	Model     *string `json:"model"`
	// Device: the kind of device, which builds before 2026-12-15 sent. Read so their Share
	// still parses, then dropped: it is not a row of the card nor in the policy.
	Device *string `json:"device"`
	Lang   *string `json:"lang"`
}

// parseDevice reads a team_device body strictly: no member it does not know,
// and either declined alone or every detail. The values' formats are the
// assistant's to check (assist.ValidateDevice).
func parseDevice(raw []byte) (*teamDeviceBody, error) {
	var d teamDeviceBody
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&d); err != nil || dec.More() {
		return nil, errors.New("json")
	}
	details := []bool{d.Version != nil, d.Build != nil, d.IOS != nil, d.Model != nil, d.Lang != nil}
	all, none := true, true
	for _, has := range details {
		all, none = all && has, none && !has
	}
	switch {
	case d.T != "team_device" || d.V == nil || *d.V != 1:
		return nil, errors.New("v")
	case !isUUID(d.InReplyTo):
		return nil, errors.New("in_reply_to")
	case d.Declined != nil && (!*d.Declined || !none || d.Device != nil):
		return nil, errors.New("declined")
	case d.Declined == nil && !all:
		return nil, errors.New("details")
	}
	for _, s := range []*string{d.Version, d.IOS, d.Model, d.Device, d.Lang} {
		if s != nil && !shortOK(*s, 64) {
			return nil, errors.New("details")
		}
	}
	d.Device = nil // never kept, never passed on
	return &d, nil
}

type teamConsentBody struct {
	V        *int64 `json:"v"`
	Provider string `json:"provider"`
	CardV    *int64 `json:"card_v"`
	State    string `json:"state"`
	Epoch    *int64 `json:"epoch"`
	// After is the epoch of the newest no this phone knew of when the person
	// chose. A build that cannot turn Plain's AI off after a yes (1.0) has none.
	After *int64 `json:"after"`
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
	if err := t.file(ctx, f, rep); err != nil {
		return err
	}
	return t.oldBuildLine(in.Header.SenderAccount, in.Header.SenderDevice, words)
}

// onQuestion answers a team_q through the assistant (§4.5, §18): a team_a
// control body to the asking device only.
func (t *Team) onQuestion(ctx context.Context, f *Friend, in *Incoming) error {
	var q teamQBody
	if err := json.Unmarshal(in.Raw, &q); err != nil {
		return skip("team_q: malformed")
	}
	// The one cheap check: an eval object is read only from an eval account
	// on the dev server; for anyone else it is dropped here.
	var eval []byte
	if len(q.Eval) > 0 && t.evalAllowed(in.Header.SenderAccount) {
		var err error
		if eval, err = t.parseEval(q.Eval); err != nil {
			return skip("team_q: malformed eval")
		}
	}
	if q.V == nil || *q.V != 1 || !isUUID(q.ID) || q.Text == nil || scalars(proto.Clean(*q.Text)) < 1 ||
		q.Build == nil || q.Epoch == nil || q.Expires == nil ||
		q.Provider == "" || !shortOK(q.Provider, 64) || !shortOK(q.Lang, 16) {
		return skip("team_q: malformed")
	}
	if scalars(proto.Clean(*q.Text)) > questionMax {
		if eval != nil {
			if err := t.traceAlone(in, q.ID, eval, "rejected_size"); err != nil {
				return t.fail(f, "team_q", err)
			}
		}
		return skip("team_q: malformed")
	}
	if err := t.logQuestion(in, &q, eval != nil); err != nil {
		return t.fail(f, "team_q", err)
	}
	// The flag log (team_flags.go): the message after an AI answer may say it was wrong.
	if eval == nil && t.ai != nil {
		if err := t.flagWrong(in.Header.SenderAccount.String(), *q.Build, proto.Clean(*q.Text), in.Row.At); err != nil {
			return t.fail(f, "team_q", err)
		}
	}
	auto := q.Provider == autoProvider
	implied, canImply := t.ai.(AssistImplied)
	if t.cfg.AIOff || t.ai == nil || (auto && !canImply) {
		t.log.Printf("team_q %s: not asked: the assistant is off", q.ID)
		if eval != nil {
			if err := t.traceAlone(in, q.ID, eval, "off"); err != nil {
				return t.fail(f, "team_q", err)
			}
		}
		if auto {
			// No stand-in answer on the phone any more: the unavailable line, with Send to the Team.
			deadline := questionDeadline(time.Unix(*q.Expires, 0), in.Row.At, t.now())
			if err := t.sendFixed(t.db, q.ID, in.Header.SenderAccount.String(), in.Header.SenderDevice.String(),
				inLang(q.Lang, lineUnavailable, lineUnavailableES), "report", deadline); err != nil {
				return t.fail(f, "team_q", err)
			}
		}
		return nil // an older build answers from its own help
	}
	if auto {
		account, device := in.Header.SenderAccount.String(), in.Header.SenderDevice.String()
		provider, epoch, err := implied.ImplyConsent(ctx, account)
		if errors.Is(err, errNoConsent) {
			// No yes: nothing goes to the provider (App Review 5.1.2(i)). A
			// build with the card hears the account's state and asks; an
			// older one gets the update line with Send to the Team.
			deadline := questionDeadline(time.Unix(*q.Expires, 0), in.Row.At, t.now())
			state, at, err := implied.ConsentState(ctx, account)
			if err != nil {
				return later(fmt.Errorf("team_q: %w", err))
			}
			if slices.Contains(q.Can, ConsentCardCapability) && (state != "off" || slices.Contains(q.Can, ConsentOffCapability)) {
				if err := t.sendConsentState(t.db, "answer-"+q.ID, q.ID, account, device, state, at, deadline); err != nil {
					return t.fail(f, "team_q", err)
				}
				return nil
			}
			if err := t.sendFixed(t.db, q.ID, account, device, inLang(q.Lang, lineUpdateForAI, lineUpdateForAIES), "report", deadline); err != nil {
				return t.fail(f, "team_q", err)
			}
			return nil
		}
		if err != nil {
			return later(fmt.Errorf("team_q: %w", err))
		}
		q.Provider, q.Epoch = provider, &epoch
	}
	key := "answer-" + q.ID
	if t.hasOutbox(key) || t.count(`SELECT count(*) FROM questions WHERE id = ?`, q.ID) > 0 {
		t.log.Printf("team_q %s: dropped: taken already", q.ID)
		return nil // taken before a restart: never asked twice
	}
	deadline := questionDeadline(time.Unix(*q.Expires, 0), in.Row.At, t.now())
	if now := t.now(); !now.Before(deadline) {
		// Too late: the app has shown its own answer. The line says how late, and
		// whether the row waited (a slow catch-up) or came expired (a clock).
		age := int64(-1)
		if in.Row.At > 0 {
			age = now.UnixMilli() - in.Row.At
		}
		t.log.Printf("team_q %s: dropped: past its deadline on arrival (row age %d ms, expires in %d ms)",
			q.ID, age, time.Unix(*q.Expires, 0).Sub(now).Milliseconds())
		if eval != nil {
			if err := t.traceDropped(t.db, q.ID, in.Header.SenderAccount.String(), in.Header.SenderDevice.String(), eval,
				"deadline", "expired on arrival"); err != nil {
				return t.fail(f, "team_q", err)
			}
		}
		return nil
	}
	// The question's clock starts when the server took it (or now, if the
	// row does not say): the assistant's budget runs from there, not from
	// when a worker picks it up.
	received := in.Row.At
	if received <= 0 {
		received = t.ms()
	}
	can := 0
	for _, c := range q.Can {
		if c == DeviceCardCapability {
			can = 1
		}
	}
	if _, err := t.db.Exec(`INSERT INTO questions (id, account, device, text, lang, provider, build, epoch, deadline, state, received, eval, can, auto)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?, ?, ?)`, q.ID, in.Header.SenderAccount.String(), in.Header.SenderDevice.String(),
		proto.Clean(*q.Text), q.Lang, q.Provider, *q.Build, *q.Epoch, deadline.UnixMilli(), received, nullBytes(eval), can, boolInt(auto)); err != nil {
		return t.fail(f, "team_q", err)
	}
	select {
	case t.asked <- struct{}{}:
	default:
	}
	return nil
}

// onDevice takes Share or Not Now on a device ask (§2): valid only for an
// ask this bot sent to this account and device, in its thread, once. The
// choice goes to the assistant, and the question the ask was for gets one
// more answer, as a team_a to the same question. Anything else is dropped and
// counted.
func (t *Team) onDevice(ctx context.Context, f *Friend, in *Incoming) error {
	dev, ok := t.ai.(AssistDevice)
	if t.cfg.AIOff || t.ai == nil || !ok {
		return nil // the app answers from its own help after its wait
	}
	d, err := parseDevice(in.Raw)
	if err != nil {
		dev.DeviceInvalid(ctx)
		return skip("team_device: malformed " + err.Error())
	}
	account := in.Header.SenderAccount.String()
	if !t.askSent(d.InReplyTo, account, in.Header.SenderDevice.String()) {
		dev.DeviceInvalid(ctx)
		return skip("team_device: no ask sent")
	}
	id := "device-" + d.InReplyTo
	if t.hasOutbox("answer-"+id) || t.count(`SELECT count(*) FROM questions WHERE id = ?`, id) > 0 {
		return nil // taken before a restart
	}
	c := DeviceChoice{Account: account, Device: in.Header.SenderDevice.String(), AskID: d.InReplyTo, Declined: d.Declined != nil}
	if !c.Declined {
		c.Version, c.Build, c.IOS, c.Model, c.Lang = *d.Version, *d.Build, *d.IOS, *d.Model, *d.Lang
	}
	asked, err := dev.ChooseDevice(ctx, c)
	switch {
	case errors.Is(err, errDeviceRefused):
		return skip("team_device: refused") // counted by the assistant
	case err != nil:
		return later(fmt.Errorf("team_device: %w", err))
	}
	received := in.Row.At
	if received <= 0 {
		received = t.ms()
	}
	deadline := questionDeadline(t.now().Add(questionBudget), in.Row.At, t.now())
	if _, err := t.db.Exec(`INSERT INTO questions (id, account, device, text, lang, provider, build, epoch, deadline, state, received, follow)
		VALUES (?, ?, ?, '', ?, ?, ?, ?, ?, 'pending', ?, ?)`, id, account, c.Device, asked.Lang, asked.Provider, asked.Build, asked.Epoch,
		deadline.UnixMilli(), received, d.InReplyTo); err != nil {
		return t.fail(f, "team_device", err)
	}
	select {
	case t.asked <- struct{}{}:
	default:
	}
	return nil
}

// askSent reports whether this bot sent a device ask for question id to this
// account's device: its team_a went out with kind device.
func (t *Team) askSent(id, account, device string) bool {
	var body []byte
	if err := t.db.QueryRow(`SELECT body FROM outbox WHERE key = ? AND account = ? AND device = ? AND kind = 'answer' AND state = 'sent'`,
		"answer-"+id, account, device).Scan(&body); err != nil {
		return false
	}
	var a struct {
		Kind string `json:"kind"`
	}
	return json.Unmarshal(body, &a) == nil && a.Kind == "device"
}

// questionBudget is how long after the server took a question its answer
// may still go: from build b91 the app waits 9 s and its expiry is sent time
// + 8 s (before b91: 6 s and + 5 s; their own expiry still bounds them).
const questionBudget = 8 * time.Second

// questionDeadline is the one deadline for a question: its expiry, never
// later than the server's own time for the row plus the budget (a client's
// far expiry is not believed), and never later than now plus the budget.
func questionDeadline(expires time.Time, rowAtMs int64, now time.Time) time.Time {
	d := expires
	if rowAtMs > 0 {
		if at := time.UnixMilli(rowAtMs).Add(questionBudget); at.Before(d) {
			d = at
		}
	}
	if lim := now.Add(questionBudget); lim.Before(d) {
		d = lim
	}
	return d
}

// onConsent passes a team_consent to the assistant (§4.5). Provider "auto"
// is a choice about the assistant's own provider (the phone never knows it).
// State "ask" changes nothing: the asking device hears the account's choice
// (a new device, a reinstall). After a change every device of the account
// hears the new choice, so a card open on another device settles
// (team-ai-consent, 2026-12-20).
func (t *Team) onConsent(ctx context.Context, f *Friend, in *Incoming) error {
	var c teamConsentBody
	if err := json.Unmarshal(in.Raw, &c); err != nil {
		return skip("team_consent: malformed")
	}
	if c.V == nil || *c.V != 1 || c.Provider == "" || !shortOK(c.Provider, 64) || c.CardV == nil || c.Epoch == nil ||
		(c.State != "yes" && c.State != "no" && c.State != "off" && c.State != "ask") {
		return skip("team_consent: malformed")
	}
	if t.ai == nil {
		return nil
	}
	account, device := in.Header.SenderAccount.String(), in.Header.SenderDevice.String()
	implied, _ := t.ai.(AssistImplied)
	if c.State == "ask" {
		if implied == nil || c.Provider != autoProvider {
			return nil
		}
		state, at, err := implied.ConsentState(ctx, account)
		if err != nil {
			return later(fmt.Errorf("team_consent: %w", err))
		}
		key := "consent-ask-" + in.Header.ClientID.String()
		if err := t.sendConsentState(t.db, key, "consent", account, device, state, at, t.now().Add(consentStateTTL)); err != nil {
			return t.fail(f, "team_consent", err)
		}
		return nil
	}
	provider := c.Provider
	if provider == autoProvider {
		own, ok := t.ai.(interface{ OwnProvider() string })
		if !ok {
			return nil
		}
		provider = own.OwnProvider()
	}
	epoch := *c.Epoch
	if implied != nil {
		state, at, err := implied.ConsentState(ctx, account)
		if err != nil {
			return later(fmt.Errorf("team_consent: %w", err))
		}
		switch {
		case c.State != "yes":
			// A no always counts, after a yes too (owner, 2026-12-27). From a
			// build that can turn it off it is kept as "off": an older phone
			// sends its yes again by itself when it hears a no, and that must
			// not turn it back on. An older build's own no stays "no", so its
			// Allow still works.
			if c.State == "off" || state == "off" || c.After != nil {
				c.State = "off"
			}
			// Chosen now: the early writers' yes never comes over it.
			if _, err := t.db.Exec(`DELETE FROM allow_backfill WHERE account = ?`, account); err != nil {
				return t.fail(f, "team_consent", err)
			}
		case state == "off" && c.After == nil:
			return nil // told, it would only send its yes once more
		case state == "off" && *c.After < at:
			// Its phone had not heard of the no: it hears it now.
			return t.tellConsent(ctx, "consent-news-"+in.Header.ClientID.String(), account, device, implied)
		}
		if c.State == "off" && state == "off" && epoch <= at {
			// The same no once more: the record stays, so an Allow that knew
			// of it still counts.
			return t.tellConsent(ctx, "consent-news-"+in.Header.ClientID.String(), account, device, implied)
		}
		// The newest record is always above the one before, whatever the
		// phones' clocks say (Codex r1). A yes over a yes keeps its own epoch.
		if epoch <= at && (c.State != "yes" || state != "yes") {
			epoch = at + 1
		}
	}
	if err := t.ai.SetConsent(ctx, account,
		AssistConsent{Provider: provider, State: c.State, CardV: *c.CardV, Epoch: epoch}); err != nil {
		// The assistant's own table could not be written: take the row again.
		return later(fmt.Errorf("team_consent: %w", err))
	}
	if c.State != "yes" {
		// A question waiting from before the withdrawal is not asked.
		if _, err := t.db.Exec(`DELETE FROM questions WHERE account = ? AND state != 'done'`, account); err != nil {
			return t.fail(f, "team_consent", err)
		}
	}
	if implied != nil && c.Provider == autoProvider {
		return t.tellConsent(ctx, "consent-news-"+in.Header.ClientID.String(), account, "", implied)
	}
	return nil
}

// tellConsent tells one device, or every device of the account when device is
// "", its AI choice as it now stands, so a card open on another device folds.
func (t *Team) tellConsent(ctx context.Context, key, account, device string, implied AssistImplied) error {
	state, at, err := implied.ConsentState(ctx, account)
	if err != nil {
		return later(fmt.Errorf("team_consent: %w", err))
	}
	if err := t.sendConsentState(t.db, key, "consent", account, device, state, at, t.now().Add(consentStateTTL)); err != nil {
		return later(fmt.Errorf("team_consent: %w", err))
	}
	return nil
}

// consentStateTTL is how long the news of an AI choice may wait to be
// delivered: a phone that comes back later asks again when its chat opens.
const consentStateTTL = time.Hour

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

// tick runs on each pass of the receive loop: a worker's fatal error, the
// replica gate and the acknowledgement it holds back, the outbox and the
// daily work. The mail and the assistant run in workers (team_work.go).
func (t *Team) tick(ctx context.Context, f *Friend) error {
	select {
	case err := <-t.fatalCh:
		f.saveFailed(err)
	default:
	}
	if fatal.isStopping() {
		return nil
	}
	if t.gate != nil {
		// The gate's own worker reads the replica (team_work.go); the loop
		// only says whether it waits for it, and acknowledges behind it.
		t.gate.want.Store(len(f.saved) > 0)
		if time.Since(t.ackTried) >= 250*time.Millisecond {
			t.ackTried = time.Now()
			if err := f.ackPending(ctx); err != nil {
				return err
			}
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
