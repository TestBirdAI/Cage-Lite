import Foundation

/// Only explicit first-party email destinations may come from the pasteboard.
/// Treat query and fragment as opaque single-use secrets. Never unpack redirects.
enum LoginLink {
    private static let mailHosts: Set<String> = ["claude.ai", "claude.com"]
    private static let sites = mailHosts.union(["console.anthropic.com", "platform.claude.com", "platform.anthropic.com"])

    static func safeHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false &&
            url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    static func firstParty(_ url: URL) -> Bool {
        safeHTTPS(url) && sites.contains(url.host?.lowercased() ?? "")
    }

    static func email(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 16384,
              text.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
              text.prefix(8).lowercased() == "https://",
              let slash = text.dropFirst(8).firstIndex(of: "/") else { return nil }
        let authority = text[text.index(text.startIndex, offsetBy: 8)..<slash].lowercased()
        guard mailHosts.contains(where: { authority == $0 || authority == $0 + ":443" }),
              let url = URL(string: text, encodingInvalidCharacters: false),
              let host = url.host?.lowercased(), mailHosts.contains(host), safeHTTPS(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = parts.percentEncodedPath
        let roots = ["/magic-link", "/cai/magic-link", "/auth/verify_magic_link", "/cai/auth/verify_magic_link"]
        guard roots.contains(where: { path == $0 || path == $0 + "/" }),
              !(parts.percentEncodedQuery ?? "").isEmpty || !(parts.percentEncodedFragment ?? "").isEmpty
        else { return nil }
        return url
    }

    // Includes Claude Code's short, opaque authorization URLs. Never try
    // to reconstruct state, decode the opaque query, or reuse an email URL.
    static func isAuthorizationPage(_ url: URL?) -> Bool {
        guard let url, firstParty(url) else { return false }
        return ["/oauth/authorize", "/cai/oauth/authorize"].contains(url.path)
    }

    static func authorization(_ line: String) -> URL? {
        guard let start = line.range(of: "https://"),
              let token = line[start.lowerBound...].split(whereSeparator: { $0.isWhitespace || $0 == "\u{1b}" }).first,
              let url = URL(string: String(token)), isAuthorizationPage(url) else { return nil }
        return url
    }

    // A single click must not accidentally forward an email OTP, a password,
    // a copied URL or arbitrary clipboard contents to the CLI.
    static func pastedAuthorizationCode(_ raw: String) -> String? {
        guard let text = authorizationCode(raw) else { return nil }
        let parts = text.split(separator: "#", omittingEmptySubsequences: false)
        let alphabet = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_.~")
        guard parts.count == 2, parts.allSatisfy({ part in
            part.utf8.count >= 12 && part.unicodeScalars.allSatisfy(alphabet.contains)
        }) else { return nil }
        return text
    }

    // The CLI expects a code (possibly code#state), never a copied login URL.
    static func authorizationCode(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 4096,
              !(value.count <= 10 && value.allSatisfy(\.isNumber)),
              !value.contains("://"), !value.lowercased().contains("%3a%2f%2f"),
              !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }
}
