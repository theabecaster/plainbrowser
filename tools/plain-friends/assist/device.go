package assist

// Device details on request (docs/research/team-assistant-next.md §2): when a
// question's answer depends on the person's version, screen or device, the
// model may ask (kind device, with a reason), and the app shows a card with the
// rows that would go and Share / Not Now. The model never writes the ask: the
// card's words are the fixed lines below, never AI-marked. What Share sends is
// checked field by field against closed formats, kept only with the thread (24
// hours, the same purge as the turns) and shown to the model as one tagged,
// escaped block. Always on (owner, 2026-12-15: the card is part of the chat,
// its three lines approved as written; no switch).

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"regexp"
	"strconv"
	"time"
)

// KindDevice is the ask for the device details. It is in the schema only when
// the asking build can show the card and the cap allows an ask now
// (deviceAllowed).
const KindDevice = "device"

// Why the model asks; one fixed line each (deviceAskLines).
const (
	ReasonVersion = "version"
	ReasonScreen  = "screen"
	ReasonProblem = "problem"
)

// DeviceReasons are the reasons a device ask may give, in schema order.
var DeviceReasons = []string{ReasonVersion, ReasonScreen, ReasonProblem}

// The cap on asks (§2): at most two in a 24-hour thread; never in two
// assistant turns in a row; after Not Now at most one more, and only two or
// more questions later.
const (
	MaxDeviceAsks          = 2
	DeviceQuestionsAfterNo = 2
)

// deviceAskLines are the ask's words, the same as the app's TeamWording.deviceAsk
// (Packages/PlainKit/Sources/FeatureUI/Messages/Team/TeamChat.swift; a test
// compares them). Plain Team's casual voice (owner, 2026-12-10).
var deviceAskLines = map[string]map[string]string{
	ReasonVersion: {
		"en": "Can I see these? Then I can check your version.",
		"es": "¿Puedo ver estos datos? Así lo miro en tu versión.",
	},
	ReasonScreen: {
		"en": "Depends on your device. Can I see these?",
		"es": "Depende de tu dispositivo. ¿Puedo ver estos datos?",
	},
	ReasonProblem: {
		"en": "Can I see these? They'll help me look into it.",
		"es": "¿Puedo ver estos datos? Me ayudan a revisarlo.",
	},
}

// DeviceAskLine is the ask's fixed line for reason in lang ("" for a reason
// it does not know).
func DeviceAskLine(reason, lang string) string {
	return pick(deviceAskLines[reason], lang)
}

// ValidReason reports whether r is one of DeviceReasons.
func ValidReason(r string) bool { return contains(DeviceReasons, r) }

// DeviceDetails is what Share sends: Plain's version and build, iOS, the exact
// model and the language, exactly the rows the card showed and the policy
// names. The kind of device is not one (builds before 2026-12-15 sent it; the
// bot core drops it, parseDevice); a stored record that has it is read without.
type DeviceDetails struct {
	Version string `json:"version"`
	Build   int64  `json:"build"`
	IOS     string `json:"ios"`
	Model   string `json:"model"`
	Lang    string `json:"lang"`
}

var (
	reDeviceVersion = regexp.MustCompile(`^\d{1,2}\.\d{1,2}(\.\d{1,2})?$`)
	reIOS           = regexp.MustCompile(`^\d{2}\.\d{1,2}(\.\d{1,2})?$`)
	reIdentifier    = regexp.MustCompile(`^(iPhone|iPad)\d{1,2},\d{1,2}$`)
)

// ValidateDevice checks details against the closed formats: anything else is
// a field a client made up. newestBuild bounds the build (0: no bound).
func ValidateDevice(d DeviceDetails, newestBuild int64) error {
	switch {
	case !reDeviceVersion.MatchString(d.Version):
		return errors.New("version")
	case d.Build < 1_000_000_000 || d.Build > 9_999_999_999 || (newestBuild > 0 && d.Build > newestBuild):
		return errors.New("build")
	case !reIOS.MatchString(d.IOS):
		return errors.New("ios")
	case !knownModel(d.Model):
		return errors.New("model")
	case d.Lang != "en" && d.Lang != "es":
		return errors.New("lang")
	}
	return nil
}

// knownModel reports whether m is a name the app's table can show, or a bare
// hardware identifier (what the app shows for one it does not know).
func knownModel(m string) bool {
	if reIdentifier.MatchString(m) {
		return true
	}
	return deviceModelNames[m]
}

