package main

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func profile(login string) *whoisResponse {
	who := &whoisResponse{}
	who.UserProfile = &struct {
		LoginName   string `json:"LoginName"`
		DisplayName string `json:"DisplayName"`
	}{LoginName: login}
	return who
}

func TestConcurrentMissesShareOneLookup(t *testing.T) {
	var calls atomic.Int32
	release := make(chan struct{})
	c := newWhoisCache(func(ctx context.Context, addr string) (*whoisResponse, error) {
		calls.Add(1)
		<-release
		return profile("a@example.com"), nil
	}, time.Minute)

	const n = 10
	var wg sync.WaitGroup
	errs := make(chan error, n)
	for range n {
		wg.Add(1)
		go func() {
			defer wg.Done()
			who, err := c.lookup(context.Background(), "100.64.0.1")
			if err == nil && who.UserProfile.LoginName != "a@example.com" {
				err = errors.New("wrong identity")
			}
			errs <- err
		}()
	}
	// Let every goroutine reach the in-flight call before it completes.
	for {
		c.mu.Lock()
		_, pending := c.inflight["100.64.0.1"]
		c.mu.Unlock()
		if pending {
			break
		}
		time.Sleep(time.Millisecond)
	}
	time.Sleep(20 * time.Millisecond)
	close(release)
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("lookups = %d, want 1", got)
	}
}

func TestSuccessIsCachedUntilTTL(t *testing.T) {
	var calls atomic.Int32
	c := newWhoisCache(func(ctx context.Context, addr string) (*whoisResponse, error) {
		calls.Add(1)
		return profile("a@example.com"), nil
	}, time.Minute)
	now := time.Unix(1000, 0)
	c.now = func() time.Time { return now }

	for range 3 {
		if _, err := c.lookup(context.Background(), "100.64.0.1"); err != nil {
			t.Fatal(err)
		}
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("lookups within TTL = %d, want 1", got)
	}
	now = now.Add(2 * time.Minute)
	if _, err := c.lookup(context.Background(), "100.64.0.1"); err != nil {
		t.Fatal(err)
	}
	if got := calls.Load(); got != 2 {
		t.Fatalf("lookups after TTL = %d, want 2", got)
	}
}

func TestFailuresAreNotCached(t *testing.T) {
	var calls atomic.Int32
	c := newWhoisCache(func(ctx context.Context, addr string) (*whoisResponse, error) {
		if calls.Add(1) == 1 {
			return nil, errors.New("tailscaled unavailable")
		}
		return profile("a@example.com"), nil
	}, time.Minute)

	if _, err := c.lookup(context.Background(), "100.64.0.1"); err == nil {
		t.Fatal("first lookup should fail")
	}
	if _, err := c.lookup(context.Background(), "100.64.0.1"); err != nil {
		t.Fatalf("retry after failure: %v", err)
	}
}

func TestExpiredEntriesAreEvicted(t *testing.T) {
	c := newWhoisCache(func(ctx context.Context, addr string) (*whoisResponse, error) {
		return profile(addr), nil
	}, time.Minute)
	now := time.Unix(1000, 0)
	c.now = func() time.Time { return now }

	for _, addr := range []string{"100.64.0.1", "100.64.0.2", "100.64.0.3"} {
		if _, err := c.lookup(context.Background(), addr); err != nil {
			t.Fatal(err)
		}
	}
	now = now.Add(2 * time.Minute)
	if _, err := c.lookup(context.Background(), "100.64.0.4"); err != nil {
		t.Fatal(err)
	}
	if got := len(c.entries); got != 1 {
		t.Fatalf("entries after expiry = %d, want 1", got)
	}
}

func TestCancelledWaiterDoesNotCancelSharedLookup(t *testing.T) {
	release := make(chan struct{})
	c := newWhoisCache(func(ctx context.Context, addr string) (*whoisResponse, error) {
		select {
		case <-release:
			return profile("a@example.com"), nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}, time.Minute)

	ctx, cancel := context.WithCancel(context.Background())
	first := make(chan error, 1)
	go func() {
		_, err := c.lookup(ctx, "100.64.0.1")
		first <- err
	}()
	for {
		c.mu.Lock()
		_, pending := c.inflight["100.64.0.1"]
		c.mu.Unlock()
		if pending {
			break
		}
		time.Sleep(time.Millisecond)
	}
	second := make(chan error, 1)
	go func() {
		_, err := c.lookup(context.Background(), "100.64.0.1")
		second <- err
	}()
	cancel()
	if err := <-first; !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled waiter got %v", err)
	}
	close(release)
	if err := <-second; err != nil {
		t.Fatalf("second waiter got %v", err)
	}
}
