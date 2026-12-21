import SwiftUI
import NetworkExtension
import SystemExtensions
import Security

@MainActor
final class SystemMode: NSObject, ObservableObject, @preconcurrency OSSystemExtensionRequestDelegate {
    static let extensionID = "com.testbird.cagelite.network"
    @Published var status = "系统保护未启用"
    @Published var message = ""
    @Published var busy = false
    @Published var hasConfiguration = false
    @Published var active = false
    @Published var count = ""
    @Published private(set) var updateAvailable = false
    private var replacing = false
    private var request: OSSystemExtensionRequest?
    private var refreshing = false
    private var action: UUID?
    private var statusDeadline: Date?
    private var connection: NETunnelProviderSession?
    var available: Bool {
        guard #available(macOS 15, *) else { return false }
        let bundle = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions/" + Self.extensionID + ".systemextension")
        guard FileManager.default.fileExists(atPath: bundle.path),
              let task = SecTaskCreateFromSelf(nil),
              let flags = SecTaskCopyValueForEntitlement(task, "com.apple.developer.networking.networkextension" as CFString, nil) as? [String],
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.system-extension.install" as CFString, nil) as? Bool == true
        else { return false }
        return flags.contains("app-proxy-provider-systemextension") && flags.contains("content-filter-provider-systemextension")
    }

    private var binding: String? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.testbird.cagelite/binding.json")
        guard let s = try? String(contentsOf: path, encoding: .utf8), s.utf8.count < 2048 else { return nil }
        return s
    }

    func enable(updating: Bool = false) {
        guard !busy, available else { return }
        action = nil
        guard binding != nil else { message = "请先绑定专线。"; return }
        guard !updating || (active && updateAvailable) else { return }
        replacing = updating
        busy = true
        active = false
        count = ""
        status = updating ? "正在更新系统扩展" : "正在申请启用系统扩展"
        message = "如有系统提示，请批准 Cage Lite 网络扩展和网络过滤。"
        let r = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request = r
        r.delegate = self
        OSSystemExtensionManager.shared.submitRequest(r)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        status = "等待 macOS 批准"
        message = "请在系统设置的「通用 → 登录项与扩展 → 网络扩展」中批准 Cage Lite。"
    }
    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        ext.bundleIdentifier == Self.extensionID && ext.bundleVersion.compare(existing.bundleVersion, options: .numeric) != .orderedAscending ? .replace : .cancel
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        self.request = nil
        fail(error)
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        self.request = nil
        guard result == .completed else {
            busy = false
            status = "系统要求重启后再启用"
            message = "重启前请继续使用沙箱启动。"
            return
        }
        Task {
            do {
                if replacing { try await resumeAfterUpdate() }
                else { try await configure() }
            } catch { fail(error) }
        }
    }

    private func fail(_ error: Error) {
        active = false
        busy = false
        status = "未确认系统保护"
        message = String(error.localizedDescription.prefix(190)) + (hasConfiguration ? "。部分规则可能仍在阻断，请重试或停用。" : "")
    }
    private func proxy() async throws -> NETransparentProxyManager? {
        let managers = try await NETransparentProxyManager.loadAllFromPreferences()
        return managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.extensionID }
    }
    private func ownFilter() async throws -> NEFilterManager {
        let filter = NEFilterManager.shared()
        try await filter.loadFromPreferences()
        if let id = filter.providerConfiguration?.filterDataProviderBundleIdentifier, id != Self.extensionID {
            throw POSIXError(.EBUSY)
        }
        return filter
    }

    // Keep both saved configurations and the existing binding during an upgrade.
    private func resumeAfterUpdate() async throws {
        status = "正在确认新扩展状态"
        message = ""
        try await Task.sleep(for: .seconds(1))
        let filter = try await ownFilter()
        guard filter.isEnabled, filter.providerConfiguration?.filterDataProviderBundleIdentifier == Self.extensionID,
              let manager = try await proxy(), manager.isEnabled else { throw POSIXError(.ENOTCONN) }
        for _ in 0..<40 {
            if manager.connection.status != .disconnecting { break }
            try await Task.sleep(for: .milliseconds(125))
        }
        if manager.connection.status == .disconnected { try manager.connection.startVPNTunnel() }
        busy = false
        refresh()
    }

    private func configure() async throws {
        guard let text = binding else { throw POSIXError(.EINVAL) }
        status = "正在配置 Claude 网络过滤"
        let filter = try await ownFilter()
        let config = NEFilterProviderConfiguration()
        config.filterSockets = true
        config.filterDataProviderBundleIdentifier = Self.extensionID
        config.organization = "Cage Lite"
        filter.providerConfiguration = config
        filter.localizedDescription = "Cage Lite · Claude 网络过滤"
        filter.isEnabled = true
        try await filter.saveToPreferences()
        hasConfiguration = true
        status = "正在启动专线代理"
        let manager = try await proxy() ?? NETransparentProxyManager()
        if manager.connection.status != .disconnected && manager.connection.status != .invalid {
            manager.connection.stopVPNTunnel()
            for _ in 0..<40 {
                if [.disconnected, .invalid].contains(manager.connection.status) { break }
                try await Task.sleep(for: .milliseconds(125))
            }
            guard [.disconnected, .invalid].contains(manager.connection.status) else { throw POSIXError(.ETIMEDOUT) }
        }
        let tunnel = NETunnelProviderProtocol()
        tunnel.providerBundleIdentifier = Self.extensionID
        tunnel.serverAddress = "Cage Lite"
        tunnel.providerConfiguration = ["binding": text]
        manager.protocolConfiguration = tunnel
        manager.localizedDescription = "Cage Lite · Claude 专线"
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        if [.disconnected, .invalid].contains(manager.connection.status) {
            try manager.connection.startVPNTunnel()
        }
        busy = false
        message = ""
        refresh()
    }

    func disable() {
        guard !busy, available else { return }
        action = nil
        busy = true
        active = false
        status = "正在移除本应用的网络规则"
        Task {
            do {
                if let manager = try await proxy() {
                    manager.connection.stopVPNTunnel()
                    try await manager.removeFromPreferences()
                }
                let filter = try await ownFilter()
                if filter.providerConfiguration?.filterDataProviderBundleIdentifier == Self.extensionID {
                    try await filter.removeFromPreferences()
                }
                connection = nil
                hasConfiguration = false
                busy = false
                count = ""
                status = "系统保护已停用"
                message = "原来的沙箱启动方式仍可使用。"
            } catch { fail(error) }
        }
    }

    func refresh() {
        guard !busy, !refreshing else { return }
        guard available else {
            status = "系统保护未启用"
            message = "需要 macOS 15 或更高版本及含有效开发签名的系统扩展。当前请使用沙箱启动。"
            return
        }
        refreshing = true
        Task { [self] in
            defer { refreshing = false }
            do {
                let filter = try await ownFilter()
                let manager = try await proxy()
                guard !busy else { return }
                let on = filter.isEnabled && filter.providerConfiguration?.filterDataProviderBundleIdentifier == Self.extensionID
                hasConfiguration = on || manager != nil
                guard hasConfiguration else {
                    action = nil
                    active = false
                    if !status.hasPrefix("未确认") && !status.contains("重启") { status = "系统保护未启用"; message = "" }
                    return
                }
                guard on, let manager, manager.isEnabled, manager.connection.status == .connected else {
                    action = nil
                    active = false
                    status = "保护组件未全部就绪"
                    message = "请重试启用，无法确认接管前不要直接启动 Claude。"
                    return
                }
                guard let session = manager.connection as? NETunnelProviderSession else {
                    active = false
                    status = "无法确认扩展运行状态"
                    return
                }
                guard action == nil || (statusDeadline ?? .distantPast) < Date() else { return }
                if action != nil { active = false; status = "扩展状态读取超时" }
                let id = UUID()
                action = id
                statusDeadline = Date().addingTimeInterval(4)
                connection = session
                try session.sendProviderMessage(Data("status".utf8)) { [weak self] data in
                    Task { @MainActor in
                        guard let self, self.action == id, !self.busy else { return }
                        self.action = nil
                        guard let data, let s = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
                              let ready = s["ready"] as? Bool, s["filter"] as? Bool == true else {
                            self.active = false
                            self.status = "未核实过滤器运行状态"
                            return
                        }
                        let installed = s["build"] as? String ?? "0"
                        let bundled = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
                        self.updateAvailable = installed.compare(bundled, options: .numeric) == .orderedAscending
                        self.active = true
                        self.status = ready ? "专线已验证 · 过滤器运行中" : "专线未通过 · 正在阻断"
                        self.message = "请重新打开 Claude，已建立的旧连接不会自动迁入。"
                        self.count = "接管 \(s["accepted"] as? Int ?? 0)   活跃 \(s["active"] as? Int ?? 0)   拒绝 \(s["blocked"] as? Int ?? 0)   未匹配 \(s["unmatched"] as? Int ?? 0)"
                        if (s["unmatched"] as? Int ?? 0) > 0 { self.message = "存在无法关联的连接，已拒绝。请检查兼容性。" }
                    }
                }
            } catch { if !busy { fail(error) } }
        }
    }
}

