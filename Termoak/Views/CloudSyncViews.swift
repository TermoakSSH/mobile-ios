import SwiftUI
import TermoakKit

// Cloud servers (server 0.8): Hetzner Cloud, DigitalOcean, Vultr and Proxmox
// VE accounts whose servers are kept as hosts of a vault. The same as the
// web, the desktop and Android.

/// The cloud integrations of an account; with several that have them, you choose.
struct CloudSyncSheet: View {
    /// The accounts whose server has integrations.
    let accounts: [AccountInfo]
    let onSynced: () -> Void
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: Accounts
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: String?

    /// The chosen one, else the current one, else the first.
    private var shown: AccountInfo? {
        accounts.first { $0.id == chosen } ?? accounts.first { $0.id == account.current?.id } ?? accounts.first
    }

    var body: some View {
        NavigationView {
            Group {
                if let a = shown {
                    CloudIntegrationList(api: CloudApi(api: model.core.api(for: a.id)), vaults: vaults(a.id), networks: networks(a.id), onSynced: onSynced) {
                        if accounts.count > 1 {
                            Picker("settings.account", selection: Binding(get: { a.id }, set: { chosen = $0 })) {
                                ForEach(accounts, id: \.id) { Text(verbatim: $0.displayName).tag($0.id) }
                            }
                        }
                    }
                    .id(a.id)
                }
            }
            .navigationTitle("cloud.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("common.close") { dismiss() }.keyboardShortcut(.cancelAction) } }
        }
        .navigationViewStyle(.stack)
    }

    /// The vaults you can add hosts to.
    private func vaults(_ accountId: String) -> [CloudChoice] {
        account.vaults.filter { $0.accountId == accountId && $0.canWrite }.map { CloudChoice(id: $0.id, name: $0.displayName) }
    }

    private func networks(_ accountId: String) -> [CloudChoice] {
        ((try? model.core.listNetworks(filter: ItemFilter(accountIds: [accountId], vaultIds: nil, includeDevice: false))) ?? [])
            .map { CloudChoice(id: $0.id, name: $0.name, vaultId: $0.vaultId) }
    }
}

/// A vault or a private network to choose.
struct CloudChoice: Identifiable, Hashable {
    let id: String
    let name: String
    /// Of a network: its vault.
    var vaultId: String?
}

private struct CloudIntegrationList<Header: View>: View {
    let api: CloudApi
    let vaults: [CloudChoice]
    let networks: [CloudChoice]
    let onSynced: () -> Void
    @ViewBuilder let header: () -> Header

    /// What the form edits (`nil` inside: a new one).
    private struct Editing: Identifiable {
        let integration: CloudIntegration?
        var id: String { integration?.id ?? "" }
    }
    private struct Certificate {
        let integration: CloudIntegration
        let fingerprint: String
    }
    private struct Report: Identifiable {
        let id = UUID()
        let name: String
        let report: CloudSyncReport
    }

    @State private var list: [CloudIntegration]?
    @State private var error: String?
    @State private var notice: String?
    @State private var busy: Set<String> = []
    @State private var editing: Editing?
    @State private var deleting: CloudIntegration?
    @State private var trusting: Certificate?
    @State private var report: Report?

