import Foundation

// Monitor and operations of a host (server 0.8) without the interface nor
// the engine's types, so the unit tests compile this file on its own: what
// the server answers, the log buffer, what is worth reading again, which
// services keep you connected and the command the sheet writes. The web
// (ops-logic.js), the desktop (ops_model.rs) and Android (OpsRules.kt) have
// the same rules.

/// Lenient reading of the server's JSON: what is missing or has another type is `nil`.
struct JsonFields {
    let raw: [String: Any]

    init(_ raw: [String: Any]) { self.raw = raw }
    init(_ json: String) { raw = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:] }

    func text(_ key: String) -> String? {
        guard let t = raw[key] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return t
    }
    func string(_ key: String) -> String { raw[key] as? String ?? "" }
    func int(_ key: String) -> Int64? { (raw[key] as? NSNumber)?.int64Value }
    func double(_ key: String) -> Double? { (raw[key] as? NSNumber)?.doubleValue }
    func bool(_ key: String) -> Bool { (raw[key] as? NSNumber)?.boolValue ?? false }
    func object(_ key: String) -> JsonFields { JsonFields(raw[key] as? [String: Any] ?? [:]) }
    func list<T>(_ key: String, _ item: (JsonFields) -> T) -> [T] { (raw[key] as? [[String: Any]] ?? []).map { item(JsonFields($0)) } }
}

struct DiskMetric: Equatable {
    let mount: String
    let totalBytes: Int64
    let usedBytes: Int64
    let usedPercent: Double
}

struct ProcessMetric: Equatable {
    let pid: Int64
    let user: String
    let cpuPercent: Double
    let memPercent: Double
    let command: String
}

struct HostMetrics: Equatable {
    var collectedAtMs: Int64 = 0
    var hostname = ""
    var os = ""
    var uptimeSecs: Int64?
    var cpuPercent: Double?
    var load1: Double?
    var memTotalBytes: Int64?
    var memUsedBytes: Int64?
    var netRxBytes: Int64?
    var netTxBytes: Int64?
    var disks: [DiskMetric] = []
    var topProcesses: [ProcessMetric] = []

    var memPercent: Double? {
        guard let total = memTotalBytes, total > 0, let used = memUsedBytes else { return nil }
        return Double(used) * 100 / Double(total)
    }
    /// The one the strip shows: `/`, or the first.
    var mainDisk: DiskMetric? { disks.first { $0.mount == "/" } ?? disks.first }
}

struct DockerContainer: Equatable, Identifiable {
    let id: String
    let name: String
    let image: String
    let state: String
    let status: String
    let ports: String

    var title: String { name.isEmpty ? String(id.prefix(12)) : name }
}

struct DockerSummary: Equatable {
    var available = false
    /// `docker` or `podman`.
    var runtime: String?
    /// Read with `sudo -n`: the user is not in the docker group.
    var sudo = false
    var error: String?
    var containers: [DockerContainer] = []
}

struct SystemdUnit: Equatable, Identifiable {
    var id: String { name }
    let name: String
    let activeState: String
    let subState: String
    let description: String

    /// Whether it is at work.
    var isActive: Bool { ["active", "activating", "reloading"].contains(activeState) }
    var isFailed: Bool { activeState == "failed" }
}

struct SystemdSummary: Equatable {
    var available = false
    var error: String?
    var units: [SystemdUnit] = []
}

struct ListeningPort: Equatable {
    let proto: String
    let address: String
    let port: Int
    let process: String
    let pid: Int64?
    let localOnly: Bool

    var isTcp: Bool { proto.lowercased().hasPrefix("tcp") }
}

struct PortsSummary: Equatable {
    var available = false
    var error: String?
    var ports: [ListeningPort] = []
}

struct FirewallRule: Equatable {
    let target: String
    let action: String
    let source: String
}

struct FirewallSummary: Equatable {
    var available = false
    var backend: String?
    var active = false
    /// There is a firewall, but only root can read its rules.
    var needsRoot = false
    var error: String?
    var rules: [FirewallRule] = []
}

struct CronJob: Equatable {
    let source: String
    let schedule: String
    let human: String
    let command: String
    let nextRun: String?
    let lastRun: String?
}

struct CronSummary: Equatable {
    var available = false
    var error: String?
    var jobs: [CronJob] = []
}

struct HostOpsSnapshot: Equatable {
    var docker = DockerSummary()
    var systemd = SystemdSummary()
    var ports = PortsSummary()
    var firewall = FirewallSummary()
    var cron = CronSummary()
}

struct OpsActionResult: Equatable {
    var ok: Bool
    /// The server stopped waiting: the action may still finish on the host.
    var timedOut = false
    var exitCode: Int64 = 0
    var stdout = ""
    var stderr = ""
}

