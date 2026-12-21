package guard

import (
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
)

var baseline = Identity{WiFi: "lab", Gateway: netip.MustParseAddr("192.0.2.1"), Exit: netip.MustParseAddr("203.0.113.8")}

type counter struct{ closed atomic.Int32 }

func (c *counter) Close() error { c.closed.Add(1); return nil }

func TestClosedUntilRecheck(t *testing.T) {
	g := New(baseline)
	c := &counter{}
	if g.Observe(baseline) {
		t.Fatal("routine observation opened the gate")
	}
	if _, ok := g.Admit(c); ok || c.closed.Load() != 1 {
		t.Fatal("initial connection was not refused")
	}
	if !g.Recheck(baseline) {
		t.Fatal("valid recheck failed")
	}
	if g.Recheck(Identity{}) || g.Observe(baseline) {
		t.Fatal("bad recheck did not keep gate shut")
	}
}

func TestIncompleteBaseline(t *testing.T) {
	noWifi, noExit, noGateway, zero := baseline, baseline, baseline, baseline
	noWifi.WiFi = ""
	noExit.Exit = netip.Addr{}
	noGateway.Gateway = netip.Addr{}
	zero.Exit = netip.IPv4Unspecified()
	for _, id := range []Identity{{}, noWifi, noExit, noGateway, zero} {
		if New(id).Recheck(id) {
			t.Fatalf("accepted incomplete identity: %v", id)
		}
	}
}

func TestMismatchDisconnectsOnlyRegisteredConnections(t *testing.T) {
	g := New(baseline)
	g.Recheck(baseline)
	a, b, c := &counter{}, &counter{}, &counter{}
	g.Admit(a)
	g.Admit(b)
	release, _ := g.Admit(c)
	release()
	release()
	if !g.Observe(baseline) || a.closed.Load() != 0 {
		t.Fatal("unchanged sample disconnected client")
	}
	changed := baseline
	changed.WiFi = "another"
	g.Observe(changed)
	g.Observe(changed)
	if a.closed.Load() != 1 || b.closed.Load() != 1 || c.closed.Load() != 0 {
		t.Fatal("unexpected closure counts")
	}
	if g.Recheck(changed) {
		t.Fatal("unexpected rebind")
	}
}

func TestConcurrentDisconnect(t *testing.T) {
	g := New(baseline)
	g.Recheck(baseline)
	clients := make([]counter, 64)
	var wg sync.WaitGroup
	for i := range clients {
		wg.Add(1)
		go func() { defer wg.Done(); g.Admit(&clients[i]) }()
	}
	g.Observe(Identity{})
	wg.Wait()
	for i := range clients {
		if clients[i].closed.Load() != 1 {
			t.Fatal("client remained open or closed twice")
		}
	}
}

func TestSealWinsOverRecheck(t *testing.T) {
	g := New(baseline)
	g.Recheck(baseline)
	old := &counter{}
	g.Admit(old)
	g.Seal()
	if g.Recheck(baseline) || g.IsOpen() || old.closed.Load() != 1 {
		t.Fatal("late recheck reopened session")
	}
	if _, ok := g.Admit(&counter{}); ok {
		t.Fatal("admitted after seal")
	}
}
