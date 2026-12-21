package main

import (
	"cagelite.local/core/internal/launcher"
	"cagelite.local/core/internal/line"
	"cagelite.local/core/internal/live"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func liveCommand(args []string) error {
	if args[0] == "sandbox-preflight" {
		return live.CheckInherited()
	}
	if args[0] == "sandbox-child" || args[0] == "sandbox-worker" {
		return live.Worker(args[0] == "sandbox-child")
	}
	root, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	profile, project := "default", "."
	for len(args) >= 2 && (args[0] == "--profile" || args[0] == "--project") {
		if args[0] == "--profile" {
			profile = args[1]
		} else {
			project = args[1]
		}
		args = args[2:]
	}
	if len(args) == 0 {
		return errors.New("请指定 claude 或 doctor")
	}
	if args[0] == "claude" || args[0] == "doctor" || args[0] == "login-web" {
		return launcher.Execute(root, profile, project, args[1:], args[0])
	}
	ctx, cancel := context.WithTimeout(root, 45*time.Second)
	defer cancel()
	switch args[0] {
	case "line-info":
		b, err := line.Load()
		if err != nil {
			return err
		}
		_, e := b.Current()
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"interface": b.Interface, "ip": b.Exit, "matched": e == nil})
	case "verify-line", "drill":
		r, err := live.Run(ctx, args[0] == "drill", nil)
		if err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(r)
	case "watch":
		// Tie a watch to the owning app/terminal. EOF releases all sockets.
		monitor, done := context.WithCancel(root)
		defer done()
		go func() { _, _ = io.Copy(io.Discard, os.Stdin); done() }()
		enc := json.NewEncoder(os.Stdout)
		_, err := live.Run(monitor, false, func(v live.Result) error { return enc.Encode(v) })
		if monitor.Err() != nil {
			return nil
		}
		return err
	case "bind":
		if len(args) != 2 {
			return errors.New("usage: cagelite-core bind EXPECTED_IPV4")
		}
		expected, err := netip.ParseAddr(args[1])
		if err != nil || !expected.Is4() {
			return errors.New("需要显式指定预期 IPv4")
		}
		b, err := line.Bind(ctx, expected)
		if err != nil {
			return err
		}
		fmt.Printf("Bound %s to verified exit %s\n", b.Interface, b.Exit)
		return nil
	}
	return errors.New("unknown command")
}
