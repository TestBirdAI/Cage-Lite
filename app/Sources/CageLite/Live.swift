import SwiftUI

struct LineInfo: Decodable {
    let interface, ip: String
    let matched: Bool
}

struct LiveResult: Decodable {
    let interface, ip, region: String
    let sandboxed, reused, disconnected, held: Bool
    let alternate, alternateRegion, recovered: String?
    let denied: Int
    let sampleMs, closeMs: Double

    var drillPassed: Bool {
        sandboxed && reused && disconnected && held && denied == 3 &&
        alternate != nil && alternate != ip && recovered == ip
    }
}

@MainActor
final class LiveSession: ObservableObject {
    @Published private(set) var info: LineInfo?
    @Published private(set) var result: LiveResult?
    @Published private(set) var error: String?
    @Published private(set) var updated: Date?
    @Published private(set) var mode: Mode?
    private var process: Process?
    private var control: Pipe?

    enum Mode: String {
        case info = "line-info", verify = "verify-line", drill, watch
    }

    func stop() {
        control?.fileHandleForWriting.closeFile()
        control = nil
        if let process, process.isRunning { process.terminate() }
        self.process = nil
        mode = nil
    }

    func start(_ action: Mode) {
        guard process == nil else { return }
        error = nil
        result = nil
        updated = nil
        mode = action
        let task = Process()
        let output = Pipe(), errors = Pipe(), input = Pipe()
        task.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cagelite-core")
        task.arguments = [action.rawValue]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = errors
        control = input
        process = task
        do { try task.run() } catch {
            self.error = "无法启动本地检测程序"
            stop()
            return
        }

        Task { [weak self] in
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard let self, self.process === task else { return }
                    let decoder = JSONDecoder()
                    if action == .info {
                        self.info = try decoder.decode(LineInfo.self, from: Data(line.utf8))
                    } else {
                        let data = try decoder.decode(LiveResult.self, from: Data(line.utf8))
                        guard data.sandboxed && data.reused && (action != .drill || data.drillPassed)
                        else { throw CocoaError(.fileReadCorruptFile) }
                        self.result = data
                        self.updated = Date()
                        self.info = nil
                    }
                }
                guard let self, self.process === task else { return }
                let reason = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !reason.isEmpty || (action == .info ? self.info == nil : self.result == nil) || action == .watch {
                    self.error = reason.isEmpty ? "专线检测中断，连接已关闭" : String(reason.prefix(180))
                    self.result = nil
                    self.info = nil
                }
                self.stop()
            } catch {
                guard let self, self.process === task else { return }
                self.error = "结果不完整，已结束检测"
                self.result = nil
                self.stop()
            }
        }
    }
}

struct Dashboard: View {
    @State private var live = true
    @StateObject private var session = LiveSession()
    private let teal = Color(red: 0.08, green: 0.49, blue: 0.43)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 24)).foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(teal.gradient, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Cage Lite").font(.title2.bold())
                    Text("TestBird  ·  macOS 原生沙箱").foregroundStyle(.secondary)
                }
                Spacer()
                Picker("测试模式", selection: $live) {
                    Text("专线实测").tag(true)
                    Text("离线演练").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 200)
                .disabled(session.mode != nil)
            }
            Divider()
            if live { liveView } else { DiagnosticsView() }
        }
        .padding(26)
        .frame(width: 650)
        .onAppear {
            // Normal launch only reads the saved local profile.
            session.start(.info)
        }
        .onDisappear { session.stop() }
    }

    private var liveView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("专线直连").font(.title.bold())
                Spacer()
                if session.mode == .watch && session.result != nil {
                    Label("持续检测中", systemImage: "waveform.path.ecg").foregroundStyle(.green)
                } else if session.mode != nil {
                    ProgressView().controlSize(.small)
                    Text("检测中…").foregroundStyle(.secondary)
                } else if let updated = session.updated {
                    Text("上次实测").foregroundStyle(.secondary)
                    Text(updated, style: .time).monospacedDigit()
                }
            }
            Text("仅测试沙箱中的 HTTPS 连接，不接管 Claude Code 或其他应用。")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                if let error = session.error {
                    Label("检测未通过", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else if let result = session.result {
                    row("专线出口", "\(result.ip)  ·  \(result.region)  ·  \(result.interface)")
                    row("原生沙箱", "主进程和子进程的直连测试均被拦截")
                    if let other = result.alternate, result.drillPassed {
                        row("测试出口", "\(other)  ·  \(result.alternateRegion ?? "")")
                        row("探测与切断", String(format: "探测 %.0f ms，发现变化后 %.1f ms 断开", result.sampleMs, result.closeMs))
                        row("连接状态", "旧连接已切断，拒绝 \(result.denied) 次新连接")
                        row("出口复检", "复检前保持关闭，复检后恢复专线")
                    } else {
                        row("HTTPS 长连接", "已验证同一连接可重复请求")
                        if let date = session.updated, session.mode == .watch {
                            row("上次检测", date.formatted(date: .omitted, time: .standard))
                        }
                    }
                } else {
                    row("绑定出口", session.info?.ip ?? "等待核验")
                    row("Wi-Fi 接口", session.info?.interface ?? "—")
                    if let info = session.info {
                        row("上次读取", info.matched ? "Wi-Fi 和网关与绑定一致" : "Wi-Fi 或网关不匹配")
                    }
                    row("检测状态", session.mode == nil ? "未在运行" : "正在核验连接")
                }
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: 204, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            Text("断网实测会让一条无账号的 Cloudflare 探测请求经过系统默认出口。持续检测每 5 秒核对一次出口，停止检测或关闭窗口即结束。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if session.mode != nil {
                    Spacer()
                    Button("停止检测") { session.stop() }
                } else {
                    Button("持续检测") { session.start(.watch) }
                    Spacer()
                    Button("实测断网") { session.start(.drill) }
                    Button("检测专线") { session.start(.verify) }
                        .buttonStyle(.borderedProminent).tint(teal)
                }
            }.controlSize(.large)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 16) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.medium).monospacedDigit().textSelection(.enabled)
        }
    }
}
