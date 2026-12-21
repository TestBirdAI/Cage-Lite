import SwiftUI

@main
struct CageLiteApp: App {
    init() {
        if CommandLine.arguments.contains("--self-test") {
            do {
                let report = try Report.run()
                guard report.passed else { exit(1) }
                print("Cage Lite: \(report.results.count) offline scenarios passed")
                exit(0)
            } catch {
                print("Core check failed: \(error)")
                exit(1)
            }
        }
    }

    var body: some Scene {
        Window("Cage Lite", id: "main") {
            WorkspaceView()
        }
        .defaultSize(width: 1030, height: 670)
        .windowResizability(.contentMinSize)
    }
}

struct DiagnosticsView: View {
    @State private var report: Report?
    @State private var running = false
    @State private var failed = false
    @State private var lastRun: Date?
    private let columns = ["断开旧连接", "拒绝新连接", "等待复检", "复检后恢复"]
    private let accent = Color(red: 0.08, green: 0.49, blue: 0.43)

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("专线断网测试").font(.title.bold())
                Text("使用模拟数据和内存连接。未接管本机网络，也不会启动 Claude Code。")
                    .foregroundStyle(.secondary)
            }
            Group {
                if let report {
                    matrix(report)
                } else if failed {
                    Label("无法读取检测结果，请重新构建完整应用。", systemImage: "exclamationmark.triangle")
                } else {
                    ProgressView("正在检测…")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 188)
            .padding(.horizontal, 16)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    if let report {
                        HStack(spacing: 7) {
                            Text(report.passed ? "全部通过" : "存在未通过的测试").bold()
                            if let lastRun {
                                Text(lastRun, style: .time).foregroundStyle(.secondary)
                            }
                        }
                        Text(report.claudeFound ? "已找到本机 Claude Code" : "常用路径中未找到 Claude Code")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(failed ? "测试未完成" : "正在调用本地核心…")
                    }
                }
                Spacer()
                Button { Task { await refresh() } } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                }
                .disabled(running)
                .buttonStyle(.borderedProminent).tint(accent).controlSize(.large)
                .keyboardShortcut("r", modifiers: .command)
            }.frame(height: 40)
        }
        .task { await refresh() }
    }

    private func matrix(_ report: Report) -> some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 12) {
            GridRow {
                Text("模拟场景").frame(width: 134, alignment: .leading)
                ForEach(columns, id: \.self) { title in
                    Text(title).frame(width: 90)
                }
            }.font(.callout).foregroundStyle(.secondary)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(report.results) { row in
                GridRow {
                    Text(row.title).frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(row.checks.indices, id: \.self) { index in
                        let ok = row.checks[index]
                        Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(ok ? accent : Color.red)
                            .accessibilityLabel(columns[index] + (ok ? "通过" : "未通过"))
                    }
                }
            }
        }
    }

    @MainActor private func refresh() async {
        guard !running else { return }
        running = true
        failed = false
        report = nil
        defer { running = false }
        do {
            report = try await Task.detached { try Report.run() }.value
            lastRun = Date()
        } catch {
            failed = true
        }
    }
}