/// A piece of a log.
struct OpsLog: Equatable {
    var lines: String
    /// Files: byte to continue from.
    var nextOffset: Int64?
    /// The file started again (rotated or emptied): `lines` is all there is.
    var reset = false
    var error: String?
}

enum OpsAction: String, CaseIterable {
    case start, stop, restart, unpause

    /// Stopping and restarting cut whoever is using it: they ask first.
    var asksFirst: Bool { self == .stop || self == .restart }
}

enum OpsParser {
    static func metrics(_ json: String) -> HostMetrics {
        let o = JsonFields(json)
        return HostMetrics(
            collectedAtMs: o.int("collected_at_ms") ?? 0, hostname: o.string("hostname"), os: o.string("os"),
            uptimeSecs: o.int("uptime_secs"), cpuPercent: o.double("cpu_percent"), load1: o.double("load_1"),
            memTotalBytes: o.int("mem_total_bytes"), memUsedBytes: o.int("mem_used_bytes"),
            netRxBytes: o.int("net_rx_bytes"), netTxBytes: o.int("net_tx_bytes"),
            disks: o.list("disks") {
                DiskMetric(mount: $0.string("mount"), totalBytes: $0.int("total_bytes") ?? 0, usedBytes: $0.int("used_bytes") ?? 0,
                           usedPercent: $0.double("used_percent") ?? 0)
            },
            topProcesses: o.list("top_processes") {
                ProcessMetric(pid: $0.int("pid") ?? 0, user: $0.string("user"), cpuPercent: $0.double("cpu_percent") ?? 0,
                              memPercent: $0.double("mem_percent") ?? 0, command: $0.string("command"))
            })
    }

    static func ops(_ json: String) -> HostOpsSnapshot {
        let o = JsonFields(json)
        let docker = o.object("docker"), systemd = o.object("systemd"), ports = o.object("ports")
        let firewall = o.object("firewall"), cron = o.object("cron")
        return HostOpsSnapshot(
            docker: DockerSummary(
                available: docker.bool("available"), runtime: docker.text("runtime"), sudo: docker.bool("sudo"), error: docker.text("error"),
                containers: docker.list("containers") {
                    DockerContainer(id: $0.string("id"), name: $0.string("name"), image: $0.string("image"), state: $0.string("state"),
                                    status: $0.string("status"), ports: $0.string("ports"))
                }),
            systemd: SystemdSummary(
                available: systemd.bool("available"), error: systemd.text("error"),
                units: systemd.list("units") {
                    SystemdUnit(name: $0.string("name"), activeState: $0.string("active_state"), subState: $0.string("sub_state"),
                                description: $0.string("description"))
                }),
            ports: PortsSummary(
                available: ports.bool("available"), error: ports.text("error"),
                ports: ports.list("ports") {
                    ListeningPort(proto: $0.string("proto"), address: $0.string("address"), port: Int($0.int("port") ?? 0),
                                  process: $0.string("process"), pid: $0.int("pid"), localOnly: $0.bool("local_only"))
                }),
            firewall: FirewallSummary(
                available: firewall.bool("available"), backend: firewall.text("backend"), active: firewall.bool("active"),
                needsRoot: firewall.bool("needs_root"), error: firewall.text("error"),
                rules: firewall.list("rules") { FirewallRule(target: $0.string("target"), action: $0.string("action"), source: $0.string("source")) }),
            cron: CronSummary(
                available: cron.bool("available"), error: cron.text("error"),
                jobs: cron.list("jobs") {
                    CronJob(source: $0.string("source"), schedule: $0.string("schedule"), human: $0.string("human"), command: $0.string("command"),
                            nextRun: $0.text("next_run"), lastRun: $0.text("last_run"))
                }))
    }

    static func action(_ json: String) -> OpsActionResult {
        let o = JsonFields(json)
        return OpsActionResult(ok: o.bool("ok"), timedOut: o.bool("timed_out"), exitCode: o.int("exit_code") ?? 0,
                               stdout: o.string("stdout"), stderr: o.string("stderr"))
    }

    static func log(_ json: String) -> OpsLog {
        let o = JsonFields(json)
        return OpsLog(lines: o.string("lines"), nextOffset: o.int("next_offset"), reset: o.bool("reset"), error: o.text("error"))
    }
}

enum OpsRules {
    /// Lines a log keeps.
    static let maxLogLines = 5000
    /// Services listed at a time (a host has hundreds).
    static let unitsPage = 60
    /// Time between two readings of a followed log.
    static let followSeconds = 2.5

