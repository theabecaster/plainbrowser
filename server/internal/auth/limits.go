package auth

import (
	"context"
	"errors"
	"net/http"
	"time"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// The rows of auth §11.
var (
	limBeginMin     = ratelimit.Rule{Bucket: "auth_begin_min", Limit: 30, Window: time.Minute}
	limBeginDay     = ratelimit.Rule{Bucket: "auth_begin_day", Limit: 300, Window: 24 * time.Hour}
	limFinishMin    = ratelimit.Rule{Bucket: "auth_finish_min", Limit: 10, Window: time.Minute}
	limFinishFail   = ratelimit.Rule{Bucket: "auth_finish_fail", Limit: 30, Window: time.Hour}
	limCredFail     = ratelimit.Rule{Bucket: "passkey_fail", Limit: 10, Window: time.Hour}
	limCreatedAddr  = ratelimit.Rule{Bucket: "accounts_addr", Limit: 5, Window: 24 * time.Hour}
	limCreatedAll   = ratelimit.Rule{Bucket: "accounts_all", Limit: 500, Window: 24 * time.Hour}
	limInviteSub    = ratelimit.Rule{Bucket: "invite_fail_sub", Limit: 5, Window: time.Hour}
	limInviteAddr   = ratelimit.Rule{Bucket: "invite_fail_addr", Limit: 20, Window: time.Hour}
	limInviteDay    = ratelimit.Rule{Bucket: "invite_fail_day", Limit: 500, Window: 24 * time.Hour}
	limHandleChkMin = ratelimit.Rule{Bucket: "handle_check_min", Limit: 30, Window: time.Minute}
	limHandleChkDay = ratelimit.Rule{Bucket: "handle_check_day", Limit: 300, Window: 24 * time.Hour}
	limHandleSet    = ratelimit.Rule{Bucket: "handle_set", Limit: 10, Window: time.Hour}
	limReauth       = ratelimit.Rule{Bucket: "reauth", Limit: 10, Window: time.Hour}
	limMethodChange = ratelimit.Rule{Bucket: "method_change", Limit: 5, Window: 24 * time.Hour}
	limDelete       = ratelimit.Rule{Bucket: "account_delete", Limit: 3, Window: 24 * time.Hour}
	limAppleNotices = ratelimit.Rule{Bucket: "apple_notices", Limit: 60, Window: time.Minute}
	serviceKey      = []byte("service")
	redeemDelay     = 2 * time.Second
)

func (s *Service) addrKey(r *http.Request) []byte {
	return ratelimit.AddressKey(s.Cfg.RateKey, httpx.ClientAddr(r))
}

// hit counts one use against each rule, outside any transaction, before
// expensive work (auth §11).
func (s *Service) hit(ctx context.Context, key []byte, rules ...ratelimit.Rule) error {
	return ratelimit.HitAll(ctx, s.Pool, s.now(), key, rules...)
}

func (s *Service) check(ctx context.Context, rule ratelimit.Rule, key []byte) error {
	return ratelimit.Check(ctx, s.Pool, s.now(), rule, key)
}

// fail counts a failure in its own committed statement, so a rollback of
// the account transaction never erases it (auth §6.6).
func (s *Service) fail(ctx context.Context, rule ratelimit.Rule, key []byte) {
	if err := ratelimit.Add(context.WithoutCancel(ctx), s.Pool, s.now(), rule, key); err != nil {
		s.Log.Error("rate limit write failed", "bucket", rule.Bucket)
	}
}

// count counts one use in its own committed statement, without refusing:
// for a rule checked before the action and counted only once it happened.
func (s *Service) count(ctx context.Context, rule ratelimit.Rule, key []byte) {
	if err := ratelimit.Add(context.WithoutCancel(ctx), s.Pool, s.now(), rule, key); err != nil {
		s.Log.Error("rate limit write failed", "bucket", rule.Bucket)
	}
}

func accountKey(id ids.ID) []byte { return id[:] }

// finishGuard is the limit every sign-in, sign-up and finish endpoint
// shares: 10 a minute per address, and no more once the address has 30
// failures in the hour.
func (s *Service) finishGuard(ctx context.Context, r *http.Request) error {
	key := s.addrKey(r)
	if err := s.check(ctx, limFinishFail, key); err != nil {
		return err
	}
	return s.hit(ctx, key, limFinishMin)
}

// finishOutcome counts a refused finish against the address's "failures
// only" bucket: every 4xx refusal, whatever its status, except a request
// a rate limit already refused.
func (s *Service) finishOutcome(ctx context.Context, r *http.Request, err error) {
	var he *httpx.Error
	if errors.As(err, &he) && he.Status >= 400 && he.Status < 500 && he.Status != http.StatusTooManyRequests {
		s.finishFailed(ctx, r)
	}
}

// finishFailed counts a failed finish for the address.
func (s *Service) finishFailed(ctx context.Context, r *http.Request) {
	s.fail(ctx, limFinishFail, s.addrKey(r))
}

// finishBody reads a finish endpoint's body. A body that cannot be decoded
// is a refused finish like any other: it counts against the address's
// failure limit, and once that limit is reached it is refused by it.
func (s *Service) finishBody(w http.ResponseWriter, r *http.Request, v any) error {
	err := body(w, r, v)
	if err == nil {
		return nil
	}
	ctx := r.Context()
	if limited := s.check(ctx, limFinishFail, s.addrKey(r)); limited != nil {
		return limited
	}
	s.finishFailed(ctx, r)
	return err
}
