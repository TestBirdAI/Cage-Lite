// Package launcher starts native Claude Code with a per-session egress route
// and a per-profile home. The controlling Go process never receives credentials.
package launcher

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"

	"cagelite.local/core/internal/live"
)

var namePattern = regexp.MustCompile("^[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}$")

type Workspace struct{ Project, Home, Claude, Helper string }

func FindClaude() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	for _, p := range []string{filepath.Join(home, ".local/bin/claude"), "/opt/homebrew/bin/claude", "/usr/local/bin/claude"} {
		path, err := filepath.EvalSymlinks(p)
		if err != nil {
			continue
		}
		if stat, e := os.Stat(path); e == nil && stat.Mode().IsRegular() && stat.Mode().Perm()&0111 != 0 {
			return path
		}
	}
	return ""
}
func inside(a, b string) bool {
	rel, err := filepath.Rel(strings.ToLower(a), strings.ToLower(b))
	return err == nil && rel != ".." && !strings.HasPrefix(rel, "../")
}
func privateDir(base string, dirs ...string) (string, error) {
	p := base
	for _, d := range dirs {
		p = filepath.Join(p, d)
		err := os.Mkdir(p, 0700)
		if err != nil && !errors.Is(err, os.ErrExist) {
			return "", err
		}
		fi, err := os.Lstat(p)
		if err != nil || !fi.IsDir() || fi.Mode().Perm()&0077 != 0 {
			return "", fmt.Errorf("配置目录权限异常或链接不安全 %s", p)
		}
	}
	return p, nil
}

func Prepare(profile, project string, login bool) (Workspace, error) {
	var w Workspace
	if !namePattern.MatchString(profile) {
		return w, errors.New("配置名称须为 1 至 40 位英文字母、数字、短横线或下划线，以字母或数字开头")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return w, err
	}
	cfg, err := os.UserConfigDir()
	if err != nil {
		return w, err
	}
	w.Claude = FindClaude()
	if w.Claude == "" {
		return w, errors.New("未找到原生 Claude Code，请先安装")
	}
	exe, err := os.Executable()
	if err != nil {
		return w, err
	}
	w.Helper, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return w, err
	}
	if !login {
		path, e := filepath.Abs(project)
		if e != nil {
			return w, e
		}
		w.Project, e = filepath.EvalSymlinks(path)
		if e != nil {
			return w, e
		}
		fi, e := os.Stat(w.Project)
		if e != nil || !fi.IsDir() {
			return w, errors.New("项目必须是本机文件夹")
		}
		if inside(w.Project, home) || inside(w.Project, w.Helper) || inside(w.Project, w.Claude) || inside(w.Project, filepath.Join(cfg, "com.testbird.cagelite")) {
			return w, errors.New("请单独选择项目，不能共享整个主目录、应用或配置目录")
		}
		restricted := []string{"/System", "/Applications", "/Library", "/private/etc", "/usr", "/opt/homebrew", cfg}
		for _, name := range []string{"Library", ".claude", ".claude-cage", ".ssh", ".gnupg", ".aws", ".codex", ".config", ".local", ".kube"} {
			restricted = append(restricted, filepath.Join(home, name))
		}
		for _, protected := range restricted {
			if inside(protected, w.Project) {
				return w, errors.New("不能把系统、账户或密钥目录作为项目")
			}
		}
	}
	w.Home, err = privateDir(cfg, "com.testbird.cagelite", "profiles", profile, "home")
	if err != nil {
		return w, err
	}
	for _, dir := range []string{".claude", "tmp", "login"} {
		if _, err = privateDir(w.Home, dir); err != nil {
			return w, err
		}
	}
	if login {
		w.Project = filepath.Join(w.Home, "login")
	}
	return w, nil
}

// The profile allows loopback listeners for OAuth callbacks. The only
// permitted outbound TCP destination is this session's authenticated proxy.
// File reads are limited to the selected workspace, sandbox home and toolchain.
const profile = `(version 1)
(deny default)
(import "system.sb")
(allow process-fork process-exec sysctl-read)
(allow signal (target self))
(allow file-read-metadata)
(allow file-read* file-map-executable
    (subpath "/usr") (subpath "/bin") (subpath "/sbin")
    (subpath "/Library/Developer") (subpath "/Applications/Xcode.app")
    (subpath "/opt/homebrew/bin") (subpath "/opt/homebrew/opt")
    (subpath "/opt/homebrew/lib") (subpath "/opt/homebrew/Cellar")
    (subpath "/opt/homebrew/share") (subpath "/private/etc")
    (literal (param "CLAUDE")) (literal (param "HELPER"))
    (subpath (param "HOME")) (subpath (param "PROJECT")))
(allow file-write* (subpath (param "HOME")) (subpath (param "PROJECT")))
(allow file-read* file-write-data file-ioctl
    (literal "/dev/tty") (literal (param "TTY")))
(deny network*)
(allow network-bind network-inbound (local tcp "localhost:*"))
(allow network-outbound (remote tcp "localhost:%d"))
(deny mach-lookup (global-name "com.apple.coreservices.launchservicesd")
    (global-name "com.apple.lsd.open") (global-name "com.apple.lsd.mapdb"))
(deny process-exec (literal "/usr/bin/open") (literal "/usr/bin/osascript"))
`

