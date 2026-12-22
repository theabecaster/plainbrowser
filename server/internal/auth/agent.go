package auth

// The agents' account, @plain.dev (docs/messages-auth.md §4B): the agents
// on the owner's Mac write to the owner through it with the plain-dev CLI
// (tools/plain-friends, agent_*.go). Auth's part is its sign-in,
// POST /v1/auth/agent, Plain Team's sign-in with three differences:
//
//   - the server holds only the hash of the CLI's 32-byte secret
//     (PLAIN_AGENT_SECRET_HASH), never the secret, which stays in the Mac's
//     Keychain;
//   - every try counts, 5 an hour per source address and 5 an hour in all,
//     before anything is compared;
//   - every refusal is the same 401 agent_sign_in_refused: a wrong account,
//     secret or device, a malformed body, a banned account, an account
//     without the handle plain.dev (429 past the limits is the exception);
//   - its sessions get no re-authentication grant, so they can never link
//     a sign-in method; each is bound to the hash it was made under, so
//     they stop working the moment the sign-in is unset, and for good when
//     the secret changes (authenticateHash, agentMethod).
//
// With PLAIN_AGENT_ACCOUNT or PLAIN_AGENT_SECRET_HASH unset the route
// answers 404: unsetting either is the revoke. The account is made by
// `plain-server agent setup plain.dev` (ops/agent.go) and is nobody's
// friend until the owner accepts its request in the app.

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// AgentHandle is the agents' account's handle, reserved twice (handles
// rules 5 and 6), assigned only by `plain-server agent setup`.
const AgentHandle = "plain.dev"

var (
	limAgentAddr = ratelimit.Rule{Bucket: "agent_sign_in_addr", Limit: 5, Window: time.Hour}
	limAgentAll  = ratelimit.Rule{Bucket: "agent_sign_in_all", Limit: 5, Window: time.Hour}

	errAgentRefused = httpx.E(http.StatusUnauthorized, "agent_sign_in_refused", "the sign-in was refused")
)

// AgentSecretHash is the form of the CLI's secret the server keeps
// (PLAIN_AGENT_SECRET_HASH): SHA-256 over a label and the secret. The CLI
// computes the same value and prints it once, at provisioning.
func AgentSecretHash(secret []byte) []byte {
	h := sha256.Sum256(append([]byte("plain.agent.secret\x00"), secret...))
	return h[:]
}

type agentSignInRequest struct {
	AccountID ids.ID `json:"account_id"`
	DeviceID  ids.ID `json:"device_id"`
	Secret    B64    `json:"secret"`
}

// HandleAgentSignIn is POST /v1/auth/agent {"account_id", "device_id",
// "secret"}. It answers SignedIn as the team sign-in does (a live device of
// the account: bound at once; a device id never seen: unbound, to enroll
// it), 401 agent_sign_in_refused for anything else, 429 past the limits,
// 404 when the agents' account is not configured.
func (s *Service) HandleAgentSignIn(w http.ResponseWriter, r *http.Request) error {
	if s.Cfg.AgentAccount == ids.Nil || len(s.Cfg.AgentSecretHash) != 32 {
		return httpx.ErrNotFound
	}
	ctx := r.Context()
	if err := s.hit(ctx, s.addrKey(r), limAgentAddr); err != nil {
		s.agentLog(slog.LevelWarn, "agent sign-in refused", "rate_limited", ids.Nil)
		return err
	}
	if err := s.hit(ctx, serviceKey, limAgentAll); err != nil {
		s.agentLog(slog.LevelWarn, "agent sign-in refused", "rate_limited_all", ids.Nil)
		return err
	}
	var req agentSignInRequest
	if err := body(w, r, &req); err != nil {
		s.agentLog(slog.LevelWarn, "agent sign-in refused", "malformed", ids.Nil)
		return errAgentRefused
	}
	out, reason, err := s.agentSignIn(ctx, &req)
	if err != nil {
		s.agentLog(slog.LevelWarn, "agent sign-in refused", reason, ids.Nil)
		var he *httpx.Error
		if errors.As(err, &he) && he.Status >= 400 && he.Status < 500 {
			return errAgentRefused
		}
		return err
	}
	s.agentLog(slog.LevelInfo, "agent sign-in", reason, s.Cfg.AgentAccount)
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// agentLog logs a try: its outcome, and the account only once it signed
// in. Never the secret, the device or the address.
func (s *Service) agentLog(level slog.Level, msg, outcome string, account ids.ID) {
	attrs := []any{slog.String("kind", "agent_sign_in"), slog.String("outcome", outcome)}
	if account != ids.Nil {
		attrs = append(attrs, slog.String("account", account.String()))
	}
	s.Log.Log(context.Background(), level, msg, attrs...)
}

func (s *Service) agentSignIn(ctx context.Context, req *agentSignInRequest) (*signedIn, string, error) {
	// Both checks run whatever the first found, so the time does not tell
	// which part was wrong.
	given := AgentSecretHash(req.Secret)
	secretOK := subtle.ConstantTimeCompare(given, s.Cfg.AgentSecretHash) == 1 && len(req.Secret) == 32
	accountOK := subtle.ConstantTimeCompare(req.AccountID[:], s.Cfg.AgentAccount[:]) == 1
	if !secretOK || !accountOK {
		return nil, "wrong_secret", errAgentRefused
	}
	if req.DeviceID == ids.Nil {
		return nil, "malformed", errAgentRefused
	}
	return s.botSession(ctx, s.Cfg.AgentAccount, AgentHandle, req.DeviceID, s.agentMethod(), errAgentRefused)
}

// agentMethod is the auth_method of an agents' session: "agent:" and the
// first 8 bytes of the hash it was made under, in hex (the hash is not a
// secret). A session works only while the server holds that same hash for
// its account (authenticateHash), so a new secret ends every older session
// for good, and an unset one ends them while it is unset.
func (s *Service) agentMethod() string {
	return agentMethodPrefix + hex.EncodeToString(s.Cfg.AgentSecretHash[:8])
}

const agentMethodPrefix = "agent:"

// agentSessionLive reports whether an agents' session may still be used.
func (s *Service) agentSessionLive(method string, account ids.ID) bool {
	return s.Cfg.AgentAccount != ids.Nil && len(s.Cfg.AgentSecretHash) == 32 &&
		account == s.Cfg.AgentAccount && method == s.agentMethod()
}
