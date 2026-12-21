// Package live keeps the diagnostic relay and the application relay separate.
package live

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"cagelite.local/core/internal/guard"
	"cagelite.local/core/internal/line"
)

// A lease covers a pending outbound dial AND both sides of an established tunnel.
type tunnel struct {
	mu     sync.Mutex
	cancel context.CancelFunc
	ends   []net.Conn
	closed bool
	forced *atomic.Int32
}

func (t *tunnel) attach(c net.Conn) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		c.Close()
		return false
	}
	t.ends = append(t.ends, c)
	return true
}

// Close is called only by the gate. Normal EOF must not count as a forced cut.
func (t *tunnel) Close() error { return t.finish(true) }

func (t *tunnel) finish(forced bool) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.closed {
		if forced && len(t.ends) == 2 && t.forced != nil {
			t.forced.Add(1)
		}
		t.closed = true
		t.cancel()
		for _, c := range t.ends {
			c.Close()
		}
	}
	return nil
}

type relay struct {
	gate        *guard.Gate
	direct      line.DialFunc
	application bool
	// A one-shot override is armed only in the explicit, account-free drill.
	// Production checks never use the system route as a fallback.
	drillDial atomic.Pointer[line.DialFunc]
	server    *http.Server
	port      int
	token     string
	dials     atomic.Int32
	active    atomic.Int32
	refused   atomic.Int32
	forced    atomic.Int32
}

func listen(ctx context.Context, gate *guard.Gate, direct line.DialFunc) (*relay, error) {
	return newRelay(ctx, gate, direct, false)
}

func newRelay(ctx context.Context, gate *guard.Gate, direct line.DialFunc, application bool) (*relay, error) {
	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		return nil, err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	r := &relay{application: application, gate: gate, direct: direct, port: ln.Addr().(*net.TCPAddr).Port, token: hex.EncodeToString(secret)}
	r.server = &http.Server{Handler: r, ReadHeaderTimeout: 3 * time.Second, MaxHeaderBytes: 4096,
		BaseContext: func(net.Listener) context.Context { return ctx }}
	go func() {
		if e := r.server.Serve(ln); e != nil && !errors.Is(e, http.ErrServerClosed) {
			gate.Seal()
		}
	}()
	return r, nil
}
func (r *relay) close() {
	r.gate.Seal()
	r.server.Close()
}

func (r *relay) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	w.Header().Set("Connection", "close")
	target := req.RequestURI
	if req.Method != http.MethodConnect || req.Host != target || req.ContentLength != 0 || len(req.TransferEncoding) > 0 {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	auth := "Bearer " + r.token
	if r.application {
		if _, err := line.HTTPSAddress(target); err != nil {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		auth = "Basic " + base64.StdEncoding.EncodeToString([]byte("lite:"+r.token))
	} else if target != line.Target {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if subtle.ConstantTimeCompare([]byte(req.Header.Get("Proxy-Authorization")), []byte(auth)) != 1 {
		if r.application {
			w.Header().Set("Proxy-Authenticate", `Basic realm="Cage Lite"`)
			w.WriteHeader(http.StatusProxyAuthRequired)
		} else {
			w.WriteHeader(http.StatusForbidden)
		}
		return
	}
	ctx, cancel := context.WithTimeout(req.Context(), line.Timeout)
	t := &tunnel{cancel: cancel}
	if r.dials.Load() == 0 {
		t.forced = &r.forced
	}
	release, ok := r.gate.Admit(t)
	if !ok {
		r.refused.Add(1)
		w.WriteHeader(http.StatusForbidden)
		return
	}
	defer release()
	defer t.finish(false)
	dial := r.direct
	if alt := r.drillDial.Swap(nil); !r.application && alt != nil {
		dial = *alt
	}
	r.dials.Add(1)
	upstream, err := dial(ctx, target)
	if err != nil || !t.attach(upstream) {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	local, rw, err := w.(http.Hijacker).Hijack()
	if err != nil || !t.attach(local) {
		return
	}
	r.active.Add(1)
	defer r.active.Add(-1)
	if _, err = rw.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil || rw.Flush() != nil {
		return
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = io.Copy(upstream, rw.Reader)
		t.finish(false)
	}()
	_, _ = io.Copy(local, upstream)
	t.finish(false)
	<-done
}
