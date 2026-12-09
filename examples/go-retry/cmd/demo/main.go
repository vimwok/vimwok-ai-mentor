package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"time"

	"example.com/mentor/retry-demo/worker"
)

type demoStore struct {
	busy int
}

func (s *demoStore) Save(_ context.Context, jobID string) error {
	fmt.Println("Saving", jobID)
	if s.busy > 0 {
		s.busy--
		return worker.ErrBusy
	}
	return nil
}

func main() {
	busy := flag.Int("busy", 2, "number of temporary failures before saving")
	timeout := flag.Duration("timeout", time.Second, "time allowed to save the job")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	if err := worker.Submit(ctx, &demoStore{busy: *busy}, "demo-42"); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println("Saved demo-42")
}
