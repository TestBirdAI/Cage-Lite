import Foundation
import Security

func check(_ condition: @autoclosure () -> Bool, _ text: String) {
    guard condition() else {
        FileHandle.standardError.write(Data(("FAILED " + text + "\n").utf8))
        exit(1)
    }
    print("PASS", text)
}

func verify(path: String, expected: Origin) {
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    var item: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &item) == errSecSuccess, let item else {
        print("unavailable", url.lastPathComponent); exit(1)
    }
    let actual = Origin.inspect(item)
    check(actual == expected, "signature \(url.lastPathComponent) -> \(actual)")
}
func verifyProcess(_ path:String, expected:Origin) throws {
    let test = Process(), input = Pipe(), output = Pipe()
    test.executableURL = URL(fileURLWithPath:"build/system/test-audit")
    test.arguments = [path]
    test.standardInput = input
    test.standardOutput = output
    try test.run()
    let token = try output.fileHandleForReading.read(upToCount: MemoryLayout<audit_token_t>.size) ?? Data()
    let start = DispatchTime.now().uptimeNanoseconds
    let actual = Origin.source(nil, token, token)
    let cold = DispatchTime.now().uptimeNanoseconds
    if expected == .cli {
        for _ in 0..<20 {
            guard Origin.source("com.anthropic.claude-code", token, token) == .cli else { exit(1) }
        }
        let end = DispatchTime.now().uptimeNanoseconds
        print("CLI cold ms", Double(cold-start)/1e6, "20 warm ms", Double(end-cold)/1e6)
        check(Decision.evaluate(origin: actual, tcp: true, host: "example.org", port: 443, name: nil, ready: false) == .deny, "cached identity still blocked offline")
    }
    if token.count > 0 { try input.fileHandleForWriting.write(contentsOf: Data([1])) }
    input.fileHandleForWriting.closeFile()
    test.waitUntilExit()
    check(test.terminationStatus == 0 && actual == expected, "kernel identity " + URL(fileURLWithPath:path).lastPathComponent + " -> " + actual.rawValue)
}

