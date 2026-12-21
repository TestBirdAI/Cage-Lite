//go:build darwin && cgo

// Adapted from TestBirdAI/Claude-Cage fbf265c5. See LICENSE.Claude-Cage.
package line

/*
#cgo LDFLAGS: -framework CoreFoundation -framework SystemConfiguration
#include <CoreFoundation/CoreFoundation.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <stdlib.h>

static CFDictionaryRef dictionary(CFDictionaryRef values, CFStringRef key) {
	CFTypeRef value = CFDictionaryGetValue(values, key);
	return value && CFGetTypeID(value) == CFDictionaryGetTypeID() ? value : NULL;
}

static Boolean copyString(CFTypeRef value, char *output, CFIndex size) {
	return value && CFGetTypeID(value) == CFStringGetTypeID() &&
		CFStringGetCString(value, output, size, kCFStringEncodingUTF8);
}

static CFTypeRef firstAddress(CFTypeRef addresses) {
	if (!addresses || CFGetTypeID(addresses) != CFArrayGetTypeID() ||
	    CFArrayGetCount(addresses) == 0) return NULL;
	return CFArrayGetValueAtIndex(addresses, 0);
}

// Read AirPort association, link and IPv4 service state in a single Dynamic
// Store transaction. ProfileID is opaque and survives SSID/BSSID redaction.
// Missing or changed OS fields do not authorize a connection.
static Boolean readWiFi(const char *name, char *profile, char *router, char *address, double *joined) {
	CFStringRef device = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
	if (!device) return false;
	CFStringRef airport = CFStringCreateWithFormat(NULL, NULL, CFSTR("State:/Network/Interface/%@/AirPort"), device);
	CFStringRef link = CFStringCreateWithFormat(NULL, NULL, CFSTR("State:/Network/Interface/%@/Link"), device);
	const void *keys[] = {airport, link};
	const void *patterns[] = {CFSTR("^State:/Network/Service/[^/]+/IPv4$")};
	CFArrayRef requested = CFArrayCreate(NULL, keys, 2, &kCFTypeArrayCallBacks);
	CFArrayRef match = CFArrayCreate(NULL, patterns, 1, &kCFTypeArrayCallBacks);
	CFDictionaryRef state = SCDynamicStoreCopyMultiple(NULL, requested, match);
	CFRelease(requested);
	CFRelease(match);
	Boolean ok = false;
	if (state) {
		CFDictionaryRef wifi = dictionary(state, airport);
		CFDictionaryRef linkState = dictionary(state, link);
		if (wifi && linkState && CFDictionaryGetValue(linkState, CFSTR("Active")) == kCFBooleanTrue &&
		    CFDictionaryGetValue(wifi, CFSTR("Power Status")) == kCFBooleanTrue &&
		    copyString(CFDictionaryGetValue(wifi, CFSTR("ProfileID")), profile, 65)) {
			CFTypeRef timestamp = CFDictionaryGetValue(wifi, CFSTR("AutoJoinTimestamp"));
			if (timestamp && CFGetTypeID(timestamp) == CFDateGetTypeID()) {
				*joined = CFDateGetAbsoluteTime(timestamp);
			}
			CFIndex count = CFDictionaryGetCount(state);
			const void **values = calloc((size_t)count, sizeof(void *));
			if (values) {
				CFDictionaryGetKeysAndValues(state, NULL, values);
				for (CFIndex i = 0; i < count; i++) {
					CFDictionaryRef service = values[i];
					if (CFGetTypeID(service) != CFDictionaryGetTypeID()) continue;
					CFTypeRef iface = CFDictionaryGetValue(service, CFSTR("InterfaceName"));
					if (iface && CFEqual(iface, device) &&
					    copyString(CFDictionaryGetValue(service, CFSTR("Router")), router, 16) &&
					    copyString(firstAddress(CFDictionaryGetValue(service, CFSTR("Addresses"))), address, 16)) {
						ok = true;
						break;
					}
				}
				free(values);
			}
		}
		CFRelease(state);
	}
	CFRelease(airport);
	CFRelease(link);
	CFRelease(device);
	return ok;
}
*/
import "C"

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os/exec"
	"strings"
	"syscall"
	"unsafe"
)

