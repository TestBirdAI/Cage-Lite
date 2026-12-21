package live

import (
	"bufio"
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"cagelite.local/core/internal/guard"
	"cagelite.local/core/internal/line"
)

func appConnect(t *testing.T, route Route, target string, status int) net.Conn {
	t.Helper()
	c, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", route.Port), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.SetDeadline(time.Now().Add(9 * time.Second))
	header := base64.StdEncoding.EncodeToString([]byte("lite:" + route.Token))
	if _, err = fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Basic %s\r\n\r\n", target, target, header); err != nil {
		t.Fatal(err)
	}
	res, err := http.ReadResponse(bufio.NewReader(c), &http.Request{Method: "CONNECT"})
	if err != nil {
		t.Fatal(err)
	}
	if res.StatusCode != status {
		t.Fatalf("status %d, expected %d", res.StatusCode, status)
	}
	return c
}

func TestApplicationRelay(t *testing.T) {
	gate := guard.New(testID)
	gate.Recheck(testID)
	server, peer := net.Pipe()
	defer peer.Close()
	r, err := newRelay(context.Background(), gate, func(context.Context, string) (net.Conn, error) { return server, nil }, true)
	if err != nil {
		t.Fatal(err)
	}
	defer r.close()
	route := Route{Port: r.port, Token: r.token}
	wrong := route
	wrong.Token = "invalid"
	appConnect(t, wrong, "api.anthropic.com:443", 407)
	appConnect(t, route, "127.0.0.1:443", 403)
	appConnect(t, route, "example.org:80", 403)
	if r.dials.Load() != 0 {
		t.Fatal("invalid request reached dialer")
	}
	alternate := line.DialFunc(func(context.Context, string) (net.Conn, error) {
		t.Error("application used drill path")
		return nil, net.ErrClosed
	})
	r.drillDial.Store(&alternate)
	c := appConnect(t, route, "example.org:443", 200)
	gate.Observe(guard.Identity{})
	c.SetReadDeadline(time.Now().Add(time.Second))
	if _, e := c.Read(make([]byte, 1)); e == nil || os.IsTimeout(e) {
		t.Fatal("existing tunnel still open", e)
	}
	for i := 0; i < 3; i++ {
		appConnect(t, route, "example.org:443", 403)
	}
	if r.dials.Load() != 1 || r.forced.Load() != 1 || r.refused.Load() != 3 {
		t.Fatal("guard counters")
	}
}

// Opt in explicitly. Real preflight, real app relay and TLS socket, a local
// child with no account. Only the scheduled observation is synthetic.
func TestLiveApplicationExitChange(t *testing.T) {
	if os.Getenv("CAGELITE_LIVE_TEST") != "1" {
		t.Skip("requires existing Wi-Fi binding and HTTPS")
	}
	root, cancel := context.WithTimeout(context.Background(), 28*time.Second)
	defer cancel()
	samples := 0
	probe := func(ctx context.Context, dial line.DialFunc, target string) (line.Trace, error) {
		samples++
		if samples <= 2 {
			return line.Probe(ctx, dial, target)
		}
		return line.Trace{IP: netip.MustParseAddr("203.0.113.37")}, nil
	}
	completed := false
	err := runProtected(root, probe, func(ctx context.Context, route Route) error {
		c := appConnect(t, route, line.Target, 200)
		stream, e := line.Secure(ctx, c, line.Target, nil)
		if e != nil {
			t.Fatal(e)
		}
		first, e := stream.Trace()
		if e != nil || first.IP != route.Exit {
			t.Fatal("wrong initial exit", e)
		}
		child := exec.CommandContext(ctx, "/bin/sleep", "30")
		if e := child.Start(); e != nil {
			t.Fatal(e)
		}
		if e := child.Wait(); e == nil || ctx.Err() == nil || root.Err() != nil {
			t.Fatal("child was not stopped by protection")
		}
		stream.SetReadDeadline(time.Now().Add(time.Second))
		if _, e := stream.Read(make([]byte, 1)); e == nil || os.IsTimeout(e) {
			t.Fatal("old tunnel still active", e)
		}
		for i := 0; i < 3; i++ {
			appConnect(t, route, line.Target, 403)
		}
		t.Log("confirmed original exit", first.IP, "and stopped child, cut tunnel, refused 3 new tunnels")
		completed = true
		return nil
	})
	if !completed || err == nil || !strings.Contains(err.Error(), "专线出口") {
		t.Fatal("unexpected exit", err)
	}
}

