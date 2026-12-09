package retry

import (
	"context"
	"time"
)

func nextDelay(delay, maximum time.Duration) time.Duration {
	if delay >= maximum-delay {
		return maximum
	}
	return delay * 2
}

func wait(ctx context.Context, delay time.Duration) error {
	if delay == 0 {
		return ctx.Err()
	}

	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
