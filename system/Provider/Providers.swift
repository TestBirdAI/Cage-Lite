import Darwin
import Foundation
import Network
import NetworkExtension

// The wildcard excludes loopback. Add it explicitly, so a client's connection
// to a system HTTP/SOCKS proxy is handled before the local proxy receives it.
private func rules() -> [NENetworkRule] {
    var result = [NENetworkRule(remoteNetworkEndpoint: nil, remotePrefix: 0,
        localNetworkEndpoint: nil, localPrefix: 0, protocol: .any, direction: .outbound)]
    for (ip, prefix) in [("127.0.0.1", 32), ("::1", 128)] {
        result.append(NENetworkRule(remoteNetworkEndpoint: .hostPort(host: .init(ip), port: .any), remotePrefix: prefix,
            localNetworkEndpoint: nil, localPrefix: 0, protocol: .any, direction: .outbound))
    }
    return result
}

final class LineFilter: NEFilterDataProvider {
    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        let settings = NEFilterSettings(rules: rules().map { NEFilterRule(networkRule: $0, action: .filterData) }, defaultAction: .allow)
        apply(settings) { error in
            Claims.shared.filter(error == nil)
            completionHandler(error)
        }
    }
    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Claims.shared.filter(false)
        CageLineStop()
        completionHandler()
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard flow.direction != .inbound else { return .allow() }
        let origin = Origin.source(nil, flow.sourceAppAuditToken, flow.sourceProcessAuditToken)
        if origin == .unrelated { return .allow() }
        guard origin != .unverified, CageLineReady() == 1, Claims.shared.filtering,
              let socket = flow as? NEFilterSocketFlow, socket.socketProtocol == IPPROTO_TCP else {
            Claims.shared.deny()
            return .drop()
        }
        // No implicit allow when the proxy is absent or the two providers
        // cannot correlate a flow. Allow either callback ordering.
        if Claims.shared.has(flow.identifier) { return .allow() }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
            guard let self else { return }
            let pass = Claims.shared.has(flow.identifier) && CageLineReady() == 1
            if !pass { Claims.shared.deny(missing: true) }
            self.resumeFlow(flow, with: pass ? NEFilterNewFlowVerdict.allow() : NEFilterNewFlowVerdict.drop())
        }
        return .pause()
    }
}

final class LineProxy: NETransparentProxyProvider, NEAppProxyUDPFlowHandling {
    private var binding: String?
    private let registry = Claims.shared

    override func startProxy(options: [String:Any]?, completionHandler: @escaping (Error?) -> Void) {
        guard let config = protocolConfiguration as? NETunnelProviderProtocol,
              let text = config.providerConfiguration?["binding"] as? String, text.utf8.count < 2048,
              text.withCString({ CageLineStart($0) }) == 1 else {
            completionHandler(POSIXError(.EINVAL))
            return
        }
        binding = text
        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.includedNetworkRules = rules()
        setTunnelNetworkSettings(settings) { error in
            if error != nil { CageLineStop() }
            completionHandler(error)
        }
    }

    override func stopProxy(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        binding = nil
        CageLineStop()
        completionHandler()
    }
    override func sleep(completionHandler: @escaping () -> Void) {
        CageLineStop()
        completionHandler()
    }
    override func wake() {
        if let binding { _ = binding.withCString { CageLineStart($0) } }
    }
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard messageData == Data("status".utf8) else { completionHandler?(nil); return }
        var state = registry.snapshot()
        state["ready"] = CageLineReady() == 1
        state["build"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        completionHandler?(try? JSONSerialization.data(withJSONObject: state))
    }
    func handleNewUDPFlow(_ flow: NEAppProxyUDPFlow, initialRemoteFlowEndpoint remoteEndpoint: Network.NWEndpoint) -> Bool {
        handleNewFlow(flow)
    }
    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        let meta = flow.metaData
        let origin = Origin.source(meta.sourceAppSigningIdentifier, meta.sourceAppAuditToken)
        guard origin != .unrelated else { return false }
        // "false" on this API means bypass, never use it to reject a target.
        guard let tcp = flow as? NEAppProxyTCPFlow,
              case let .hostPort(host, port) = tcp.remoteFlowEndpoint,
              let id = meta.filterFlowIdentifier,
              case let .tunnel(target) = Decision.evaluate(origin: origin, tcp: true, host: String(describing: host),
                  port: port.rawValue, name: flow.remoteHostname, ready: CageLineReady() == 1),
              registry.admit(id) else { return reject(flow) }
        let fd = target.withCString { CageLineOpen($0) }
        guard fd >= 0 else {
            registry.release(id)
            return reject(flow)
        }
        PipeSession(tcp, id, fd)?.begin()
        return true
    }

    private func reject(_ flow: NEAppProxyFlow) -> Bool {
        registry.deny()
        let error = POSIXError(.EACCES)
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
        return true
    }
}