func TestSupervisorWithRealChild(t *testing.T) {
	for _, kind := range []string{"wifi", "exit"} {
		t.Run(kind, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			gate := guard.New(testID)
			gate.Recheck(testID)
			upstream, peer := net.Pipe()
			defer peer.Close()
			r, err := newRelay(ctx, gate, func(context.Context, string) (net.Conn, error) { return upstream, nil }, true)
			if err != nil {
				t.Fatal(err)
			}
			defer r.close()
			route := Route{Port: r.port, Token: r.token}
			c := appConnect(t, route, "example.org:443", 200)
			ready := make(chan struct{})
			current := func() bool {
				select {
				case <-ready:
					return kind != "wifi"
				default:
					return true
				}
			}
			sample := func(ctx context.Context, endpoint string) (netip.Addr, error) {
				select {
				case <-ready:
				case <-ctx.Done():
					return netip.Addr{}, ctx.Err()
				}
				if kind == "wifi" {
					<-ctx.Done()
					return netip.Addr{}, ctx.Err()
				}
				return netip.MustParseAddr("203.0.113.18"), nil
			}
			err = supervise(ctx, gate, testID, current, sample, 20*time.Millisecond, func(childCtx context.Context) error {
				cmd := exec.CommandContext(childCtx, "/bin/sleep", "30")
				if e := cmd.Start(); e != nil {
					t.Fatal(e)
				}
				close(ready)
				if e := cmd.Wait(); e == nil || childCtx.Err() == nil || ctx.Err() != nil {
					t.Fatal("child not stopped by supervisor")
				}
				if r.forced.Load() != 1 {
					t.Fatal("cut did not precede child cancellation")
				}
				c.SetReadDeadline(time.Now().Add(time.Second))
				if _, e := c.Read(make([]byte, 1)); e == nil || os.IsTimeout(e) {
					t.Fatal("old tunnel active", e)
				}
				for i := 0; i < 3; i++ {
					appConnect(t, route, "example.org:443", 403)
				}
				return nil
			})
			if err == nil || r.dials.Load() != 1 || r.refused.Load() != 3 {
				t.Fatal("wrong result", err)
			}
		})
	}
}

func TestPausedSession(t *testing.T) {
	for _, kind := range []string{"recover", "wifi", "exit", "cancel"} {
		t.Run(kind, func(t *testing.T) {
			root, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			gate := guard.New(testID)
			gate.Recheck(testID)
			var changed atomic.Bool
			current := func() bool { return !changed.Load() }
			r, err := newRelay(root, gate, func(context.Context, string) (net.Conn, error) {
				a, b := net.Pipe()
				go func() { defer b.Close(); io.Copy(io.Discard, b) }()
				return a, nil
			}, true)
			if err != nil {
				t.Fatal(err)
			}
			defer r.close()
			bridge := SystemBridge{current: &window{ctx: root, gate: gate}}
			route := Route{Port: r.port, Token: r.token}
			const dst = "example.org:443"
			old := appConnect(t, route, dst, 200)
			blocked := make(chan struct{})
			release := make(chan struct{})
			resumed := make(chan struct{})
			var calls atomic.Int32
			sample := func(ctx context.Context, target string) (netip.Addr, error) {
				n := calls.Add(1)
				switch n {
				case 1, 2:
					if (n == 1 && target != line.Target) || (n == 2 && target != line.Secondary) {
						t.Error("wrong probe order")
					}
					if n == 2 && gate.IsOpen() {
						t.Error("backup ran before pause")
					}
					return netip.Addr{}, context.DeadlineExceeded
				case 3:
					close(blocked)
					select {
					case <-release:
					case <-ctx.Done():
					}
					if kind == "exit" {
						return netip.MustParseAddr("203.0.113.99"), nil
					}
					return testID.Exit, nil
				case 4:
					close(resumed)
				}
				return testID.Exit, nil
			}
			err = supervise(root, gate, testID, current, sample, 20*time.Millisecond, func(ctx context.Context) error {
				select {
				case <-blocked:
				case <-ctx.Done():
					t.Fatal("lost child during outage")
				}
				if gate.IsOpen() || bridge.Ready() || r.forced.Load() != 1 || ctx.Err() != nil {
					t.Fatal("failed to suspend")
				}
				old.SetReadDeadline(time.Now().Add(time.Second))
				if _, e := old.Read(make([]byte, 1)); e == nil || os.IsTimeout(e) {
					t.Fatal("old tunnel still open", e)
				}
				for i := 0; i < 3; i++ {
					appConnect(t, route, dst, 403)
				}
				if r.dials.Load() != 1 {
					t.Fatal("attempted upstream while paused")
				}
				switch kind {
				case "wifi":
					changed.Store(true) // Local watcher must act even with the probe held.
				case "cancel":
					cancel()
				default:
					close(release)
				}
				if kind == "recover" {
					select {
					case <-resumed:
					case <-ctx.Done():
						t.Fatal("did not recover")
					}
					if !bridge.Ready() || ctx.Err() != nil {
						t.Fatal("session did not resume")
					}
					appConnect(t, route, dst, 200).Close()
					return nil
				}
				<-ctx.Done()
				if root.Err() == context.DeadlineExceeded || gate.IsOpen() {
					t.Fatal("not stopped on mismatch")
				}
				return nil
			})
			if (kind == "recover") != (err == nil) || gate.IsOpen() {
				t.Fatal("unexpected final state", err)
			}
			if kind == "wifi" && !strings.Contains(err.Error(), "Wi-Fi") {
				t.Fatal(err)
			}
			if kind == "exit" && !strings.Contains(err.Error(), "专线出口") {
				t.Fatal(err)
			}
		})
	}
}

