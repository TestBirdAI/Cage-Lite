import SwiftUI
import WebKit
import Network

// Keep editing actions for email addresses and codes. WebKit's default
// context menu can also offer opening a link in the system browser.
@MainActor
private final class LoginBrowser: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let editing: Set<String> = ["cut:", "copy:", "paste:", "selectAll:", "undo:", "redo:"]
        for item in menu.items where !editing.contains(item.action.map(NSStringFromSelector) ?? "") {
            menu.removeItem(item)
        }
    }
}

@MainActor
final class LoginSession: NSObject, ObservableObject, WKNavigationDelegate {
    private struct Route: Decodable { let port: UInt16; let token, ip: String }
    enum Stage { case checking, ready, waiting, signingIn, complete, failed }
    @Published var stage = Stage.checking
    @Published var status = "正在验证沙箱与登录页出口…"
    @Published var web: WKWebView?
    @Published private(set) var mail: WKWebView?
    @Published private(set) var mailStatus = ""
    @Published private(set) var notice = ""
    private var pendingMail: URL?
    private var mailLocation: NSKeyValueObservation?
    @Published private(set) var returnedFromMail = false
    @Published private(set) var submitting = false
    @Published private(set) var checkingMail = false
    private var expected = ""
    private var process: Process?
    private var input: Pipe?
    private let trace = URL(string: "https://one.one.one.one/cdn-cgi/trace")!

    private let helper: URL

    init(helper: URL = helperURL) {
        self.helper = helper
        super.init()
    }

    func prepare(_ profile: String) {
        close()
        stage = .checking
        status = "正在验证沙箱与登录页出口…"
        let task = Process(), output = Pipe(), pipe = Pipe()
        task.executableURL = helper
        task.arguments = ["--profile", profile, "login-web"]
        task.standardInput = pipe
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        input = pipe
        process = task
        do { try task.run() } catch { fail("无法启动登录程序"); return }
        Task { [weak self] in
            do {
                for try await text in output.fileHandleForReading.bytes.lines {
                    guard let self, self.process === task else { return }
                    if self.web == nil {
                        let route = try JSONDecoder().decode(Route.self, from: Data(text.utf8))
                        self.checkBrowser(route)
                    } else if self.stage == .waiting {
                        self.loadAuthorization(text)
                    }
                }
                guard let self, self.process === task else { return }
                task.waitUntilExit()
                if task.terminationStatus == 0 && self.stage == .signingIn {
                    self.close()
                    self.stage = .complete
                    self.status = "Claude 登录完成。关闭后可检查登录状态。"
                } else {
                    self.fail("登录已结束。请检查专线和运行环境后重试。")
                }
            } catch { if self?.process === task { self?.fail("登录程序返回的数据无效。") } }
        }
    }

