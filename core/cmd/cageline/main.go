// macOS system extension static library. No privileged helper or listener.
package main

import "C"
import (
	"cagelite.local/core/internal/live"
	"net"
	"os"
	"syscall"
)

var bridge live.SystemBridge

//export CageLineStart
func CageLineStart(binding *C.char) C.int {
	if binding == nil || bridge.Start([]byte(C.GoString(binding))) != nil {
		return 0
	}
	return 1
}

//export CageLineStop
func CageLineStop() { bridge.Stop() }

//export CageLineReady
func CageLineReady() C.int {
	if bridge.Ready() {
		return 1
	}
	return 0
}

//export CageLineOpen
func CageLineOpen(target *C.char) C.int {
	if target == nil || !bridge.Ready() {
		return -1
	}
	pair, e := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if e != nil {
		return -1
	}
	syscall.CloseOnExec(pair[0])
	syscall.CloseOnExec(pair[1])
	file := os.NewFile(uintptr(pair[0]), "CageLine")
	conn, e := net.FileConn(file)
	file.Close()
	if e != nil || !bridge.Attach(conn, C.GoString(target)) {
		syscall.Close(pair[1])
		return -1
	}
	return C.int(pair[1])
}

func main() {}
