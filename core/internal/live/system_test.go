package live

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"cagelite.local/core/internal/guard"
)

func TestSystemPathsAndRevocation(t *testing.T) {
	for _, kind := range []string{"raw", "HTTP CONNECT", "SOCKS5"} {
		t.Run(kind, func(t *testing.T) {
			gate := guard.New(testID)
			gate.Recheck(testID)
			src, client := net.Pipe()
			dst, service := net.Pipe()
			defer client.Close()
			defer service.Close()
			deadline := time.Now().Add(3 * time.Second)
			client.SetDeadline(deadline)
			service.SetDeadline(deadline)
			var dials atomic.Int32
			const target = "example.org:443"
			b := SystemBridge{current: &window{context.Background(), gate, func(_ context.Context, address string) (net.Conn, error) {
				if address != target {
					t.Errorf("unexpected upstream %q", address)
				}
				dials.Add(1)
				return dst, nil
			}}}
			defer b.Stop()
			destination := ""
			if kind == "raw" {
				destination = target
			}
			if !b.Attach(src, destination) {
				t.Fatal("failed to attach")
			}
			const msg = "hello"
			response := ""
			prefix := ""
			switch kind {
			case "HTTP CONNECT":
				prefix = "CONNECT example.org:443 HTTP/1.1\r\nHost: example.org:443\r\nProxy-Authorization: Basic dummy\r\n\r\n"
				response = "HTTP/1.1 200 Connection Established\r\n\r\n"
			case "SOCKS5":
				if _, e := client.Write([]byte{5, 1, 0}); e != nil {
					t.Fatal(e)
				}
				choice := make([]byte, 2)
				if _, e := io.ReadFull(client, choice); e != nil || !bytes.Equal(choice, []byte{5, 0}) {
					t.Fatal("SOCKS negotiation", e)
				}
				prefix = string([]byte{5, 1, 0, 3, 11}) + "example.org" + string([]byte{1, 187})
				response = string([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0})
			}
			if _, e := io.WriteString(client, prefix+msg); e != nil {
				t.Fatal(e)
			}
			data := make([]byte, len(response))
			if _, e := io.ReadFull(client, data); e != nil || string(data) != response {
				t.Fatal("response", e)
			}
			var payload [5]byte
			if _, e := io.ReadFull(service, payload[:]); e != nil || string(payload[:]) != msg {
				t.Fatal("payload or header isolation", e)
			}
			if _, e := io.WriteString(service, "reply"); e != nil {
				t.Fatal(e)
			}
			if _, e := io.ReadFull(client, payload[:]); e != nil || string(payload[:]) != "reply" {
				t.Fatal("downstream", e)
			}
			gate.Observe(guard.Identity{})
			for _, end := range []net.Conn{client, service} {
				if _, e := end.Read(payload[:]); e != io.EOF {
					t.Fatal("not closed on mismatch", e)
				}
			}
			for i := 0; i < 3; i++ {
				x, y := net.Pipe()
				if b.Attach(x, destination) {
					t.Fatal("accepted after revocation")
				}
				y.Close()
			}
			if dials.Load() != 1 {
				t.Fatal("refused flow reached upstream")
			}
		})
	}
}

func TestRefuseBadProxyHandshakes(t *testing.T) {
	for _, raw := range []string{
		"GET http://example.org/ HTTP/1.1\r\n\r\n",
		"CONNECT 127.0.0.1:443 HTTP/1.1\r\n\r\n",
		"CONNECT example.org:80 HTTP/1.1\r\n\r\n",
		"CONNECT example.org:443 HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n",
		"CONNECT example.org:443 HTTP/1.1\r\nX: " + strings.Repeat("a", 10000) + "\r\n\r\n",
		string([]byte{5, 1, 0, 5, 3, 0, 1, 1, 1, 1, 1, 1, 187}),
		string([]byte{5, 1, 0, 5, 1, 0, 1, 192, 168, 0, 1, 1, 187}),
		string([]byte{5, 1, 2}),
	} {
		if _, _, e := readProxyTarget(bufio.NewReader(strings.NewReader(raw)), io.Discard); e == nil {
			t.Fatal("accepted disallowed handshake")
		}
	}
}

func TestBridgeClosedAtStartupAndOnStop(t *testing.T) {
	var bridge SystemBridge
	if bridge.Start([]byte("{}")) == nil || bridge.Ready() {
		t.Fatal("invalid binding")
	}
	pre, app := net.Pipe()
	defer app.Close()
	if bridge.Attach(pre, "example.org:443") {
		t.Fatal("started before validation")
	}
	gate := guard.New(testID)
	gate.Recheck(testID)
	bridge.current = &window{context.Background(), gate, nil}
	s, c := net.Pipe()
	defer c.Close()
	if !bridge.Attach(s, "") {
		t.Fatal("attach")
	}
	bridge.Stop()
	if bridge.Ready() {
		t.Fatal("still ready")
	}
	c.SetReadDeadline(time.Now().Add(time.Second))
	if _, e := c.Read(make([]byte, 1)); e != io.EOF {
		t.Fatal("pending handshake not cut", e)
	}
}
