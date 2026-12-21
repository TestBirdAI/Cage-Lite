package live

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	"cagelite.local/core/internal/guard"
	"cagelite.local/core/internal/line"
)

type Result struct {
	Interface       string  `json:"interface"`
	IP              string  `json:"ip"`
	Region          string  `json:"region"`
	Sandboxed       bool    `json:"sandboxed"`
	Reused          bool    `json:"reused"`
	Alternate       string  `json:"alternate,omitempty"`
	AlternateRegion string  `json:"alternateRegion,omitempty"`
	Disconnected    bool    `json:"disconnected"`
	Denied          int     `json:"denied"`
	Held            bool    `json:"held"`
	Recovered       string  `json:"recovered,omitempty"`
	SampleMS        float64 `json:"sampleMs"`
	CloseMS         float64 `json:"closeMs"`
}

// A session never follows a new association, even to the same profile. Only a
// new session can pass verification again after a physical network change.
type session struct {
	wifi     line.WiFi
	baseline guard.Identity
	gate     *guard.Gate
	lost     atomic.Bool
}

func (s *session) observe(ip netip.Addr, full bool) bool {
	if !s.wifi.Current() {
		s.lost.Store(true)
	}
	if s.lost.Load() {
		return s.gate.Observe(guard.Identity{})
	}
	if full {
		ok := s.gate.Recheck(s.wifi.Identity(ip))
		if s.lost.Load() {
			return s.gate.Observe(guard.Identity{})
		}
		return ok
	}
	return s.gate.Observe(s.wifi.Identity(ip))
}

func (s *session) watch(ctx context.Context) {
	ticker := time.NewTicker(200 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			s.gate.Observe(guard.Identity{})
			return
		case <-ticker.C:
			if !s.wifi.Current() {
				s.lost.Store(true)
				s.gate.Observe(guard.Identity{})
				return
			}
		}
	}
}

func (s *session) check(ctx context.Context, endpoint string, full bool) (line.Trace, error) {
	t, err := line.Probe(ctx, s.wifi.Dial, endpoint)
	if err != nil {
		s.gate.Observe(guard.Identity{})
		return line.Trace{}, err
	}
	if !s.observe(t.IP, full) {
		return t, fmt.Errorf("出口 %s 或 Wi-Fi 与绑定不一致，已关闭", t.IP)
	}
	return t, nil
}

func waitActive(r *relay, n int32) error {
	until := time.Now().Add(700 * time.Millisecond)
	for r.active.Load() != n {
		if time.Now().After(until) {
			return fmt.Errorf("隧道数异常 %d，预期 %d", r.active.Load(), n)
		}
		time.Sleep(2 * time.Millisecond)
	}
	return nil
}

func ms(since time.Time) float64 { return float64(time.Since(since).Microseconds()) / 1000 }

