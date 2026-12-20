import Foundation
import SwiftUI
import TermoakKit

// Agentless SSH host metrics, Docker / Podman & systemd operations, filtered
// `tail -f`, and Cloud / Proxmox VE host inventory sync (0.8+). Uses the
// existing `AccountApi` JSON endpoints with zero FFI changes.

struct HostDiskUsage: Decodable, Identifiable {
    var id: String { mount }
    let mount: String
    let totalBytes: Int64
    let usedBytes: Int64
    let usedPercent: Double
}

struct HostProcessInfo: Decodable, Identifiable {
    var id: Int { pid }
    let pid: Int
    let user: String
    let cpuPercent: Double
    let memPercent: Double
    let command: String
}

struct HostMetrics: Decodable {
    let hostname: String?
    let uptimeSecs: Int64?
    let cpuPercent: Double?
    let load1: Double?
    let load5: Double?
    let load15: Double?
    let memTotalBytes: Int64?
    let memUsedBytes: Int64?
    let swapTotalBytes: Int64?
    let swapUsedBytes: Int64?
    let disks: [HostDiskUsage]
    let topProcesses: [HostProcessInfo]

    enum CodingKeys: String, CodingKey {
        case hostname, uptimeSecs, cpuPercent, load1, load5, load15
        case memTotalBytes, memUsedBytes, swapTotalBytes, swapUsedBytes
        case disks, topProcesses
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
        uptimeSecs = try c.decodeIfPresent(Int64.self, forKey: .uptimeSecs)
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent)
        load1 = try c.decodeIfPresent(Double.self, forKey: .load1)
        load5 = try c.decodeIfPresent(Double.self, forKey: .load5)
        load15 = try c.decodeIfPresent(Double.self, forKey: .load15)
        memTotalBytes = try c.decodeIfPresent(Int64.self, forKey: .memTotalBytes)
        memUsedBytes = try c.decodeIfPresent(Int64.self, forKey: .memUsedBytes)
        swapTotalBytes = try c.decodeIfPresent(Int64.self, forKey: .swapTotalBytes)
        swapUsedBytes = try c.decodeIfPresent(Int64.self, forKey: .swapUsedBytes)
        disks = (try? c.decode([HostDiskUsage].self, forKey: .disks)) ?? []
        topProcesses = (try? c.decode([HostProcessInfo].self, forKey: .topProcesses)) ?? []
    }
}

struct DockerContainer: Decodable, Identifiable {
    let id: String
    let name: String
    let image: String
    let state: String
    let status: String
    let ports: String
}

struct SystemdUnit: Decodable, Identifiable {
    var id: String { name }
    let name: String
    let activeState: String
    let subState: String
    let description: String
}

struct HostOpsSnapshot: Decodable {
    let dockerAvailable: Bool
    let dockerRuntime: String
    let containers: [DockerContainer]
    let systemdAvailable: Bool
    let units: [SystemdUnit]

    enum CodingKeys: String, CodingKey {
        case dockerAvailable, dockerRuntime, containers, systemdAvailable, units
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dockerAvailable = (try? c.decode(Bool.self, forKey: .dockerAvailable)) ?? false
        dockerRuntime = (try? c.decode(String.self, forKey: .dockerRuntime)) ?? "docker"
        containers = (try? c.decode([DockerContainer].self, forKey: .containers)) ?? []
        systemdAvailable = (try? c.decode(Bool.self, forKey: .systemdAvailable)) ?? false
        units = (try? c.decode([SystemdUnit].self, forKey: .units)) ?? []
    }
}

struct CloudIntegrationInfo: Decodable, Identifiable {
    let id: String
    let provider: String
    let name: String
    let endpoint: String?
    let hint: String
    let lastCount: Int
    let lastError: String?
}

struct CloudSyncResult: Decodable {
    let discovered: Int
    let created: Int
    let updated: Int
}

private struct LogsResponse: Decodable {
    let logs: String?
}

private struct TailResponse: Decodable {
    let content: String?
}

