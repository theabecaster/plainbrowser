package comments

import (
	"context"
	"time"

	"plainbrowser.com/server/internal/db"
)

// AttachMentions exposes attachMentions to the external tests, which need to
// run it apart from the read that loaded the comments (the snapshot test).
func (s *Service) AttachMentions(ctx context.Context, q db.Querier, list ...*Comment) error {
	return s.attachMentions(ctx, q, list...)
}

// SetCreated sets c's unexported stored posting time for tests that call
// AttachMentions directly.
func (c *Comment) SetCreated(t time.Time) *Comment {
	c.created = t
	return c
}