func checkSignatures() {
    func key(_ token: UInt8, _ hash: UInt8) -> VerifiedSignatures.Key {
        .init(token: Data([token]), hash: Data([hash]), identifier: "com.anthropic.claude-code")
    }
    let cache = VerifiedSignatures(capacity: 1)
    let a = key(1, 1), b = key(2, 1), c = key(1, 2)
    check(!cache.verify(a) { false } && cache.verify(a) { true }, "failed signatures are not remembered")
    check(cache.verify(a) { false }, "warm signature")
    check(!cache.verify(b) { false } && !cache.verify(c) { false }, "new process and changed code require validation")
    check(cache.verify(b) { true } && !cache.verify(a) { false }, "bounded cache eviction")
    let expired = VerifiedSignatures(lifetime: .zero)
    check(expired.verify(a) { true } && !expired.verify(a) { false }, "expired signature must be verified again")
    let calls = DispatchSemaphore(value: 0)
    let shared = VerifiedSignatures()
    DispatchQueue.concurrentPerform(iterations: 16) { _ in
        guard shared.verify(a, { calls.signal(); Thread.sleep(forTimeInterval: 0.02); return true }) else { exit(1) }
    }
    check(calls.wait(timeout: .now()) == .success && calls.wait(timeout: .now()) == .timedOut, "simultaneous filter and proxy perform one validation")
}
checkSignatures()
check(Origin.identify("Q6L2SF6YDW.com.anthropic.claude-code") == .cli, "signed CLI id")
check(Origin.identify("com.anthropic.claudefordesktop.helper.other") == .unrelated, "no wildcard match")
check(Decision.evaluate(origin: .unverified, tcp: true, host: "example.org", port: 443, name: nil, ready: true) == .deny, "unverified target")
for target in [Origin.cli, .desktop, .helper] {
    check(Decision.evaluate(origin: target, tcp: true, host: "1.1.1.1", port: 443, name: nil, ready: false) == .deny, "\(target) blocked until ready")
    check(Decision.evaluate(origin: target, tcp: false, host: "1.1.1.1", port: 443, name: nil, ready: true) == .deny, "\(target) UDP denied")
    check(Decision.evaluate(origin: target, tcp: true, host: "127.0.0.1", port: 7897, name: nil, ready: true) == .tunnel(""), "\(target) local proxy captured")
    check(Decision.evaluate(origin: target, tcp: true, host: "198.18.0.1", port: 443, name: "example.org", ready: true) == .tunnel("example.org:443"), "\(target) named HTTPS")
}
check(Decision.evaluate(origin: .unrelated, tcp: false, host: "localhost", port: 7897, name: nil, ready: false) == .bypass, "unrelated flow untouched")
let id = UUID(), state = Claims()
check(!state.admit(id), "filter absent")
state.filter(true)
check(state.admit(id) && state.has(id) && !state.has(UUID()) && !state.admit(id), "claim exact flow once")
state.filter(false)
check(!state.has(id), "stale flow revoked")
check(CageLineReady() == 0 && CageLineOpen("example.org:443") == -1, "static bridge closed on boot")
if CommandLine.arguments.contains("--local") {
    verify(path: "/opt/homebrew/bin/claude", expected: .cli)
    let desktop = "/Applications/Claude.app"
    verify(path: desktop, expected: .desktop)
    for suffix in ["", " (Renderer)", " (GPU)", " (Plugin)"] {
        verify(path: desktop + "/Contents/Frameworks/Claude Helper" + suffix + ".app", expected: .helper)
    }
    verify(path: "/Applications/Clash Verge.app", expected: .unrelated)
    verify(path: "/usr/bin/curl", expected: .unrelated)
    if CommandLine.arguments.contains("--audit") {
        try verifyProcess("/opt/homebrew/bin/claude", expected: .cli)
        try verifyProcess(desktop + "/Contents/MacOS/Claude", expected: .desktop)
        try verifyProcess(desktop + "/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", expected: .helper)
        try verifyProcess("/usr/bin/curl", expected: .unrelated)
    }
    let user = FileManager.default.homeDirectoryForCurrentUser
    let file = user.appendingPathComponent("Library/Application Support/com.testbird.cagelite/binding.json")
    let binding = try String(contentsOf: file, encoding: .utf8)
    check(binding.withCString { CageLineStart($0) } == 1, "actual local binding accepted")
    Thread.sleep(forTimeInterval: 4)
    if CageLineReady() == 1 {
        print("Bound network ready after both probes")
        let fd = CageLineOpen("1.1.1.1:443")
        check(fd >= 0, "accepted on bound line")
        CageLineStop()
        if fd >= 0 { close(fd) }
    } else {
        check(CageLineOpen("1.1.1.1:443") == -1 && CageLineOpen("") == -1, "current unverified line denied, direct and local proxy")
        CageLineStop()
    }
    check(CageLineReady() == 0 && CageLineOpen("1.1.1.1:443") == -1, "closed after stop")
}

// Run the provider's exact byte pump against a private Unix socket instead
// of making any network request, including multiple 64 KiB boundaries.
private final class Fixture: FlowIO {
    private var sent = false
    private let lock = NSLock()
    let closed = DispatchSemaphore(value: 0)
    let complete = DispatchSemaphore(value: 0)
    let payload = Data(repeating: 0x53, count: 256 * 1024 + 27)
    var output = Data()
    func startIO(_ result: @escaping (Error?) -> Void) { result(nil) }
    func receiveIO(_ result: @escaping (Data?, Error?) -> Void) {
        if !sent { sent = true; result(payload, nil) }
    }
    func sendIO(_ data: Data, _ result: @escaping (Error?) -> Void) {
        lock.withLock { output.append(data); if output.count == payload.count { complete.signal() } }
        result(nil)
    }
    func closeIO() { closed.signal() }
}

private func checkSocketpair() throws {
    var pair: [Int32] = [0,0]
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "private socket pair")
    let app = Fixture(), key = UUID()
    let peer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    Claims.shared.filter(true)
    check(Claims.shared.admit(key), "filter claim")
    let timeout = DispatchWorkItem { print("stream pump timed out"); exit(1) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
    defer { timeout.cancel() }
    PipeSession(app, key, pair[0])?.begin()
    let sent = try peer.read(upToCount: app.payload.count) ?? Data()
    var outbound = sent
    while outbound.count < app.payload.count {
        guard let part = try peer.read(upToCount: app.payload.count - outbound.count), !part.isEmpty else { break }
        outbound.append(part)
    }
    check(outbound == app.payload, "outbound stream integrity")
    try peer.write(contentsOf: outbound)
    check(app.complete.wait(timeout: .now() + 3) == .success && app.output == app.payload, "inbound stream integrity")
    try peer.close()
    check(app.closed.wait(timeout: .now() + 3) == .success && !Claims.shared.has(key), "socket loss closes application flow")
    Claims.shared.filter(false)
}
try checkSocketpair()
