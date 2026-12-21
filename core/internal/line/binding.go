package line

import (
	"cagelite.local/core/internal/guard"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
)

type Binding struct {
	Interface   string     `json:"interface"`
	Fingerprint string     `json:"profileSHA256"`
	Gateway     netip.Addr `json:"gateway"`
	Exit        netip.Addr `json:"exit"`
}

func (w WiFi) Identity(ip netip.Addr) guard.Identity {
	return guard.Identity{WiFi: w.Profile, Gateway: w.Gateway, Exit: ip}
}

func bindingPath() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "com.testbird.cagelite", "binding.json"), nil
}

func Load() (Binding, error) {
	p, err := bindingPath()
	if err != nil {
		return Binding{}, err
	}
	data, err := os.ReadFile(p)
	if err != nil {
		return Binding{}, errors.New("还没有可读取的专线绑定")
	}
	return ParseBinding(data)
}

func ParseBinding(data []byte) (Binding, error) {
	var b Binding
	if json.Unmarshal(data, &b) != nil || b.Interface == "" || len(b.Fingerprint) != 64 || !b.Gateway.Is4() || !Public(b.Exit) {
		return Binding{}, errors.New("专线绑定无效")
	}
	return b, nil
}

func (b Binding) Current() (WiFi, error) {
	w, err := Read(b.Interface)
	if err != nil {
		return WiFi{}, err
	}
	if w.Gateway != b.Gateway || w.Profile != b.Fingerprint {
		return WiFi{}, errors.New("当前 Wi-Fi 或网关与绑定不符，已拒绝连接")
	}
	return w, nil
}

// Only create a binding for an explicitly expected IP. A subsequent bind
// cannot silently replace another line.
func Bind(ctx context.Context, expected netip.Addr) (Binding, error) {
	name, err := WiFiName(ctx)
	if err != nil {
		return Binding{}, err
	}
	w, err := Read(name)
	if err != nil {
		return Binding{}, err
	}
	for _, target := range []string{Target, Secondary} {
		t, e := Probe(ctx, w.Dial, target)
		if e != nil {
			return Binding{}, e
		}
		if t.IP != expected {
			return Binding{}, fmt.Errorf("直连出口 %s 与指定 IP 不符，未绑定", t.IP)
		}
	}
	if !w.Current() {
		return Binding{}, errors.New("绑定时 Wi-Fi 已变更")
	}
	b := Binding{w.Name, w.Profile, w.Gateway, expected}
	p, err := bindingPath()
	if err != nil {
		return Binding{}, err
	}
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		return Binding{}, err
	}
	data, err := json.Marshal(b)
	if err != nil {
		return Binding{}, err
	}
	f, err := os.CreateTemp(filepath.Dir(p), ".binding-*")
	if err != nil {
		return Binding{}, err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	closeErr := f.Close()
	if err != nil {
		return Binding{}, err
	}
	if closeErr != nil {
		return Binding{}, closeErr
	}
	if err = os.Link(f.Name(), p); err != nil {
		if old, e := Load(); e == nil && old == b {
			return b, nil
		}
		return Binding{}, errors.New("专线基准已存在或无法保存，未覆盖")
	}
	return b, nil
}
