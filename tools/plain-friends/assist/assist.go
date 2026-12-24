// Package assist is layer 2 of Plain Team (docs/research/team-friend-design.md
// §4.5, §18): one call to a cheap cloud model per question, grounded in the
// three help articles the bot's own search found, with structured output and
// output checks in code. The bot core calls Service.Handle; the eval harness
// (cmd/plain-team-eval) calls the same Answer function, so a provider switch
// is judged by the same numbers.
//
// Nothing in this package is secret except the provider key, which is read
// from the environment and never logged, stored or sent anywhere but the
// provider's own endpoint.
package assist

import (
	"context"
	"errors"
	"fmt"
	"time"
)

// Reply kinds, the eval's kinds (§18; the eval's passOn is KindReport).
const (
	KindAnswer    = "answer"
	KindClarify   = "clarify"
	KindUnknown   = "unknown"
	KindOffTopic  = "offTopic"
	KindSafety    = "safety"
	KindReport    = "report"
	KindIdentity  = "identity"
	KindSmallTalk = "smalltalk"
)

// Kinds lists every kind the model may return, in schema order.
var Kinds = []string{KindAnswer, KindClarify, KindUnknown, KindOffTopic, KindSafety, KindReport, KindIdentity, KindSmallTalk}

// OfferReport asks the app to show the Send to Abe card under the answer.
const OfferReport = "report"

// noneValue stands for "no place" and "no offer" in the schema's enums, so
// every member is required and no provider has to support nullable enums.
const noneValue = "none"

// Fixed limits from the design (§4.5). They are not configuration: changing
// one changes what the eval measured.
const (
	MaxOutputTokens  = 400                     // max_tokens on every call
	CallDeadline     = 7500 * time.Millisecond // whole answer, retry included (4.5 s before the app's 9 s wait, lead batch 9)
	RetryMinimumLeft = 2 * time.Second         // retry a 429/5xx only with this much left
	MaxQuestionChars = 500                     // team_q text limit (§18)
	MaxReplyChars    = 350                     // longer replies are refused
	MaxThreadTurns   = 6                       // AI thread: turns kept
	MaxThreadTokens  = 2000                    // AI thread: estimated tokens kept
	ThreadLifetime   = 24 * time.Hour          // AI thread rows are deleted after this
	TopArticles      = 3                       // articles sent per question
)

// Turn is one message of the person's AI thread. Role is "user" or
// "assistant"; the last turn of a Request is the question being answered.
type Turn struct {
	Role string
	Text string
}

// Article is one help article as the model sees it.
type Article struct {
	ID     string
	Title  string
	Place  string // catalog id, or "" for none
	Kind   string
	Answer string // the article's short answer, in the request's language
	Body   string // the whole article, in the request's language
}

// Request is everything one answer is made from (§18).
type Request struct {
	Turns []Turn
	// Abe is the owner's own replies in this chat, oldest first: the <abe>
	// block, for consented accounts only (service.go).
	Abe      []string
	Articles []Article
	// Map is the app map's rows for this question (map.go, MapFor): the
	// <map> block.
	Map    []MapRow
	Places []string // the places the reply may name: the articles' places
	Lang   string   // "en", "es"
	// OffTopicOK is Help.Impersonal of the question as the person wrote it:
	// only then may the reply be the off-topic line (Check). BuildRequest
	// sets it from the text it gets; Service.Handle sets it from the text
	// before providerText, whose flattening joins clauses (Codex r23).
	OffTopicOK bool
	// SafetyID is the asker's safety identifier (grade.go, SafetyID): sent
	// as OpenAI's safety_identifier, never in the prompt; "" sends none.
	SafetyID string
	// Releases is the person's version and the newer builds' note lines
	// (releases.go); empty for a build the notes cannot place.
	Releases Releases
	// Device details on request (device.go). DeviceOn: the feature is on, so
	// the instructions carry its section. DeviceAsk: kind device is offered
	// for this question (in the schema). Device: the shared details' block,
	// or the Not Now block, shown before the question; "" for none.
	DeviceOn  bool
	DeviceAsk bool
	Device    string
	// Flow is the troubleshooting flow open in the thread before this answer
	// (flow.go): its article is pinned first, and the <flow> tag says how
	// many questions it asked. Nil for none.
	Flow *Flow
	// flowBase is the newest answer's open flow as read (openFlow; nil for
	// none); flowGuard: it was read from the stored thread, so the answer's
	// write checks it is still the open flow (flowWrite). Never in the prompt.
	flowBase  *Flow
	flowGuard bool
	// Known is the titles of the problems the team already knows about
	// (known.go): the <known> block. Empty for none.
	Known []string
}

// Usage is what the provider billed for one answer, retry included.
type Usage struct {
	In           int // input tokens, cached and cache-write ones included
	CachedIn     int // input tokens read from the provider's cache
	CacheWriteIn int // input tokens written to the provider's cache
	Out          int // output tokens, reasoning included
}

// Reply is the model's structured answer (§18). Place and Offer are "" when
// the model chose none.
type Reply struct {
	Kind  string
	Text  string
	Place string
	Offer string
	// Reason is a device ask's reason (device.go); "" for every other kind.
	Reason string
	Usage  Usage // the usage every attempt reported, retry included
	// Unknown counts attempts whose usage the provider did not report (an
	// error status, a timeout, a response without usage). The service keeps
	// the worst case reserved for each.
	Unknown int
}

// Answerer is one provider and model. Answer makes one structured call under
// the context's deadline, with at most one retry (see call.go).
type Answerer interface {
	Answer(ctx context.Context, req Request) (Reply, error)
	Provider() string
	Model() string
}

// ErrRefused means the provider declined (a refusal stop reason or a safety
// block). The bot sends nothing; the app shows layer 1.
var ErrRefused = errors.New("assist: provider refused")

// ErrMalformed means the provider answered with something that is not the
// schema's JSON. The bot sends nothing.
var ErrMalformed = errors.New("assist: malformed reply")

// StatusError is a provider HTTP error. Usage is unknown for these. It holds
// the status and the provider's request id only: an error body can echo the
// person's words, so it is never kept or logged.
type StatusError struct {
	Provider  string
	Status    int
	RequestID string
}

func (e *StatusError) Error() string {
	if e.RequestID == "" {
		return fmt.Sprintf("assist: %s answered HTTP %d", e.Provider, e.Status)
	}
	return fmt.Sprintf("assist: %s answered HTTP %d (request %s)", e.Provider, e.Status, e.RequestID)
}

// retryable reports whether one retry may help: rate limited or a server error.
func (e *StatusError) retryable() bool {
	return e.Status == 429 || e.Status >= 500
}

// RefusalError carries the usage of a refused call, so the spend still settles.
type RefusalError struct {
	Usage  Usage
	Reason string
}

func (e *RefusalError) Error() string { return "assist: provider refused: " + e.Reason }
func (e *RefusalError) Unwrap() error { return ErrRefused }
