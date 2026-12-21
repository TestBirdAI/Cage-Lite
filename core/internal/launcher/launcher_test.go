package launcher

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"cagelite.local/core/internal/live"
)

func TestWorkspacePolicy(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", root)
	t.Setenv("ANTHROPIC_API_KEY", "unit-test-fixture")
	for _, dir := range []string{"Library/Application Support", ".local/bin", ".ssh", "project", "sibling"} {
		if err := os.MkdirAll(filepath.Join(root, dir), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/bin/echo", filepath.Join(root, ".local/bin/claude")); err != nil {
		t.Fatal(err)
	}
	project := filepath.Join(root, "project")
	secret := filepath.Join(root, "sibling", "file")
	if err := os.WriteFile(secret, []byte("outside"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secret, filepath.Join(project, "link")); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{"/", root, filepath.Join(root, ".ssh"), filepath.Join(root, "Library")} {
		if _, e := Prepare("test", dir, false); e == nil {
			t.Errorf("accepted %s", dir)
		}
	}
	for _, name := range []string{"", "..", "foo/other", "/abc", "a b", "--help"} {
		if _, e := Prepare(name, project, false); e == nil {
			t.Errorf("accepted %s", name)
		}
	}
	w, err := Prepare("test", project, false)
	if err != nil {
		t.Fatal(err)
	}
	account, err := Prepare("other", project, true)
	if err != nil {
		t.Fatal(err)
	}
	if account.Home == w.Home || account.Project == w.Project || !inside(account.Home, account.Project) {
		t.Fatal("auth isolation")
	}
	target := filepath.Join(account.Home, ".claude", "other")
	if err := os.WriteFile(target, []byte("unrelated"), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	const script = `set -eu
test -z "${ANTHROPIC_API_KEY:-}"
test "$CLAUDE_CODE_TMPDIR" = "$HOME/tmp"
echo ok > local
echo ok > "$CLAUDE_CONFIG_DIR/settings"
echo ok > "$CLAUDE_CODE_TMPDIR/tmpfile"
test "$(cat local)" = ok
if cat link; then exit 21;fi
if cat "$1"; then exit 22;fi
if echo write > "$1"; then exit 23;fi
if cat "$2"; then exit 24;fi
exit 0`
	cmd := w.command(ctx, live.Route{Port: 43215, Token: "unit-test"}, "/bin/sh", "-c", script, "check", secret, target)
	if data, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("workspace isolation %s %v", data, err)
	}
	if raw, err := os.ReadFile(secret); err != nil || string(raw) != "outside" {
		t.Fatal("outside file altered")
	}
}

// Optional smoke test of the actual installed client. The disposable home
// has no account. The only permitted proxy is a local listener that never
// connects to an upstream server. This can run away from the bound Wi-Fi.
func TestNativeClaudeOffline(t *testing.T) {
	if os.Getenv("CAGELITE_CLIENT_TEST") != "1" {
		t.Skip("requires native Claude Code")
	}
	program := FindClaude()
	if program == "" {
		t.Fatal("missing native Claude Code")
	}
	temp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", temp)
	for _, dir := range []string{"Library/Application Support", ".local/bin", "project"} {
		if e := os.MkdirAll(filepath.Join(temp, dir), 0700); e != nil {
			t.Fatal(e)
		}
	}
	if e := os.Symlink(program, filepath.Join(temp, ".local/bin/claude")); e != nil {
		t.Fatal(e)
	}
	w, err := Prepare("test", filepath.Join(temp, "project"), false)
	if err != nil {
		t.Fatal(err)
	}
	local, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	go func() {
		for {
			c, e := local.Accept()
			if e != nil {
				return
			}
			c.Close()
		}
	}()
	route := live.Route{Port: local.Addr().(*net.TCPAddr).Port, Token: "test"}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	raw, e := w.command(ctx, route, w.Claude, "--version").Output()
	if e != nil || !bytes.Contains(raw, []byte("Claude Code")) {
		t.Fatal("version command failed", e)
	}
	raw, _ = w.command(ctx, route, w.Claude, "auth", "status").Output()
	var status struct{ LoggedIn *bool }
	if json.Unmarshal(raw, &status) != nil || status.LoggedIn == nil || *status.LoggedIn {
		t.Fatal("isolated account status was not signed out")
	}
}
