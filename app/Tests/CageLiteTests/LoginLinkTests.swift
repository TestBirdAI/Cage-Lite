import Foundation
import XCTest
import WebKit
@testable import CageLite

final class LoginLinkTests: XCTestCase {
    func testKeepsOpaqueEmailData() {
        for address in ["https://claude.ai/magic-link#sample=a+b%23c",
                        "https://claude.ai/magic-link?test=%2F%3F&k=v#sample",
                        "https://claude.com/cai/magic-link/?test=x",
                        "https://claude.ai:443/auth/verify_magic_link?test=only"] {
            XCTAssertEqual(LoginLink.email(" \n" + address + "\t")?.absoluteString, address)
        }
    }

    func testRejectsUntrustedOrAmbiguousPaste() {
        for text in ["", "123456", "https://claude.ai/magic-link", "https://claude.ai/login?test=x",
                     "https://claude.ai/oauth/authorize?test=x", "https://claude.ai/magic-link-redirect?test=x",
                     "https://claude.ai/magic-link/../chat?test=x", "https://claude.ai/%6dagic-link?x",
                     "https://claude.ai/magic-link#x\nhttps://example.org", "https://claude.ai/magic-link?x y",
                     "https://claude.ai/magic-link#x\u{0}y", "https://claude.ai/magic-link?%zz",
                     "https://mail.example.org/?url=https://claude.ai/magic-link#x",
                     "javascript:alert(1)", "file:///magic-link?x", "claude://magic-link?x",
                     "http://claude.ai/magic-link?x", "https://claude.ai/magic-link#" + String(repeating: "x", count: 16385)] {
            XCTAssertNil(LoginLink.email(text))
        }
        for host in ["claude.ai:7897", "claude.ai.example.com", "claude.ai@evil.invalid", "user@claude.ai",
                     "claude.ai.", "%63laude.ai", "claude.ai\\@evil.invalid", "127.0.0.1", "[::1]", "localhost",
                     "clаude.ai", "evil.invalid?redirect=claude.ai", "claude.ai%00.invalid", "www.claude.ai"] {
            XCTAssertNil(LoginLink.email("https://" + host + "/magic-link?x"))
        }
    }

    func testSeparatesCodeAndLink() {
        XCTAssertEqual(LoginLink.authorizationCode(" test-code#state\n"), "test-code#state")
        for text in ["", "https://claude.ai/magic-link?x", "https%3A%2F%2Fclaude.ai%2Fmagic-link",
                     "foo\nbar", "\u{1B}x", " https://example.org/a#x "] {
            XCTAssertNil(LoginLink.authorizationCode(text))
        }
        XCTAssertNotNil(LoginLink.authorization("Visit https://claude.ai/oauth/authorize?test=true"))
        XCTAssertNotNil(LoginLink.authorization("https://claude.com/cai/oauth/authorize?test=true"))
        XCTAssertNil(LoginLink.authorization("https://claude.ai/magic-link#example"))
        XCTAssertNil(LoginLink.authorization("https://claude.ai.bad.invalid/oauth/authorize?test=true"))
        for blocked in ["http://localhost:9000", "claude://action", "https://evil.invalid/",
                        "https://claude.ai:7897/", "https://abc@claude.ai/"] {
            XCTAssertFalse(LoginLink.firstParty(URL(string: blocked)!))
        }
    }

    func testConsentRouteAndCodeButton() {
        for url in ["https://claude.ai/oauth/authorize?opaque",
                    "https://claude.com/cai/oauth/authorize?state=example",
                    "https://platform.claude.com/oauth/authorize/"] {
            XCTAssertTrue(LoginLink.isAuthorizationPage(URL(string: url)))
        }
        for url in ["https://claude.ai/login?returnTo=/oauth/authorize",
                    "https://claude.ai/magic-link#example",
                    "https://claude.ai/oauth/code/callback", "https://claude.ai/oauth/authorize-untrusted",
                    "https://evil.invalid/oauth/authorize", "http://localhost:9000/callback"] {
            XCTAssertFalse(LoginLink.isAuthorizationPage(URL(string: url)))
        }
        let sample = "sample_code-123456#sample_state-1234"
        XCTAssertEqual(LoginLink.pastedAuthorizationCode(" " + sample + "\n"), sample)
        for raw in ["123456", "this-is-a-password", "a#b", "https://claude.ai/magic-link#" + sample,
                    "https://claude.ai/oauth/authorize?test", sample + "#duplicate", sample + "\nother", ""] {
            XCTAssertNil(LoginLink.pastedAuthorizationCode(raw))
        }
        XCTAssertNil(LoginLink.authorizationCode("123456"))
    }

    @MainActor
    func testInactiveSessionCannotOpenLink() {
        let session = LoginSession()
        session.openMail("https://claude.ai/magic-link#example")
        XCTAssertNil(session.mail)
        session.stage = .ready
        session.openMail("https://claude.ai/magic-link#example")
        XCTAssertNil(session.mail)
    }
}