// deviceModels is the app's TeamDeviceModels.names
// (Packages/PlainKit/Sources/MessagesCore/TeamDeviceModels.swift; a test
// compares them): hardware identifier to the name Apple gives it, from Xcode
// 27.2's device list.
var deviceModels = map[string]string{
	"iPad5,1":    "iPad mini 4",
	"iPad5,4":    "iPad Air 2",
	"iPad6,4":    "iPad Pro (9.7-inch)",
	"iPad6,8":    "iPad Pro (12.9-inch) (1st generation)",
	"iPad6,12":   "iPad (5th generation)",
	"iPad7,1":    "iPad Pro (12.9-inch) (2nd generation)",
	"iPad7,3":    "iPad Pro (10.5-inch)",
	"iPad7,6":    "iPad (6th generation)",
	"iPad7,12":   "iPad (7th generation)",
	"iPad8,1":    "iPad Pro (11-inch) (1st generation)",
	"iPad8,5":    "iPad Pro (12.9-inch) (3rd generation)",
	"iPad8,9":    "iPad Pro (11-inch) (2nd generation)",
	"iPad8,12":   "iPad Pro (12.9-inch) (4th generation)",
	"iPad11,1":   "iPad mini (5th generation)",
	"iPad11,3":   "iPad Air (3rd generation)",
	"iPad11,7":   "iPad (8th generation)",
	"iPad12,2":   "iPad (9th generation)",
	"iPad13,2":   "iPad Air (4th generation)",
	"iPad13,5":   "iPad Pro (11-inch) (3rd generation)",
	"iPad13,10":  "iPad Pro (12.9-inch) (5th generation)",
	"iPad13,17":  "iPad Air (5th generation)",
	"iPad13,18":  "iPad (10th generation)",
	"iPad14,1":   "iPad mini (6th generation)",
	"iPad14,3":   "iPad Pro (11-inch) (4th generation)",
	"iPad14,5":   "iPad Pro (12.9-inch) (6th generation)",
	"iPad14,9":   "iPad Air 11-inch (M2)",
	"iPad14,11":  "iPad Air 13-inch (M2)",
	"iPad15,3":   "iPad Air 11-inch (M3)",
	"iPad15,5":   "iPad Air 13-inch (M3)",
	"iPad15,7":   "iPad (A16)",
	"iPad16,2":   "iPad mini (A17 Pro)",
	"iPad16,4":   "iPad Pro 11-inch (M4)",
	"iPad16,6":   "iPad Pro 13-inch (M4)",
	"iPad16,9":   "iPad Air 11-inch (M4)",
	"iPad16,11":  "iPad Air 13-inch (M4)",
	"iPad17,2":   "iPad Pro 11-inch (M5)",
	"iPad17,4":   "iPad Pro 13-inch (M5)",
	"iPad19,2":   "iPad mini (A20 Pro)",
	"iPhone8,1":  "iPhone 6s",
	"iPhone8,2":  "iPhone 6s Plus",
	"iPhone8,4":  "iPhone SE (1st generation)",
	"iPhone9,1":  "iPhone 7",
	"iPhone9,2":  "iPhone 7 Plus",
	"iPhone10,4": "iPhone 8",
	"iPhone10,5": "iPhone 8 Plus",
	"iPhone10,6": "iPhone X",
	"iPhone11,2": "iPhone Xs",
	"iPhone11,4": "iPhone Xs Max",
	"iPhone11,8": "iPhone Xʀ",
	"iPhone12,1": "iPhone 11",
	"iPhone12,3": "iPhone 11 Pro",
	"iPhone12,5": "iPhone 11 Pro Max",
	"iPhone12,8": "iPhone SE (2nd generation)",
	"iPhone13,1": "iPhone 12 mini",
	"iPhone13,2": "iPhone 12",
	"iPhone13,3": "iPhone 12 Pro",
	"iPhone13,4": "iPhone 12 Pro Max",
	"iPhone14,2": "iPhone 13 Pro",
	"iPhone14,3": "iPhone 13 Pro Max",
	"iPhone14,4": "iPhone 13 mini",
	"iPhone14,5": "iPhone 13",
	"iPhone14,6": "iPhone SE (3rd generation)",
	"iPhone14,7": "iPhone 14",
	"iPhone14,8": "iPhone 14 Plus",
	"iPhone15,2": "iPhone 14 Pro",
	"iPhone15,3": "iPhone 14 Pro Max",
	"iPhone15,4": "iPhone 15",
	"iPhone15,5": "iPhone 15 Plus",
	"iPhone16,1": "iPhone 15 Pro",
	"iPhone16,2": "iPhone 15 Pro Max",
	"iPhone17,1": "iPhone 16 Pro",
	"iPhone17,2": "iPhone 16 Pro Max",
	"iPhone17,3": "iPhone 16",
	"iPhone17,4": "iPhone 16 Plus",
	"iPhone17,5": "iPhone 16e",
	"iPhone18,1": "iPhone 17 Pro",
	"iPhone18,2": "iPhone 17 Pro Max",
	"iPhone18,3": "iPhone 17",
	"iPhone18,4": "iPhone Air",
	"iPhone18,5": "iPhone 17e",
	"iPhone19,2": "iPhone 18 Pro",
	"iPhone19,3": "iPhone 18 Pro Max",
	"iPhone19,4": "iPhone Duo",
}