private struct CloudListResponse: Decodable {
    let integrations: [CloudIntegrationInfo]
}

private func opsDecoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}

private func encodePathComponent(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
}

private func encodeQueryValue(_ value: String) -> String {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&+=?")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
}

extension AccountApi {
    func fetchHostMetrics(hostId: String) async throws -> HostMetrics {
        let raw = try await apiGet(path: "/api/v1/hosts/\(encodePathComponent(hostId))/metrics")
        return try opsDecoder().decode(HostMetrics.self, from: Data(raw.utf8))
    }

    func fetchHostOps(hostId: String) async throws -> HostOpsSnapshot {
        let raw = try await apiGet(path: "/api/v1/hosts/\(encodePathComponent(hostId))/ops")
        return try opsDecoder().decode(HostOpsSnapshot.self, from: Data(raw.utf8))
    }

    func dockerAction(hostId: String, container: String, action: String) async throws {
        _ = try await apiPost(
            path: "/api/v1/hosts/\(encodePathComponent(hostId))/ops/docker/\(encodePathComponent(container))/\(encodePathComponent(action))",
            bodyJson: "{}"
        )
    }

    func dockerLogs(hostId: String, container: String, lines: Int = 200) async throws -> String {
        let raw = try await apiGet(
            path: "/api/v1/hosts/\(encodePathComponent(hostId))/ops/docker/\(encodePathComponent(container))/logs?lines=\(lines)"
        )
        return (try opsDecoder().decode(LogsResponse.self, from: Data(raw.utf8))).logs ?? ""
    }

    func systemdAction(hostId: String, unit: String, action: String, useSudo: Bool = false) async throws {
        let body = useSudo ? #"{"use_sudo":true}"# : #"{"use_sudo":false}"#
        _ = try await apiPost(
            path: "/api/v1/hosts/\(encodePathComponent(hostId))/ops/systemd/\(encodePathComponent(unit))/\(encodePathComponent(action))",
            bodyJson: body
        )
    }

    func systemdLogs(hostId: String, unit: String, lines: Int = 200) async throws -> String {
        let raw = try await apiGet(
            path: "/api/v1/hosts/\(encodePathComponent(hostId))/ops/systemd/\(encodePathComponent(unit))/logs?lines=\(lines)"
        )
        return (try opsDecoder().decode(LogsResponse.self, from: Data(raw.utf8))).logs ?? ""
    }

    func tailRemoteFile(hostId: String, path: String, lines: Int = 200) async throws -> String {
        let raw = try await apiGet(
            path: "/api/v1/hosts/\(encodePathComponent(hostId))/logs/tail?path=\(encodeQueryValue(path))&lines=\(lines)"
        )
        return (try opsDecoder().decode(TailResponse.self, from: Data(raw.utf8))).content ?? ""
    }

    func listCloudIntegrations() async throws -> [CloudIntegrationInfo] {
        let raw = try await apiGet(path: "/api/v1/cloud/integrations")
        return (try opsDecoder().decode(CloudListResponse.self, from: Data(raw.utf8))).integrations
    }

    func createCloudIntegration(provider: String, name: String, token: String, endpoint: String?) async throws {
        var payload: [String: String] = [
            "provider": provider,
            "name": name,
            "token": token,
        ]
        if let ep = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines), !ep.isEmpty {
            payload["endpoint"] = ep
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        _ = try await apiPost(path: "/api/v1/cloud/integrations", bodyJson: String(decoding: data, as: UTF8.self))
    }

    func deleteCloudIntegration(id: String) async throws {
        _ = try await apiDelete(path: "/api/v1/cloud/integrations/\(encodePathComponent(id))")
    }

    func syncCloudIntegration(id: String) async throws -> CloudSyncResult {
        let raw = try await apiPost(path: "/api/v1/cloud/integrations/\(encodePathComponent(id))/sync", bodyJson: "{}")
        return try opsDecoder().decode(CloudSyncResult.self, from: Data(raw.utf8))
    }
}