// Grant the interactive session only its own pseudo-terminal, if any.
func controllingTTY() string {
	fi, err := os.Stdin.Stat()
	if err == nil && fi.Mode()&os.ModeCharDevice != 0 {
		devices, _ := filepath.Glob("/dev/ttys*")
		for _, path := range devices {
			if candidate, e := os.Stat(path); e == nil && os.SameFile(fi, candidate) {
				return path
			}
		}
	}
	return "/dev/tty"
}

func (w Workspace) command(ctx context.Context, r live.Route, program string, args ...string) *exec.Cmd {
	params := []string{"-D", "TTY=" + controllingTTY(), "-D", "HOME=" + w.Home, "-D", "PROJECT=" + w.Project, "-D", "HELPER=" + w.Helper, "-D", "CLAUDE=" + w.Claude, "-p", fmt.Sprintf(profile, r.Port), program}
	cmd := exec.CommandContext(ctx, "/usr/bin/sandbox-exec", append(params, args...)...)
	cmd.Dir = w.Project
	proxy := r.ProxyURL()
	cmd.Env = []string{
		"HOME=" + w.Home, "CLAUDE_CONFIG_DIR=" + filepath.Join(w.Home, ".claude"), "TMPDIR=" + filepath.Join(w.Home, "tmp") + "/",
		"CLAUDE_CODE_TMPDIR=" + filepath.Join(w.Home, "tmp"), "CLAUDE_TMPDIR=" + filepath.Join(w.Home, "tmp"),
		"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "SHELL=/bin/zsh",
		"LANG=en_US.UTF-8", "TERM=xterm-256color", "COLORTERM=truecolor", "BROWSER=/usr/bin/false",
		"HTTP_PROXY=" + proxy, "HTTPS_PROXY=" + proxy, "http_proxy=" + proxy, "https_proxy=" + proxy,
		"NO_PROXY=", "no_proxy=", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1", "DISABLE_AUTOUPDATER=1",
		"GIT_CONFIG_NOSYSTEM=1", "CAGE_LITE_ACTIVE=1",
	}
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 2 * time.Second
	return cmd
}

func Execute(ctx context.Context, account, project string, args []string, action string) error {
	doctor, webLogin := action == "doctor", action == "login-web"
	if webLogin {
		out, e := os.Stdout.Stat()
		if e != nil || out.Mode()&os.ModeNamedPipe == 0 {
			return errors.New("请在应用中登录")
		}
		args = []string{"auth", "login"}
	}
	isAuth := len(args) > 0 && args[0] == "auth"
	w, err := Prepare(account, project, isAuth || doctor)
	if err != nil {
		return err
	}
	return live.Protected(ctx, func(ctx context.Context, r live.Route) error {
		pre, cancel := context.WithTimeout(ctx, 12*time.Second)
		defer cancel()
		check := w.command(pre, r, w.Helper, "sandbox-preflight")
		check.Stderr = os.Stderr
		if e := check.Run(); e != nil {
			return fmt.Errorf("原生沙箱隔离检查未通过 %w", e)
		}
		// Use an independent TLS client in the exact same sandbox. It must
		// traverse the authenticated relay and report the bound public address.
		curl := w.command(pre, r, "/usr/bin/curl", "-q", "-fsS", "--max-time", "8", "--cacert", "/etc/ssl/cert.pem", "https://one.one.one.one/cdn-cgi/trace")
		data, e := curl.Output()
		if e != nil || !strings.Contains("\n"+string(data), "\nip="+r.Exit.String()+"\n") {
			return errors.New("沙箱内 HTTPS 出口验证失败，未启动 Claude")
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if webLogin {
			// Private anonymous pipe to the embedded login view. Never emit
			// this capability to a terminal or to the diagnostic logs.
			if e := json.NewEncoder(os.Stdout).Encode(map[string]any{"port": r.Port, "token": r.Token, "ip": r.Exit}); e != nil {
				return e
			}
			// Wait for the web view's independent egress check and user action.
			ready := make(chan bool, 1)
			go func() {
				var marker [1]byte
				_, err := io.ReadFull(os.Stdin, marker[:])
				ready <- err == nil && marker[0] == '1'
			}()
			select {
			case ok := <-ready:
				if !ok {
					return errors.New("登录已取消")
				}
			case <-ctx.Done():
				return ctx.Err()
			}
		} else if doctor || len(args) == 0 || args[0] == "-c" || isAuth && len(args) > 1 && args[1] == "login" {
			fmt.Fprintf(os.Stderr, "Cage Lite · %s · %s · %s  专线检查通过，沙箱已开启\n", account, r.Interface, r.Exit)
		}
		if doctor {
			args = []string{"--version"}
		}
		cmd := w.command(ctx, r, w.Claude, args...)
		cmd.Stdin = os.Stdin
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if webLogin {
			cmd.Stderr = os.Stdout
		}
		return cmd.Run()
	})
}
