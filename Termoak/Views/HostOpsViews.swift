import SwiftUI
import TermoakKit
import UIKit

// Live monitor and operations of a host (server 0.8): its ports, containers,
// services, firewall, scheduled jobs and logs, read by the server over SSH.
// The same as the web, the desktop and Android (docs-next/PLAN-0.8.md).

// MARK: - Live monitor

/// CPU, memory, disk and network of a server under the terminal bar, read
/// every few seconds while the app is on screen. It backs off when the
/// server does not answer and stops when asking again cannot help.
struct LiveMonitorStrip: View {
    let api: HostOpsApi
    let onClose: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var metrics: HostMetrics?
    @State private var rate: (rx: Double, tx: Double)?
    @State private var error: String?
    @State private var expanded = false

    var body: some View {
        MonitorStrip(metrics: metrics, rate: rate, error: error, expanded: $expanded, onClose: onClose)
            .task(id: "\(api.hostId) \(phase == .active)") {
                if phase == .active { await poll() }
            }
    }

    private func poll() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let now = try await api.metrics()
                rate = OpsRules.netRate(metrics, now)
                metrics = now
                error = nil
                failures = 0
            } catch {
                if Task.isCancelled { return }
                self.error = userMessage(error)
                if HostOpsApi.isFinal(error) { return }
                failures += 1
            }
            try? await Task.sleep(nanoseconds: UInt64(OpsRules.pollSeconds(failures) * 1_000_000_000))
        }
    }
}

/// What `LiveMonitorStrip` shows.
struct MonitorStrip: View {
    let metrics: HostMetrics?
    let rate: (rx: Double, tx: Double)?
    let error: String?
    @Binding var expanded: Bool
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let m = metrics {
                    ScrollView(.horizontal, showsIndicators: false) { summary(m) }
                    Button { expanded.toggle() } label: { Text(expanded ? "ops.monitor.less" : "ops.monitor.details").font(.caption) }
                        .buttonStyle(.borderless)
                } else {
                    Group {
                        if let error { Text(error).foregroundColor(Brand.red) } else { Text("ops.monitor.loading").foregroundColor(.secondary) }
                    }
                    .font(.caption)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(action: onClose) { Image(systemName: "xmark").font(.caption).frame(width: 28, height: 28) }
                    .buttonStyle(.borderless)
                    .foregroundColor(.secondary)
                    .accessibilityLabel(Text("ops.monitor.close"))
            }
            .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 2)
            if expanded, let m = metrics {
                Divider()
                ScrollView { details(m) }.frame(maxHeight: 220)
            }
            Divider()
        }
        .background(.bar)
    }

    private func summary(_ m: HostMetrics) -> some View {
        HStack(spacing: 12) {
            // Old numbers are not shown as if they were current.
            if error != nil { Text("ops.monitor.stale").foregroundColor(Brand.amber) }
            metric("CPU", m.cpuPercent)
            metric("RAM", m.memPercent)
            if let d = m.mainDisk { metric(d.mount == "/" ? String(localized: "ops.monitor.disk") : d.mount, d.usedPercent) }
            if let l = m.load1 { Text("ops.monitor.load \(String(format: "%.2f", l))").foregroundColor(.secondary) }
            if let r = rate {
                Text(verbatim: "↓ \(OpsRules.bytes(r.rx))/s  ↑ \(OpsRules.bytes(r.tx))/s").foregroundColor(.secondary)
            }
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
    }

    private func metric(_ name: String, _ percent: Double?) -> some View {
        let color: Color = percent.map { $0 >= 90 ? Brand.red : $0 >= 75 ? Brand.amber : .primary } ?? .secondary
        return Text(verbatim: "\(name) \(OpsRules.percent(percent))").foregroundColor(color)
    }

    private func details(_ m: HostMetrics) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let error { Text(error).foregroundColor(Brand.red) }
            Text(verbatim: about(m)).foregroundColor(.secondary)
            if !m.disks.isEmpty { Text("ops.monitor.disks").fontWeight(.semibold).padding(.top, 4) }
            ForEach(Array(m.disks.enumerated()), id: \.offset) { _, d in
                line(d.mount, "\(OpsRules.bytes(d.usedBytes)) / \(OpsRules.bytes(d.totalBytes)) · \(OpsRules.percent(d.usedPercent))")
            }
            if !m.topProcesses.isEmpty { Text("ops.monitor.top_processes").fontWeight(.semibold).padding(.top, 4) }
            ForEach(Array(m.topProcesses.prefix(5).enumerated()), id: \.offset) { _, p in
                line("\(p.command) · \(p.user) · PID \(p.pid)", String(format: "CPU %.1f %% · RAM %.1f %%", p.cpuPercent, p.memPercent))
            }
        }
        .font(.caption2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func about(_ m: HostMetrics) -> String {
        var parts = [m.hostname, m.os].filter { !$0.isEmpty }
        if let u = m.uptimeSecs { parts.append(String(localized: "ops.monitor.uptime \(OpsRules.uptime(u))")) }
        if let t = m.memTotalBytes { parts.append("RAM \(OpsRules.bytes(m.memUsedBytes)) / \(OpsRules.bytes(t))") }
        return parts.joined(separator: " · ")
    }

    private func line(_ name: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: name).font(.system(.caption2, design: .monospaced)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: value).foregroundColor(.secondary).lineLimit(1).fixedSize()
        }
    }
}

