package live

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"time"

	"cagelite.local/core/internal/guard"
	"cagelite.local/core/internal/line"
)

// Route is a capability for one local session. Never print ProxyURL or put
// it in arguments or files. Application relays have no alternate dial path.
type Route struct {
	Port      int
	Token     string
	Exit      netip.Addr
	Interface string
}

func (r Route) ProxyURL() string { return fmt.Sprintf("http://lite:%s@127.0.0.1:%d", r.Token, r.Port) }

func Protected(parent context.Context, run func(context.Context, Route) error) error {
	return runProtected(parent, line.Probe, run)
}

type probeFunc func(context.Context, line.DialFunc, string) (line.Trace, error)

func runProtected(parent context.Context, probe probeFunc, run func(context.Context, Route) error) error {
	b, err := line.Load()
	if err != nil {
		return err
	}
	return verified(parent, b, probe, func(ctx context.Context, w line.WiFi, gate *guard.Gate) error {
		r, err := newRelay(ctx, gate, w.DialHTTPS, true)
		if err != nil {
			return err
		}
		defer r.close()
		return run(ctx, Route{Port: r.port, Token: r.token, Exit: b.Exit, Interface: w.Name})
	})
}

// The system extension receives a snapshot from the signed host. It must not
// use the system user's HOME, nor take a different network path on failure.
func verified(parent context.Context, b line.Binding, probe probeFunc, run func(context.Context, line.WiFi, *guard.Gate) error) error {
	w, err := b.Current()
	if err != nil {
		return err
	}
	expected := w.Identity(b.Exit)
	s := &session{wifi: w, baseline: expected, gate: guard.New(expected)}
	ctx, closeSession := context.WithCancel(parent)
	defer closeSession()
	// No listener or child until BOTH independent pinned connections succeeded.
	for _, target := range []string{line.Target, line.Secondary} {
		t, e := probe(ctx, w.Dial, target)
		if e != nil {
			return fmt.Errorf("专线预检未通过 %w", e)
		}
		if t.IP != b.Exit || !w.Current() {
			return errors.New("Wi-Fi 或公网出口不符，已拒绝启动")
		}
	}
	if !s.observe(b.Exit, true) {
		return errors.New("专线发生变化")
	}
	sample := func(ctx context.Context, endpoint string) (netip.Addr, error) {
		trace, e := probe(ctx, w.Dial, endpoint)
		return trace.IP, e
	}
	return supervise(ctx, s.gate, expected, w.Current, sample, 5*time.Second, func(ctx context.Context) error { return run(ctx, w, s.gate) })
}

// A network change closes all registered sockets before notifying the child.
// The fast local watcher stays independent of the remote probe's timeout.
func supervise(parent context.Context, gate *guard.Gate, expected guard.Identity,
	current func() bool, sample func(context.Context, string) (netip.Addr, error), interval time.Duration,
	run func(context.Context) error) error {
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	defer gate.Seal()
	stop := func(err error) {
		gate.Seal()
		cancel(err)
	}
	go func() {
		tick := time.NewTicker(200 * time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				gate.Seal()
				return
			case <-tick.C:
				if !current() {
					stop(errors.New("Wi-Fi 变化，已中止会话"))
					return
				}
			}
		}
	}()
	go func() {
		// Use a single probe at a time. Never race a late "good" result
		// against a more recent mismatch. A probe always uses w.Dial.
		timer := time.NewTimer(interval)
		defer timer.Stop()
		target, backup := line.Target, line.Secondary
		paused := false
		for {
			select {
			case <-ctx.Done():
				return
			case <-timer.C:
			}
			started := time.Now()
			ip, err := sample(ctx, target)
			if ctx.Err() != nil {
				return
			}
			if !current() {
				stop(errors.New("Wi-Fi 变化，已中止会话"))
				return
			}
			if ip.IsValid() && ip != expected.Exit {
				stop(errors.New("专线出口已变更，已关闭连接并停止会话"))
				return
			}
			if err != nil || !ip.IsValid() {
				// Loss of evidence is not evidence of a different exit.
				// Drop every lease BEFORE any retry. Only the first miss
				// gets an immediate retry; sustained outages are rate-limited.
				target, backup = backup, target
				if !paused {
					gate.Observe(guard.Identity{})
					paused = true
					timer.Reset(0)
					fmt.Fprintln(os.Stderr, "Cage Lite · 暂时无法确认专线出口，已断网。保留会话，正在复检…")
				} else {
					timer.Reset(interval)
				}
				continue
			}
			observed := expected
			observed.Exit = ip
			if paused {
				// current() checked the original association including the
				// gateway and join timestamp. Seal wins over late replies.
				if !gate.Recheck(observed) {
					stop(errors.New("专线代理已关闭"))
					return
				}
				paused = false
				fmt.Fprintln(os.Stderr, "Cage Lite · 专线出口复检通过，已恢复联网。中断的请求可重试。")
			} else if !gate.Observe(observed) {
				stop(errors.New("专线代理已关闭"))
				return
			}
			timer.Reset(interval - time.Since(started))
		}
	}()
	err := run(ctx)
	if reason := context.Cause(ctx); reason != nil {
		return reason
	}
	return err
}