// Run is a bounded diagnostic session. The worker can request only one fixed
// HTTPS trace endpoint. No other app is attached to a drill's relay.
func Run(parent context.Context, drill bool, notify func(Result) error) (out Result, err error) {
	b, err := line.Load()
	if err != nil {
		return out, err
	}
	w, err := b.Current()
	if err != nil {
		return out, err
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	baseline := w.Identity(b.Exit)
	s := &session{wifi: w, baseline: baseline, gate: guard.New(baseline)}
	go s.watch(ctx)
	proxy, err := listen(ctx, s.gate, w.Dial)
	if err != nil {
		return out, err
	}
	defer proxy.close()
	client, err := launch(ctx, proxy)
	if err != nil {
		return out, err
	}
	defer client.close()
	iso, err := client.call("isolation")
	if err != nil {
		return out, err
	}
	if !iso.ChildDenied {
		return out, errors.New("子进程未确认隔离")
	}
	out.Sandboxed = true
	if err = client.refused(); err != nil {
		return out, err
	}
	if _, err = s.check(ctx, line.Secondary, true); err != nil {
		return out, err
	}
	v, err := client.call("hold")
	if err != nil {
		return out, err
	}
	if !s.observe(v.Trace.IP, false) {
		return out, errors.New("沙箱内出口与绑定不符")
	}
	out.Interface, out.IP, out.Region = w.Name, v.Trace.IP.String(), v.Trace.Country
	// A second GET on the same persistent HTTPS stream establishes liveness.
	v, err = client.call("repeat")
	if err != nil {
		return out, err
	}
	if !s.observe(v.Trace.IP, false) || proxy.dials.Load() != 1 || proxy.active.Load() != 1 {
		return out, errors.New("未能确认 HTTPS 长连接")
	}
	out.Reused = true
	if notify != nil {
		return out, s.monitor(ctx, client, out, notify)
	}
	if !drill {
		return out, nil
	}
	if err = s.drill(ctx, proxy, client, &out); err != nil {
		return out, err
	}
	return out, nil
}

// Only the next trace request on this private test relay is directed down the
// existing system route. The held stream stays attached to the Wi-Fi socket.
func (s *session) drill(ctx context.Context, r *relay, c *worker, out *Result) error {
	alternate := line.DialFunc(func(ctx context.Context, endpoint string) (net.Conn, error) {
		if endpoint != line.Target {
			return nil, errors.New("非演练目标")
		}
		return (&net.Dialer{}).DialContext(ctx, "tcp4", line.Target)
	})
	r.drillDial.Store(&alternate)
	start := time.Now()
	sample, err := c.call("sample")
	if err != nil {
		s.gate.Observe(guard.Identity{})
		return err
	}
	observed := time.Now()
	out.SampleMS = ms(start)
	open := s.observe(sample.Trace.IP, false)
	if sample.Trace.IP == s.baseline.Exit {
		return errors.New("默认路径与专线出口相同，无法实测出口变化")
	}
	if open || s.lost.Load() || !sample.Trace.IP.Is4() {
		return errors.New("出口变化与链路状态无法确认")
	}
	out.Alternate, out.AlternateRegion = sample.Trace.IP.String(), sample.Trace.Country
	old, err := c.call("closed")
	if err != nil {
		return err
	}
	if !old.Closed || r.forced.Load() != 1 {
		return errors.New("未观察到已有连接关闭")
	}
	if err = waitActive(r, 0); err != nil {
		return err
	}
	out.CloseMS = ms(observed)
	out.Disconnected = true
	for i := 0; i < 3; i++ {
		if err = c.refused(); err != nil {
			return err
		}
		out.Denied++
	}
	// A matching routine sample must not turn the relay back on.
	t, err := line.Probe(ctx, s.wifi.Dial, line.Target)
	if err != nil {
		return err
	}
	if t.IP != s.baseline.Exit || s.observe(t.IP, false) {
		return errors.New("恢复前保持关闭验证失败")
	}
	if err = c.refused(); err != nil {
		return err
	}
	out.Held = true
	if _, err = s.check(ctx, line.Secondary, true); err != nil {
		return err
	}
	restored, err := c.call("sample")
	if err != nil {
		return err
	}
	if !s.observe(restored.Trace.IP, false) {
		return errors.New("复检后专线未恢复")
	}
	out.Recovered = restored.Trace.IP.String()
	return nil
}

// Keep an authenticated tunnel open and take a fresh HTTPS sample on a
// different socket each cycle. Never change the route in monitor mode.
func (s *session) monitor(ctx context.Context, c *worker, out Result, notify func(Result) error) error {
	if err := notify(out); err != nil {
		return err
	}
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if s.lost.Load() {
				return errors.New("Wi-Fi 发生变化，已切断")
			}
			v, err := c.call("sample")
			if err != nil {
				s.gate.Observe(guard.Identity{})
				return err
			}
			if !s.observe(v.Trace.IP, false) {
				return fmt.Errorf("实测出口 %s 或 Wi-Fi 发生变化，已切断", v.Trace.IP)
			}
			v, err = c.call("repeat")
			if err != nil {
				s.gate.Observe(guard.Identity{})
				return err
			}
			if !s.observe(v.Trace.IP, false) {
				return errors.New("长连接出口变化，已切断")
			}
			if err := notify(out); err != nil {
				return err
			}
		}
	}
}