// MARK: - Operations

private enum OpsTab: CaseIterable, Hashable {
    case ports, docker, systemd, firewall, cron, file

    var title: LocalizedStringKey {
        switch self {
        case .ports: return "ops.tab.ports"
        case .docker: return "ops.tab.docker"
        case .systemd: return "ops.tab.systemd"
        case .firewall: return "ops.tab.firewall"
        case .cron: return "ops.tab.cron"
        case .file: return "ops.tab.tail"
        }
    }
}

private extension OpsAction {
    var title: LocalizedStringKey {
        switch self {
        case .start: return "ops.action.start"
        case .stop: return "ops.action.stop"
        case .restart: return "ops.action.restart"
        case .unpause: return "ops.action.unpause"
        }
    }

    func done(_ name: String) -> String {
        switch self {
        case .start: return String(localized: "ops.done.start \(name)")
        case .stop: return String(localized: "ops.done.stop \(name)")
        case .restart: return String(localized: "ops.done.restart \(name)")
        case .unpause: return String(localized: "ops.done.unpause \(name)")
        }
    }
}

/// An action on a container or a service.
private struct OpsStep {
    /// What is busy meanwhile.
    let key: String
    let name: String
    let action: OpsAction
    /// The connection may depend on it.
    var lifeline = false
    let run: () async throws -> OpsActionResult
}

private struct OpsNotice {
    let text: String
    let failed: Bool
}

/// Ports, containers, services, firewall, scheduled jobs and logs of a host.
/// `onType` writes a command in the terminal (never with Enter) and
/// `onTunnel` opens a tunnel to a port; without them those buttons are not
/// there. `file`: a log to open at once.
struct HostOpsSheet: View {
    let api: HostOpsApi
    let title: String
    var onType: ((String) -> Void)?
    var onTunnel: ((ListeningPort) -> Void)?
    var file: String?
    @Environment(\.dismiss) private var dismiss

    @State private var tab: OpsTab
    @State private var snapshot: HostOpsSnapshot?
    @State private var loading = false
    @State private var error: String?
    @State private var notice: OpsNotice?
    @State private var busy: Set<String> = []
    @State private var asking: OpsStep?
    /// Log of a container or a service.
    @State private var log: LogTarget?
    @State private var portQuery = ""
    @State private var localOnly = false
    @State private var unitQuery = ""
    @State private var failedOnly = false
    @State private var sudo = false
    @State private var unitLimit = OpsRules.unitsPage
    @State private var cronQuery = ""
    @State private var path: String
    @State private var opened: String?

