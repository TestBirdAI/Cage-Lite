package live

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
)

// The profile is generated from an integer port. No shells, arbitrary executables,
// user files, user-managed proxy settings or ambient credentials are inherited.
// Apple's sandbox-exec is deprecated. On unsupported systems fail closed.
const seatbelt = `(version 1)
(deny default)
(allow process-exec (literal (param "WORKER")))
(allow process-fork sysctl-read)
(allow file-write-data (literal "/dev/null"))
(allow file-read* (literal "/") (literal (param "WORKER"))
    (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share")
    (literal "/private/etc/ssl/cert.pem")
    (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random"))
(allow network-outbound (remote tcp "localhost:%d"))`

type worker struct {
	cmd  *exec.Cmd
	in   io.WriteCloser
	send *json.Encoder
	recv *json.Decoder
	r    *relay
}

func launch(ctx context.Context, r *relay) (*worker, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, "/usr/bin/sandbox-exec", "-D", "WORKER="+exe, "-p", fmt.Sprintf(seatbelt, r.port), exe, "sandbox-worker")
	cmd.Env = []string{"HOME=/var/empty", "PATH=/usr/bin:/bin", "LANG=C"}
	cmd.Dir = "/"
	cmd.Stderr = os.Stderr
	input, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	output, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err = cmd.Start(); err != nil {
		return nil, err
	}
	return &worker{cmd, input, json.NewEncoder(input), json.NewDecoder(output), r}, nil
}

func (c *worker) call(op string) (response, error) {
	var v response
	if err := c.send.Encode(request{Op: op, Port: c.r.port, Token: c.r.token}); err != nil {
		return v, err
	}
	if err := c.recv.Decode(&v); err != nil {
		return v, fmt.Errorf("沙箱 %s 无响应 %w", op, err)
	}
	if v.Err != "" {
		return v, fmt.Errorf("沙箱 %s %s", op, v.Err)
	}
	if op != "reject" && v.Code != 0 && v.Code != 200 {
		return v, fmt.Errorf("隧道被拒绝 HTTP %d", v.Code)
	}
	return v, nil
}

func (c *worker) close() {
	c.in.Close()
	_ = c.cmd.Wait()
}

func (c *worker) refused() error {
	before := c.r.dials.Load()
	n := c.r.refused.Load()
	v, err := c.call("reject")
	if err != nil {
		return err
	}
	if v.Code != 403 || c.r.dials.Load() != before || c.r.refused.Load() != n+1 {
		return errors.New("新连接未在拨号前被拒绝")
	}
	return nil
}
