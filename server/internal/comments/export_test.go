package comments

import (
	"context"

	"plainbrowser.com/server/internal/db"
)

// AttachMentions exposes attachMentions to the external tests, which need to
// run it apart from the read that loaded the comments (the snapshot test).
func (s *Service) AttachMentions(ctx context.Context, q db.Querier, list ...*Comment) error {
	return s.attachMentions(ctx, q, list...)
}
