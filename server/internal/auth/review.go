package auth

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/ratelimit"
)

// Review sign-in (docs/decisions.md, "App Review: the review accounts";
// messages-auth §4A). App Review cannot read an inbox of ours, so each review
// address takes a fixed 6-digit code set on the service. Everything else is the
// email flow, its limits included. On top:
//
//   - nothing is ever emailed to a review address, and no random code is made
//     for it;
//   - the code works only for an account `plain-server review setup` made and
//     marked (email_identities.review). It never creates an account or signs in
//     to anyone else's, even when the setting names one by mistake;
//   - every review address shares one budget of wrong codes a day across all
//     sources (limReviewFail);
//   - every issue, sign-in, wrong code and lockout is logged with the kind
//     "review_sign_in", never the address or the code.

// ReviewSignIn is one review address and its fixed code (config.Review).
type ReviewSignIn struct {
	Role  string // "reviewer" or "team"
	Email string // normalized
	Code  string
}

// limReviewFail: wrong review codes a day, per review address, all sources and
// purposes together.
var limReviewFail = ratelimit.Rule{Bucket: "review_fail", Limit: 10, Window: 24 * time.Hour}

// reviewSignIn is the review entry of a normalized address.
func (s *Service) reviewSignIn(email string) (ReviewSignIn, bool) {
	for _, r := range s.Cfg.Review {
		if r.Email == email {
			return r, true
		}
	}
	return ReviewSignIn{}, false
}

// ReviewSignIns are the configured review addresses, for the ops command.
func (s *Service) ReviewSignIns() []ReviewSignIn { return s.Cfg.Review }

func (s *Service) reviewFailKey(email string) []byte {
	return s.emailKey("review\x00fail\x00" + email)
}

// reviewMarked reports whether the address's account was made by the
// review command. No account: false.
func reviewMarked(ctx context.Context, q interface {
	QueryRow(context.Context, string, ...any) pgx.Row
}, email string) (bool, error) {
	var marked bool
	err := q.QueryRow(ctx, `SELECT review FROM email_identities WHERE email = $1`, email).Scan(&marked)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	return marked, err
}

func (s *Service) reviewLog(level slog.Level, msg string, r ReviewSignIn, purpose string) {
	s.Log.Log(context.Background(), level, msg, slog.String("kind", "review_sign_in"), slog.String("role", r.Role), slog.String("purpose", purpose))
}
