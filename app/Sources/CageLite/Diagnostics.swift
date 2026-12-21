import Foundation

struct Scenario: Decodable, Identifiable, Sendable {
    let scenario: String
    let disconnected, denied, held, restored: Bool
    var id: String { scenario }
    var checks: [Bool] { [disconnected, denied, held, restored] }
    var passed: Bool { checks.allSatisfy { $0 } }

    var title: String {
        switch scenario {
        case "wifi": return "Wi-Fi 变化"
        case "gateway": return "网关变化"
        case "exit": return "出口 IP 变化"
        case "missing": return "缺少检测结果"
        default: return "未知场景"
        }
    }
}

struct Report: Decodable, Sendable {
    let claudeFound: Bool
    let results: [Scenario]
    var passed: Bool { results.allSatisfy { $0.passed } }

    static func run() throws -> Report {
        let bundle = Bundle.main.bundleURL
        let helper = bundle.appendingPathComponent("Contents/Helpers/cagelite-core")
        let task = Process()
        task.executableURL = helper
        task.arguments = ["selftest"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try task.run()
        // The bundled helper writes only a bounded, single JSON report, then exits.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let report = try JSONDecoder().decode(Report.self, from: data)
        guard report.results.map(\.id) == ["wifi", "gateway", "exit", "missing"],
              task.terminationReason == .exit,
              task.terminationStatus == (report.passed ? 0 : 1)
        else { throw CocoaError(.fileReadCorruptFile) }
        return report
    }
}
