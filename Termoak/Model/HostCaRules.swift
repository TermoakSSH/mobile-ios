import Foundation

// Host certificates (0.8, TEAMS-SECURITY.md §4.10) without the interface nor
// the engine's types, so the unit tests compile this file on its own (with
// OpsRules.swift for the JSON): the server's answers and what signing a host
// asks for. The web (host-ca.js), the desktop (host_ca.rs) and Android
// (HostCa.kt) have the same rules.

/// The authority that vouches for the hosts of a team or of your own vaults.
struct HostCa: Equatable {
    struct Previous: Equatable {
        let fingerprint: String
        let until: Int64?
    }

    /// `nil`: there is none yet.
    var algorithm: String?
    var fingerprint = ""
    var createdAt: Int64 = 0
    /// Replaced ones that are still trusted.
    var previous: [Previous] = []
    /// `@cert-authority` lines for other SSH clients.
    var knownHosts: [String] = []
    /// Certificates that are valid now.
    var certificates = 0
    var canManage = false

    var exists: Bool { algorithm != nil }
}

struct HostCert: Equatable, Identifiable {
    enum State: Equatable {
        case valid
        /// Ends within 30 days.
        case soon
        case expired, revoked
    }

    static let soonMs: Int64 = 30 * 86_400_000

    var serial: Int64
    var hostId: String?
    var principals: [String] = []
    var keyFingerprint = ""
    var validBefore: Int64 = 0
    var createdAt: Int64 = 0
    var revoked = false

    var id: Int64 { serial }

    func state(_ now: Int64) -> State {
        if revoked { return .revoked }
        if validBefore <= now { return .expired }
        return validBefore - now <= Self.soonMs ? .soon : .valid
    }
}

/// A host's certificate and whether you may sign it.
struct HostCertInfo: Equatable {
    var available: Bool
    var canSign: Bool
    var certificate: HostCert?
}

/// What signing a host gave: installed, or the script to run on it.
struct SignedHost: Equatable {
    var certificate: HostCert
    var script: String
    var installed: Bool
    var installError: String?
}

/// How the certificate gets to the host: the server installs it, it gives
/// you a script, or you paste the host's key.
enum SignHow: String, CaseIterable, Identifiable {
    case install, script, key
    var id: String { rawValue }
}

enum HostCaRules {
    /// Lengths offered for a certificate (days).
    static let days = [90, 180, 365, 730, 1825]
    /// Most people a policy may ask to approve (as the server's).
    static let maxApprovalsNeeded = 10

    enum NeededProblem: Equatable { case number, fewApprovers }

    /// What is wrong with the people who must approve (`chosen`: approvers
    /// picked, 0 for the vault's Admins).
    static func neededProblem(_ text: String, chosen: Int) -> NeededProblem? {
        guard let n = AccessRules.number(text, in: 1...maxApprovalsNeeded) else { return .number }
        return chosen > 0 && chosen < n ? .fewApprovers : nil
    }

    /// The parts of teams security that are on in `/info` (`host_ca`, `multi_approval`…).
    static func extras(_ features: [String: Any]?) -> Set<String> {
        let t = features?["teams_security"] as? [String: Any] ?? [:]
        return Set(t.filter { ($0.value as? Bool) == true }.keys)
    }

    /// The names besides the host's address, which the server always adds.
    static func extraNames(_ address: String, _ text: String) -> [String] {
        let own = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out: [String] = []
        for part in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let n = part.lowercased()
            if n != own && !out.contains(n) { out.append(n) }
        }
        return out
    }

    /// Hours the previous authority stays trusted (`nil`: not valid).
    static func overlapHours(_ text: String) -> Int? { AccessRules.number(text, in: 1...2160) }

    /// The host key pasted by hand is one that sshd has certificates for.
    static func hostKeyOk(_ key: String) -> Bool {
        AccessRules.looksLikePublicKey(key) && !key.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("sk-")
    }

    static func signBody(_ how: SignHow, address: String, names: String, days: Int, key: String) -> [String: Any] {
        var body: [String: Any] = ["principals": extraNames(address, names), "days": days, "install": how == .install]
        if how == .key { body["public_key"] = key.trimmingCharacters(in: .whitespacesAndNewlines) }
        return body
    }

    // MARK: Paths and answers

    static func path(_ teamId: String?) -> String { teamId.map { "/api/v1/teams/\($0)/ca/host" } ?? "/api/v1/me/ca/host" }

    static func hostPath(_ hostId: String) -> String { "/api/v1/hosts/\(hostId)/host-certificate" }

    /// `confirm`: the team's name, or `personal`.
    static func disablePath(_ teamId: String?, confirm: String) -> String {
        var ok = CharacterSet.alphanumerics
        ok.insert(charactersIn: "-._~")
        return path(teamId) + "?confirm=" + (confirm.addingPercentEncoding(withAllowedCharacters: ok) ?? "")
    }

    static func authority(_ json: String) -> HostCa {
        let o = JsonFields(json)
        let ca = o.raw["ca"] as? [String: Any]
        return HostCa(
            algorithm: ca?["algorithm"] as? String, fingerprint: ca?["fingerprint"] as? String ?? "",
            createdAt: ca.map { JsonFields($0).int("created_at") ?? 0 } ?? 0,
            previous: o.list("previous") { $0 }.filter { $0.string("status") == "retiring" }
                .map { HostCa.Previous(fingerprint: $0.string("fingerprint"), until: $0.int("retire_at")) },
            knownHosts: o.raw["known_hosts"] as? [String] ?? [], certificates: Int(o.int("certificates") ?? 0), canManage: o.bool("can_manage"))
    }

    static func certificates(_ json: String) -> [HostCert] {
        let a = json.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        return a.map { certificate(JsonFields($0)) }
    }

    static func ofHost(_ json: String) -> HostCertInfo {
        let o = JsonFields(json)
        return HostCertInfo(available: o.bool("available"), canSign: o.bool("can_sign"),
                            certificate: (o.raw["certificate"] as? [String: Any]).map { certificate(JsonFields($0)) })
    }

    static func signed(_ json: String) -> SignedHost {
        let o = JsonFields(json)
        let e = o.string("install_error")
        return SignedHost(certificate: certificate(o.object("certificate")), script: o.string("script"), installed: o.bool("installed"),
                          installError: e.isEmpty ? nil : e)
    }

    private static func certificate(_ o: JsonFields) -> HostCert {
        HostCert(serial: o.int("serial") ?? 0, hostId: o.raw["host_id"] as? String, principals: o.raw["principals"] as? [String] ?? [],
                 keyFingerprint: o.string("key_fingerprint"), validBefore: o.int("valid_before") ?? 0, createdAt: o.int("created_at") ?? 0,
                 revoked: o.int("revoked_at") != nil)
    }
}
