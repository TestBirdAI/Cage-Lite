package line

import (
	"context"
	"testing"
)

func TestTraceEvidence(t *testing.T) {
	valid := "fl=23\nip=203.0.113.8\nloc=SG\n"
	trace, err := parseTrace(valid)
	if err != nil || trace.IP.String() != "203.0.113.8" || trace.Country != "SG" {
		t.Fatal(trace, err)
	}
	for _, data := range []string{"", "ip=203.0.113.8", "ip=127.0.0.1\nloc=SG", "ip=::1\nloc=SG",
		"loc=SG\nip=192.168.2.1", valid + "ip=203.0.113.8\n", "ip=invalid\nloc=US"} {
		if _, e := parseTrace(data); e == nil {
			t.Errorf("bad sample was accepted: %q", data)
		}
	}
}

func TestRejectUnboundInterface(t *testing.T) {
	for _, endpoint := range []string{"1.1.1.1:443", "example.invalid:443", "[::1]:443"} {
		if c, err := (WiFi{}).Dial(context.Background(), endpoint); err == nil {
			c.Close()
			t.Fatalf("unbound dial to %s", endpoint)
		}
	}
}
