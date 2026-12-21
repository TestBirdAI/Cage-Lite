package line

import (
	"testing"
)

func TestTargets(t *testing.T) {
	for _, target := range []string{"127.0.0.1:443", "10.0.0.1:443", "[::1]:443", "[::ffff:8.8.8.8]:443", "0.0.0.0:443", "198.18.0.3:443", "100.64.1.2:443", "169.254.169.254:443", "a.local:443", "a.localhost:443", "user@example.com:443", "x..com:443", "-foo.org:443", "abc:443", "a.com:80", "a.com:443/"} {
		if _, err := HTTPSAddress(target); err == nil {
			t.Error("accepted", target)
		}
	}
	for _, target := range []string{"api.anthropic.com:443", "Claude.ai:443", "1.1.1.1:443"} {
		if _, err := HTTPSAddress(target); err != nil {
			t.Error("refused", target)
		}
	}
}

func TestDNSValidation(t *testing.T) {
	const start = `{"Status":0,"Question":[{"name":"a.test.","type":1}],"Answer":[`
	const ip = `{"type":1,"name":"a.test.","data":"1.1.1.1"}`
	valid := start + ip + "]}"
	if got, e := parseAnswers("a.test", []byte(valid)); e != nil || len(got) != 1 || got[0].String() != "1.1.1.1" {
		t.Error(got, e)
	}
	if _, e := parseAnswers("b.test", []byte(valid)); e == nil {
		t.Error("different query accepted")
	}
	for _, bad := range []string{"{}", start + "]}", start + ip + `,{"type":1,"name":"a.test.","data":"192.168.0.1"}]}`} {
		if _, e := parseAnswers("a.test", []byte(bad)); e == nil {
			t.Error("unsafe result accepted")
		}
	}
}
