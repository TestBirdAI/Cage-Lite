package live

import (
	"bufio"
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"syscall"
	"time"

	"cagelite.local/core/internal/line"
)

type request struct {
	Op    string
	Port  int
	Token string
}
type response struct {
	Trace       line.Trace
	Code        int
	Closed      bool
	ChildDenied bool
	Err         string
}

// Only an explicit OS permission denial is evidence. A timeout, refusal or
// missing route would produce a false pass on a machine without connectivity.
func denied() error {
	for _, dest := range [][2]string{{"tcp4", "127.0.0.1:1"}, {"tcp4", line.Target}, {"tcp6", "[::1]:1"}, {"udp4", "1.1.1.1:53"}} {
		c, err := net.DialTimeout(dest[0], dest[1], time.Second)
		if c != nil {
			c.Close()
		}
		if !errors.Is(err, syscall.EPERM) && !errors.Is(err, syscall.EACCES) {
			return fmt.Errorf("%s %s 未被内核明确拒绝 (%v)", dest[0], dest[1], err)
		}
	}
	return nil
}

func inherited() error {
	if err := denied(); err != nil {
		return err
	}
	executable, err := os.Executable()
	if err != nil {
		return err
	}
	cmd := exec.Command(executable, "sandbox-child")
	cmd.Stderr = os.Stderr
	if err = cmd.Run(); err != nil {
		return fmt.Errorf("子进程检查失败 %w", err)
	}
	return nil
}

func open(req request) (*line.Stream, int, error) {
	ctx, cancel := context.WithTimeout(context.Background(), line.Timeout)
	defer cancel()
	d := net.Dialer{}
	c, err := d.DialContext(ctx, "tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(req.Port)))
	if err != nil {
		return nil, 0, err
	}
	_ = c.SetDeadline(time.Now().Add(line.Timeout))
	if _, err = fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Bearer %s\r\n\r\n", line.Target, line.Target, req.Token); err != nil {
		c.Close()
		return nil, 0, err
	}
	res, err := http.ReadResponse(bufio.NewReader(c), &http.Request{Method: "CONNECT"})
	if err != nil {
		c.Close()
		return nil, 0, err
	}
	if res.StatusCode != 200 {
		c.Close()
		return nil, res.StatusCode, nil
	}
	// Use the read-only system PEM bundle in the sandbox. No access to user
	// keychains or trust services, and never skip chain or IP SAN verification.
	pem, err := os.ReadFile("/private/etc/ssl/cert.pem")
	roots := x509.NewCertPool()
	if err != nil || !roots.AppendCertsFromPEM(pem) {
		c.Close()
		return nil, 0, errors.New("无法加载系统 CA 证书")
	}
	s, err := line.Secure(ctx, c, line.Target, roots)
	if err != nil {
		c.Close()
		return nil, 0, err
	}
	return s, 200, nil
}

// Worker is a fixed protocol, not a command interpreter. It receives no
// credentials other than a single relay capability over its anonymous pipe.
func Worker(child bool) error {
	if child {
		return denied()
	}
	decoder := json.NewDecoder(os.Stdin)
	encoder := json.NewEncoder(os.Stdout)
	var held *line.Stream
	defer func() {
		if held != nil {
			held.Close()
		}
	}()
	for {
		var req request
		err := decoder.Decode(&req)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		var out response
		switch req.Op {
		case "isolation":
			err = inherited()
			out.ChildDenied = err == nil
		case "hold", "sample", "reject":
			var stream *line.Stream
			stream, out.Code, err = open(req)
			if stream != nil {
				if req.Op != "reject" {
					out.Trace, err = stream.Trace()
				}
				if req.Op == "hold" && err == nil {
					held = stream
				} else {
					stream.Close()
				}
			}
		case "repeat":
			if held == nil {
				return errors.New("没有长连接")
			}
			out.Trace, err = held.Trace()
		case "closed":
			if held == nil {
				return errors.New("没有长连接")
			}
			_ = held.SetReadDeadline(time.Now().Add(1500 * time.Millisecond))
			var buf [1]byte
			n, readErr := held.Read(buf[:])
			out.Closed = n == 0 && (errors.Is(readErr, io.EOF) || errors.Is(readErr, io.ErrUnexpectedEOF) || errors.Is(readErr, syscall.ECONNRESET))
			held.Close()
			held = nil
		default:
			return errors.New("未知沙箱操作")
		}
		if err != nil {
			out.Err = err.Error()
		}
		if err := encoder.Encode(out); err != nil {
			return err
		}
	}
}

// CheckInherited runs in the same sandbox as the application, with a nested
// child that independently verifies the system denies direct socket access.
func CheckInherited() error { return inherited() }
