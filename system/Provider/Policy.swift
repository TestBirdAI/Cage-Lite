import Foundation
import Security
import Darwin

enum Origin: String {
    case cli, desktop, helper, unrelated, unverified

    static let team = "Q6L2SF6YDW"
    static func identify(_ identifier: String?) -> Origin {
        guard var id = identifier else { return .unrelated }
        if id.hasPrefix(team + ".") { id.removeFirst(team.count + 1) }
        switch id {
        case "com.anthropic.claude-code": return .cli
        case "com.anthropic.claudefordesktop": return .desktop
        case "com.anthropic.claudefordesktop.helper": return .helper
        default: return .unrelated
        }
    }

    private static let signatures = VerifiedSignatures()

    static func inspect(_ code: SecStaticCode, token: Data? = nil) -> Origin {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(), &info) == errSecSuccess,
              let id = (info as? [String:Any])?[kSecCodeInfoIdentifier as String] as? String else { return .unrelated }
        let origin = identify(id)
        guard origin != .unrelated else { return origin }
        // Always resolve the live guest and its current CodeDirectory hash first.
        // No caching by PID, executable path, bundle name or caller-supplied hint.
        let validate = { validateSignature(code, id: id) }
        guard let token, let hash = (info as? [String:Any])?[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { return validate() ? origin : .unverified }
        let key = VerifiedSignatures.Key(token: token, hash: hash, identifier: id)
        return signatures.verify(key, validate) ? origin : .unverified
    }

    private static func validateSignature(_ code: SecStaticCode, id: String) -> Bool {
        var req: SecRequirement?
        let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(id)\""
        guard SecRequirementCreateWithString(rule as CFString, SecCSFlags(), &req) == errSecSuccess,
              let req, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), req) == errSecSuccess else { return false }
        return true
    }

    static func audit(_ data: Data?) -> Origin {
        guard let data, data.count == MemoryLayout<audit_token_t>.size else { return .unrelated }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: data] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code) == errSecSuccess,
              let code, let staticCode = getStatic(code) else { return .unrelated }
        return inspect(staticCode, token: data)
    }

    static func getStatic(_ code: SecCode) -> SecStaticCode? {
        var value: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &value) == errSecSuccess else { return nil }
        return value
    }

    static func source(_ hint: String?, _ app: Data?, _ process: Data? = nil) -> Origin {
        // Check the actual socket owner as well as the responsible application.
        // A filter must not classify every process of the same Terminal as Claude.
        if let process, process != app {
            let actual = audit(process)
            if actual != .unrelated { return actual }
        }
        let reported = identify(hint)
        let checked = audit(app)
        if checked != .unrelated { return checked }
        return reported == .unrelated ? .unrelated : .unverified
    }
}

// Only a successful signature check can be reused. Admission, reachability
// and filter/flow correlation are evaluated outside this cache on every flow.
final class VerifiedSignatures {
    struct Key: Hashable {
        let token: Data
        let hash: Data
        let identifier: String
    }

    private let condition = NSCondition()
    private var deadlines: [Key: ContinuousClock.Instant] = [:]
    private var pending = Set<Key>()
    private let capacity: Int
    private let lifetime: Duration

    init(capacity: Int = 128, lifetime: Duration = .seconds(60)) {
        self.capacity = capacity
        self.lifetime = lifetime
    }

    func verify(_ key: Key, _ validate: () -> Bool) -> Bool {
        condition.lock()
        while pending.contains(key) { condition.wait() }
        if let expiry = deadlines[key], expiry > .now {
            condition.unlock()
            return true
        }
        pending.insert(key)
        condition.unlock()

        // The filter and transparent proxy may see the same process at once.
        // Other processes must never wait behind an expensive verification.
        let valid = validate()
        condition.lock()
        defer { condition.broadcast(); condition.unlock() }
        pending.remove(key)
        if valid {
            if deadlines.count >= capacity, let oldest = deadlines.min(by: { $0.value < $1.value }) {
                deadlines.removeValue(forKey: oldest.key)
            }
            deadlines[key] = .now.advanced(by: lifetime)
        } else {
            deadlines.removeValue(forKey: key)
        }
        return valid
    }
}

enum Decision: Equatable {
    case bypass, deny, tunnel(String)
    static func evaluate(origin: Origin, tcp: Bool, host: String, port: UInt16, name: String?, ready: Bool) -> Decision {
        if origin == .unrelated { return .bypass }
        guard origin != .unverified, ready, tcp else { return .deny }
        // An empty target asks the private bridge to parse CONNECT or SOCKS.
        // Do not open any sockets to loopback destinations, including Clash.
        let lower = host.lowercased()
        if lower == "localhost" || lower == "::1" || lower == "127.0.0.1" {
            return port > 0 ? .tunnel("") : .deny
        }
        guard port == 443 else { return .deny }
        let target = name?.isEmpty == false ? name! : lower
        guard !target.isEmpty, target.utf8.count <= 253,
              target.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 })
        else { return .deny }
        // The Go bridge checks resolved IPv4s, reserved ranges and HTTPS port.
        return .tunnel(target + ":443")
    }
}

// Both providers share a system-extension process. A filter that cannot
// confirm the transparent proxy claimed this exact flow must never allow it.
final class Claims {
    static let shared = Claims()
    private let lock = NSLock()
    private var claimed = Set<UUID>()
    private var online = false
    private var accepted = 0, refused = 0, misses = 0
    var filtering: Bool { lock.withLock { online } }
    func filter(_ value: Bool) { lock.withLock { online = value; if !value { claimed.removeAll() } } }
    func admit(_ id: UUID) -> Bool {
        lock.withLock {
            guard online, claimed.count < 2048, claimed.insert(id).inserted else { return false }
            accepted += 1
            return true
        }
    }
    func has(_ id: UUID) -> Bool { lock.withLock { online && claimed.contains(id) } }
    func release(_ id: UUID) { _ = lock.withLock { claimed.remove(id) } }
    func deny(missing: Bool = false) { lock.withLock { refused += 1; if missing { misses += 1 } } }
    func snapshot() -> [String:Any] {
        lock.withLock { ["filter": online, "active": claimed.count, "accepted": accepted, "blocked": refused, "unmatched": misses] }
    }
}
