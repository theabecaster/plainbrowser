package notices

// SetBetweenSteps runs f between a send's mark and its send (tests only).
func SetBetweenSteps(s *Service, f func()) { s.betweenSteps = f }