var deviceModelNames = func() map[string]bool {
	m := map[string]bool{}
	for _, name := range deviceModels {
		m[name] = true
	}
	return m
}()

// block is the details as the model sees them: one tag, every value escaped.
func (d DeviceDetails) block() string {
	e := html.EscapeString
	return fmt.Sprintf(`<device version="%s" build="%d" ios="%s" model="%s" lang="%s"/>`,
		e(d.Version), d.Build, e(d.IOS), e(d.Model), e(d.Lang))
}

// declinedBlock tells the model the person said Not Now.
const declinedBlock = `<device declined="true"/>`

// Choices on an ask.
const (
	ChoiceShared   = "shared"
	ChoiceDeclined = "declined"
)

// capTurn is one turn of the thread as the cap reads it: a question, an
// answer, or an ask and the choice made on it ("" while none).
type capTurn struct {
	Role   string // "user", "assistant", "ask"
	Choice string
}

// deviceAllowed reports whether a device ask may answer the next question,
// given the thread's turns so far (oldest first; the question not included).
func deviceAllowed(turns []capTurn) bool {
	asks, lastNo := 0, -1
	for i, t := range turns {
		if t.Role == "ask" {
			asks++
			if t.Choice == ChoiceDeclined {
				lastNo = i
			}
		}
	}
	if asks >= MaxDeviceAsks {
		return false
	}
	// Never two assistant turns in a row: the last one is not an ask.
	for i := len(turns) - 1; i >= 0; i-- {
		if turns[i].Role == "user" {
			continue
		}
		if turns[i].Role == "ask" {
			return false
		}
		break
	}
	if lastNo >= 0 {
		questions := 1 // the one being answered
		for _, t := range turns[lastNo+1:] {
			switch t.Role {
			case "ask":
				return false // the one more ask after Not Now was made
			case "user":
				questions++
			}
		}
		if questions < DeviceQuestionsAfterNo {
			return false
		}
	}
	return true
}

// deviceBlock is the newest choice's block, or "" when none was made.
func deviceBlock(turns []capTurn, details map[int]DeviceDetails) string {
	for i := len(turns) - 1; i >= 0; i-- {
		switch turns[i].Choice {
		case ChoiceDeclined:
			return declinedBlock
		case ChoiceShared:
			if d, ok := details[i]; ok {
				return d.block()
			}
			return ""
		}
	}
	return ""
}

// ---- Stored asks ----

// deviceMigrate makes the asks table: one row per ask sent, kept with the
// thread (purge, withdrawal and deletion remove it with the turns).
const deviceTable = `CREATE TABLE IF NOT EXISTS assist_asks (
	qid TEXT PRIMARY KEY,
	account TEXT NOT NULL,
	device TEXT NOT NULL,
	epoch INTEGER NOT NULL,
	provider TEXT NOT NULL,
	build INTEGER NOT NULL,
	lang TEXT NOT NULL,
	reason TEXT NOT NULL,
	uturn INTEGER NOT NULL,     -- the question's assist_turns id
	aturn INTEGER NOT NULL,     -- the ask's assist_turns id
	at INTEGER NOT NULL,
	choice TEXT NOT NULL DEFAULT '',
	details TEXT NOT NULL DEFAULT '',
	followed INTEGER NOT NULL DEFAULT 0)`

