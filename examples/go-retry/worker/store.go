// Package worker submits jobs and retries temporary store failures.
package worker

import (
	"context"
	"errors"
	"strings"
	"time"

	"example.com/mentor/retry-demo/retry"
)

var ErrBusy = errors.New("store busy")

type Store interface {
	Save(context.Context, string) error
}

// Submit saves a job ID, retrying only when the store reports ErrBusy.
func Submit(ctx context.Context, store Store, jobID string) error {
	jobID = strings.TrimSpace(jobID)
	if jobID == "" {
		return errors.New("missing job ID")
	}

	policy := retry.Policy{
		Attempts:     4,
		InitialDelay: 20 * time.Millisecond,
		MaxDelay:     80 * time.Millisecond,
		ShouldRetry:  func(err error) bool { return errors.Is(err, ErrBusy) },
	}
	return retry.Do(ctx, policy, func(ctx context.Context) error {
		return store.Save(ctx, jobID)
	})
}
