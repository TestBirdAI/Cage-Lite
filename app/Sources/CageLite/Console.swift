import SwiftUI
import SwiftTerm

let helperURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cagelite-core")
let accent = Color(red: 0.04, green: 0.49, blue: 0.43)

typealias Console = LocalProcessTerminalView

// Forward only input and sizing to the local PTY. Project output must not
// turn into a LaunchServices request or read the system clipboard via OSC.
@MainActor
final class ConsoleIO: TerminalViewDelegate {
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) { NSSound.beep() }
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func clipboardCopy(source: TerminalView, content: Data) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func notification(source: TerminalView, title: String, body: String) {}
    func progressReport(source: TerminalView, report: Terminal.ProgressReport) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        (source as? Console)?.send(source: source, data: data)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        (source as? Console)?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
}

struct ConsolePane: NSViewRepresentable {
    let console: Console
    let arguments: [String]
    let ended: (Int32?) -> Void

    @MainActor
    final class Delegate: NSObject, LocalProcessTerminalViewDelegate {
        let io = ConsoleIO()
        var ended: ((Int32?) -> Void)?
        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func processTerminated(source: TerminalView, exitCode: Int32?) { ended?(exitCode) }
        func processFailedToStart(source: TerminalView, error: LocalProcessError) { ended?(nil) }
    }
    func makeCoordinator() -> Delegate { Delegate() }
    func makeNSView(context: Context) -> Console {
        let delegate = context.coordinator
        delegate.ended = ended
        console.appearance = NSAppearance(named: .darkAqua)
        console.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        console.nativeBackgroundColor = .init(srgbRed: 0.07, green: 0.095, blue: 0.12, alpha: 1)
        console.nativeForegroundColor = .init(srgbRed: 0.91, green: 0.94, blue: 0.94, alpha: 1)
        console.processDelegate = delegate
        console.terminalDelegate = delegate.io
        DispatchQueue.main.async { [weak console] in
            guard let console, let window = console.window, console.processDelegate != nil else { return }
            window.makeFirstResponder(console)
            let env = ["HOME=" + NSHomeDirectory(), "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "TERM=xterm-256color"]
            console.startProcess(executable: helperURL.path, args: arguments, environment: env)
        }
        return console
    }
    func updateNSView(_ nsView: Console, context: Context) {}
    static func dismantleNSView(_ nsView: Console, coordinator: Delegate) {
        coordinator.ended = nil
        nsView.processDelegate = nil
        nsView.terminate()
    }
}
