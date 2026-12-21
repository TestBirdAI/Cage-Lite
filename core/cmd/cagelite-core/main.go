// cagelite-core keeps offline selftests separate from opt-in network diagnostics.
package main

import (
	"cagelite.local/core/internal/launcher"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"time"

	"cagelite.local/core/internal/guard"
)

type result struct {
	Case         string `json:"scenario"`
	Disconnected bool   `json:"disconnected"`
	Denied       bool   `json:"denied"`
	Held         bool   `json:"held"`
	Restored     bool   `json:"restored"`
}

type report struct {
	ClaudeFound bool     `json:"claudeFound"`
	Results     []result `json:"results"`
}

func tryConnection(g *guard.Gate) bool {
	local, remote := net.Pipe()
	defer remote.Close()
	defer local.Close()
	release, ok := g.Admit(local)
	defer release()
	return ok
}

func exercise(name string, baseline, changed guard.Identity) result {
	r := result{Case: name}
	g := guard.New(baseline)
	if !g.Recheck(baseline) {
		return r
	}
	local, remote := net.Pipe()
	defer remote.Close()
	defer local.Close()
	release, ok := g.Admit(local)
	defer release()
	if !ok {
		return r
	}
	_ = remote.SetReadDeadline(time.Now().Add(time.Second))
	g.Observe(changed)
	var one [1]byte
	_, err := remote.Read(one[:])
	r.Disconnected = err == io.EOF
	r.Denied = !tryConnection(g)
	r.Held = !g.Observe(baseline) && !tryConnection(g)
	r.Restored = g.Recheck(baseline) && tryConnection(g)
	return r
}

func check() report {
	baseline := guard.Identity{WiFi: "demo", Gateway: netip.MustParseAddr("192.0.2.1"), Exit: netip.MustParseAddr("203.0.113.7")}
	wifi, gateway, exit := baseline, baseline, baseline
	wifi.WiFi = "other"
	gateway.Gateway = netip.MustParseAddr("192.0.2.2")
	exit.Exit = netip.MustParseAddr("198.51.100.42")
	return report{ClaudeFound: launcher.FindClaude() != "", Results: []result{
		exercise("wifi", baseline, wifi),
		exercise("gateway", baseline, gateway),
		exercise("exit", baseline, exit),
		exercise("missing", baseline, guard.Identity{}),
	}}
}

func main() {
	if len(os.Args) == 1 || os.Args[1] == "--help" || os.Args[1] == "help" {
		fmt.Println(`Cage Lite  0.4
  cage-lite claude [Claude 参数…]             在当前项目启动
  cage-lite --profile work claude auth login  登录独立账号
  cage-lite --profile work claude -c          继续会话
  cage-lite doctor                            检测专线、沙箱和 Claude 版本
  cage-lite line-info | verify-line | watch | drill | selftest
  cage-lite bind <已确认的专线公网IPv4>`)
		return
	}
	if len(os.Args) > 1 && os.Args[1] != "selftest" {
		if err := liveCommand(os.Args[1:]); err != nil {
			var child *exec.ExitError
			if errors.As(err, &child) && err == child && child.ExitCode() > 0 {
				os.Exit(child.ExitCode())
			}
			fmt.Fprintln(os.Stderr, "Cage Lite ·", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) != 2 || os.Args[1] != "selftest" {
		fmt.Fprintln(os.Stderr, "usage: cagelite-core selftest")
		os.Exit(2)
	}
	r := check()
	if err := json.NewEncoder(os.Stdout).Encode(r); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	for _, s := range r.Results {
		if !s.Disconnected || !s.Denied || !s.Held || !s.Restored {
			os.Exit(1)
		}
	}
}