    init(api: HostOpsApi, title: String, onType: ((String) -> Void)? = nil, onTunnel: ((ListeningPort) -> Void)? = nil, file: String? = nil) {
        self.api = api
        self.title = title
        self.onType = onType
        self.onTunnel = onTunnel
        self.file = file
        _tab = State(initialValue: file == nil ? .ports : .file)
        _path = State(initialValue: file ?? "/var/log/syslog")
        _opened = State(initialValue: file)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 8) {
                tabs
                if let notice { noticeLine(notice) }
                if tab == .file {
                    fileTab
                } else {
                    if let error { Text(error).font(.footnote).foregroundColor(Brand.red).padding(.horizontal) }
                    if let snapshot { list(snapshot) } else { waiting }
                }
            }
            .navigationTitle(Text("ops.title \(title)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("common.close") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .primaryAction) {
                    if tab != .file {
                        if loading {
                            ProgressView()
                        } else {
                            Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                                .accessibilityLabel(Text("ops.refresh"))
                        }
                    }
                }
            }
            .sheet(item: $log) { target in
                NavigationView {
                    LogView(api: api, target: target, following: false)
                        .navigationTitle(Text(verbatim: target.name))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("common.close") { log = nil } } }
                }
                .navigationViewStyle(.stack)
            }
            .alert(askTitle, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { step in
                Button("common.cancel", role: .cancel) {}
                Button(step.action.title, role: step.action == .stop || step.lifeline ? .destructive : nil) { run(step) }
            } message: { step in
                Text(verbatim: askText(step))
            }
        }
        .navigationViewStyle(.stack)
        // The file log needs nothing of the rest.
        .task(id: tab == .file) { if tab != .file && snapshot == nil { await reload() } }
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(OpsTab.allCases, id: \.self) { t in
                    Button { tab = t } label: {
                        Text(t.title)
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(tab == t ? Color.accentColor : Color(.tertiarySystemFill), in: Capsule())
                            .foregroundColor(tab == t ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab == t ? .isSelected : [])
                }
            }
            .padding(.horizontal)
        }
        .padding(.top, 8)
    }

    private var waiting: some View {
        VStack {
            if loading { ProgressView() } else if error != nil { Button("common.retry") { Task { await reload() } }.buttonStyle(.bordered) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func noticeLine(_ n: OpsNotice) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: n.failed ? "exclamationmark.triangle" : "checkmark.circle").foregroundColor(n.failed ? Brand.red : Brand.green)
            Text(verbatim: n.text).lineLimit(6).frame(maxWidth: .infinity, alignment: .leading)
            Button { notice = nil } label: { Image(systemName: "xmark").font(.caption) }
                .foregroundColor(.secondary)
                .accessibilityLabel(Text("common.close"))
        }
        .font(.footnote)
        .padding(10)
        .background((n.failed ? Brand.red : Brand.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal)
    }

    // MARK: Actions

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            snapshot = try await api.ops()
            error = nil
        } catch {
            self.error = userMessage(error)
        }
    }

    private func act(_ step: OpsStep) {
        if step.action.asksFirst { asking = step } else { run(step) }
    }

    private func run(_ step: OpsStep) {
        guard busy.insert(step.key).inserted else { return }
        notice = nil
        Task {
            do {
                let r = try await step.run()
                if r.ok {
                    notice = OpsNotice(text: step.action.done(step.name), failed: false)
                } else if r.timedOut {
                    notice = OpsNotice(text: String(localized: "ops.timed_out \(step.name)"), failed: true)
                } else {
                    notice = OpsNotice(text: String(localized: "ops.failed \(step.name) \(OpsRules.failure(r))"), failed: true)
                }
            } catch {
                notice = OpsNotice(text: String(localized: "ops.failed \(step.name) \(userMessage(error))"), failed: true)
            }
            await reload()
            busy.remove(step.key)
        }
    }

    private var askTitle: String {
        guard let a = asking else { return "" }
        return a.action == .stop ? String(localized: "ops.confirm.stop_title \(a.name)") : String(localized: "ops.confirm.restart_title \(a.name)")
    }

    private func askText(_ a: OpsStep) -> String {
        let text = a.action == .stop ? String(localized: "ops.confirm.stop_text") : String(localized: "ops.confirm.restart_text")
        return a.lifeline ? text + "\n\n" + String(localized: "ops.confirm.lifeline") : text
    }

    // MARK: Lists

    @ViewBuilder private func list(_ s: HostOpsSnapshot) -> some View {
        List {
            switch tab {
            case .ports: ports(s.ports)
            case .docker: containers(s.docker)
            case .systemd: units(s.systemd)
            case .firewall: firewall(s.firewall)
            case .cron: jobs(s.cron)
            case .file: EmptyView()
            }
        }
        .listStyle(.plain)
        .refreshable { await reload() }
    }

    private func message(_ key: LocalizedStringKey) -> some View { Text(key).font(.callout).foregroundColor(.secondary) }

    /// Why there is nothing: the host's words, or ours.
    @ViewBuilder private func problem(_ error: String?, _ key: LocalizedStringKey) -> some View {
        if let error { Text(verbatim: error).font(.callout).foregroundColor(.secondary) } else { message(key) }
    }

    private func search(_ key: LocalizedStringKey, _ text: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            TextField(key, text: text).textInputAutocapitalization(.never).autocorrectionDisabled()
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .accessibilityLabel(Text("common.close"))
            }
        }
        .font(.callout)
    }

    private func row<Actions: View>(_ title: String, chip: (String, Color)?, details: [String], command: String? = nil,
                                    @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: title).font(.subheadline.weight(.semibold)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                if let chip { Chip(chip.0, chip.1) }
            }
            ForEach(details.filter { !$0.isEmpty }, id: \.self) { Text(verbatim: $0).font(.caption).foregroundColor(.secondary).lineLimit(3) }
            if let command { Text(verbatim: command).font(.system(.caption, design: .monospaced)).lineLimit(4) }
            HStack(spacing: 8) { actions() }
                // Each button on its own, not the whole row.
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func ports(_ p: PortsSummary) -> some View {
        if p.available {
            search("ops.ports.search", $portQuery)
            Toggle("ops.ports.local_only", isOn: $localOnly).font(.callout)
            let shown = OpsRules.filterPorts(p.ports, query: portQuery, localOnly: localOnly)
            if shown.isEmpty { message("ops.ports.empty") }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, port in
                let place = ["\(port.address):\(port.port)", port.proto, port.pid.map { "PID \($0)" }].compactMap { $0 }.joined(separator: " · ")
                row("\(port.port) · \(port.process.isEmpty ? port.proto : port.process)", chip: portChip(port), details: [place]) {
                    if port.isTcp, let onTunnel {
                        Button("ops.ports.tunnel") {
                            dismiss()
                            onTunnel(port)
                        }
                    }
                }
            }
        } else {
            problem(p.error, "ops.ports.unavailable")
        }
    }

    private func portChip(_ p: ListeningPort) -> (String, Color)? {
        if p.localOnly { return (String(localized: "ops.ports.local_badge"), Brand.green) }
        return OpsRules.isWildcard(p.address) ? (String(localized: "ops.ports.exposed_badge"), Brand.amber) : nil
    }

    @ViewBuilder private func containers(_ d: DockerSummary) -> some View {
        if d.available {
            if d.sudo { message("ops.docker.sudo") }
            if d.containers.isEmpty { problem(d.error, "ops.docker.empty") }
            ForEach(d.containers) { c in
                let running = c.state == "running", paused = c.state == "paused"
                let color: Color = running ? Brand.green : paused || c.state == "restarting" ? Brand.amber : .secondary
                let step = { (action: OpsAction) in
                    OpsStep(key: "d:" + c.id, name: c.title, action: action) { try await api.dockerAction(c.id, action) }
                }
                row(c.title, chip: (c.state, color), details: [c.image, c.status, c.ports]) {
                    Group {
                        if paused { actionButton(step(.unpause)) }
                        if !running && !paused { actionButton(step(.start)) }
                        if running { actionButton(step(.restart)) }
                        if running || paused { actionButton(step(.stop)) }
                    }
                    Button("ops.logs.short") { log = .container(id: c.id, name: c.title) }
                    if running, let onType {
                        Button("ops.docker.shell") {
                            dismiss()
                            onType(OpsRules.containerShell(d, c.name.isEmpty ? c.id : c.name))
                        }
                    }
                    if busy.contains("d:" + c.id) { ProgressView() }
                }
            }
        } else {
            problem(d.error, "ops.docker.unavailable")
        }
    }

    private func actionButton(_ step: OpsStep) -> some View {
        Button(step.action.title) { act(step) }.disabled(busy.contains(step.key))
    }

    @ViewBuilder private func units(_ s: SystemdSummary) -> some View {
        if s.available {
            search("ops.systemd.search", Binding(get: { unitQuery }, set: { unitQuery = $0; unitLimit = OpsRules.unitsPage }))
            Toggle("ops.systemd.failed_only", isOn: $failedOnly).font(.callout)
            Toggle("ops.systemd.sudo", isOn: $sudo).font(.callout)
            let shown = OpsRules.filterUnits(s.units, query: unitQuery, failedOnly: failedOnly)
            if shown.isEmpty { message("ops.systemd.empty") }
            ForEach(shown.prefix(unitLimit)) { u in
                let color: Color = u.isFailed ? Brand.red : u.isActive ? Brand.green : .secondary
                let withSudo = sudo
                let step = { (action: OpsAction) in
                    OpsStep(key: "s:" + u.name, name: u.name, action: action, lifeline: OpsRules.isLifeline(u.name)) {
                        try await api.systemdAction(u.name, action, sudo: withSudo)
                    }
                }
                row(u.name, chip: (u.subState.isEmpty ? u.activeState : u.subState, color), details: [u.description]) {
                    if u.isActive {
                        actionButton(step(.restart))
                        actionButton(step(.stop))
                    } else {
                        actionButton(step(.start))
                    }
                    Button("ops.logs.short") { log = .service(u.name) }
                    if busy.contains("s:" + u.name) { ProgressView() }
                }
            }
            if shown.count > unitLimit {
                Button { unitLimit += OpsRules.unitsPage * 4 } label: { Text("ops.show_more \(shown.count - unitLimit)") }
            }
        } else {
            problem(s.error, "ops.systemd.unavailable")
        }
    }

    @ViewBuilder private func firewall(_ f: FirewallSummary) -> some View {
        if f.needsRoot {
            message("ops.firewall.needs_root")
        } else if f.available {
            HStack {
                Text(verbatim: f.backend ?? "").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                Chip(f.active ? String(localized: "ops.firewall.active") : String(localized: "ops.firewall.inactive"), f.active ? Brand.green : Brand.amber)
            }
            if f.rules.isEmpty { message("ops.firewall.empty") }
            ForEach(Array(f.rules.enumerated()), id: \.offset) { _, r in
                let color: Color = OpsRules.ruleAllows(r.action).map { $0 ? Brand.green : Brand.red } ?? .secondary
                row(r.target, chip: r.action.isEmpty ? nil : (r.action, color),
                    details: r.source.isEmpty ? [] : [String(localized: "ops.firewall.from \(r.source)")]) { EmptyView() }
            }
        } else {
            problem(f.error, "ops.firewall.unavailable")
        }
    }

    @ViewBuilder private func jobs(_ c: CronSummary) -> some View {
        if c.jobs.isEmpty {
            problem(c.error, "ops.cron.empty")
        } else {
            search("ops.cron.search", $cronQuery)
            ForEach(Array(OpsRules.filterJobs(c.jobs, query: cronQuery).enumerated()), id: \.offset) { _, j in
                row(j.human.isEmpty ? j.schedule : j.human, chip: j.source.isEmpty ? nil : (j.source, .secondary), details: jobDetails(j), command: j.command) {
                    EmptyView()
                }
            }
        }
    }

    private func jobDetails(_ j: CronJob) -> [String] {
        var out: [String] = []
        if !j.human.isEmpty && j.schedule != j.human { out.append(j.schedule) }
        if let n = j.nextRun { out.append(String(localized: "ops.cron.next \(n)")) }
        if let l = j.lastRun { out.append(String(localized: "ops.cron.last \(l)")) }
        return out
    }

    // MARK: Log file

    /// The path of a file and its end. Opened with the button, not while its path is being typed.
    private var fileTab: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("/var/log/syslog", text: $path)
                    .font(.system(.callout, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit(open)
                Button("ops.tail.load", action: open)
                    .buttonStyle(.borderedProminent)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal)
            if let opened {
                LogView(api: api, target: .file(opened), following: file != nil).id(opened)
            } else {
                Text("ops.tail.hint").font(.callout).foregroundColor(.secondary).padding(.horizontal)
                Spacer()
            }
        }
    }

    private func open() {
        let p = path.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty { opened = p }
    }
}