// Permit only the real, credential-free exit check. Cancel the synthetic mail
// navigation before a network request; no email or clipboard is needed.
@MainActor private final class ObserveNavigation: NSObject, WKNavigationDelegate {
    let session: LoginSession
    var issued = [URL]()
    init(_ session: LoginSession) { self.session = session }
    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        session.webView(view, decidePolicyFor: action) { policy in
            if policy == .allow, let url = action.request.url {
                self.issued.append(url)
                if url.absoluteString == "https://one.one.one.one/cdn-cgi/trace" {
                    decisionHandler(.allow)
                    return
                }
            }
            decisionHandler(.cancel)
        }
    }
    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        session.webView(view, didFinish: navigation)
    }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        session.webView(view, didFailProvisionalNavigation: navigation, withError: error)
    }
}

final class ProtectedLoginTests: XCTestCase {
    @MainActor
    func testMailWithUnmatchedLine() async throws {
        guard let path = ProcessInfo.processInfo.environment["CAGELITE_UNMATCHED_HELPER"] else {
            throw XCTSkip("Opt in with an isolated mismatched test binding.")
        }
        _ = NSApplication.shared
        let session = LoginSession(helper: URL(fileURLWithPath: path))
        defer { session.close() }
        session.prepare("web-test")
        for _ in 0..<100 where session.stage == .checking {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(session.stage, .failed)
        session.openMail("https://claude.ai/magic-link#sample")
        XCTAssertNil(session.web)
        XCTAssertNil(session.mail)
        XCTAssertFalse(session.checkingMail)
    }

    @MainActor
    func testMailOnBoundLine() async throws {
        guard let path = ProcessInfo.processInfo.environment["CAGELITE_WEB_TEST_HELPER"] else {
            throw XCTSkip("Opt in using a helper with an isolated test home and a verified binding.")
        }
        _ = NSApplication.shared
        let session = LoginSession(helper: URL(fileURLWithPath: path))
        defer { session.close() }
        session.prepare("web-test")
        for _ in 0..<320 where session.stage == .checking {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(session.stage, .ready, session.status)
        let original = try XCTUnwrap(session.web)
        let store = original.configuration.websiteDataStore
        XCTAssertFalse(store.isPersistent)
        XCTAssertEqual(store.proxyConfigurations.count, 1)
        XCTAssertEqual(store.proxyConfigurations.first?.allowFailover, false)
        session.openMail("https://example.org/magic-link#fake")
        XCTAssertNil(session.mail)
        XCTAssertFalse(session.notice.isEmpty)
        let fake = "https://claude.ai/magic-link#local-test-only"
        // Neither path calls begin() or starts an actual Claude login.
        for stage in [LoginSession.Stage.ready, .signingIn] {
            session.stage = stage
            session.openMail(fake)
            let tab = try XCTUnwrap(session.mail, session.status)
            let recorder = ObserveNavigation(session)
            tab.navigationDelegate = recorder
            XCTAssertTrue(session.checkingMail)
            XCTAssertTrue(tab !== original)
            XCTAssertTrue(tab.configuration.websiteDataStore === store)
            XCTAssertFalse(tab.configuration.websiteDataStore.isPersistent)
            for _ in 0..<180 where recorder.issued.count < 2 && session.mail != nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(recorder.issued.map(\.absoluteString), ["https://one.one.one.one/cdn-cgi/trace", fake], session.status)
            XCTAssertFalse(session.mailStatus.contains("local-test-only"))
            XCTAssertTrue(session.checkingMail) // The simulated request never committed.
            // Only static local HTML is loaded here. No page on claude.ai is requested.
            tab.navigationDelegate = session
            let challenge = URL(string: "https://claude.ai/login?returnTo=/oauth/authorize")!
            tab.loadHTMLString("<html><body>Verification</body></html>", baseURL: challenge)
            for _ in 0..<90 where session.checkingMail || tab.isLoading {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(session.mail === tab)
            XCTAssertFalse(session.checkingMail)
            XCTAssertFalse(session.returnedFromMail)
            let consent = URL(string: "https://claude.ai/oauth/authorize?local-fixture")!
            tab.loadHTMLString("<html><body>Consent</body></html>", baseURL: consent)
            for _ in 0..<90 where session.mail != nil && (tab.url != consent || tab.isLoading) {
                try await Task.sleep(for: .milliseconds(50))
            }
            if stage == .ready {
                XCTAssertTrue(session.mail === tab, "Standalone verification has no originating CLI page")
                XCTAssertFalse(session.returnedFromMail)
                session.returnToLogin()
            } else {
                XCTAssertTrue(session.returnedFromMail)
                XCTAssertNil(tab.navigationDelegate)
            }
            XCTAssertNil(session.mail)
            XCTAssertTrue(session.web === original)
            XCTAssertEqual(session.stage, stage)
        }
        session.openMail(fake)
        let cancelledView = try XCTUnwrap(session.mail)
        session.close()
        XCTAssertNil(cancelledView.navigationDelegate)
        XCTAssertNil(session.mail)
        XCTAssertNil(session.web)
        XCTAssertFalse(session.checkingMail)
    }
}