struct SystemPanel: View {
    @ObservedObject var mode: SystemMode
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("系统保护模式", systemImage: "shield.lefthalf.filled").font(.title2.bold())
            Text("管控本机可识别的 Claude Code、Claude Desktop 和 Helper。专线不匹配时拒绝连接。")
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Text(mode.status).bold().foregroundStyle(mode.active ? Color.primary : .orange)
                    if !mode.message.isEmpty { Text(mode.message).textSelection(.enabled) }
                    if !mode.count.isEmpty { Text(mode.count).monospacedDigit() }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            Text("覆盖本机可识别的 HTTPS 连接。系统模式不隔离账号和文件，不控制云端任务、独立浏览器或无法归属的工具进程。").foregroundStyle(.secondary)
            HStack {
                if mode.busy { ProgressView().controlSize(.small) }
                if mode.hasConfiguration {
                    Button("停用…") { confirm = true }.disabled(mode.busy)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if mode.active && mode.updateAvailable {
                    Button("更新系统扩展") { mode.enable(updating: true) }.disabled(mode.busy)
                } else if !mode.active {
                    Button(mode.hasConfiguration ? "重新启用" : "启用系统保护") { mode.enable() }
                        .buttonStyle(.borderedProminent).tint(accent).disabled(!mode.available || mode.busy)
                }
            }
        }.padding(24).frame(width: 510)
        .onAppear { mode.refresh() }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in mode.refresh() }
        .confirmationDialog("停用后，直接启动 Claude 将使用系统网络。", isPresented: $confirm) {
            Button("停用系统保护", role: .destructive) { mode.disable() }
            Button("取消", role: .cancel) {}
        }
    }
}