// Only the first scheduled timeout is injected. Both preflight probes, the
// fallback probe and the TLS streams before/after recovery use the bound NIC.
func TestLiveApplicationRecovery(t *testing.T) {
	if os.Getenv("CAGELITE_LIVE_TEST") != "1" {
		t.Skip("requires existing Wi-Fi binding and HTTPS")
	}
	root, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	paused, allow := make(chan struct{}), make(chan struct{})
	var calls atomic.Int32
	probe := func(ctx context.Context, dial line.DialFunc, target string) (line.Trace, error) {
		switch calls.Add(1) {
		case 3:
			if target != line.Target {
				return line.Trace{}, fmt.Errorf("wrong primary")
			}
			select {
			case <-ctx.Done():
				return line.Trace{}, ctx.Err()
			case <-time.After(line.Timeout):
			}
			return line.Trace{}, context.DeadlineExceeded
		case 4:
			close(paused)
			select {
			case <-allow:
			case <-ctx.Done():
				return line.Trace{}, ctx.Err()
			}
			if target != line.Secondary {
				return line.Trace{}, fmt.Errorf("wrong fallback")
			}
		}
		return line.Probe(ctx, dial, target)
	}
	b, err := line.Load()
	if err != nil {
		t.Fatal(err)
	}
	err = verified(root, b, probe, func(ctx context.Context, w line.WiFi, g *guard.Gate) error {
		r, e := newRelay(ctx, g, w.DialHTTPS, true)
		if e != nil {
			return e
		}
		defer r.close()
		route := Route{Port: r.port, Token: r.token}
		open := func() *line.Stream {
			c := appConnect(t, route, line.Target, 200)
			s, e := line.Secure(ctx, c, line.Target, nil)
			if e != nil {
				t.Fatal(e)
			}
			v, e := s.Trace()
			if e != nil || v.IP != b.Exit {
				t.Fatal("unexpected TLS exit", e)
			}
			t.Log("TLS exit", v.IP, v.Country)
			return s
		}
		old := open()
		child := exec.CommandContext(ctx, "/bin/sleep", "50")
		if e := child.Start(); e != nil {
			return e
		}
		defer func() { child.Process.Kill(); child.Wait() }()
		select {
		case <-paused:
		case <-ctx.Done():
			return ctx.Err()
		}
		old.SetReadDeadline(time.Now().Add(time.Second))
		if _, e := old.Read(make([]byte, 1)); e == nil || os.IsTimeout(e) || r.forced.Load() != 1 {
			t.Fatal("old TLS tunnel not cut", e)
		}
		for i := 0; i < 3; i++ {
			appConnect(t, route, line.Target, 403)
		}
		if r.dials.Load() != 1 || child.Process.Signal(syscall.Signal(0)) != nil || ctx.Err() != nil {
			t.Fatal("incorrect pause")
		}
		t.Log("timeout: old tunnel cut, 3 refused, no new outbound dial, live PID", child.Process.Pid)
		close(allow)
		for !g.IsOpen() {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(10 * time.Millisecond):
			}
		}
		fresh := open()
		defer fresh.Close()
		if ctx.Err() != nil || child.Process.Signal(syscall.Signal(0)) != nil || calls.Load() != 4 {
			t.Fatal("child exited or fallback failed")
		}
		t.Log("fallback verified, new TLS tunnel, same live PID", child.Process.Pid)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}
