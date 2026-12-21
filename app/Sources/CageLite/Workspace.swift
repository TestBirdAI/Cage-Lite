import SwiftUI
import Network

private final class PathObserver: ObservableObject {
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    init() {
        monitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        monitor.start(queue: DispatchQueue(label: "cagelite.wifi"))
    }
    deinit { monitor.cancel() }
}

struct WorkspaceView: View {
    enum Panel: String, Identifiable {
        case network, login, profile, binding, systemMode
        var id: String { rawValue }
    }
    @AppStorage("profile") private var profile = "default"
    @AppStorage("project") private var project = ""
    @StateObject private var system = SystemMode()
    @StateObject private var path = PathObserver()
    @StateObject private var line = LiveSession()
    @State private var panel: Panel?
    @State private var newProfile = ""
    @State private var profiles = ["default"]
    @State private var console: Console?
    @State private var arguments: [String] = []
    @State private var job = ""
    @State private var running = false
    @State private var stopping = false
    @State private var result = ""
    @State private var confirmStop = false
    @State private var confirmLogout = false
    private var matched: Bool { line.info?.matched == true }
    private var ready: Bool { !running && matched }
    private var validName: Bool {
        newProfile.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$", options: .regularExpression) != nil
    }
    private var shortPath: String { (project as NSString).abbreviatingWithTildeInPath }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 258).background(.regularMaterial)
            Divider()
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                    Text(console == nil ? "工作区" : job).font(.headline)
                    if console != nil {
                        Text("·  " + profile).foregroundStyle(.secondary)
                        Spacer()
                        if running {
                            Button(stopping ? "正在停止…" : "停止", role: .destructive) { confirmStop = true }
                                .disabled(stopping)
                        } else {
                            Text(result).foregroundStyle(.secondary)
                            Button("关闭终端") { console = nil }
                        }
                    } else { Spacer() }
                }.padding(.horizontal, 22).frame(height: 54)
                Divider()
                if let console {
                    ConsolePane(console: console, arguments: arguments) { code in
                        if self.console === console {
                            result = stopping ? "已停止" : code == 0 ? "已完成" : "已退出 · " + (code.map(String.init) ?? "中断")
                            running = false
                            stopping = false
                            refresh()
                        }
                    }.id(ObjectIdentifier(console)).padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.07, green: 0.095, blue: 0.12))
                } else { welcome }
            }.frame(minWidth: 650, maxWidth: .infinity, maxHeight: .infinity)
        }.frame(minHeight: 592)
        .onAppear {
            refresh()
            if CommandLine.arguments.contains("--system-mode") { panel = .systemMode }
        }
        .onReceive(path.objectWillChange) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in console?.terminate() }
        .onDisappear { console?.terminate(); line.stop() }
        .onChange(of: profile) { _, _ in if !running { console = nil } }
        .confirmationDialog("停止当前会话并关闭连接？", isPresented: $confirmStop) {
            Button("停止会话", role: .destructive) { stopping = true; console?.terminate() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("退出此配置的 Claude 账号？", isPresented: $confirmLogout) {
            Button("退出登录", role: .destructive) { start("退出登录", ["claude", "auth", "logout"]) }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $panel, onDismiss: { refresh() }) { sheet in
            switch sheet {
            case .systemMode: SystemPanel(mode: system)
            case .network:
                VStack(spacing: 0) {
                    Dashboard()
                    Divider()
                    HStack { Spacer(); Button("完成") { panel = nil }.keyboardShortcut(.cancelAction) }.padding()
                }
            case .login: LoginView(profile: profile)
            case .binding: BindView()
            case .profile:
                VStack(alignment: .leading, spacing: 15) {
                    Text("添加配置").font(.title2.bold())
                    Text("每个配置使用单独的 Claude 登录目录和会话历史。")
                    TextField("例如 work", text: $newProfile).textFieldStyle(.roundedBorder)
                    Text("支持 1–40 位英文、数字、短横线和下划线，以字母或数字开头。").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button("取消") { panel = nil }.keyboardShortcut(.cancelAction)
                        Button("使用配置") {
                            profile = profiles.first { $0.lowercased() == newProfile.lowercased() } ?? newProfile
                            panel = nil
                        }.disabled(!validName).keyboardShortcut(.defaultAction)
                    }
                }.padding(24).frame(width: 412)
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack(spacing: 12) {
                Image(systemName: "shield.lefthalf.filled").font(.system(size: 23)).foregroundStyle(.white)
                    .frame(width: 43, height: 43).background(accent.gradient, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cage Lite").font(.title2.bold())
                    Text("macOS 原生沙箱").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("专线直连").font(.headline)
                    Spacer()
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain).help("更新 Wi-Fi 状态")
                }
                if let info = line.info {
                    Label(info.matched ? "Wi-Fi 与绑定一致" : "Wi-Fi 不匹配", systemImage: info.matched ? "wifi" : "wifi.slash")
                        .foregroundStyle(info.matched ? Color.primary : Color.orange)
                    Text(info.ip + "  ·  " + info.interface).font(.system(.callout, design: .monospaced))
                    Text(info.matched ? "绑定出口，启动时重新验证" : "已阻止启动，请连接已绑定的 Wi-Fi").font(.caption).foregroundStyle(.secondary)
                } else if line.error != nil {
                    Button("绑定专线…") { panel = .binding }.disabled(running)
                } else { Text("正在读取绑定…").foregroundStyle(.secondary) }
                Button { panel = .systemMode } label: {
                    Label("系统保护模式", systemImage: "network.badge.shield.half.filled")
                }.disabled(running)
                Button("专线检测与断网测试") { panel = .network }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("账号配置").font(.headline)
                    Spacer()
                    Menu {
                        Button("退出此配置的登录…") { confirmLogout = true }.disabled(!ready)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    Button { newProfile = ""; panel = .profile } label: { Image(systemName: "plus.circle") }
                        .buttonStyle(.plain).help("添加配置")
                }
                Picker("账号配置", selection: $profile) {
                    ForEach(profiles, id: \.self) { Text($0).tag($0) }
                }.labelsHidden()
                HStack {
                    Button("登录 Claude") { panel = .login }
                    Button("登录状态") { start("登录状态", ["claude", "auth", "status"]) }
                }.disabled(!ready)
            }.disabled(running)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("项目文件夹").font(.headline)
                if !project.isEmpty {
                    Text(shortPath).font(.callout).lineLimit(2).truncationMode(.middle).help(project)
                }
                Button(project.isEmpty ? "选择项目…" : "更换项目…") { choose() }
                Text("Claude 可读写所选目录中的文件。").foregroundStyle(.secondary).font(.caption)
            }.disabled(running)
            Spacer(minLength: 0)
            Button { start("环境检查", ["doctor"]) } label: {
                Label("检查运行环境", systemImage: "stethoscope")
            }.disabled(!ready)
        }.padding(22)
    }

    private var welcome: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "terminal.fill").font(.system(size: 50)).foregroundStyle(accent.gradient)
            Text("启动 Claude Code").font(.system(size: 27, weight: .semibold))
            Text(!matched ? "请先确认专线绑定和当前 Wi-Fi。" :
                project.isEmpty ? "首次使用请先登录，再选择要交给 Claude 的项目文件夹。" :
                "复检超时会暂停联网，验证通过后自动恢复。Wi-Fi 或出口变化会结束会话。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button(project.isEmpty ? "选择项目文件夹" : "启动 Claude") {
                    if project.isEmpty { choose() } else { start("Claude Code", ["claude"]) }
                }.buttonStyle(.borderedProminent).tint(accent).disabled(!ready && !project.isEmpty)
                Button("继续上次会话") { start("Claude Code", ["claude", "-c"]) }
                    .disabled(!ready || project.isEmpty)
            }.controlSize(.large)
            Spacer()
            VStack(spacing: 7) {
                Text("也可在项目目录的终端中运行").foregroundStyle(.secondary).font(.callout)
                Text("cage-lite " + (profile == "default" ? "" : "--profile \(profile) ") + "claude")
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("系统保护未启用时，直接运行 claude 不受保护。").font(.caption).foregroundStyle(.secondary)
            }.padding(.bottom, 25)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "选择项目"
        if !project.isEmpty { picker.directoryURL = URL(fileURLWithPath: project) }
        if picker.runModal() == .OK, let url = picker.url {
            project = url.resolvingSymlinksInPath().path
            console = nil
        }
    }
    private func start(_ label: String, _ args: [String]) {
        guard ready else { return }
        arguments = ["--profile", profile, "--project", project] + args
        job = label
        running = true
        stopping = false
        console = Console(frame: NSRect(x: 0, y: 0, width: 700, height: 520))
    }
    private func refresh() {
        line.start(.info)
        let dir = NSHomeDirectory() + "/Library/Application Support/com.testbird.cagelite/profiles"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        profiles = Array(Set(["default", profile] + names.filter {
            $0.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$", options: .regularExpression) != nil
        })).sorted()
    }
}

struct BindView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var ip = ""
    @State private var busy = false
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("绑定当前 Wi-Fi").font(.title2.bold())
            Text("输入已确认的专线公网 IPv4。两次检测都一致才会保存，不会覆盖已有绑定。")
            TextField("预期公网 IPv4", text: $ip).textFieldStyle(.roundedBorder)
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.disabled(busy)
                Button(busy ? "检查中…" : "验证并绑定") {
                    busy = true
                    let address = ip
                    Task {
                        let message = await Task.detached { () -> String in
                            let p = Process(), output = Pipe()
                            p.executableURL = helperURL
                            p.arguments = ["bind", address]
                            p.standardError = output
                            p.standardOutput = FileHandle.nullDevice
                            do { try p.run() } catch { return "无法启动检测程序" }
                            let data = output.fileHandleForReading.readDataToEndOfFile()
                            p.waitUntilExit()
                            return p.terminationStatus == 0 ? "" : String(decoding: data, as: UTF8.self)
                        }.value
                        busy = false
                        if message.isEmpty { dismiss() } else { error = message }
                    }
                }.disabled(busy || ip.isEmpty)
            }
        }.padding(24).frame(width: 420)
    }
}
