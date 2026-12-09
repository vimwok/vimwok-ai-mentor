package retry_test

import (
	"context"
	"errors"
	"testing"
	"time"

	"example.com/mentor/retry-demo/retry"
)

func TestDoRetriesUntilSuccess(t *testing.T) {
	transient := errors.New("temporary failure")
	calls := 0
	err := retry.Do(context.Background(), retry.Policy{Attempts: 3}, func(context.Context) error {
		calls++
		if calls < 3 {
			return transient
		}
		return nil
	})
	if err != nil || calls != 3 {
		t.Fatalf("got %d calls and %v; want 3 calls and a successful return", calls, err)
	}
}

func TestDoReturnsPermanentError(t *testing.T) {
	permanent := errors.New("permanent failure")
	calls := 0
	policy := retry.Policy{
		Attempts:    4,
		ShouldRetry: func(err error) bool { return !errors.Is(err, permanent) },
	}
	err := retry.Do(context.Background(), policy, func(context.Context) error {
		calls++
		return permanent
	})
	if !errors.Is(err, permanent) || calls != 1 {
		t.Fatalf("got %d calls and %v; want 1 call and %v", calls, err, permanent)
	}
}

func TestDoStopsAfterCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	calls := 0
	policy := retry.Policy{Attempts: 3, InitialDelay: time.Hour, MaxDelay: time.Hour}
	err := retry.Do(ctx, policy, func(context.Context) error {
		calls++
		cancel()
		return errors.New("temporary failure")
	})
	if !errors.Is(err, context.Canceled) || calls != 1 {
		t.Fatalf("got %d calls and %v; want 1 call and context cancellation", calls, err)
	}
}
