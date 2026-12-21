// Package guard owns admission and shutdown of registered connections.
// It does not observe macOS or intercept OS network traffic.
package guard

import (
	"io"
	"net/netip"
	"sync"
)

// Identity holds the results of one complete observation. Missing information
// is never a match, including when a baseline has not been set.
type Identity struct {
	WiFi    string
	Gateway netip.Addr
	Exit    netip.Addr
}

func (id Identity) valid() bool {
	return id.WiFi != "" && id.Gateway.Is4() && !id.Gateway.IsUnspecified() &&
		id.Exit.Is4() && !id.Exit.IsUnspecified()
}

type connection struct{ io.Closer }

type Gate struct {
	mu       sync.Mutex
	expected Identity
	open     bool
	sealed   bool
	live     map[*connection]struct{}
}

func New(expected Identity) *Gate {
	return &Gate{expected: expected, live: make(map[*connection]struct{})}
}

// Recheck is the only way to open a gate. A caller must complete all checks
// before submitting a successful observation.
func (g *Gate) Recheck(sample Identity) bool {
	return g.update(sample, true)
}

// Observe can close a gate, but a routine observation cannot reopen one.
func (g *Gate) Observe(sample Identity) bool {
	return g.update(sample, false)
}

// Seal is irreversible for this session. A late recovery sample must never
// resurrect a session after a Wi-Fi change, shutdown or relay failure.
func (g *Gate) Seal() {
	g.mu.Lock()
	g.sealed = true
	g.closeLocked()
}

func (g *Gate) IsOpen() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.open
}

func (g *Gate) update(sample Identity, recheck bool) bool {
	g.mu.Lock()
	if !g.sealed && sample.valid() && sample == g.expected {
		g.open = g.open || recheck
		open := g.open
		g.mu.Unlock()
		return open
	}
	g.closeLocked()
	return false
}

// closeLocked releases mu before calling into connection owners.
func (g *Gate) closeLocked() {
	g.open = false
	previous := g.live
	g.live = make(map[*connection]struct{})
	g.mu.Unlock()
	// Close outside the lock. A closer may call its own release function.
	for c := range previous {
		_ = c.Close()
	}
}

// Admit registers a local connection before any outbound dial. A rejected
// connection is closed. The owner releases an accepted connection after use.
func (g *Gate) Admit(c io.Closer) (release func(), accepted bool) {
	g.mu.Lock()
	if !g.open {
		g.mu.Unlock()
		_ = c.Close()
		return func() {}, false
	}
	item := &connection{c}
	g.live[item] = struct{}{}
	g.mu.Unlock()
	return func() {
		g.mu.Lock()
		delete(g.live, item)
		g.mu.Unlock()
	}, true
}