// The interface is resolved from the hardware inventory. Never silently select
// the default route, which may be a virtual adapter.
func WiFiName(ctx context.Context) (string, error) {
	cmd := exec.CommandContext(ctx, "/usr/sbin/networksetup", "-listallhardwareports")
	cmd.Env = []string{"LC_ALL=C", "PATH=/usr/sbin:/usr/bin:/bin"}
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	lines := strings.Split(string(output), "\n")
	for i, line := range lines {
		if strings.TrimSpace(line) == "Hardware Port: Wi-Fi" && i+1 < len(lines) {
			name, ok := strings.CutPrefix(strings.TrimSpace(lines[i+1]), "Device: ")
			if ok && strings.HasPrefix(name, "en") {
				return name, nil
			}
		}
	}
	return "", errors.New("无法识别 Wi-Fi 物理网卡")
}

// A profile fingerprint is stable across joins. The IP and association time
// are deliberately session-local so reconnects force fresh validation.
type WiFi struct {
	Name    string
	Profile string
	Gateway netip.Addr
	Address netip.Addr
	Index   int
	Joined  float64
}

func Read(name string) (WiFi, error) {
	var p [65]C.char
	var gw, ip [16]C.char
	var joined C.double
	device := C.CString(name)
	defer C.free(unsafe.Pointer(device))
	if C.readWiFi(device, &p[0], &gw[0], &ip[0], &joined) == 0 {
		return WiFi{}, errors.New("当前 Wi-Fi 身份或网关不可读")
	}
	profile, err := hex.DecodeString(C.GoString(&p[0]))
	if err != nil || len(profile) != 32 || strings.Trim(C.GoString(&p[0]), "0") == "" {
		return WiFi{}, errors.New("无效 Wi-Fi 标识")
	}
	gateway, _ := netip.ParseAddr(C.GoString(&gw[0]))
	addr, _ := netip.ParseAddr(C.GoString(&ip[0]))
	iface, err := net.InterfaceByName(name)
	if err != nil || iface.Flags&net.FlagUp == 0 || !addr.Is4() || !addr.IsGlobalUnicast() || !gateway.Is4() || !gateway.IsGlobalUnicast() {
		return WiFi{}, errors.New("Wi-Fi 物理链路不可用")
	}
	return WiFi{name, fmt.Sprintf("%x", sha256.Sum256(profile)), gateway, addr, iface.Index, float64(joined)}, nil
}

func (w WiFi) Current() bool {
	now, err := Read(w.Name)
	return err == nil && now == w
}

// Dial only literal IPv4 endpoints. Pin both the source address and Darwin
// interface before connect. Any failure is terminal, never retry via default.
func (w WiFi) Dial(ctx context.Context, endpoint string) (net.Conn, error) {
	remote, err := netip.ParseAddrPort(endpoint)
	if err != nil || !remote.Addr().Is4() || !w.Current() {
		return nil, errors.New("专线接口已变更或目标无效")
	}
	d := net.Dialer{
		LocalAddr: net.TCPAddrFromAddrPort(netip.AddrPortFrom(w.Address, 0)),
		Control: func(_, _ string, c syscall.RawConn) error {
			var bindErr error
			if err := c.Control(func(fd uintptr) {
				bindErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, w.Index)
			}); err != nil {
				return err
			}
			return bindErr
		},
	}
	conn, err := d.DialContext(ctx, "tcp4", endpoint)
	if err != nil {
		return nil, err
	}
	if conn.LocalAddr().(*net.TCPAddr).AddrPort().Addr().Unmap() != w.Address || !w.Current() {
		conn.Close()
		return nil, errors.New("专线地址或 Wi-Fi 已变化")
	}
	return conn, nil
}
