package line

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"time"
)

const (
	Target    = "1.1.1.1:443"
	Secondary = "1.0.0.1:443"
	Timeout   = 6 * time.Second
)

type DialFunc func(context.Context, string) (net.Conn, error)

type Trace struct {
	IP      netip.Addr
	Country string
}

// Stream never redials. Multiple Read calls must use the original TLS socket.
type Stream struct {
	*tls.Conn
	buf  *bufio.Reader
	host string
}

func Secure(ctx context.Context, raw net.Conn, endpoint string, roots *x509.CertPool) (*Stream, error) {
	host, _, err := net.SplitHostPort(endpoint)
	if err != nil {
		return nil, err
	}
	c := tls.Client(raw, &tls.Config{ServerName: host, RootCAs: roots, MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"}})
	if err := c.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	return &Stream{c, bufio.NewReader(c), host}, nil
}

func (c *Stream) Trace() (Trace, error) {
	if err := c.SetDeadline(time.Now().Add(Timeout)); err != nil {
		return Trace{}, err
	}
	if _, err := fmt.Fprintf(c, "GET /cdn-cgi/trace HTTP/1.1\r\nHost: %s\r\nUser-Agent: CageLite/0.4\r\nConnection: keep-alive\r\nCache-Control: no-cache\r\n\r\n", c.host); err != nil {
		return Trace{}, err
	}
	r, err := http.ReadResponse(c.buf, &http.Request{Method: "GET"})
	if err != nil {
		return Trace{}, err
	}
	defer r.Body.Close()
	if r.StatusCode != http.StatusOK {
		return Trace{}, fmt.Errorf("探测 HTTP %d", r.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(r.Body, 8193))
	if err != nil || len(data) > 8192 {
		return Trace{}, errors.New("出口探测响应异常")
	}
	return parseTrace(string(data))
}

func parseTrace(body string) (Trace, error) {
	var t Trace
	var seen bool
	for _, l := range strings.Split(body, "\n") {
		k, v, _ := strings.Cut(strings.TrimSpace(l), "=")
		switch k {
		case "ip":
			if seen {
				return Trace{}, errors.New("出口证据重复")
			}
			seen = true
			t.IP, _ = netip.ParseAddr(v)
		case "loc":
			t.Country = v
		}
	}
	if !t.IP.Is4() || !t.IP.IsGlobalUnicast() || t.IP.IsPrivate() || len(t.Country) != 2 {
		return Trace{}, errors.New("无有效 IPv4 出口证据")
	}
	return t, nil
}

// Probe uses neither environment proxy variables nor a system resolver.
func Probe(parent context.Context, dial DialFunc, endpoint string) (Trace, error) {
	ctx, cancel := context.WithTimeout(parent, Timeout)
	defer cancel()
	conn, err := dial(ctx, endpoint)
	if err != nil {
		return Trace{}, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	stream, err := Secure(ctx, conn, endpoint, nil)
	if err != nil {
		return Trace{}, err
	}
	return stream.Trace()
}
