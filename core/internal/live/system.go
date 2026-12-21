package live

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"

	"cagelite.local/core/internal/guard"
	"cagelite.local/core/internal/line"
)

// SystemBridge is embedded in the provider. There is no TCP listener, public
// command, shell or user-writable port through which a flow can opt in.
type SystemBridge struct {
	mu      sync.Mutex
	current *window
	cancel  context.CancelFunc
	epoch   uint64
}

type window struct {
	ctx  context.Context
	gate *guard.Gate
	dial line.DialFunc
}

func (b *SystemBridge) invalidate() {
	if b.current != nil {
		b.current.gate.Seal()
		b.current = nil
	}
	if b.cancel != nil {
		b.cancel()
		b.cancel = nil
	}
	b.epoch++
}

func (b *SystemBridge) Stop() { b.mu.Lock(); defer b.mu.Unlock(); b.invalidate() }
func (b *SystemBridge) Ready() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.current != nil && b.current.ctx.Err() == nil && b.current.gate.IsOpen()
}

func (b *SystemBridge) Start(raw []byte) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.invalidate()
	binding, err := line.ParseBinding(raw)
	if err != nil {
		return err
	}
	root, cancel := context.WithCancel(context.Background())
	b.cancel = cancel
	epoch := b.epoch
	go func() {
		for root.Err() == nil {
			_ = verified(root, binding, line.Probe, func(ctx context.Context, w line.WiFi, g *guard.Gate) error {
				b.mu.Lock()
				if epoch != b.epoch || ctx.Err() != nil {
					b.mu.Unlock()
					return context.Canceled
				}
				b.current = &window{ctx, g, w.DialHTTPS}
				b.mu.Unlock()
				<-ctx.Done()
				b.mu.Lock()
				if epoch == b.epoch {
					b.current = nil
				}
				b.mu.Unlock()
				return ctx.Err()
			})
			select {
			case <-root.Done():
				return
			case <-time.After(5 * time.Second):
			}
		}
	}()
	return nil
}

// Attach takes ownership of a private socketpair endpoint. An empty target
// means the app addressed a local explicit proxy. Never forward to that proxy.
func (b *SystemBridge) Attach(c net.Conn, target string) bool {
	b.mu.Lock()
	state := b.current
	b.mu.Unlock()
	if state == nil || state.ctx.Err() != nil {
		c.Close()
		return false
	}
	if target != "" {
		if _, err := line.HTTPSAddress(target); err != nil {
			c.Close()
			return false
		}
	}
	ctx, cancel := context.WithCancel(state.ctx)
	t := &tunnel{ends: []net.Conn{c}, cancel: cancel}
	release, ok := state.gate.Admit(t)
	if !ok {
		return false
	}
	go func() {
		defer release()
		defer t.finish(false)
		reader := bufio.NewReader(c)
		var response []byte
		if target == "" {
			c.SetDeadline(time.Now().Add(8 * time.Second))
			var err error
			target, response, err = readProxyTarget(reader, c)
			if err != nil {
				return
			}
		}
		if _, err := line.HTTPSAddress(target); err != nil {
			return
		}
		dialCtx, done := context.WithTimeout(ctx, line.Timeout)
		up, err := state.dial(dialCtx, target)
		done()
		if err != nil || !t.attach(up) {
			return
		}
		if len(response) > 0 {
			if _, err = c.Write(response); err != nil {
				return
			}
			c.SetDeadline(time.Time{})
		}
		complete := make(chan struct{})
		go func() {
			defer close(complete)
			_, _ = io.Copy(up, reader)
			t.finish(false)
		}()
		_, _ = io.Copy(c, up)
		t.finish(false)
		<-complete
	}()
	return true
}

var invalidHandshake = errors.New("仅支持 HTTPS CONNECT 或 SOCKS5 CONNECT 至公网 443")

// Parse and consume the local proxy handshake, including any client proxy
// headers. Never log or forward those headers. Preserve coalesced TLS bytes.
func readProxyTarget(r *bufio.Reader, w io.Writer) (string, []byte, error) {
	first, e := r.Peek(1)
	if e != nil {
		return "", nil, e
	}
	if first[0] == 5 {
		return readSOCKS(r, w)
	}
	if first[0] != 'C' {
		return "", nil, invalidHandshake
	}
	var header strings.Builder
	for {
		row, err := r.ReadSlice('\n')
		if err != nil || len(row)+header.Len() > 8192 {
			return "", nil, invalidHandshake
		}
		header.Write(row)
		if string(row) == "\r\n" {
			break
		}
	}
	req, e := http.ReadRequest(bufio.NewReader(strings.NewReader(header.String())))
	if e != nil || req.Method != "CONNECT" || req.RequestURI != req.Host || req.ContentLength != 0 || len(req.TransferEncoding) > 0 {
		return "", nil, invalidHandshake
	}
	if _, e := line.HTTPSAddress(req.RequestURI); e != nil {
		return "", nil, invalidHandshake
	}
	return req.RequestURI, []byte("HTTP/1.1 200 Connection Established\r\n\r\n"), nil
}

func readSOCKS(r *bufio.Reader, w io.Writer) (string, []byte, error) {
	var buf [256]byte
	if _, err := io.ReadFull(r, buf[:2]); err != nil || buf[0] != 5 || buf[1] == 0 {
		return "", nil, invalidHandshake
	}
	methods := buf[:int(buf[1])]
	if _, err := io.ReadFull(r, methods); err != nil {
		return "", nil, err
	}
	none := false
	for _, method := range methods {
		if method == 0 {
			none = true
		}
	}
	if !none {
		return "", nil, invalidHandshake
	}
	if _, err := w.Write([]byte{5, 0}); err != nil {
		return "", nil, err
	}
	if _, err := io.ReadFull(r, buf[:4]); err != nil || buf[0] != 5 || buf[1] != 1 || buf[2] != 0 {
		return "", nil, invalidHandshake
	}
	var host string
	switch buf[3] {
	case 1:
		if _, err := io.ReadFull(r, buf[:4]); err != nil {
			return "", nil, err
		}
		host = netip.AddrFrom4([4]byte(buf[:4])).String()
	case 3:
		n, err := r.ReadByte()
		if err != nil || n == 0 {
			return "", nil, invalidHandshake
		}
		if _, err := io.ReadFull(r, buf[:n]); err != nil {
			return "", nil, err
		}
		host = string(buf[:n])
	default:
		return "", nil, invalidHandshake
	}
	if _, err := io.ReadFull(r, buf[:2]); err != nil {
		return "", nil, err
	}
	target := net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(buf[:2]))))
	if _, e := line.HTTPSAddress(target); e != nil {
		return "", nil, invalidHandshake
	}
	return target, []byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0}, nil
}