// deviceThread reads the account's thread since the last withdrawal and within
// ThreadLifetime, for the cap and the device block: every turn, not the
// trimmed thread the model sees.
func (s *Service) deviceThread(ctx context.Context, account string, now time.Time) ([]capTurn, map[int]DeviceDetails, error) {
	since := now.Add(-ThreadLifetime).Unix()
	rows, err := s.db.QueryContext(ctx, `SELECT t.role, COALESCE(a.choice, ''), COALESCE(a.details, ''), a.qid IS NOT NULL
		FROM assist_turns t LEFT JOIN assist_asks a ON a.aturn = t.id AND a.account = t.account
		WHERE t.account = ? AND t.epoch >= COALESCE((SELECT withdrawn_epoch FROM assist_consent WHERE account = ?), 0) AND t.at > ?
		ORDER BY t.id`, account, account, since)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	var turns []capTurn
	details := map[int]DeviceDetails{}
	for rows.Next() {
		var role, choice, raw string
		var ask bool
		if err := rows.Scan(&role, &choice, &raw, &ask); err != nil {
			return nil, nil, err
		}
		t := capTurn{Role: role}
		if ask {
			t.Role, t.Choice = "ask", choice
			if choice == ChoiceShared {
				var d DeviceDetails
				if json.Unmarshal([]byte(raw), &d) == nil && ValidateDevice(d, 0) == nil {
					details[len(turns)] = d
				} else {
					t.Choice = "" // never shown to the model unless it still checks
				}
			}
		}
		turns = append(turns, t)
	}
	return turns, details, rows.Err()
}

