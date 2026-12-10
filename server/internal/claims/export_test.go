package claims

import (
	"context"

	"plainbrowser.com/server/internal/ids"
)

// ApplyForTest runs one check of host and applies it under lease seq.
func ApplyForTest(s *Service, ctx context.Context, host string, seq int64) error {
	return s.apply(ctx, host, seq, s.Checker.Check(ctx, host), ids.Nil)
}
