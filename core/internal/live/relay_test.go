package live

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"testing"
	"time"

	"cagelite.local/core/internal/guard"
	"cagelite.local/core/internal/line"
)

var testID = guard.Identity{WiFi: "test", Gateway: netip.MustParseAddr("192.0.2.1"), Exit: netip.MustParseAddr("203.0.113.5")}

func connectLocal(t *testing.T, r *relay, token, endpoint string, code int) net.Conn {
	t.Helper()
	c, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", r.port), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.SetDeadline(time.Now().Add(2 * time.Second))
	_, err = fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Bearer %s\r\n\r\n", endpoint, endpoint, token)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.ReadResponse(bufio.NewReader(c), &http.Request{Method: "CONNECT"})
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != code {
		t.Fatalf("got %d expected %d", resp.StatusCode, code)
	}
	return c
}

func TestRelayCutsBothSidesAndRefusesBeforeDial(t *testing.T) {
	gate := guard.New(testID)
	upstream, peer := net.Pipe()
	defer peer.Close()
	defer upstream.Close()
	r, err := listen(context.Background(), gate, func(context.Context, string) (net.Conn, error) { return upstream, nil })
	if err != nil {
		t.Fatal(err)
	}
	defer r.close()
	connectLocal(t, r, r.token, line.Target, 403)
	gate.Recheck(testID)
	connectLocal(t, r, "wrong-token", line.Target, 403)
	connectLocal(t, r, r.token, "127.0.0.1:80", 403)
	if r.dials.Load() != 0 {
		t.Fatal("disallowed request reached dialer")
	}
	c := connectLocal(t, r, r.token, line.Target, 200)
	peer.SetDeadline(time.Now().Add(time.Second))
	if _, err = c.Write([]byte("ok")); err != nil {
		t.Fatal(err)
	}
	var buf [2]byte
	if _, err = io.ReadFull(peer, buf[:]); err != nil || string(buf[:]) != "ok" {
		t.Fatal("tunnel not live", err)
	}
	changed := testID
	changed.Exit = netip.MustParseAddr("198.51.100.3")
	gate.Observe(changed)
	for _, side := range []net.Conn{c, peer} {
		if _, err = side.Read(buf[:]); err != io.EOF {
			t.Fatal("old connection not cut", err)
		}
	}
	if r.forced.Load() != 1 {
		t.Fatal("cut not attributed to gate")
	}
	for i := 0; i < 3; i++ {
		connectLocal(t, r, r.token, line.Target, 403)
	}
	gate.Observe(testID)
	connectLocal(t, r, r.token, line.Target, 403)
	if r.dials.Load() != 1 {
		t.Fatal("a blocked connection dialed out")
	}
	if !gate.Recheck(testID) {
		t.Fatal("failed recheck")
	}
}

func TestCloseCancelsPendingDial(t *testing.T) {
	gate := guard.New(testID)
	gate.Recheck(testID)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	lease := &tunnel{cancel: cancel}
	release, ok := gate.Admit(lease)
	if !ok {
		t.Fatal("admit")
	}
	defer release()
	gate.Observe(guard.Identity{})
	if ctx.Err() == nil {
		t.Fatal("pending dial was not cancelled")
	}
	late, other := net.Pipe()
	defer other.Close()
	if lease.attach(late) {
		t.Fatal("late socket accepted")
	}
	if _, err := other.Read(make([]byte, 1)); err != io.EOF {
		t.Fatal("late socket was not closed")
	}
}

func TestPeerEOFIsNotAProtectionEvent(t *testing.T) {
	r := &relay{}
	_, cancel := context.WithCancel(context.Background())
	tnl := &tunnel{cancel: cancel, forced: &r.forced}
	for i := 0; i < 2; i++ {
		a, b := net.Pipe()
		defer b.Close()
		tnl.attach(a)
	}
	tnl.finish(false)
	tnl.Close()
	if r.forced.Load() != 0 {
		t.Fatal("peer EOF reported as guard cut")
	}
}