    /// Path of a host's endpoint; `rest` is already encoded.
    static func path(_ hostId: String, _ rest: String) -> String { "/api/v1/hosts/\(segment(hostId))/\(rest)" }

    /// A path segment or query value: `getty@tty1.service`, `/var/log/my app.log`.
    static func segment(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: safe) ?? text
    }

    /// The end of a file or, with `from`, what was written since.
    static func tailPath(_ file: String, from: Int64?, lines: Int) -> String {
        "logs/tail?path=\(segment(file))&lines=\(lines)" + (from.map { "&from=\($0)" } ?? "")
    }

    /// Whether an answer of the server will be the same next time.
    static func isFinal(status: Int, code: String?) -> Bool {
        if [400, 401, 403, 404, 409].contains(status) { return true }
        guard let code else { return false }
        return code.hasPrefix("e2ee_") || code.hasPrefix("access_") || ["auth_failed", "host_key_changed", "host_key_unknown"].contains(code)
    }

    /// Time to the next reading after `failures` errors in a row.
    static func pollSeconds(_ failures: Int) -> Double { min(60, 5 * Double(1 << min(max(failures, 0), 4))) }

    /// Bytes per second received and sent between two readings (`nil`: unknown, e.g. the host restarted).
    static func netRate(_ before: HostMetrics?, _ now: HostMetrics) -> (rx: Double, tx: Double)? {
        guard let before, let rx0 = before.netRxBytes, let tx0 = before.netTxBytes, let rx1 = now.netRxBytes, let tx1 = now.netTxBytes else { return nil }
        let ms = now.collectedAtMs - before.collectedAtMs
        guard ms > 0, rx1 >= rx0, tx1 >= tx0 else { return nil }
        return (Double(rx1 - rx0) * 1000 / Double(ms), Double(tx1 - tx0) * 1000 / Double(ms))
    }

    private static let escapes = try? NSRegularExpression(
        pattern: "\u{1B}(?:\\[[^@-~]*(?:[@-~]|$)|\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\?|$)|[^\\[\\]]|$)")

    /// Text without terminal escape sequences (colours, titles) and carriage returns.
    static func stripAnsi(_ text: String) -> String {
        var t = text
        if t.unicodeScalars.contains("\u{1B}"), let escapes {
            t = escapes.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        }
        // `\r\n` is one Character: by scalars.
        return t.unicodeScalars.contains("\r") ? String(String.UnicodeScalarView(t.unicodeScalars.filter { $0 != "\r" })) : t
    }

    private static func has(_ text: String, _ query: String) -> Bool { text.range(of: query, options: .caseInsensitive) != nil }
    private static func clean(_ query: String) -> String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Units that match the filters: the failed ones, the active ones and the rest.
    static func filterUnits(_ units: [SystemdUnit], query: String, failedOnly: Bool) -> [SystemdUnit] {
        let q = clean(query)
        func rank(_ u: SystemdUnit) -> Int { u.isFailed ? 0 : u.isActive ? 1 : 2 }
        return units
            .filter { (!failedOnly || $0.isFailed) && (q.isEmpty || has($0.name, q) || has($0.description, q)) }
            .sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }

    static func filterPorts(_ ports: [ListeningPort], query: String, localOnly: Bool) -> [ListeningPort] {
        let q = clean(query)
        return ports.filter { p in
            (!localOnly || p.localOnly) && (q.isEmpty || [String(p.port), p.process, p.address, p.proto].contains { has($0, q) })
        }
    }

    static func filterJobs(_ jobs: [CronJob], query: String) -> [CronJob] {
        let q = clean(query)
        return q.isEmpty ? jobs : jobs.filter { j in [j.command, j.schedule, j.human, j.source].contains { has($0, q) } }
    }

    static func filterLines(_ lines: [String], query: String) -> [String] {
        let q = clean(query)
        return q.isEmpty ? lines : lines.filter { has($0, q) }
    }

    private static let lifelines: Set<String> = [
        "ssh", "sshd", "dropbear", "network", "networking", "NetworkManager", "systemd-networkd", "systemd-resolved", "dhcpcd",
        "wpa_supplicant", "wg-quick", "tailscaled", "headscale", "zerotier-one", "ufw", "firewalld", "nftables", "iptables",
        "ip6tables", "netfilter-persistent",
    ]
    private static let lifelinePrefixes = ["netplan", "wireguard", "openvpn", "strongswan", "cloudflared", "netbird"]

    /// Whether the connection to the host may depend on a service: stopping it can leave you without a way in.
    static func isLifeline(_ unit: String) -> Bool {
        guard let suffix = [".service", ".socket"].first(where: unit.hasSuffix) else { return false }
        let name = unit.dropLast(suffix.count)
        let base = String(name.prefix { $0 != "@" })
        return lifelines.contains(base) || lifelinePrefixes.contains(where: base.hasPrefix)
    }

    /// Whether a firewall rule lets traffic in (`nil`: neither yes nor no).
    static func ruleAllows(_ action: String) -> Bool? {
        let a = action.uppercased()
        if ["ALLOW", "ACCEPT", "LIMIT"].contains(where: a.contains) { return true }
        if ["DENY", "DROP", "REJECT"].contains(where: a.contains) { return false }
        return nil
    }

    private static func bareAddress(_ address: String) -> String {
        var a = address.prefix { $0 != "%" }
        if a.hasPrefix("[") { a = a.dropFirst() }
        if a.hasSuffix("]") { a = a.dropLast() }
        return String(a)
    }

    /// The port listens on every interface of the host.
    static func isWildcard(_ address: String) -> Bool { ["", "*", "0.0.0.0", "::"].contains(bareAddress(address)) }

    /// Where a tunnel reaches a listening port, from the host itself.
    static func tunnelDestination(_ address: String) -> String {
        switch bareAddress(address) {
        case "", "*", "0.0.0.0": return "127.0.0.1"
        case "::": return "localhost"
        case let a: return a
        }
    }

    /// Local port to ask for: apps can't open the ones below 1024.
    static func localPort(_ port: Int) -> Int { port < 1024 ? port + 8000 : port }

    /// A word safe to paste in a POSIX shell.
    static func shellQuote(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        if !s.isEmpty && s.unicodeScalars.allSatisfy(safe.contains) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Command that opens a shell in a container.
    static func containerShell(_ docker: DockerSummary, _ container: String) -> String {
        (docker.sudo ? "sudo " : "") + (docker.runtime == "podman" ? "podman" : "docker") + " exec -it \(shellQuote(container)) sh"
    }

    static func uptime(_ secs: Int64) -> String {
        let d = secs / 86400, h = secs % 86400 / 3600, m = secs % 3600 / 60
        return d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    static func bytes(_ count: Double?) -> String {
        guard var v = count, v >= 0 else { return "—" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var u = 0
        while v >= 1024 && u < units.count - 1 {
            v /= 1024
            u += 1
        }
        return String(format: v >= 100 || u == 0 ? "%.0f" : "%.1f", v) + " " + units[u]
    }

    static func bytes(_ count: Int64?) -> String { bytes(count.map(Double.init)) }

    static func percent(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) + " %" } ?? "—" }

    /// Why an action failed, in the host's words.
    static func failure(_ r: OpsActionResult) -> String {
        let out = [r.stderr, r.stdout].map(clean).first { !$0.isEmpty } ?? "exit \(r.exitCode)"
        return String(stripAnsi(out).prefix(500))
    }
}