protocol FlowIO: AnyObject {
    func startIO(_ result: @escaping (Error?) -> Void)
    func receiveIO(_ result: @escaping (Data?, Error?) -> Void)
    func sendIO(_ data: Data, _ result: @escaping (Error?) -> Void)
    func closeIO()
}
extension NEAppProxyTCPFlow: FlowIO {
    func startIO(_ result: @escaping (Error?) -> Void) { open(withLocalFlowEndpoint: nil, completionHandler: result) }
    func receiveIO(_ result: @escaping (Data?, Error?) -> Void) { readData(completionHandler: result) }
    func sendIO(_ data: Data, _ result: @escaping (Error?) -> Void) { write(data, withCompletionHandler: result) }
    func closeIO() { closeReadWithError(nil); closeWriteWithError(nil) }
}

// One outstanding read and write per direction. No unbounded buffering. The
// Go side closes its private endpoint on gate revocation, including mid-dial.
final class PipeSession {
    private let flow: FlowIO
    private let id: UUID
    private let queue = DispatchQueue(label: "com.testbird.cagelite.flow")
    private let io: DispatchIO
    private let reader: DispatchSourceRead
    private var waiting = true
    private var done = false, pending = true
    private var keepAlive: PipeSession?

    init?(_ flow: FlowIO, _ id: UUID, _ fd: Int32) {
        let source = Darwin.dup(fd)
        guard source >= 0 else {
            Darwin.close(fd)
            Claims.shared.release(id)
            flow.closeIO()
            return nil
        }
        _ = fcntl(source, F_SETFD, FD_CLOEXEC)
        reader = DispatchSource.makeReadSource(fileDescriptor: source, queue: queue)
        self.flow = flow
        self.id = id
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        reader.setCancelHandler { Darwin.close(source) }
        reader.setEventHandler { [weak self] in self?.receiveLine() }
        io.setLimit(lowWater: 1)
        io.setLimit(highWater: 64 * 1024)
    }
    func begin() {
        keepAlive = self
        queue.asyncAfter(deadline: .now() + .seconds(12)) { [weak self] in
            if self?.pending == true { self?.end() }
        }
        flow.startIO { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.pending = false
                guard error == nil, !self.done else { self.end(); return }
                self.receiveApp()
                self.waiting = false
                self.reader.resume()
            }
        }
    }
    private func receiveApp() {
        guard !done else { return }
        flow.receiveIO { [weak self] data, error in
            guard let self else { return }
            self.queue.async {
                guard !self.done, error == nil, let data, !data.isEmpty else { self.end(); return }
                let chunk = data.withUnsafeBytes { DispatchData(bytes: $0) }
                self.io.write(offset: 0, data: chunk, queue: self.queue) { finished, _, code in
                    if code != 0 { self.end() }
                    else if finished { self.receiveApp() }
                }
            }
        }
    }
    private func receiveLine() {
        guard !done, !waiting else { return }
        var data = Data(count: 65536)
        let count = data.withUnsafeMutableBytes { buf in
            Darwin.recv(Int32(reader.handle), buf.baseAddress, buf.count, MSG_DONTWAIT)
        }
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard count > 0 else { end(); return }
        waiting = true
        reader.suspend()
        data.count = count
        flow.sendIO(data) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.done else { return }
                if error != nil { self.end(); return }
                self.waiting = false
                self.reader.resume()
            }
        }
    }
    private func end() {
        guard !done else { return }
        done = true
        Claims.shared.release(id)
        io.close(flags: .stop)
        reader.cancel()
        if waiting { waiting = false; reader.resume() }
        flow.closeIO()
        keepAlive = nil
    }
}
