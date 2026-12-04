package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

type whoisResponse struct {
	UserProfile *struct {
		LoginName   string `json:"LoginName"`
		DisplayName string `json:"DisplayName"`
	} `json:"UserProfile"`
}

// whoisCache answers repeated identity lookups for the same tailnet address.
// A single Grafana page load triggers 5–10 simultaneous auth_request
// subrequests; without it each would spawn its own `tailscale whois`, the
// daemon would queue them serially, and the later ones would hit the 5s
// timeout. Concurrent misses for one address share a single lookup, successes
// are kept for cacheTTL, and failures are not cached so a tailscaled blip
// does not lock anyone out for the whole TTL.
type whoisCache struct {
	lookupFn func(ctx context.Context, addr string) (*whoisResponse, error)
	ttl      time.Duration
	now      func() time.Time

	mu       sync.Mutex
	entries  map[string]whoisEntry
	inflight map[string]*whoisCall
}

type whoisEntry struct {
	who *whoisResponse
	exp time.Time
}

type whoisCall struct {
	done chan struct{}
	who  *whoisResponse
	err  error
}

const cacheTTL = 5 * time.Minute

func newWhoisCache(lookupFn func(ctx context.Context, addr string) (*whoisResponse, error), ttl time.Duration) *whoisCache {
	return &whoisCache{
		lookupFn: lookupFn,
		ttl:      ttl,
		now:      time.Now,
		entries:  make(map[string]whoisEntry),
		inflight: make(map[string]*whoisCall),
	}
}

func (c *whoisCache) lookup(ctx context.Context, addr string) (*whoisResponse, error) {
	c.mu.Lock()
	now := c.now()
	if e, ok := c.entries[addr]; ok && now.Before(e.exp) {
		c.mu.Unlock()
		return e.who, nil
	}
	call, ok := c.inflight[addr]
	if !ok {
		call = &whoisCall{done: make(chan struct{})}
		c.inflight[addr] = call
		// The shared lookup must outlive the request that started it: if that
		// client goes away, the others waiting on the same address still need
		// the answer. lookupFn applies its own timeout.
		go c.run(context.WithoutCancel(ctx), addr, call)
	}
	c.mu.Unlock()

	select {
	case <-call.done:
		return call.who, call.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (c *whoisCache) run(ctx context.Context, addr string, call *whoisCall) {
	call.who, call.err = c.lookupFn(ctx, addr)

	c.mu.Lock()
	delete(c.inflight, addr)
	if call.err == nil {
		now := c.now()
		// Drop expired entries so the map stays as small as the set of
		// recently active devices.
		for k, e := range c.entries {
			if !now.Before(e.exp) {
				delete(c.entries, k)
			}
		}
		c.entries[addr] = whoisEntry{who: call.who, exp: now.Add(c.ttl)}
	}
	c.mu.Unlock()
	close(call.done)
}

func main() {
	listenAddr := envOrDefault("LISTEN_ADDR", "127.0.0.1:3180")
	tailscaleBin := envOrDefault("TAILSCALE_BIN", "tailscale")
	defaultRole := envOrDefault("DEFAULT_ROLE", "Viewer")

	roleMap := map[string]string{}
	if raw := os.Getenv("ROLE_MAP_JSON"); raw != "" {
		if err := json.Unmarshal([]byte(raw), &roleMap); err != nil {
			log.Fatalf("parse ROLE_MAP_JSON: %v", err)
		}
	}

	cache := newWhoisCache(func(ctx context.Context, addr string) (*whoisResponse, error) {
		return lookupWhois(ctx, tailscaleBin, addr)
	}, cacheTTL)

	mux := http.NewServeMux()
	mux.HandleFunc("/auth", func(w http.ResponseWriter, r *http.Request) {
		remoteAddr := strings.TrimSpace(r.Header.Get("X-Tailscale-Remote-Addr"))
		if remoteAddr == "" {
			http.Error(w, "missing remote addr", http.StatusBadRequest)
			return
		}

		who, err := cache.lookup(r.Context(), remoteAddr)
		if err != nil {
			log.Printf("whois %q failed: %v", remoteAddr, err)
			http.Error(w, "tailscale identity lookup failed", http.StatusUnauthorized)
			return
		}
		if who.UserProfile == nil || strings.TrimSpace(who.UserProfile.LoginName) == "" {
			http.Error(w, "tagged devices do not get Grafana SSO", http.StatusForbidden)
			return
		}

		login := strings.TrimSpace(who.UserProfile.LoginName)
		name := strings.TrimSpace(who.UserProfile.DisplayName)
		if name == "" {
			name = login
		}

		role := defaultRole
		if mappedRole, ok := roleMap[login]; ok && mappedRole != "" {
			role = mappedRole
		}

		w.Header().Set("X-Auth-Request-User", login)
		w.Header().Set("X-Auth-Request-Email", login)
		w.Header().Set("X-Auth-Request-Name", name)
		w.Header().Set("X-Auth-Request-Role", role)
		w.WriteHeader(http.StatusNoContent)
	})

	server := &http.Server{
		Addr:              listenAddr,
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}

	log.Printf("listening on %s", listenAddr)
	log.Fatal(server.ListenAndServe())
}

func lookupWhois(ctx context.Context, tailscaleBin, remoteAddr string) (*whoisResponse, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()

	cmd := exec.CommandContext(ctx, tailscaleBin, "whois", "--json", remoteAddr)
	output, err := cmd.Output()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return nil, fmt.Errorf("%w: %s", err, strings.TrimSpace(string(exitErr.Stderr)))
		}
		return nil, err
	}

	var who whoisResponse
	if err := json.Unmarshal(output, &who); err != nil {
		return nil, err
	}
	return &who, nil
}

func envOrDefault(name, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(name)); value != "" {
		return value
	}
	return fallback
}