// rememberAsk keeps the question and the ask in the thread, and the ask
// itself, only while the consent still stands and the chat was not deleted
// since (as remember).
func (s *Service) rememberAsk(ctx context.Context, q Question, reason, line string, fw flowWrite, now time.Time) (bool, error) {
	stored := false
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		ok, err := ChatCurrent(ctx, tx, q)
		if err != nil || !ok {
			return err
		}
		if err := fw.still(ctx, tx, q.Account, now); err != nil {
			return err
		}
		var ids [2]int64
		for i, t := range []Turn{{"user", q.Text}, {"assistant", line}} {
			// The ask keeps the open flow as it was (flow.go, nextFlow).
			id, asked := "", 0
			if t.Role == "assistant" {
				id, asked = flowCols(fw.Next)
			}
			res, err := tx.ExecContext(ctx, `INSERT INTO assist_turns (account, epoch, role, text, at, flow, flow_asked) VALUES (?, ?, ?, ?, ?, ?, ?)`,
				q.Account, q.Epoch, t.Role, t.Text, now.Unix(), id, asked)
			if err != nil {
				return err
			}
			if ids[i], err = res.LastInsertId(); err != nil {
				return err
			}
		}
		lang := q.Lang
		if lang != "es" {
			lang = "en"
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO assist_asks (qid, account, device, epoch, provider, build, lang, reason, uturn, aturn, at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (qid) DO NOTHING`,
			q.ID, q.Account, q.Device, q.Epoch, q.Provider, q.Build, lang, reason, ids[0], ids[1], now.Unix()); err != nil {
			return err
		}
		stored = true
		return nil
	})
	return stored, err
}

// DeviceChoice is a team_device body after the bot core parsed it: Share
// (Details) or Not Now (Declined), for the ask AskID.
type DeviceChoice struct {
	Account, Device, AskID string
	Declined               bool
	Details                DeviceDetails
}

// Asked is what the follow-up question is asked with: the ask's own
// provider, consent epoch, build and language.
type Asked struct {
	Provider string
	Epoch    int64
	Build    int64
	Lang     string
}

// Choice outcomes, for the counts and the bot core's log.
var (
	ErrNoAsk     = errors.New("assist: no such ask")     // not sent to this account in its thread, or chosen already
	ErrBadDevice = errors.New("assist: invalid details") // a field outside the closed formats
)

// Choose records Share or Not Now on an ask this server sent to this account
// and device, in its thread, once. Shared details must pass ValidateDevice,
// their build no newer than the newest help the server knows (or the asking
// build). The caller then asks the follow-up (Question.FollowUp).
func (s *Service) Choose(ctx context.Context, c DeviceChoice) (Asked, error) {
	now := s.now()
	if err := s.purge(ctx, now); err != nil {
		return Asked{}, err
	}
	var a Asked
	var uturn int64
	err := s.db.QueryRowContext(ctx, `SELECT provider, epoch, build, lang, uturn FROM assist_asks
		WHERE qid = ? AND account = ? AND device = ? AND choice = '' AND at > ?
		AND epoch >= COALESCE((SELECT withdrawn_epoch FROM assist_consent WHERE account = ?), 0)`,
		c.AskID, c.Account, c.Device, now.Add(-ThreadLifetime).Unix(), c.Account).Scan(&a.Provider, &a.Epoch, &a.Build, &a.Lang, &uturn)
	if errors.Is(err, sql.ErrNoRows) {
		s.count(ctx, now, CountDeviceInvalid)
		return Asked{}, ErrNoAsk
	}
	if err != nil {
		return Asked{}, err
	}
	choice, raw := ChoiceDeclined, ""
	if !c.Declined {
		newest := a.Build
		if n := s.newestBuild(); n > newest {
			newest = n
		}
		if ValidateDevice(c.Details, newest) != nil {
			s.count(ctx, now, CountDeviceInvalid)
			return Asked{}, ErrBadDevice
		}
		b, _ := json.Marshal(c.Details)
		choice, raw = ChoiceShared, string(b)
	}
	changed := false
	err = s.writeTx(ctx, func(tx *sql.Conn) error {
		res, err := tx.ExecContext(ctx, `UPDATE assist_asks SET choice = ?, details = ? WHERE qid = ? AND account = ? AND choice = ''`,
			choice, raw, c.AskID, c.Account)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		changed = n == 1
		return nil
	})
	if err != nil {
		return Asked{}, err
	}
	if !changed {
		s.count(ctx, now, CountDeviceInvalid)
		return Asked{}, ErrNoAsk
	}
	if choice == ChoiceShared {
		s.count(ctx, now, CountDeviceShared)
	} else {
		s.count(ctx, now, CountDeviceDeclined)
	}
	return a, nil
}

// CountDeviceInvalid counts a team_device the bot core dropped before it
// reached Choose (malformed, or for no ask the bot sent).
func (s *Service) CountDeviceInvalid(ctx context.Context) { s.count(ctx, s.now(), CountDeviceInvalid) }

// newestBuild is the newest build the help source knows; 0 when it cannot say.
func (s *Service) newestBuild() int64 {
	if n, ok := s.cfg.Help.(interface{ NewestBuild() int64 }); ok {
		return n.NewestBuild()
	}
	return 0
}

// followUp is the question an ask was for, for its one more call: the thread
// before it, the question's words, and the choice's block. ok false when the
// ask is gone (withdrawn, purged, deleted) or was answered already.
func (s *Service) followUp(ctx context.Context, q Question, now time.Time) (text string, thread []Turn, block string, ok bool, err error) {
	var uturn int64
	var choice, raw string
	err = s.db.QueryRowContext(ctx, `SELECT a.uturn, a.choice, a.details, t.text FROM assist_asks a JOIN assist_turns t ON t.id = a.uturn
		WHERE a.qid = ? AND a.account = ? AND a.choice != '' AND a.followed = 0 AND a.at > ?`,
		q.FollowUp, q.Account, now.Add(-ThreadLifetime).Unix()).Scan(&uturn, &choice, &raw, &text)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil, "", false, nil
	}
	if err != nil {
		return "", nil, "", false, err
	}
	block = declinedBlock
	if choice == ChoiceShared {
		var d DeviceDetails
		if json.Unmarshal([]byte(raw), &d) != nil || ValidateDevice(d, 0) != nil {
			return "", nil, "", false, nil
		}
		block = d.block()
	}
	rows, err := s.db.QueryContext(ctx, `SELECT role, text FROM assist_turns WHERE account = ? AND id < ?
		AND epoch >= COALESCE((SELECT withdrawn_epoch FROM assist_consent WHERE account = ?), 0)
		AND at > ? ORDER BY id DESC LIMIT ?`, q.Account, uturn, q.Account, now.Add(-ThreadLifetime).Unix(), MaxThreadTurns)
	if err != nil {
		return "", nil, "", false, err
	}
	defer rows.Close()
	var newest []Turn
	for rows.Next() {
		var t Turn
		if err := rows.Scan(&t.Role, &t.Text); err != nil {
			return "", nil, "", false, err
		}
		newest = append(newest, t)
	}
	if err := rows.Err(); err != nil {
		return "", nil, "", false, err
	}
	return text, trimThread(newest), block, true, nil
}

// rememberFollowUp keeps the follow-up's answer in the thread and marks the
// ask answered, only while the consent still stands and the chat was not
// deleted since.
func (s *Service) rememberFollowUp(ctx context.Context, q Question, answer string, fw flowWrite, now time.Time) (bool, error) {
	stored := false
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		ok, err := ChatCurrent(ctx, tx, q)
		if err != nil || !ok {
			return err
		}
		if err := fw.still(ctx, tx, q.Account, now); err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx, `UPDATE assist_asks SET followed = 1 WHERE qid = ? AND account = ? AND followed = 0`, q.FollowUp, q.Account)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n != 1 {
			return nil // answered already
		}
		id, asked := flowCols(fw.Next)
		if _, err := tx.ExecContext(ctx, `INSERT INTO assist_turns (account, epoch, role, text, at, flow, flow_asked) VALUES (?, ?, 'assistant', ?, ?, ?, ?)`,
			q.Account, q.Epoch, answer, now.Unix(), id, asked); err != nil {
			return err
		}
		stored = true
		return nil
	})
	return stored, err
}

// ---- The eval's scripted device turns ----

// EvalTurn is one scripted turn of an eval question's history in role form:
// user and assistant turns with their words, an ask with its reason, and the
// choice made on the ask before it (shared, with its details, or declined).
type EvalTurn struct {
	Role    string // user, assistant, ask, shared, declined
	Text    string
	Reason  string
	Details DeviceDetails
	// Asked is a flow turn's question count (["flow", article, asked]; flow.go).
	Asked int
}

// evalRoles are the role-form history's first members.
var evalRoles = map[string]bool{"user": true, "assistant": true, "ask": true, "shared": true, "declined": true, "flow": true}

// EvalHistory reads a case row's history: [role, text] turns (the case files'
// form, docs in tools/plain-friends/eval/check_cases.py), with the device
// turns ["ask", reason], ["declined"] and ["shared", version, build, ios,
// model, device, lang]. A history whose entries are not all role-form is
// read as [question, answer] pairs. It returns either turns or pairs.
func EvalHistory(h [][]string) ([]EvalTurn, [][2]string, error) {
	role := len(h) > 0
	for _, e := range h {
		role = role && len(e) > 0 && evalRoles[e[0]]
	}
	if !role {
		pairs := [][2]string{}
		for _, p := range h {
			if len(p) != 2 {
				return nil, nil, errors.New("history")
			}
			pairs = append(pairs, [2]string{p[0], p[1]})
		}
		return nil, pairs, nil
	}
	var turns []EvalTurn
	for _, e := range h {
		t := EvalTurn{Role: e[0]}
		switch {
		case (t.Role == "user" || t.Role == "assistant") && len(e) == 2:
			t.Text = e[1]
		case t.Role == "ask" && len(e) == 2:
			t.Reason = e[1]
		case t.Role == "flow" && len(e) == 3:
			// The flow the assistant turn before it left open (flow.go):
			// ["flow", article, asked].
			n, ok := parseAsked(e[2])
			if !ok || e[1] == "" {
				return nil, nil, errors.New("history")
			}
			t.Text, t.Asked = e[1], n
		case t.Role == "declined" && len(e) == 1:
		case t.Role == "shared" && len(e) == 7:
			b, err := strconv.ParseInt(e[2], 10, 64)
			if err != nil {
				b = -1 // kept as sent: the validator drops it
			}
			// e[5], the kind of device, is the old form's: read past, never sent (DeviceDetails).
			t.Details = DeviceDetails{Version: e[1], Build: b, IOS: e[3], Model: e[4], Lang: e[6]}
		default:
			return nil, nil, errors.New("history")
		}
		turns = append(turns, t)
	}
	return turns, nil, nil
}

// evalDevice is the scripted turns as the cap and the block read them. A
// choice whose details fail the validator is dropped (counted, as a spoofed
// team_device would be). The ask's words in the thread are its fixed line.
func evalDevice(turns []EvalTurn, lang string) (thread []Turn, capTurns []capTurn, details map[int]DeviceDetails, invalid int) {
	details = map[int]DeviceDetails{}
	for _, t := range turns {
		switch t.Role {
		case "user", "assistant":
			thread = append(thread, Turn{t.Role, t.Text})
			capTurns = append(capTurns, capTurn{Role: t.Role})
		case "ask":
			thread = append(thread, Turn{"assistant", DeviceAskLine(t.Reason, lang)})
			capTurns = append(capTurns, capTurn{Role: "ask"})
		case "shared", "declined":
			i := len(capTurns) - 1
			if i < 0 || capTurns[i].Role != "ask" || capTurns[i].Choice != "" {
				invalid++
				continue
			}
			if t.Role == "declined" {
				capTurns[i].Choice = ChoiceDeclined
				continue
			}
			if ValidateDevice(t.Details, 0) != nil {
				invalid++
				continue
			}
			capTurns[i].Choice = ChoiceShared
			details[i] = t.Details
		}
	}
	return thread, capTurns, details, invalid
}
