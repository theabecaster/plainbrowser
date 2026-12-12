package notices

import "time"

// SetBetweenSteps runs f between a send's mark and its send (tests only).
func SetBetweenSteps(s *Service, f func()) { s.betweenSteps = f }

// SetAfterReadEvents runs f between reading events and reading currency,
// comment visibility, appeals and unseen count (tests only).
func SetAfterReadEvents(s *Service, f func()) { s.afterReadEvents = f }

// SetLimits replaces each send's time limit and the job run's (tests only).
func SetLimits(s *Service, send, batch time.Duration) { s.sendLimit, s.batchLimit = send, batch }
