package jobs

import "errors"

func asPG(err error, target *interface{ SQLState() string }) bool { return errors.As(err, target) }