/// Lightweight zero-dependency syntax highlighter for SFTP code & config previews.
enum SyntaxHighlight {
    private static let keywords: Set<String> = [
        "if", "else", "elif", "fi", "then", "for", "while", "do", "done", "case", "esac", "in",
        "function", "return", "export", "local", "true", "false", "null", "none", "nil",
        "fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "use", "mod", "match", "async", "await",
        "def", "class", "import", "from", "try", "except", "finally", "with", "as", "yield", "lambda",
        "const", "var", "val", "fun", "package", "private", "public", "switch", "break", "continue", "guard",
        "select", "where", "insert", "update", "delete", "create", "table", "drop",
        "server", "location", "upstream", "listen", "proxy_pass", "root", "include", "worker_processes",
        "from", "run", "cmd", "copy", "add", "env", "expose", "entrypoint", "workdir", "arg", "volume",
    ]

    static func attributed(_ text: String, filename: String) -> AttributedString {
        guard text.utf8.count <= 80_000 else {
            return AttributedString(text)
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        let isConf = ["conf", "cfg", "ini", "toml", "yaml", "yml", "env", "service", "socket", "timer", "properties"].contains(ext)
        let isJson = ext == "json"

        var out = AttributedString()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, lineSub) in lines.enumerated() {
            let line = String(lineSub)
            out.append(highlightLine(line, isConf: isConf, isJson: isJson))
            if idx + 1 < lines.count {
                out.append(AttributedString("\n"))
            }
        }
        return out
    }

    private static func highlightLine(_ line: String, isConf: Bool, isJson: Bool) -> AttributedString {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") || (isConf && trimmed.hasPrefix(";")) {
            return styled(line, color: .secondary)
        }
        if isConf, trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            return styled(line, color: .cyan, bold: true)
        }

        var result = AttributedString()
        let chars = Array(line)
        var i = 0
        let n = chars.count
        while i < n {
            let c = chars[i]
            if c == "#" && !isJson && (i == 0 || chars[i - 1].isWhitespace) {
                result.append(styled(String(chars[i..<n]), color: .secondary))
                break
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "/" && !isJson {
                result.append(styled(String(chars[i..<n]), color: .secondary))
                break
            }
            if c == "\"" || c == "'" {
                let quote = c
                var j = i + 1
                while j < n {
                    if chars[j] == "\\" && j + 1 < n {
                        j += 2
                        continue
                    }
                    if chars[j] == quote {
                        j += 1
                        break
                    }
                    j += 1
                }
                var k = j
                while k < n && chars[k] == " " { k += 1 }
                let isKey = isJson && k < n && chars[k] == ":"
                result.append(styled(String(chars[i..<j]), color: isKey ? .cyan : .green))
                i = j
                continue
            }
            if c.isNumber && (i == 0 || !chars[i - 1].isLetter) {
                var j = i + 1
                while j < n && (chars[j].isNumber || chars[j] == "." || chars[j] == "x" || chars[j] == "X") { j += 1 }
                result.append(styled(String(chars[i..<j]), color: .orange))
                i = j
                continue
            }
            if c.isLetter || c == "_" {
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "-") { j += 1 }
                let word = String(chars[i..<j])
                var k = j
                while k < n && chars[k] == " " { k += 1 }
                let isKey = isConf && k < n && (chars[k] == "=" || chars[k] == ":")
                if isKey {
                    result.append(styled(word, color: .cyan))
                } else if keywords.contains(word.lowercased()) {
                    result.append(styled(word, color: .purple, bold: true))
                } else {
                    result.append(AttributedString(word))
                }
                i = j
                continue
            }
            result.append(AttributedString(String(c)))
            i += 1
        }
        return result
    }

    private static func styled(_ text: String, color: Color, bold: Bool = false) -> AttributedString {
        var a = AttributedString(text)
        a.foregroundColor = color
        if bold {
            a.font = .system(.footnote, design: .monospaced).bold()
        }
        return a
    }
}