// MARK: - Logs

/// The end of a log: its lines (filtered, copied), read again on demand or
/// every few seconds while "Follow" is on and the app is on screen.
struct LogView: View {
    let api: HostOpsApi
    let target: LogTarget
    @Environment(\.scenePhase) private var phase
    @State private var buffer = LogBuffer()
    @State private var query = ""
    @State private var follow: Bool
    @State private var reads = 0
    @State private var loaded = false
    @State private var error: String?
    /// At the end, it stays at the end as lines arrive; scrolled up, it stays where you are reading.
    @State private var atEnd = true

    init(api: HostOpsApi, target: LogTarget, following: Bool) {
        self.api = api
        self.target = target
        _follow = State(initialValue: following)
    }

    private var shown: [String] { OpsRules.filterLines(buffer.lines, query: query) }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                TextField("ops.logs.filter", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("ops.tail.follow", isOn: $follow).toggleStyle(.button).controlSize(.small)
                Button { UIPasteboard.general.string = shown.joined(separator: "\n") } label: { Image(systemName: "doc.on.doc") }
                    .disabled(shown.isEmpty)
                    .accessibilityLabel(Text("ops.logs.copy"))
                Button { reads += 1 } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel(Text("ops.refresh"))
            }
            .padding(.horizontal)
            if let error { Text(error).font(.footnote).foregroundColor(Brand.red).padding(.horizontal) }
            lines
        }
        .padding(.top, 8)
        .task(id: "\(follow) \(reads) \(phase == .active)") { if phase == .active { await read() } }
    }

    private var lines: some View {
        ScrollViewReader { reader in
            ScrollView {
                let shown = self.shown
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(shown.indices, id: \.self) { i in
                        Text(verbatim: shown[i].isEmpty ? " " : shown[i])
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("end")
                        .onAppear { atEnd = true }
                        .onDisappear { atEnd = false }
                }
                .padding(10)
            }
            .background(Color(.secondarySystemBackground))
            .overlay {
                if !loaded { ProgressView() } else if shown.isEmpty { Text("ops.logs.empty").foregroundColor(.secondary) }
            }
            .onChange(of: buffer.lines) { _ in if atEnd { reader.scrollTo("end", anchor: .bottom) } }
        }
    }

    private func read() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let part = try await api.log(target, from: buffer.offset)
                buffer.apply(part)
                error = part.error
                failures = 0
            } catch {
                if Task.isCancelled { return }
                self.error = userMessage(error)
                failures += 1
                if HostOpsApi.isFinal(error) { failures = -1 }
            }
            loaded = true
            if !follow || failures < 0 { return }
            try? await Task.sleep(nanoseconds: UInt64((failures == 0 ? OpsRules.followSeconds : OpsRules.pollSeconds(failures)) * 1_000_000_000))
        }
    }
}
