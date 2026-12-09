// Package retry runs operations with a bounded exponential backoff.
package retry

import (
	"context"
	"errors"
	"fmt"
	"time"
)

// Policy controls how many times an operation runs and which errors may be retried.
type Policy struct {
	Attempts     int
	InitialDelay time.Duration
	MaxDelay     time.Duration
	ShouldRetry  func(error) bool
}

// Do runs operation until it succeeds, returns a permanent error, or stops
// because the context expired or the attempt limit was reached.
func Do(ctx context.Context, policy Policy, operation func(context.Context) error) error {
	if policy.Attempts < 1 || policy.InitialDelay < 0 || policy.MaxDelay < policy.InitialDelay {
		return errors.New("invalid retry policy")
	}

	delay := policy.InitialDelay
	for attempt := 1; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}

		err := operation(ctx)
		if err == nil {
			return nil
		}
		if policy.ShouldRetry != nil && !policy.ShouldRetry(err) {
			return err
		}
		if attempt == policy.Attempts {
			return fmt.Errorf("retry limit reached after %d attempts: %w", attempt, err)
		}

		if err := wait(ctx, delay); err != nil {
			return err
		}
		delay = nextDelay(delay, policy.MaxDelay)
	}
}
