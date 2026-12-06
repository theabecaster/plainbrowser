package devices

import "context"

// HistoryCheck reports "history_space" once the history logs of every
// account hold 80 % of the server's total cap (review round 2): past the cap
// every upload answers history_full, so the owner hears first and raises
// the cap or the volume.
func (s *Service) HistoryCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		_, total := s.historyCaps()
		var used int64
		if err := s.Pool.QueryRow(ctx, `SELECT coalesce(sum(bytes), 0)::bigint FROM history_logs`).Scan(&used); err != nil {
			return nil // the "db" check reports a database that does not answer
		}
		if used*5 >= total*4 {
			return []string{"history_space"}
		}
		return nil
	}
}