    var body: some View {
        List {
            Section {
                header()
                if let notice { Text(verbatim: notice).font(.footnote).foregroundColor(.accentColor) }
                if let error { Text(verbatim: error).font(.footnote).foregroundColor(Brand.red) }
                content
            } footer: {
                Text("cloud.subtitle")
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { editing = Editing(integration: nil) } label: { Image(systemName: "plus") }
                    .disabled(vaults.isEmpty)
                    .accessibilityLabel(Text("cloud.add_title"))
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $editing) { e in
            CloudFormView(editing: e.integration, vaults: vaults, networks: networks) { form in try await save(form, e.integration) }
        }
        .sheet(item: $report) { r in CloudReportView(name: r.name, report: r.report) }
        .confirmationDialog("cloud.delete_title", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { it in
            Button("cloud.delete", role: .destructive) {
                work(it.id) {
                    do { try await api.delete(it.id) } catch { self.error = userMessage(error) }
                }
            }
        } message: { it in
            Text("cloud.delete_text \(it.name)")
        }
        .alert("cloud.tls.title", isPresented: Binding(get: { trusting != nil }, set: { if !$0 { trusting = nil } }), presenting: trusting) { c in
            Button("common.cancel", role: .cancel) {}
            Button("cloud.tls.accept", role: c.integration.tlsFingerprint == nil ? nil : .destructive) { trust(c) }
        } message: { c in
            Text(verbatim: [
                c.integration.tlsFingerprint == nil ? String(localized: "cloud.tls.text") : String(localized: "cloud.tls.changed"),
                CloudRules.fingerprintText(c.fingerprint), String(localized: "cloud.tls.where"),
            ].joined(separator: "\n\n"))
        }
    }

    @ViewBuilder private var content: some View {
        if let list {
            if list.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("cloud.empty_title").font(.headline)
                    if vaults.isEmpty {
                        Text("cloud.no_vault").font(.callout).foregroundColor(.secondary)
                    } else {
                        Button("cloud.add_title") { editing = Editing(integration: nil) }.buttonStyle(.borderedProminent)
                    }
                }
                .padding(.vertical, 6)
            }
            ForEach(list) { row($0) }
        } else if error != nil {
            Button("common.retry") {
                error = nil
                Task { await load() }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    private func row(_ it: CloudIntegration) -> some View {
        let working = busy.contains(it.id)
        let vault = vaults.first { $0.id == it.vaultId }?.name ?? String(localized: "cloud.vault_gone")
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(verbatim: it.name).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
                if it.lastError != nil { Chip(String(localized: "cloud.failing"), Brand.red) }
            }
            Group {
                Text(verbatim: [CloudRules.label(it.provider), vault, cloudEvery(it.autoSyncMinutes)].joined(separator: " · "))
                if let at = it.lastSyncAt { Text("cloud.last_sync \(it.lastCount) \(relativeTime(at))") } else { Text("cloud.never_synced") }
            }
            .font(.caption)
            .foregroundColor(.secondary)
            if let e = it.lastError { Text(verbatim: e).font(.caption).foregroundColor(Brand.red) }
            HStack(spacing: 8) {
                Button("cloud.sync_now") {
                    notice = nil
                    error = nil
                    work(it.id) { await sync(it) }
                }
                Button("common.edit") { editing = Editing(integration: it) }
                Button("cloud.delete", role: .destructive) { deleting = it }
                if working { ProgressView() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(working)
            .padding(.top, 4)
        }
        .padding(.vertical, 2)
    }

    /// The error of what was just done stays: only a failed load writes one.
    private func load() async {
        do { list = try await api.list() } catch { self.error = userMessage(error) }
    }

    /// Only one thing at a time with each integration.
    private func work(_ id: String, _ block: @escaping () async -> Void) {
        guard busy.insert(id).inserted else { return }
        Task {
            await block()
            await load()
            busy.remove(id)
        }
    }

    private func sync(_ it: CloudIntegration) async {
        do {
            let r = try await api.sync(it.id)
            notice = String(localized: "cloud.sync_done \(r.discovered) \(r.created) \(r.updated)")
            error = nil
            if r.hasDetails { report = Report(name: it.name, report: r) }
            onSynced()
        } catch {
            notice = nil
            // A Proxmox with its own certificate (as it comes) asks to trust it.
            let info = (error as? TermoakError)?.apiError
            if let f = CloudRules.untrustedFingerprint(code: info?.code, details: info?.detailsJson) {
                trusting = Certificate(integration: it, fingerprint: f)
            } else {
                self.error = userMessage(error)
            }
        }
    }

    private func trust(_ c: Certificate) {
        work(c.integration.id) {
            do {
                await sync(try await api.update(c.integration.id, ["tls_fingerprint": c.fingerprint]))
            } catch {
                self.error = userMessage(error)
            }
        }
    }

    private func save(_ form: CloudForm, _ current: CloudIntegration?) async throws {
        let body = CloudRules.body(form, current: current)
        error = nil
        guard let current else {
            let new = try await api.create(body)
            notice = String(localized: "cloud.saved")
            work(new.id) { await sync(new) }
            return
        }
        if !body.isEmpty { _ = try await api.update(current.id, body) }
        notice = String(localized: "cloud.updated")
        if CloudRules.reconnects(body) { work(current.id) { await sync(current) } } else { await load() }
    }
}

/// "Every 6 hours".
private func cloudEvery(_ minutes: Int) -> String {
    if minutes <= 0 { return String(localized: "cloud.every.off") }
    if minutes % 1440 == 0 { return String(localized: "cloud.every.days \(minutes / 1440)") }
    if minutes % 60 == 0 { return String(localized: "cloud.every.hours \(minutes / 60)") }
    return String(localized: "cloud.every.minutes \(minutes)")
}

/// The form of an integration.
private struct CloudFormView: View {
    let editing: CloudIntegration?
    let vaults: [CloudChoice]
    let networks: [CloudChoice]
    let onSave: (CloudForm) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var form: CloudForm
    @State private var saving = false
    @State private var error: String?

    init(editing: CloudIntegration?, vaults: [CloudChoice], networks: [CloudChoice], onSave: @escaping (CloudForm) async throws -> Void) {
        self.editing = editing
        self.vaults = vaults
        self.networks = networks
        self.onSave = onSave
        _form = State(initialValue: editing.map { CloudForm($0) } ?? CloudForm(vaultId: vaults.first?.id))
    }

    private var isProxmox: Bool { form.provider == CloudRules.proxmox }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    if editing == nil {
                        Picker("cloud.provider", selection: $form.provider) {
                            ForEach(CloudRules.providers) { Text(verbatim: $0.label).tag($0.id) }
                        }
                        // A network belongs to its vault.
                        Picker("cloud.vault", selection: Binding(get: { form.vaultId }, set: { form.vaultId = $0; form.networkId = nil })) {
                            ForEach(vaults) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                        }
                    }
                    TextField("cloud.name", text: $form.name)
                }
                if isProxmox { proxmoxSection }
                tokenSection
                Section {
                    TextField("cloud.default_user", text: $form.defaultUser).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("cloud.tag_prefix", text: $form.tagPrefix).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Picker("cloud.every", selection: $form.autoSyncMinutes) {
                        ForEach(CloudRules.syncOptions(editing?.autoSyncMinutes ?? 0), id: \.self) { Text(verbatim: cloudEvery($0)).tag($0) }
                    }
                }
                if let error { Section { Text(verbatim: error).foregroundColor(Brand.red) } }
            }
            .navigationTitle(Text(verbatim: editing.map { String(localized: "cloud.edit_title \($0.name)") } ?? String(localized: "cloud.add_title")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else { Button(editing == nil ? "cloud.add" : "common.save", action: save) }
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(saving)
    }

    private var proxmoxSection: some View {
        let usable = networks.filter { $0.vaultId == form.vaultId }
        return Section {
            TextField("cloud.endpoint", text: $form.endpoint)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            if !usable.isEmpty || form.networkId != nil {
                Picker("cloud.network", selection: $form.networkId) {
                    Text("cloud.network_none").tag(String?.none)
                    ForEach(usable) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("cloud.endpoint_hint")
                if !usable.isEmpty { Text("cloud.network_hint") }
            }
        }
    }

    private var tokenSection: some View {
        Section {
            SecureField("cloud.token", text: $form.token).textInputAutocapitalization(.never).autocorrectionDisabled()
            if let t = CloudRules.providers.first(where: { $0.id == form.provider })?.tokensUrl, let url = URL(string: t) {
                Button("cloud.token_open") { openURL(url) }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let editing { Text("cloud.token_keep \(editing.hint)") }
                if let help = tokenHelp { Text(help) }
                Text("cloud.add_sub")
            }
        }
    }

    private var tokenHelp: LocalizedStringKey? {
        switch form.provider {
        case "hetzner": return "cloud.token_help.hetzner"
        case "digitalocean": return "cloud.token_help.digitalocean"
        case "vultr": return "cloud.token_help.vultr"
        case CloudRules.proxmox: return "cloud.token_help.proxmox"
        default: return nil
        }
    }

    private func save() {
        switch CloudRules.problem(form, creating: editing == nil) {
        case .required?: error = String(localized: "cloud.required")
        case .endpoint?: error = String(localized: "cloud.endpoint_invalid")
        case nil:
            error = nil
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await onSave(form)
                    dismiss()
                } catch {
                    self.error = userMessage(error)
                }
            }
        }
    }
}

/// What a sync left out, and the hosts whose server is gone.
private struct CloudReportView: View {
    let name: String
    let report: CloudSyncReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section { Text("cloud.sync_done \(report.discovered) \(report.created) \(report.updated)") }
                if !report.skipped.isEmpty {
                    Section("cloud.report.skipped") {
                        ForEach(Array(report.skipped.enumerated()), id: \.offset) { _, s in Text(verbatim: "\(s.label): \(why(s.reason))") }
                    }
                }
                if !report.missing.isEmpty {
                    Section {
                        ForEach(Array(report.missing.enumerated()), id: \.offset) { _, name in Text(verbatim: name) }
                    } header: {
                        Text("cloud.report.missing")
                    } footer: {
                        Text("cloud.report.missing_text")
                    }
                }
                if report.ignored > 0 { Section { Text("cloud.report.ignored \(report.ignored)") } }
            }
            .navigationTitle(Text("cloud.report.title \(name)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("common.ok") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
    }

    private func why(_ reason: String) -> String {
        switch reason {
        case "no_address": return String(localized: "cloud.report.no_address")
        case "invalid": return String(localized: "cloud.report.invalid")
        default: return reason
        }
    }
}
