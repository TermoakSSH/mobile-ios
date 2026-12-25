import Foundation
import TermoakKit

// The host monitor, its operations and the cloud integrations (server 0.8)
// over the account's REST API. What they mean and the rules are in
// OpsRules.swift and CloudRules.swift.

/// Whether a server can do them (`/info` features), see `E2eeBook`.
struct ServerFeatures08: Equatable {
    /// Monitor and operations of a host.
    var ops = false
    /// Cloud integrations (the owner of the server may turn them off).
    var cloud = false
    /// Another AI or effort for a conversation, and retrying its last answer.
    var aiV2 = false

    init(ops: Bool = false, cloud: Bool = false, aiV2: Bool = false) {
        self.ops = ops
        self.cloud = cloud
        self.aiV2 = aiV2
    }

    init(_ features: [String: Any]) {
        self.init(ops: features["ops"] is [String: Any], cloud: features["cloud"] is [String: Any], aiV2: features["ai_v2"] is [String: Any])
    }
}

/// A log that can be read: of a container, a service or a file.
enum LogTarget: Equatable, Identifiable {
    case container(id: String, name: String)
    case service(String)
    case file(String)

    var name: String {
        switch self {
        case .container(_, let name): return name
        case .service(let unit): return unit
        case .file(let path): return path
        }
    }
    var id: String {
        switch self {
        case .container(let id, _): return "d:" + id
        case .service(let unit): return "s:" + unit
        case .file(let path): return "f:" + path
        }
    }
}

/// Monitor and operations of a host.
struct HostOpsApi {
    let api: AccountApi
    let hostId: String
    static let logLines = 300

    /// Of a host, if its account's server has them: not of the hosts kept
    /// only in this device, Telnet ones or older servers.
    @MainActor static func of(_ host: SshHost?, core: TermoakCore) -> HostOpsApi? {
        guard let host, !host.isTelnet, let account = host.accountId, E2eeBook.shared.ops(account) else { return nil }
        return HostOpsApi(api: core.api(for: account), hostId: host.id)
    }

    private func get(_ rest: String) async throws -> String { try await api.apiGet(path: OpsRules.path(hostId, rest)) }

    func metrics() async throws -> HostMetrics { OpsParser.metrics(try await get("metrics")) }
    func ops() async throws -> HostOpsSnapshot { OpsParser.ops(try await get("ops")) }

    func dockerAction(_ container: String, _ action: OpsAction) async throws -> OpsActionResult {
        OpsParser.action(try await api.apiPost(path: OpsRules.path(hostId, "ops/docker/\(OpsRules.segment(container))/\(action.rawValue)"), bodyJson: "{}"))
    }

    func systemdAction(_ unit: String, _ action: OpsAction, sudo: Bool) async throws -> OpsActionResult {
        OpsParser.action(try await api.apiPost(path: OpsRules.path(hostId, "ops/systemd/\(OpsRules.segment(unit))/\(action.rawValue)"),
                                               bodyJson: sudo ? #"{"sudo":true}"# : #"{"sudo":false}"#))
    }

    /// The end of a log; of a file, with `from`, what was written since.
    func log(_ target: LogTarget, from: Int64?) async throws -> OpsLog {
        switch target {
        case .container(let id, _): return OpsParser.log(try await get("ops/docker/\(OpsRules.segment(id))/logs?tail=\(Self.logLines)"))
        case .service(let unit): return OpsParser.log(try await get("ops/systemd/\(OpsRules.segment(unit))/logs?tail=\(Self.logLines)"))
        case .file(let path): return OpsParser.log(try await get(OpsRules.tailPath(path, from: from, lines: Self.logLines)))
        }
    }

    /// Whether asking again would get the same "no".
    static func isFinal(_ error: Error) -> Bool {
        guard let e = error as? TermoakError else { return false }
        switch e {
        case .NotLoggedIn, .SessionExpired: return true
        default: return e.apiError.map { OpsRules.isFinal(status: Int($0.status), code: $0.code) } ?? false
        }
    }
}

extension Reattach {
    static func worthRetrying(_ error: Error) -> Bool {
        guard let e = error as? TermoakError else { return false }
        var unreachable = false
        switch e {
        case .Network, .Connection, .Io: unreachable = true
        default: break
        }
        return worthRetrying(status: Int(e.apiError?.status ?? 0), unreachable: unreachable)
    }
}

/// The cloud integrations of an account.
struct CloudApi {
    let api: AccountApi

    func list() async throws -> [CloudIntegration] { CloudRules.list(try await api.apiGet(path: CloudRules.path)) }

    func create(_ body: [String: Any]) async throws -> CloudIntegration {
        CloudRules.integration(try await api.apiPost(path: CloudRules.path, bodyJson: CloudRules.json(body)))
    }

    func update(_ id: String, _ body: [String: Any]) async throws -> CloudIntegration {
        CloudRules.integration(try await api.apiRequest(method: .patch, path: "\(CloudRules.path)/\(id)", bodyJson: CloudRules.json(body)))
    }

    func delete(_ id: String) async throws { _ = try await api.apiDelete(path: "\(CloudRules.path)/\(id)") }

    func sync(_ id: String) async throws -> CloudSyncReport {
        CloudRules.report(try await api.apiPost(path: "\(CloudRules.path)/\(id)/sync", bodyJson: "{}"))
    }
}

/// The host CA of a team (`teamId`) or yours (`nil`), and the certificate of a host.
struct HostCaApi {
    let api: AccountApi

    func authority(_ teamId: String?) async throws -> HostCa { HostCaRules.authority(try await api.apiGet(path: HostCaRules.path(teamId))) }

    func create(_ teamId: String?, algorithm: String) async throws { try await post(HostCaRules.path(teamId), ["algorithm": algorithm]) }

    func rotate(_ teamId: String?, overlapHours: Int) async throws {
        try await post(HostCaRules.path(teamId) + "/rotate", ["overlap_hours": overlapHours])
    }

    func disable(_ teamId: String?, confirm: String) async throws { _ = try await api.apiDelete(path: HostCaRules.disablePath(teamId, confirm: confirm)) }

    func certificates(_ teamId: String?) async throws -> [HostCert] {
        HostCaRules.certificates(try await api.apiGet(path: HostCaRules.path(teamId) + "/certificates?limit=200"))
    }

    func revoke(_ teamId: String?, serial: Int64) async throws { try await post(HostCaRules.path(teamId) + "/revoke", ["serial": serial]) }

    /// A host's key: every certificate for it, and it gets no more.
    func revokeKey(_ teamId: String?, _ key: String) async throws {
        try await post(HostCaRules.path(teamId) + "/revoke", ["public_key": key.trimmingCharacters(in: .whitespacesAndNewlines)])
    }

    func ofHost(_ hostId: String) async throws -> HostCertInfo { HostCaRules.ofHost(try await api.apiGet(path: HostCaRules.hostPath(hostId))) }

    func sign(_ hostId: String, _ body: [String: Any]) async throws -> SignedHost {
        HostCaRules.signed(try await api.apiPost(path: HostCaRules.hostPath(hostId), bodyJson: CloudRules.json(body)))
    }

    private func post(_ path: String, _ body: [String: Any]) async throws { _ = try await api.apiPost(path: path, bodyJson: CloudRules.json(body)) }
}