/// What a log view has read so far.
struct LogBuffer {
    private(set) var lines: [String] = []
    /// Byte to continue from (files).
    private(set) var offset: Int64?
    /// The last line has no line break yet: more of it may come.
    private var partial = false

    /// Adds an answer, or replaces what there was if it is not the
    /// continuation. An answer that is only an error (its text also comes in
    /// `lines`, for older apps) keeps what was read.
    mutating func apply(_ log: OpsLog) {
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let error = log.error, trimmed(error) == trimmed(log.lines) { return }
        let more = offset != nil && !log.reset
        offset = log.nextOffset
        if more && log.lines.isEmpty { return }
        let text = OpsRules.stripAnsi(log.lines)
        var added = text.isEmpty ? [] : text.components(separatedBy: "\n")
        // `a\n` is one line, not one and an empty one.
        let ended = text.hasSuffix("\n")
        if ended { added.removeLast() }
        if !more { lines = [] }
        if partial, !lines.isEmpty, !text.isEmpty {
            lines[lines.count - 1] += added.isEmpty ? "" : added.removeFirst()
        }
        lines += added
        if lines.count > OpsRules.maxLogLines { lines.removeFirst(lines.count - OpsRules.maxLogLines) }
        partial = !text.isEmpty && !ended
    }
}

/// When to attach again to a session of the server whose connection was lost.
enum Reattach {
    private static let waits: [Double] = [0.8, 1.5, 3, 5, 8, 12]

    /// Wait before the attempt number `attempt` (from 1); `nil`: enough, the person decides.
    static func seconds(_ attempt: Int) -> Double? { waits.indices.contains(attempt - 1) ? waits[attempt - 1] : nil }

    /// Whether the same attempt can work in a while: a server that is
    /// starting (or `status` 0, no answer, with `unreachable`), not a "no".
    static func worthRetrying(status: Int, unreachable: Bool) -> Bool {
        status == 0 ? unreachable : status == 429 || status >= 500
    }
}
