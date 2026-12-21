import SwiftUI
import TermoakKit

private func formatOpsBytes(_ bytes: Int64?) -> String {
    guard let bytes, bytes >= 0 else { return "—" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var v = Double(bytes)
    var u = 0
    while v >= 1024 && u < units.count - 1 {
        v /= 1024
        u += 1
    }
    return (v >= 100 || u == 0) ? String(format: "%.0f %@", v, units[u]) : String(format: "%.1f %@", v, units[u])
}

/// Compact live agentless SSH metrics strip shown above the terminal (0.8+).
struct LiveMonitorStrip: View {
    let api: AccountApi
    let hostId: String
    let onClose: () -> Void

    @State private var metrics: HostMetrics?
    @State private var error: String?
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let m = metrics {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            let cpu = m.cpuPercent.map { String(format: "CPU %.1f%%", $0) } ?? "CPU —"
                            let ram = m.memTotalBytes != nil
                                ? "RAM \(formatOpsBytes(m.memUsedBytes))/\(formatOpsBytes(m.memTotalBytes))"
                                : "RAM —"
                            let rootDisk = m.disks.first(where: { $0.mount == "/" }) ?? m.disks.first
                            let disk = rootDisk.map { String(format: "%@ %.0f%%", $0.mount, $0.usedPercent) } ?? "Disk —"
                            Text(cpu).font(.caption.monospacedDigit().bold()).foregroundColor(.accentColor)
                            Text(ram).font(.caption.monospacedDigit())
                            Text(disk).font(.caption.monospacedDigit())
                            if let l1 = m.load1 {
                                Text(String(format: "Load %.2f", l1))
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                    } label: {
                        Text(expanded ? "ops.monitor.less" : "ops.monitor.details")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                } else {
                    Text(error ?? String(localized: "ops.monitor.loading"))
                        .font(.caption)
                        .foregroundColor(error != nil ? .red : .secondary)
                        .lineLimit(1)
                    Spacer()
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("common.close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if expanded, let m = metrics {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(m.disks) { d in
                        Text(String(format: "%@: %@ / %@ (%.0f%%)", d.mount, formatOpsBytes(d.usedBytes), formatOpsBytes(d.totalBytes), d.usedPercent))
                            .font(.system(.caption2, design: .monospaced))
                    }
                    ForEach(Array(m.topProcesses.prefix(5))) { p in
                        Text(String(format: "%.1f%% CPU  %.1f%% MEM  %@ (%@)", p.cpuPercent, p.memPercent, p.command, p.user))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            Divider()
        }
        .background(.ultraThinMaterial)
        .task(id: hostId) {
            while !Task.isCancelled {
                do {
                    metrics = try await api.fetchHostMetrics(hostId: hostId)
                    error = nil
                } catch {
                    self.error = userMessage(error)
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }
}

/// Agentless Listening Ports, Docker / Podman, systemd, Firewall, Cron & live `tail -f` sheet.
struct HostOpsSheet: View {
    let api: AccountApi
    let hostId: String
    let title: String
    let onExecCommand: (String) -> Void
    var onOpenTunnels: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0 // 0=Ports, 1=Docker, 2=systemd, 3=Firewall, 4=Cron, 5=Tail
    @State private var snapshot: HostOpsSnapshot?
    @State private var loading = true
    @State private var error: String?
    @State private var logText: String?
    @State private var logFilter = ""
    @State private var portQuery = ""
    @State private var portLocalOnly = false
    @State private var sdQuery = ""
    @State private var sdFailedOnly = false
    @State private var sdSudo = false
    @State private var cronQuery = ""
    @State private var tailPath = "/var/log/syslog"
    @State private var tailFollow = false

    private var filteredLogs: String {
        guard let raw = logText else { return "" }
        let q = logFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return raw }
        return raw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(q) }
            .joined(separator: "\n")
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        opsTabChip("ops.tab.ports", 0)
                        opsTabChip("Docker", 1, localized: false)
                        opsTabChip("systemd", 2, localized: false)
                        opsTabChip("ops.tab.firewall", 3)
                        opsTabChip("ops.tab.cron", 4)
                        opsTabChip("ops.tab.tail", 5)
                    }
                    .padding(.horizontal)
                }

                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                }

                if tab == 0 {
                    portsTab
                } else if tab == 1 {
                    dockerTab
                } else if tab == 2 {
                    systemdTab
                } else if tab == 3 {
                    firewallTab
                } else if tab == 4 {
                    cronTab
                } else {
                    tailTab
                }

                if logText != nil {
                    Divider()
                    VStack(spacing: 6) {
                        TextField("ops.logs.filter", text: $logFilter)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        ScrollView {
                            Text(filteredLogs)
                                .font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(8)
                        }
                        .frame(maxHeight: 200)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(8)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
            }
            .navigationTitle("\(String(localized: "ops.short")) · \(title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("ops.refresh")
                }
            }
        }
        .navigationViewStyle(.stack)
        .task { await reload() }
        .task(id: "\(tab)-\(tailFollow)-\(tailPath)") {
            guard tab == 5, tailFollow, !tailPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            while !Task.isCancelled {
                do {
                    logText = try await api.tailRemoteFile(hostId: hostId, path: tailPath.trimmingCharacters(in: .whitespaces), lines: 200)
                    error = nil
                } catch {
                    self.error = userMessage(error)
                }
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
        }
    }

    @ViewBuilder private func opsTabChip(_ label: String, _ index: Int, localized: Bool = true) -> some View {
        Button {
            tab = index
            if index != 5 { logText = nil }
        } label: {
            Text(localized ? LocalizedStringKey(label) : LocalizedStringKey(stringLiteral: label))
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(tab == index ? Color.accentColor : Color(.secondarySystemBackground))
                .foregroundColor(tab == index ? .white : .primary)
                .cornerRadius(8)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var portsTab: some View {
        if loading && snapshot == nil {
            ProgressView().frame(maxHeight: .infinity)
        } else if let s = snapshot, !s.portsAvailable {
            Text("ops.ports.unavailable").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot, s.ports.isEmpty {
            Text("ops.ports.empty").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot {
            VStack(spacing: 8) {
                TextField("ops.ports.search", text: $portQuery)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal)
                Toggle("ops.ports.local_only", isOn: $portLocalOnly)
                    .font(.caption)
                    .padding(.horizontal)
                let filtered = s.ports.filter { p in
                    (!portLocalOnly || p.localOnly) &&
                        (portQuery.isEmpty ||
                            String(p.port).contains(portQuery) ||
                            p.process.localizedCaseInsensitiveContains(portQuery) ||
                            p.address.localizedCaseInsensitiveContains(portQuery) ||
                            p.proto.localizedCaseInsensitiveContains(portQuery))
                }
                List(filtered) { p in
                    let isTcp = p.proto.lowercased().hasPrefix("tcp")
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(":\(p.port)").font(.headline.monospacedDigit())
                                Text(p.proto).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(Color(.tertiarySystemFill)).cornerRadius(4)
                                Text(p.localOnly ? "ops.ports.local_badge" : "ops.ports.exposed_badge")
                                    .font(.caption2)
                                    .foregroundColor(p.localOnly ? .orange : .secondary)
                            }
                            let detail = [
                                "\(p.address):\(p.port)",
                                p.process.isEmpty ? nil : p.process,
                                p.pid.map { "PID \($0)" },
                            ].compactMap { $0 }.joined(separator: " · ")
                            Text(detail).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        if isTcp, let openTunnels = onOpenTunnels {
                            Button("ops.ports.tunnel") {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openTunnels() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
    }

    @ViewBuilder private var firewallTab: some View {
        if loading && snapshot == nil {
            ProgressView().frame(maxHeight: .infinity)
        } else if let s = snapshot, !s.firewallAvailable {
            Text("ops.firewall.unavailable").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(s.firewallBackend ?? "firewall").font(.headline)
                    Text(s.firewallStatus.isEmpty ? (s.firewallActive ? "active" : "inactive") : s.firewallStatus)
                        .font(.caption.weight(.medium))
                        .foregroundColor(s.firewallActive ? .green : .orange)
                }
                .padding(.horizontal)
                if s.firewallRules.isEmpty {
                    Text("ops.firewall.empty").foregroundColor(.secondary).padding(.horizontal)
                    Spacer()
                } else {
                    List(s.firewallRules) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(r.target).font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(r.action)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(r.action.uppercased().contains("ALLOW") ? .green : .red)
                            }
                            if !r.source.isEmpty {
                                Text(r.source).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private var cronTab: some View {
        if loading && snapshot == nil {
            ProgressView().frame(maxHeight: .infinity)
        } else if let s = snapshot, s.cronJobs.isEmpty {
            Text("ops.cron.empty").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot {
            VStack(spacing: 8) {
                TextField("ops.cron.search", text: $cronQuery)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal)
                let filtered = s.cronJobs.filter { j in
                    cronQuery.isEmpty ||
                        j.command.localizedCaseInsensitiveContains(cronQuery) ||
                        j.schedule.localizedCaseInsensitiveContains(cronQuery) ||
                        j.human.localizedCaseInsensitiveContains(cronQuery) ||
                        j.source.localizedCaseInsensitiveContains(cronQuery)
                }
                List(filtered) { j in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(j.human).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(j.source).font(.caption2).foregroundColor(.secondary)
                        }
                        Text("\(j.schedule)  \(j.command)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
    }

    @ViewBuilder private var dockerTab: some View {
        if loading && snapshot == nil {
            ProgressView().frame(maxHeight: .infinity)
        } else if let s = snapshot, !s.dockerAvailable {
            Text("ops.docker.unavailable").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot, s.containers.isEmpty {
            Text("ops.docker.empty").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot {
            List(s.containers) { c in
                let running = c.state == "running"
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(c.name).font(.headline)
                        Spacer()
                        Text(c.state)
                            .font(.caption.weight(.medium))
                            .foregroundColor(running ? .green : .secondary)
                    }
                    Text("\(c.image) · \(c.status)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        Button(running ? "ops.action.restart" : "ops.action.start") {
                            Task {
                                try? await api.dockerAction(hostId: hostId, container: c.id, action: running ? "restart" : "start")
                                await reload()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        if running {
                            Button("ops.action.stop") {
                                Task {
                                    try? await api.dockerAction(hostId: hostId, container: c.id, action: "stop")
                                    await reload()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button("ops.logs.short") {
                            Task {
                                do {
                                    logText = try await api.dockerLogs(hostId: hostId, container: c.id, lines: 200)
                                    error = nil
                                } catch {
                                    self.error = userMessage(error)
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        if running {
                            Button("ops.docker.shell") {
                                onExecCommand("\(s.dockerRuntime) exec -it \(c.name) sh")
                                dismiss()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder private var systemdTab: some View {
        if loading && snapshot == nil {
            ProgressView().frame(maxHeight: .infinity)
        } else if let s = snapshot, !s.systemdAvailable {
            Text("ops.systemd.unavailable").foregroundColor(.secondary).frame(maxHeight: .infinity)
        } else if let s = snapshot {
            VStack(spacing: 8) {
                TextField("ops.systemd.search", text: $sdQuery)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal)
                HStack(spacing: 16) {
                    Toggle("ops.systemd.failed_only", isOn: $sdFailedOnly).toggleStyle(.switch)
                    Toggle("sudo", isOn: $sdSudo).toggleStyle(.switch)
                }
                .font(.caption)
                .padding(.horizontal)

                let filtered = s.units.filter { u in
                    (!sdFailedOnly || u.activeState == "failed") &&
                        (sdQuery.isEmpty || u.name.localizedCaseInsensitiveContains(sdQuery) || u.description.localizedCaseInsensitiveContains(sdQuery))
                }
                List(Array(filtered.prefix(60))) { u in
                    let active = u.activeState == "active"
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(u.name).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(u.activeState)
                                .font(.caption)
                                .foregroundColor(active ? .green : (u.activeState == "failed" ? .red : .secondary))
                        }
                        if !u.description.isEmpty {
                            Text(u.description).font(.caption).foregroundColor(.secondary)
                        }
                        HStack(spacing: 8) {
                            Button("ops.action.restart") {
                                Task {
                                    try? await api.systemdAction(hostId: hostId, unit: u.name, action: "restart", useSudo: sdSudo)
                                    await reload()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button(active ? "ops.action.stop" : "ops.action.start") {
                                Task {
                                    try? await api.systemdAction(hostId: hostId, unit: u.name, action: active ? "stop" : "start", useSudo: sdSudo)
                                    await reload()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("ops.logs.short") {
                                Task {
                                    do {
                                        logText = try await api.systemdLogs(hostId: hostId, unit: u.name, lines: 200)
                                        error = nil
                                    } catch {
                                        self.error = userMessage(error)
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
    }

    private var tailTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("/var/log/syslog", text: $tailPath)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack(spacing: 12) {
                Button("ops.tail.load") {
                    Task {
                        do {
                            logText = try await api.tailRemoteFile(hostId: hostId, path: tailPath.trimmingCharacters(in: .whitespaces), lines: 200)
                            error = nil
                        } catch {
                            self.error = userMessage(error)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                Toggle("ops.tail.follow", isOn: $tailFollow)
            }
            Spacer()
        }
        .padding(.horizontal)
    }

    private func reload() async {
        loading = true
        error = nil
        do {
            snapshot = try await api.fetchHostOps(hostId: hostId)
        } catch {
            self.error = userMessage(error)
        }
        loading = false
    }
}

/// Cloud & Proxmox VE server inventory sync sheet (Hetzner, DigitalOcean, Proxmox, Vultr).
struct CloudSyncSheet: View {
    let api: AccountApi
    let onSynced: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var integrations: [CloudIntegrationInfo] = []
    @State private var provider = "hetzner"
    @State private var name = ""
    @State private var token = ""
    @State private var endpoint = ""
    @State private var status: String?
    @State private var busy = false

    private let providers: [(id: String, label: String)] = [
        ("hetzner", "Hetzner"),
        ("digitalocean", "DigitalOcean"),
        ("proxmox", "Proxmox"),
        ("vultr", "Vultr"),
    ]

    var body: some View {
        NavigationView {
            Form {
                Section("cloud.add") {
                    Picker("cloud.provider", selection: $provider) {
                        ForEach(providers, id: \.id) { p in
                            Text(p.label).tag(p.id)
                        }
                    }
                    TextField("cloud.name", text: $name)
                    if provider == "proxmox" {
                        TextField("cloud.endpoint", text: $endpoint)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    SecureField("cloud.token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("cloud.add") {
                        Task { await add() }
                    }
                    .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty || token.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if let status {
                    Section {
                        Text(status).font(.footnote).foregroundColor(.accentColor)
                    }
                }

                Section("cloud.connections") {
                    if integrations.isEmpty {
                        Text("cloud.empty").foregroundColor(.secondary)
                    } else {
                        ForEach(integrations) { item in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(item.name) (\(item.provider))").font(.headline)
                                    Text("•••• \(item.hint) · \(item.lastCount) hosts")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    if let err = item.lastError, !err.isEmpty {
                                        Text(err).font(.caption2).foregroundColor(.red)
                                    }
                                }
                                Spacer()
                                Button("cloud.sync_now") {
                                    Task { await sync(item) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(busy)
                            }
                        }
                        .onDelete { offsets in
                            let targets = offsets.map { integrations[$0] }
                            Task {
                                for t in targets { try? await api.deleteCloudIntegration(id: t.id) }
                                await reload()
                            }
                        }
                    }
                }
            }
            .navigationTitle("cloud.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.close") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task { await reload() }
    }

    private func reload() async {
        do {
            integrations = try await api.listCloudIntegrations()
        } catch {
            status = userMessage(error)
        }
    }

    private func add() async {
        busy = true
        defer { busy = false }
        do {
            try await api.createCloudIntegration(
                provider: provider,
                name: name.trimmingCharacters(in: .whitespaces),
                token: token.trimmingCharacters(in: .whitespaces),
                endpoint: provider == "proxmox" ? endpoint : nil
            )
            name = ""
            token = ""
            endpoint = ""
            await reload()
        } catch {
            status = userMessage(error)
        }
    }

    private func sync(_ item: CloudIntegrationInfo) async {
        busy = true
        defer { busy = false }
        do {
            let r = try await api.syncCloudIntegration(id: item.id)
            status = "\(r.discovered) hosts (+\(r.created) / ~\(r.updated))"
            onSynced()
            await reload()
        } catch {
            status = userMessage(error)
        }
    }
}