    private func checkBrowser(_ route: Route) {
        guard let port = NWEndpoint.Port(rawValue: route.port) else { fail("代理端口无效"); return }
        expected = route.ip
        let store = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port), tlsOptions: nil)
        proxy.allowFailover = false
        proxy.applyCredential(username: "lite", password: route.token)
        store.proxyConfigurations = [proxy]
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let browser = LoginBrowser(frame: .zero, configuration: config)
        browser.navigationDelegate = self
        browser.allowsLinkPreview = false
        web = browser
        checkExit(in: browser)
    }

    /// Keep the original challenge alive. Only this second view may visit the
    /// pasted URL, and only after checking the proxy again in that exact view.
    func openMail(_ text: String) {
        guard stage == .ready || stage == .signingIn, mail == nil, !submitting,
              let web, process?.isRunning == true else { return }
        guard let link = LoginLink.email(text) else {
            notice = "请复制 Claude 邮件中登录按钮的原始链接。短链、邮件跟踪跳转和非官方地址无法打开。"
            return
        }
        let config = web.configuration
        let store = config.websiteDataStore
        guard !store.isPersistent, store.proxyConfigurations.count == 1,
              store.proxyConfigurations.first?.allowFailover == false else {
            fail("无法确认专线代理，已停止登录。")
            return
        }
        let tab = LoginBrowser(frame: .zero, configuration: config)
        tab.navigationDelegate = self
        tab.allowsLinkPreview = false
        checkingMail = true
        mail = tab
        pendingMail = link
        notice = ""
        mailStatus = "正在复核验证页出口…"
        // In-page routing via history.pushState does not always call didFinish.
        // Observe only this temporary view's location, never the page contents.
        mailLocation = tab.observe(\.url, options: [.new]) { [weak self, weak tab] _, _ in
            Task { @MainActor in
                guard let self, let tab, !tab.isLoading else { return }
                self.resumeOriginalIfNeeded(tab)
            }
        }
        checkExit(in: tab)
    }

    private func resumeOriginalIfNeeded(_ tab: WKWebView) {
        guard tab === mail, !checkingMail, pendingMail == nil,
              stage == .signingIn, web != nil, process?.isRunning == true,
              LoginLink.isAuthorizationPage(tab.url) else { return }
        // The original page owns this CLI login. Do not replay the OAuth URL,
        // copy any tokens between tabs or click the web consent button.
        returnToLogin()
    }

    func returnToLogin() {
        guard mail != nil else { return }
        returnedFromMail = stage == .signingIn
        closeMail()
    }

    func closeMail() {
        mailLocation?.invalidate()
        mailLocation = nil
        pendingMail = nil
        mail?.navigationDelegate = nil
        mail?.stopLoading()
        mail = nil
        checkingMail = false
        mailStatus = ""
        notice = ""
    }

    private func checkExit(in browser: WKWebView) {
        browser.load(URLRequest(url: trace, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === mail, pendingMail == nil {
            resumeOriginalIfNeeded(webView)
            return
        }
        let checkingMail = webView === mail && pendingMail != nil
        guard checkingMail || (webView === web && stage == .checking) else { return }
        guard webView.url == trace else { fail("检测页地址不符，已停止登录。"); return }
        // The only document inspected is the credential-free exit probe.
        webView.evaluateJavaScript("document.body.innerText") { [weak self, weak webView] value, _ in
            guard let self, let webView else { return }
            if checkingMail {
                guard self.mail === webView, self.pendingMail != nil else { return }
            } else {
                guard self.web === webView, self.stage == .checking else { return }
            }
            guard self.process?.isRunning == true, webView.url == self.trace, let text = value as? String,
                  text.components(separatedBy: .newlines).contains("ip=" + self.expected) else {
                self.fail("登录页出口不符，已停止登录。")
                return
            }
            if checkingMail, let link = self.pendingMail {
                self.pendingMail = nil
                self.mailStatus = (link.host ?? "Claude") + "  ·  " + self.expected
                webView.load(URLRequest(url: link, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
            } else {
                self.status = "登录页出口已确认  ·  " + self.expected
                self.stage = .ready
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, LoginLink.safeHTTPS(url), let frame = action.targetFrame,
              !action.shouldPerformDownload, process?.isRunning == true else {
            decisionHandler(.cancel)
            return
        }
        if webView === mail {
            if pendingMail != nil {
                decisionHandler(url == trace ? .allow : .cancel)
                return
            }
            // Refuse external redirects and app handoffs from a pasted link.
            guard !frame.isMainFrame || LoginLink.firstParty(url) else {
                notice = "已拦截站外跳转，请返回原登录页。"
                decisionHandler(.cancel)
                return
            }
            if frame.isMainFrame { mailStatus = (url.host ?? "Claude") + "  ·  " + expected }
        } else if webView === web, stage == .signingIn || (stage == .checking && url == trace) {
            if stage == .signingIn && frame.isMainFrame {
                status = (url.host ?? "Claude") + "  ·  " + expected
            }
        } else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === mail, pendingMail == nil {
            checkingMail = false
            resumeOriginalIfNeeded(webView)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        if webView === mail && pendingMail == nil {
            closeMail()
            notice = "邮件验证页连接失败。请检查专线或重新获取邮件，不会改用系统浏览器。"
        } else if webView === web || webView === mail {
            fail("登录页连接失败（\((error as NSError).code)），未切换到系统浏览器。")
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === web || webView === mail { fail("登录窗口已停止，请重试。") }
    }

    func begin() {
        guard stage == .ready, mail == nil else { return }
        notice = ""
        stage = .waiting
        status = "正在请求 Claude 授权链接…"
        send("1")
        Task { [weak self, weak process] in
            try? await Task.sleep(for: .seconds(20))
            if self?.process === process && self?.stage == .waiting {
                self?.fail("未获取到有效的 Claude 授权链接，请检查 Claude Code 版本。")
            }
        }
    }
    private func loadAuthorization(_ line: String) {
        guard let url = LoginLink.authorization(line), let host = url.host else { return }
        stage = .signingIn
        status = host + "  ·  " + expected
        web?.load(URLRequest(url: url))
    }
    func submit(_ code: String, fromClipboard: Bool = false) {
        guard stage == .signingIn, !submitting, mail == nil, process?.isRunning == true else { return }
        let candidate = fromClipboard ? LoginLink.pastedAuthorizationCode(code) : LoginLink.authorizationCode(code)
        guard let text = candidate else {
            if fromClipboard {
                notice = "未识别完整的授权码，未提交。请复制网页上的 Claude Code 授权码，或手动填入下方。"
                return
            }
            notice = "这里仅用于 Claude Code 授权码。邮件链接请用上方按钮，邮箱验证码请填回网页。"
            return
        }
        notice = ""
        submitting = true
        send(text + "\n")
        Task { [weak self, weak process] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, let process, self.process === process, self.submitting else { return }
            self.submitting = false
            self.notice = "仍未收到 Claude Code 的登录结果。请确认专线状态及授权码是否过期。"
        }
    }
    private func send(_ text: String) {
        do { try input?.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
        catch { fail("登录程序已停止。") }
    }
    private func fail(_ message: String) {
        close()
        stage = .failed
        status = message
    }
    func close() {
        closeMail()
        returnedFromMail = false
        submitting = false
        web?.navigationDelegate = nil
        web?.stopLoading()
        web = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        input?.fileHandleForWriting.closeFile()
        input = nil
    }
}

struct LoginPage: NSViewRepresentable {
    let browser: WKWebView
    func makeNSView(context: Context) -> WKWebView { browser }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct LoginView: View {
    let profile: String
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = LoginSession()
    @State private var code = ""
    private func submitCode() {
        if code.isEmpty {
            session.submit(NSPasteboard.general.string(forType: .string) ?? "", fromClipboard: true)
        } else {
            session.submit(code)
            code = ""
        }
    }

    private var pasteMail: some View {
        Button {
            let board = NSPasteboard.general
            let text = board.string(forType: .string) ?? board.string(forType: .URL) ?? ""
            session.openMail(text)
        } label: {
            Label("粘贴邮件链接", systemImage: "envelope.open")
        }
        .help("仅在点按时读取剪贴板，在专线验证页打开链接")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("登录 Claude  ·  " + profile, systemImage: "lock.shield").font(.headline)
                Spacer()
                if session.mail != nil || session.stage == .signingIn {
                    Text(session.mail == nil ? session.status : session.mailStatus)
                        .font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                Button("关闭") { session.close(); dismiss() }
            }.padding(16)
            Divider()
            if !session.notice.isEmpty {
                Label(session.notice, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout)
                    .fixedSize(horizontal: false, vertical: true).padding(10)
            }
            if session.stage == .signingIn || session.mail != nil {
                HStack(spacing: 12) {
                    if session.mail != nil {
                        Button(session.stage == .ready ? "返回" : "返回登录页") { session.returnToLogin() }
                            .buttonStyle(.borderedProminent).tint(accent)
                        Text(session.stage == .ready
                             ? "如显示邮箱验证码，请填回发起登录的窗口。"
                             : "若出现授权按钮，请返回登录页授权。若显示邮箱验证码，请记下后返回填写。")
                            .foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        if session.returnedFromMail {
                            Label("请在此页完成验证和授权，再复制授权码。", systemImage: "arrow.uturn.backward.circle")
                            Spacer()
                            pasteMail
                        } else {
                            Text("邮箱登录时，请右键复制邮件里的登录链接，不要直接点击。")
                            Spacer()
                            pasteMail.buttonStyle(.borderedProminent).tint(accent)
                        }
                    }
                }.disabled(session.submitting).padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                ZStack {
                    if session.stage == .signingIn, let web = session.web {
                        LoginPage(browser: web).id(ObjectIdentifier(web))
                            .opacity(session.mail == nil ? 1 : 0)
                            .allowsHitTesting(session.mail == nil)
                            .accessibilityHidden(session.mail != nil)
                    }
                    if let mail = session.mail {
                        LoginPage(browser: mail).id(ObjectIdentifier(mail))
                            .opacity(session.checkingMail ? 0 : 1)
                        if session.checkingMail { ProgressView("正在复核邮件验证页的出口…") }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.mail == nil {
                    Divider()
                    HStack {
                        if session.submitting {
                            ProgressView().controlSize(.small)
                            Text("正在确认 Claude Code 登录结果…")
                            Spacer()
                        } else {
                            SecureField("Claude Code 授权码（邮箱验证码请填在网页上）", text: $code)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { if !code.isEmpty { submitCode() } }
                            Button(code.isEmpty ? "粘贴并提交授权码" : "提交授权码", action: submitCode)
                                .buttonStyle(.borderedProminent).tint(accent)
                        }
                    }.padding(16)
                }
            } else {
                VStack(spacing: 16) {
                    if session.stage == .checking || session.stage == .waiting { ProgressView() }
                    else {
                        Image(systemName: session.stage == .failed ? "exclamationmark.triangle" : "checkmark.shield")
                            .font(.system(size: 34)).foregroundStyle(session.stage == .failed ? Color.orange : accent)
                    }
                    Text(session.status).font(.headline).textSelection(.enabled)
                    if session.stage == .ready {
                        Text("授权页面只在此窗口打开。关闭后清除临时网页数据。").foregroundStyle(.secondary)
                        Button("继续登录") { session.begin() }.buttonStyle(.borderedProminent).tint(accent).controlSize(.large)
                        HStack {
                            Text("已在其他窗口申请登录邮件？").foregroundStyle(.secondary)
                            pasteMail
                        }
                    }
                    if session.stage == .failed { Button("重试") { session.prepare(profile) } }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(width: 760, height: (session.stage == .signingIn || session.mail != nil) ? 660 : 365)
        .onAppear { session.prepare(profile) }
        .onDisappear { code = ""; session.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in session.close() }
    }
}
